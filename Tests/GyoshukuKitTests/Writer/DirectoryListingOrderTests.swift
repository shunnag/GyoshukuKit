import Darwin
import Foundation
import KaitoKit
import XCTest
@testable import GyoshukuKit

/// 再帰追加と進捗の事前走査が同じ子を同じ名前順で訪れることと、追加を閉じる経路と破棄の始末を全形式で固定する。
final class DirectoryListingOrderTests: XCTestCase {
    private typealias S = AdditionProgressTestSupport

    private static let formats: [GyoshukuKit.ArchiveFormat] = [
        .zip, .tar, .tarGzip, .tarBzip2, .tarXZ, .tarZstd, .tarLZMA, .tarLzip, .tarLZ4, .tarBrotli, .tarLZFSE,
        .tarCompress, .appleArchive, .sevenZip, .lha
    ]

    // 大文字小文字を分けない volume でも衝突しない名前。結合文字・合成済み・互換文字・BMP 外を混ぜる。
    // ASCII でない名前は、Foundation から連続していない文字列として返る。
    private static let names = [
        "b", "A", "a0", "Z", "z1", "10", "9", "-dash", ".hidden",
        "e\u{301}clair", "\u{e9}tude", "e", "f", "\u{212b}ngstrom", "\u{fb01}n",
        "\u{304b}", "\u{304b}\u{3099}", "\u{304c}\u{3044}", "\u{304d}", "\u{1112}\u{1161}\u{11ab}", "\u{d55c}\u{ae00}",
        "\u{1f600}", "x\u{301}\u{323}", "x\u{323}"
    ]

    // URL を経由すると名前が分解されるので、渡した byte のまま作る。
    private func createFile(_ folder: URL, _ name: String, size: Int = 0) throws {
        let fd = Darwin.open(folder.path + "/" + name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw WriterError.io(operation: "test create \(name)", code: errno) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: Data(repeating: 0x61, count: size))
        try handle.close()
    }

    // MARK: 子の順

    /// 開けない folder の子は lstat では見えるが、一覧で失敗する。最初に失敗した子を一つずつ消し、訪れる順を取り出す。
    private func visitOrder(_ folder: URL, archives: URL, progress: Bool) throws -> [String] {
        for name in Self.names { XCTAssertEqual(mkdir(folder.path + "/" + name, 0), 0, name) }
        defer { for name in Self.names { chmod(folder.path + "/" + name, 0o700) } }
        return try Self.names.indices.map { round in
            let writer = try ArchiveWriter.create(url: archives.appendingPathComponent("\(progress)-\(round).tar"), format: .tar)
            var child: URL?
            XCTAssertThrowsError(try writer.add([.init(path: "tree", source: .contents(of: folder))], events: progress ? { event in
                // 事前走査は最初の進捗より前に終わる。
                if case .progress = event { XCTFail("the pre-walk must fail before the first progress") }
            } : nil)) {
                let failure = $0 as? ArchiveAdditionError
                XCTAssertEqual((failure?.underlying as? CocoaError)?.code, .fileReadNoPermission)
                child = failure?.sourceURL
            }
            let name = try XCTUnwrap(child).lastPathComponent
            XCTAssertEqual(rmdir(folder.path + "/" + name), 0, name)
            return name
        }
    }

