import Foundation
import GyoshukuKit
import KaitoKit
import XCTest

final class AppleArchiveAndLZFSETests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gyoshuku-aa-lzfse-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func runAA(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/aa")
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        let out = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let err = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, "aa failed: \(err)")
        return out
    }

    func testAppleArchiveRoundTripAndOfficialAACLIExtraction() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: src.appendingPathComponent("sub/日本語"), withIntermediateDirectories: true)
        let textData = Data("Hello Apple Archive from GyoshukuKit!\n".utf8)
        let bigData = Data((0..<200_000).map { UInt8(($0 * 29 + 7) & 0xFF) })
        let textURL = src.appendingPathComponent("hello.txt")
        let emptyURL = src.appendingPathComponent("sub/empty.bin")
        let bigURL = src.appendingPathComponent("sub/日本語/big.bin")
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
        try writer.add(contentsOf: bigURL, as: "sub/日本語/big.bin")
        try writer.add(contentsOf: src.appendingPathComponent("sym.txt"), as: "sym.txt")
        try writer.finish()

        // 1. Verify via KaitoKit
        XCTAssertEqual(try FormatDetector.detect(url: aar), .appleArchive)
        let reader = try ArchiveReader.open(url: aar)
        XCTAssertEqual(reader.format, .appleArchive)
        let byName = Dictionary(uniqueKeysWithValues: reader.entries.map { ($0.name, $0) })
        XCTAssertEqual(try reader.read(XCTUnwrap(byName["hello.txt"])), textData)
        XCTAssertEqual(byName["hello.txt"]?.posixPermissions, 0o755)
        XCTAssertEqual(try reader.read(XCTUnwrap(byName["sub/empty.bin"])), Data())
        XCTAssertEqual(try reader.read(XCTUnwrap(byName["sub/日本語/big.bin"])), bigData)
        XCTAssertEqual(byName["sym.txt"]?.kind, .symlink)
        XCTAssertEqual(byName["sym.txt"]?.formatSpecific["linkPath"], "hello.txt")

        // 2. Verify via Apple's official /usr/bin/aa extract
        let extracted = dir.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
        _ = try runAA(["extract", "-i", aar.path, "-d", extracted.path])
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("hello.txt")), textData)
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("sub/empty.bin")), Data())
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("sub/日本語/big.bin")), bigData)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: extracted.appendingPathComponent("sym.txt").path), "hello.txt")

        // 3. Verify ArchiveRewriter edit (add, rename, remove) on .aar
        let rewriter = try ArchiveRewriter.open(url: aar, format: .appleArchive)
        try rewriter.add(data: Data("added".utf8), as: "added.txt")
        let emptyIdx = try XCTUnwrap(reader.entries.first { $0.name == "sub/empty.bin" }?.index)
        try rewriter.remove(entriesAt: [emptyIdx])
        let helloIdx = try XCTUnwrap(reader.entries.first { $0.name == "hello.txt" }?.index)
        try rewriter.rename(entryAt: helloIdx, to: "renamed.txt")
        try rewriter.commit()

        let edited = try ArchiveReader.open(url: aar)
        let editedNames = Set(edited.entries.map(\.name))
        XCTAssertTrue(editedNames.contains("renamed.txt"))
        XCTAssertTrue(editedNames.contains("added.txt"))
        XCTAssertFalse(editedNames.contains("hello.txt"))
        XCTAssertFalse(editedNames.contains("sub/empty.bin"))
        XCTAssertEqual(try edited.read(XCTUnwrap(edited.entries.first { $0.name == "renamed.txt" })), textData)
        XCTAssertEqual(try edited.read(XCTUnwrap(edited.entries.first { $0.name == "added.txt" })), Data("added".utf8))
    }

    func testSingleStreamLZFSEAndTarLZFSE() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        for (label, payload) in [
            ("empty", Data()),
            ("small", Data("Single stream LZFSE\n".utf8)),
            ("large", Data((0..<120_000).map { UInt8(($0 * 13 + ($0 >> 6)) & 0xFF) }))
        ] {
            let src = dir.appendingPathComponent("\(label).bin")
            let dst = dir.appendingPathComponent("\(label).bin.lzfse")
            try payload.write(to: src)
            try SingleStreamCompressor.compress(file: src, to: dst, format: .lzfse)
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
