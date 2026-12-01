import Foundation
import GyoshukuKit
import KaitoKit
import XCTest

final class AppleArchiveAndLZFSETests: XCTestCase {
    private func mixedPayload() -> Data {
        var data = TestCorpus.random(2 << 20)
        data.append(Data(repeating: 0x61, count: (3 << 20) + 1))
        return data
    }

    private func assertRewriteRefused(_ archive: URL, reader: ArchiveReader) throws {
        let directory = archive.deletingLastPathComponent()
        let original = try Data(contentsOf: archive)
        let originalNames = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let output = directory.appendingPathComponent("rewritten.aar")

        func checkError(_ error: Error) {
            guard case let RewriterError.unsupportedFormat(reason) = error else {
                return XCTFail("予期しない編集エラー: \(error)")
            }
            XCTAssertTrue(reason.contains("Apple Archive") && reason.contains("入力"), reason)
        }
        XCTAssertThrowsError(try ArchiveRewriter.probe(reader: reader, format: .appleArchive), "", checkError)
        XCTAssertThrowsError(try ArchiveRewriter.open(url: archive, format: .appleArchive), "", checkError)
        XCTAssertThrowsError(try ArchiveRewriter.open(url: archive, output: output, format: .appleArchive), "", checkError)

        // 入力が Apple Archive なら別形式への置換も、圧縮 tar updater からの再構築への誘導も拒否する。
        XCTAssertThrowsError(try ArchiveRewriter.probe(reader: reader, format: .tar), "", checkError)
        XCTAssertThrowsError(try ArchiveRewriter.open(url: archive, format: .tar), "", checkError)
        // entry を索引化すると上限を超える入力でも、先に形式の拒否理由を返す。
        let limits = WriterOptions(editingReadLimits: ReadLimits(maxEntrySize: 1))
        XCTAssertThrowsError(try ArchiveRewriter.open(url: archive, output: directory.appendingPathComponent("new.tar"),
                                                      format: .tar, options: limits), "", checkError)
        XCTAssertNil(CompressedTarUpdater.assess(reader: reader))
        XCTAssertThrowsError(try CompressedTarUpdater.open(reader: ArchiveReader.open(url: archive),
                                                           output: output, format: .tarLZFSE), "", checkError)
        XCTAssertThrowsError(try TarUpdater.open(url: archive, output: output))
        XCTAssertThrowsError(try LHAUpdater.open(url: archive, output: output))
        XCTAssertThrowsError(try SevenZipUpdater.open(url: archive, output: output))
        XCTAssertThrowsError(try ArchiveUpdater.open(url: archive, output: output))
        XCTAssertEqual(try Data(contentsOf: archive), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(), originalNames.sorted())
    }