    func testAddWalkAndPreWalkVisitSameChildrenInSameOrder() throws {
        let root = try TestSupport.directory("listing-order")
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = Self.names.sorted(), files = root.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        for name in Self.names { try createFile(files, name) }
        for progress in [false, true] {
            for format in [GyoshukuKit.ArchiveFormat.zip, .tar] {
                let output = root.appendingPathComponent("\(progress)." + format.testFileExtension)
                let writer = try ArchiveWriter.create(url: output, format: format)
                try writer.add(contentsOf: files, as: "tree", progress: progress ? { _ in } : nil)
                try writer.finish()
                let entries = try ArchiveReader.open(url: output).entries.filter { $0.kind == .file }
                XCTAssertEqual(entries.map(\.name), expected.map { "tree/" + $0 }, "\(format)")
            }
            let folder = root.appendingPathComponent("folders-\(progress)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            XCTAssertEqual(try visitOrder(folder, archives: root, progress: progress), expected, "progress \(progress)")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        }
    }

    func testPreWalkTotalEqualsBytesActuallyRead() throws {
        let root = try TestSupport.directory("listing-total")
        defer { try? FileManager.default.removeItem(at: root) }
        let tree = root.appendingPathComponent("tree"), nested = tree.appendingPathComponent("nested/deep")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tree.appendingPathComponent("vacant"), withIntermediateDirectories: false)
        var total: UInt64 = 0
        for (index, name) in Self.names.enumerated() {
            for (folder, size) in [(tree, index * 977), (nested, index == 5 ? 300_001 : index)] {
                try createFile(folder, name, size: size)
                total += UInt64(size)
            }
        }
        // symlink の target は数えない。
        try FileManager.default.createSymbolicLink(atPath: tree.appendingPathComponent("file-link").path, withDestinationPath: "nested/deep/e")
        try FileManager.default.createSymbolicLink(atPath: tree.appendingPathComponent("folder-link").path, withDestinationPath: "nested")
        XCTAssertEqual(try ArchiveWriter.inputByteCount(tree), total)
        for format in [GyoshukuKit.ArchiveFormat.zip, .tar, .sevenZip, .appleArchive] {
            let output = root.appendingPathComponent("read." + format.testFileExtension)
            let writer = try ArchiveWriter.create(url: output, format: format)
            var read: UInt64 = 0
            try writer.add(contentsOf: tree, as: "tree") { handle, count in
                let bytes = try FileRead.readChunk(handle.fileDescriptor, upTo: count)
                read += UInt64(bytes.count)
                return bytes
            }
            try writer.finish()
            XCTAssertEqual(read, total, "\(format)")
            let reader = try ArchiveReader.open(url: output)
            XCTAssertEqual(try reader.entries.filter { $0.kind == .file }.reduce(UInt64(0)) { try $0 + UInt64(reader.read($1).count) }, total, "\(format)")

            let observed = try ArchiveWriter.create(url: root.appendingPathComponent("observed." + format.testFileExtension), format: format)
            let session = S.Session()
            try observed.add(contentsOf: tree, as: "tree", progress: session.record)
            session.check(total: total)
            try observed.finish()
        }
    }

    // MARK: 追加を閉じる経路と破棄

    // ZIP の部分出力は呼出側が消す契約。他の形式は出力も作業 file も残さない。
    private static func assertCleanedUp(_ work: URL, _ format: GyoshukuKit.ArchiveFormat, _ message: String = "", line: UInt = #line) throws {
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), format == .zip ? ["output"] : [],
                       "\(format) \(message)", line: line)
    }

    func testFinishAdditionsAfterFailedAdditionReportsInvalidState() throws {
        let root = try TestSupport.directory("finish-after-failure")
        defer { try? FileManager.default.removeItem(at: root) }
        for format in Self.formats {
            let work = try TestSupport.work(in: root)
            let writer = try ArchiveWriter.create(url: work.appendingPathComponent("output"), format: format)
            try writer.add(data: Data(repeating: 0x61, count: 100_000), as: "first", modificationDate: TestSupport.date)
            XCTAssertThrowsError(try writer.add(contentsOf: root.appendingPathComponent("missing"), as: "missing"), "\(format)") {
                XCTAssertEqual($0 as? WriterError, .io(operation: "lstat", code: ENOENT), "\(format)")
            }
            // 始末は失敗した時点で済み、破棄を待たない。
            try Self.assertCleanedUp(work, format)
            let operations: [() throws -> Void] = [
                { try writer.finishAdditions(progress: { _ in XCTFail("failed writer callback") }) },
                { try writer.finishAdditions(progress: nil) },
                { try writer.finishAdditions(meter: nil) },
                { try writer.finish() }
            ]
            for operation in operations {
                XCTAssertThrowsError(try operation(), "\(format)") { XCTAssertEqual($0 as? WriterError, .invalidState, "\(format)") }
            }
            try Self.assertCleanedUp(work, format)
        }
    }

    // 待ちの圧縮の失敗は、公開の入口でも updater が直接呼ぶ入口でも元の error のまま返り、writer を失敗にする。
    func testDrainFailureFailsWriterFromBothEntryPoints() throws {
        let root = try TestSupport.directory("finish-drain-failure")
        defer { try? FileManager.default.removeItem(at: root) }
        let failure = WriterError.compression(-77)
        for format in [GyoshukuKit.ArchiveFormat.zip, .tarGzip, .sevenZip, .lha] {
            for direct in [false, true] {
                let work = try TestSupport.work(in: root)
                let writer = try ArchiveWriter.create(
                    url: work.appendingPathComponent("output"), format: format,
                    options: .init(useCompressionHeuristic: false, compressionThreads: 4),
                    deflateEncoder: { _, _ in throw failure }, lzmaChunkSize: nil,
                    lzmaEncoder: { _ in throw failure }, lh5Encoder: { _ in throw failure })
                try writer.add(data: Data(repeating: 0x61, count: 100_000), as: "first", modificationDate: TestSupport.date)
                XCTAssertGreaterThan(writer.pendingInputBytes, 0, "\(format)")
                var calls = 0
                XCTAssertThrowsError(try {
                    if direct { try writer.finishAdditions(meter: nil) } else { try writer.finishAdditions(progress: { _ in calls += 1 }) }
                }(), "\(format)") { XCTAssertEqual($0 as? WriterError, failure, "\(format)") }
                XCTAssertEqual(calls, direct ? 0 : 1, "\(format)")
                try Self.assertCleanedUp(work, format, "direct \(direct)")
                XCTAssertThrowsError(try writer.finish()) { XCTAssertEqual($0 as? WriterError, .invalidState, "\(format)") }
            }
        }
    }

    // 開始の通知で取り消されたら、待ちが無い形式でも次の通知へ進まない。
    func testCancellationInFirstProgressStopsFinishAdditions() async throws {
        let root = try TestSupport.directory("finish-cancelled")
        defer { try? FileManager.default.removeItem(at: root) }
        for format in Self.formats {
            for filled in [false, true] {
                let work = try TestSupport.work(in: root)
                try await Task {
                    let writer = try ArchiveWriter.create(url: work.appendingPathComponent("output"), format: format)
                    if filled { try writer.add(data: Data(repeating: 0x61, count: 100_000), as: "first", modificationDate: TestSupport.date) }
                    var calls = 0
                    XCTAssertThrowsError(try writer.finishAdditions(progress: { _ in
                        calls += 1
                        withUnsafeCurrentTask { $0?.cancel() }
                    }), "\(format)") { XCTAssertTrue($0 is CancellationError, "\(format) \($0)") }
                    XCTAssertEqual(calls, 1, "\(format)")
                    try Self.assertCleanedUp(work, format, "filled \(filled)")
                    XCTAssertThrowsError(try writer.finish()) { XCTAssertEqual($0 as? WriterError, .invalidState, "\(format)") }
                }.value
            }
        }
    }

    // 最後の通知の時点で、待ちの入力だけでなく溜めた出力もファイルに揃っている。
    func testLastProgressOfFinishAdditionsFollowsBufferedOutput() throws {
        let root = try TestSupport.directory("finish-last-progress")
        defer { try? FileManager.default.removeItem(at: root) }
        for format in [GyoshukuKit.ArchiveFormat.zip, .tar, .tarGzip, .sevenZip, .lha] {
            let output = root.appendingPathComponent("output." + format.testFileExtension)
            let writer = try ArchiveWriter.create(url: output, format: format, options: .init(compressionThreads: 4))
            try writer.add(data: LHATestSupport.random(10_000), as: "first", modificationDate: TestSupport.date)
            var sizes: [Int] = []
            try writer.finishAdditions(progress: { _ in sizes.append(Int(try ZipEditTestSupport.info(output).st_size)) })
            XCTAssertEqual(sizes.count, 2, "\(format)")
            XCTAssertGreaterThan(try XCTUnwrap(sizes.last), 10_000, "\(format)")
            XCTAssertEqual(sizes.last, Int(try ZipEditTestSupport.info(output).st_size), "\(format)")
            try writer.finish()
        }
    }

    func testDeinitWithoutFinishLeavesNoOutput() throws {
        let root = try TestSupport.directory("deinit-without-finish")
        defer { try? FileManager.default.removeItem(at: root) }
        for format in Self.formats {
            for filled in [false, true] {
                let work = try TestSupport.work(in: root), output = work.appendingPathComponent("output")
                weak var released: ArchiveWriter?
                try autoreleasepool {
                    let writer = try ArchiveWriter.create(url: output, format: format)
                    released = writer
                    if filled { try writer.add(data: Data(repeating: 0x61, count: 300_000), as: "first", modificationDate: TestSupport.date) }
                    XCTAssertTrue(FileManager.default.fileExists(atPath: output.path), "\(format)")
                }
                XCTAssertNil(released, "\(format)")
                try Self.assertCleanedUp(work, format, "filled \(filled)")
            }
        }
    }
}