    func testConvertZIPAndTarToNewAppleArchives() throws {
        try ArchiveRewriter.probe(entries: [], format: .appleArchive)
        let payload = Data([0x23, 0x21, 0x0A, 0x00, 0xFF])
        for format in [GyoshukuKit.ArchiveFormat.zip, .tar] {
            let dir = try TestSupport.directory("to-apple-archive-\(format)")
            let source = dir.appendingPathComponent("source." + format.testFileExtension)
            let link = dir.appendingPathComponent("alias")
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "tool")
            let writer = try ArchiveWriter.create(url: source, format: format)
            try writer.add(data: payload, as: "tool", permissions: 0o751)
            try writer.add(contentsOf: link, as: "alias")
            try writer.finish()
            let original = try Data(contentsOf: source)

            let input = try ArchiveReader.open(url: source, options: TestSupport.editingReaderOptions)
            try ArchiveRewriter.probe(entries: input.entries, format: .appleArchive)
            try ArchiveRewriter.probe(reader: input, format: .appleArchive)
            let output = dir.appendingPathComponent("converted.aar")
            let rewriter = try ArchiveRewriter.open(url: source, output: output, format: .appleArchive)
            try rewriter.commit()
            XCTAssertEqual(try Data(contentsOf: source), original)

            let reader = try ArchiveReader.open(url: output)
            XCTAssertEqual(reader.format, .appleArchive)
            XCTAssertEqual(reader.entries.map(\.name), ["tool", "alias"])
            let file = try XCTUnwrap(reader.entries.first { $0.name == "tool" })
            let alias = try XCTUnwrap(reader.entries.first { $0.name == "alias" })
            XCTAssertEqual(try reader.read(file), payload)
            XCTAssertEqual(file.posixPermissions, 0o751)
            XCTAssertEqual(alias.kind, .symlink)
            XCTAssertEqual(alias.formatSpecific["linkPath"], "tool")

            let extracted = dir.appendingPathComponent("extracted")
            try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
            try ReferenceTool.run("/usr/bin/aa", ["extract", "-i", output.path, "-d", extracted.path], in: dir, log: "extract")
            let tool = extracted.appendingPathComponent("tool")
            XCTAssertEqual(try Data(contentsOf: tool), payload)
            let attributes = try FileManager.default.attributesOfItem(atPath: tool.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o751)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: extracted.appendingPathComponent("alias").path), "tool")
        }
    }

    func testConvertTarTreeWithOwnersAndHardLinkToAppleArchive() throws {
        let dir = try TestSupport.directory("tar-tree-to-apple-archive")
        let tree = dir.appendingPathComponent("tree")
        let nested = tree.appendingPathComponent("nested")
        let fm = FileManager.default
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o751], ofItemAtPath: nested.path)
        let name = #"a:b\payload"#
        let payloadURL = nested.appendingPathComponent(name)
        let payload = TestCorpus.random((1 << 20) + 17)
        try payload.write(to: payloadURL)
        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: payloadURL.path)
        try fm.linkItem(at: payloadURL, to: nested.appendingPathComponent("copy"))
        let empty = nested.appendingPathComponent("empty")
        try Data().write(to: empty)

        let source = dir.appendingPathComponent("tree.tar")
        let writer = try ArchiveWriter.create(url: source, format: .tar)
        try writer.add([ArchiveAddition(path: "tree", source: .contents(of: tree),
                                        ownerIDs: ArchiveOwnerIDs(user: 123, group: 456))], events: nil)
        try writer.finish()
        let original = try Data(contentsOf: source)
        let input = try ArchiveReader.open(url: source)
        let filePath = "tree/nested/" + name
        let copyPath = "tree/nested/copy"
        let link = try XCTUnwrap(input.entries.first { $0.name == copyPath })
        XCTAssertEqual(link.kind, .hardlink)
        XCTAssertEqual(link.formatSpecific["linkPath"], filePath)
        for entry in input.entries {
            XCTAssertEqual(entry.formatSpecific["uid"], "123", entry.name)
            XCTAssertEqual(entry.formatSpecific["gid"], "456", entry.name)
        }

        let disk = try ZipEditTestSupport.info(empty)
        for preserve in [false, true] {
            let output = dir.appendingPathComponent("converted-\(preserve).aar")
            let editor = try ArchiveRewriter.open(url: source, output: output, format: .appleArchive,
                                                  options: .init(preserveOwnerIDs: preserve))
            try editor.add(contentsOf: empty, as: "added")
            try editor.commit()
            XCTAssertEqual(try Data(contentsOf: source), original)
            let reader = try ArchiveReader.open(url: output)
            XCTAssertEqual(reader.entries.map(\.name), input.entries.map(\.name) + ["added"])
            for (entry, previous) in zip(reader.entries, input.entries) {
                XCTAssertNil(entry.formatSpecific["uid"], entry.name)
                XCTAssertNil(entry.formatSpecific["gid"], entry.name)
                XCTAssertEqual(entry.posixPermissions, previous.posixPermissions, entry.name)
                XCTAssertEqual(entry.kind, previous.kind == .hardlink ? .file : previous.kind)
                if entry.kind == .file {
                    XCTAssertEqual(try reader.read(entry), entry.name == "tree/nested/empty" ? Data() : payload)
                    XCTAssertNil(entry.formatSpecific["hardLinkCluster"], entry.name)
                }
            }
            let added = try XCTUnwrap(reader.entries.last)
            XCTAssertEqual(added.formatSpecific["uid"], preserve ? String(disk.st_uid) : nil)
            XCTAssertEqual(added.formatSpecific["gid"], preserve ? String(disk.st_gid) : nil)

            let extracted = dir.appendingPathComponent("extracted-\(preserve)")
            try fm.createDirectory(at: extracted, withIntermediateDirectories: true)
            try ReferenceTool.run("/usr/bin/aa", ["extract", "-i", output.path, "-d", extracted.path], in: dir, log: "extract-\(preserve)")
            let file = extracted.appendingPathComponent(filePath)
            let copy = extracted.appendingPathComponent(copyPath)
            XCTAssertEqual(try Data(contentsOf: file), payload)
            XCTAssertEqual(try Data(contentsOf: copy), payload)
            XCTAssertNotEqual(try ZipEditTestSupport.info(file).st_ino, try ZipEditTestSupport.info(copy).st_ino)
            XCTAssertEqual(try ZipEditTestSupport.info(file).st_mode & 0o777, 0o640)
            XCTAssertEqual(try ZipEditTestSupport.info(extracted.appendingPathComponent("tree/nested")).st_mode & 0o777, 0o751)
            XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("tree/nested/empty")), Data())
        }
    }

    func testAppleArchiveRoundTripAndOfficialAACLIExtraction() throws {
        let dir = try TestSupport.directory("apple-archive-create")
        let src = dir.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: src.appendingPathComponent("sub/日本語"), withIntermediateDirectories: true)
        let textData = Data("Hello Apple Archive from GyoshukuKit!\n".utf8)
        let bigData = mixedPayload()
        let bigName = #"sub/日本語/12:34\big.bin"#
        let textURL = src.appendingPathComponent("hello.txt")
        let emptyURL = src.appendingPathComponent("sub/empty.bin")
        let bigURL = src.appendingPathComponent(bigName)
        try textData.write(to: textURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: textURL.path)
        try Data().write(to: emptyURL)
        try bigData.write(to: bigURL)
        try FileManager.default.createSymbolicLink(atPath: src.appendingPathComponent("sym.txt").path, withDestinationPath: "hello.txt")

        let aar = dir.appendingPathComponent("output.aar")
        let writer = try ArchiveWriter.create(url: aar, format: .appleArchive)
        try writer.add(contentsOf: textURL, as: "hello.txt")
        try writer.addDirectory("sub/")
        try writer.add(contentsOf: emptyURL, as: "sub/empty.bin")
        try writer.addDirectory("sub/日本語/")
        try writer.add(contentsOf: bigURL, as: bigName)
        try writer.add(contentsOf: src.appendingPathComponent("sym.txt"), as: "sym.txt")
        try writer.finish()

        // pbze header の block 幅より大きい本文を、一つの DAT として往復する。
        let bytes = try Data(contentsOf: aar)
        XCTAssertEqual(bytes.prefix(4), Data("pbze".utf8))
        guard bytes.count >= 12 else { return XCTFail("pbze header が短すぎます") }
        let blockSize = bytes.withUnsafeBytes {
            UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt64.self))
        }
        XCTAssertGreaterThan(blockSize, 0)
        XCTAssertGreaterThan(UInt64(bigData.count), blockSize)

        XCTAssertEqual(try FormatDetector.detect(url: aar), .appleArchive)
        let reader = try ArchiveReader.open(url: aar)
        XCTAssertEqual(reader.format, .appleArchive)
        let byName = Dictionary(uniqueKeysWithValues: reader.entries.map { ($0.name, $0) })
        XCTAssertEqual(try reader.read(XCTUnwrap(byName["hello.txt"])), textData)
        XCTAssertEqual(byName["hello.txt"]?.posixPermissions, 0o755)
        XCTAssertEqual(try reader.read(XCTUnwrap(byName["sub/empty.bin"])), Data())
        XCTAssertEqual(try reader.read(XCTUnwrap(byName[bigName])), bigData)
        XCTAssertEqual(byName["sym.txt"]?.kind, .symlink)
        XCTAssertEqual(byName["sym.txt"]?.formatSpecific["linkPath"], "hello.txt")

        // POSIX 名のコロンとバックスラッシュもそのまま展開される。
        let extracted = dir.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
        try ReferenceTool.run("/usr/bin/aa", ["extract", "-i", aar.path, "-d", extracted.path], in: dir, log: "extract")
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("hello.txt")), textData)
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("sub/empty.bin")), Data())
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent(bigName)), bigData)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: extracted.appendingPathComponent("sym.txt").path), "hello.txt")

        try assertRewriteRefused(aar, reader: reader)
    }

    func testRefusesOfficialAppleArchiveWithExtendedAttributesAndHardLinks() throws {
        let dir = try TestSupport.directory("apple-archive-refuse")
        let tree = dir.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        let file = tree.appendingPathComponent("file")
        try Data("hard-linked contents".utf8).write(to: file)
        try ReferenceTool.run(ReferenceTool.xattr, ["-w", "org.gyoshukukit.test", "value", file.path], in: dir, log: "xattr")
        try FileManager.default.linkItem(at: file, to: tree.appendingPathComponent("link"))

        let archive = dir.appendingPathComponent("original.yaa")
        try ReferenceTool.run("/usr/bin/aa", ["archive", "-d", tree.path, "-o", archive.path], in: dir, log: "archive")
        let reader = try ArchiveReader.open(url: archive, options: TestSupport.editingReaderOptions)
        let files = reader.entries.filter { $0.kind == .file }
        let cluster = try XCTUnwrap(files.first?.formatSpecific["hardLinkCluster"])
        XCTAssertEqual(files.count, 2)
        XCTAssertTrue(files.allSatisfy { $0.formatSpecific["hardLinkCluster"] == cluster })
        XCTAssertTrue(files.contains { $0.formatSpecific["hasExtendedAttributes"] == "true" })
        try assertRewriteRefused(archive, reader: reader)
    }

    func testSingleStreamLZFSEAndTarLZFSE() throws {
        let dir = try TestSupport.directory("single-stream-and-tar-lzfse")

        for (label, payload) in [
            ("empty", Data()),
            ("small", Data("Single stream LZFSE\n".utf8)),
            ("large", mixedPayload())
        ] {
            let src = dir.appendingPathComponent("\(label).bin")
            let dst = dir.appendingPathComponent("\(label).bin.lzfse")
            try payload.write(to: src)
            try SingleStreamCompressor.compress(file: src, to: dst, format: .lzfse)
            try SingleStreamTestSupport.assertCLI(dst, format: .lzfse, input: payload, in: dir, label: label)
            XCTAssertEqual(try FormatDetector.detect(url: dst), .lzfse, label)
            let reader = try ArchiveReader.open(url: dst)
            XCTAssertEqual(reader.format, .lzfse, label)
            XCTAssertEqual(reader.entries.map(\.name), ["\(label).bin"], label)
            XCTAssertEqual(try reader.read(reader.entries[0]), payload, label)
        }

        // .tar.lzfse
        let tarLzfse = dir.appendingPathComponent("bundle.tar.lzfse")
        let writer = try ArchiveWriter.create(url: tarLzfse, format: .tarLZFSE)
        let content = Data("tar inside LZFSE from GyoshukuKit".utf8)
        try writer.add(data: content, as: "dir/note.txt")
        try writer.finish()

        XCTAssertEqual(try FormatDetector.detect(url: tarLzfse), .lzfse)
        let reader = try ArchiveReader.open(url: tarLzfse)
        XCTAssertEqual(reader.format, .tar)
        let entry = try XCTUnwrap(reader.entries.first { $0.name == "dir/note.txt" })
        XCTAssertEqual(try reader.read(entry), content)
    }
}
