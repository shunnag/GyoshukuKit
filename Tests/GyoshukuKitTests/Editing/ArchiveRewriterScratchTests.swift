import Darwin
import Foundation
import KaitoKit
import XCTest
@testable import GyoshukuKit

/// ArchiveRewriter が本文を一時ファイルへ退避する経路の試験。通るのは、内容を展開する hard link の参照先と、
/// サイズの分からない entry だけ。
final class ArchiveRewriterScratchTests: XCTestCase {
    private typealias Member = (TarRecords.Entry, Data)
    private static let mib = 1024 * 1024

    private func directory(_ label: String) throws -> URL {
        let directory = try TestSupport.directory("rewriter-scratch-" + label)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func file(_ name: String, _ data: Data) -> Member {
        (.init(name: Data(name.utf8), size: UInt64(data.count), mtime: 1_700_000_001), data)
    }

    private func link(_ name: String, to target: String) -> Member {
        (.init(name: Data(name.utf8), mtime: 1_700_000_001, type: TarRecords.TypeFlag.hardLink, link: Data(target.utf8)), Data())
    }

    private func archive(_ members: [Member], in root: URL) throws -> URL {
        let url = root.appendingPathComponent("source")
        try TarEditTestSupport.archive(members, at: url)
        return url
    }

    /// 参照先を削除した hard link か、サイズの分からない gzip。どちらも carry の前に全体を退避する。
    private func buffered(_ data: Data, unknownSize: Bool, output: URL?, format: GyoshukuKit.ArchiveFormat,
                          in root: URL) throws -> ArchiveRewriter {
        guard unknownSize else {
            let source = try archive([file("target", data), link("hard", to: "target")], in: root)
            let rewriter = try ArchiveRewriter.open(url: source, output: output, format: format)
            try rewriter.remove(entriesAt: [0])
            return rewriter
        }
        let source = root.appendingPathComponent("source")
        var bytes = Data()
        try GzipCompressor(level: 6).write(data, finish: true) { bytes.append($0) }
        try bytes.write(to: source)
        XCTAssertNil(try ArchiveReader.open(url: source).entries[0].uncompressedSize)
        return try ArchiveRewriter.open(url: source, output: output, format: format)
    }

    private static func workDirectory(in root: URL) throws -> URL? {
        try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix(".gyoshuku-rewrite-") }
    }

    private func withLimit(_ resource: Int32, _ value: rlim_t, _ body: () throws -> Void) throws {
        var saved = rlimit()
        XCTAssertEqual(getrlimit(resource, &saved), 0)
        var limited = saved
        limited.rlim_cur = min(saved.rlim_cur, value)
        XCTAssertEqual(setrlimit(resource, &limited), 0)
        defer { XCTAssertEqual(setrlimit(resource, &saved), 0) }
        try body()
    }

    /// 三回読む参照先の間に、別の参照先の退避と読取りを挟む。内容だけでなく、同じ項目を直接書いた書庫の byte とも比べる。
    func testHardLinkTargetBufferGivesTheSameBytesOnEveryRead() throws {
        let a = TestCorpus.random(700_001), b = Data(a.prefix(300_003).reversed()), c = Data(a.dropFirst(300_000).prefix(300_007))
        let last = Data("last".utf8)
        // b を退避した後で a を読み直し、その後に c を退避する。退避する位置が読取りでずれれば b1 の内容が変わる。
        let members = [file("a", a), link("a1", to: "a"), file("b", b), link("a2", to: "a"), file("c", c), link("b1", to: "b"),
                       link("c1", to: "c"), file("empty", Data()), link("empty1", to: "empty"), link("a3", to: "a"), file("last", last)]
        let bodies = [a, a, b, a, c, b, c, Data(), Data(), a, last]
        let targets = [0, 2, 4, 7]
        let options = AdditionProgressTestSupport.options
        for format in AdditionProgressTestSupport.formats + [.appleArchive] {
            // tar は残る参照先への hard link をそのまま運び、退避しない。
            for removed in format.isTar ? [targets] : [[], targets] {
                let label = "\(format)-\(removed.count)"
                let root = try directory("reads-" + label)
                let source = try archive(members, in: root)
                let survivors = try ArchiveReader.open(url: source, options: TestSupport.editingReaderOptions).entries
                    .filter { !removed.contains($0.index) }
                let output = root.appendingPathComponent("output." + format.testFileExtension)
                let rewriter = try ArchiveRewriter.open(url: source, output: output, format: format, options: options)
                try rewriter.remove(entriesAt: removed)
                try rewriter.commit()

                let reader = try ArchiveReader.open(url: output)
                XCTAssertEqual(reader.entries.map(\.name), survivors.map(\.name), label)
                for (entry, original) in zip(reader.entries, survivors) {
                    XCTAssertEqual(entry.kind, .file, "\(label) \(entry.name)")
                    XCTAssertTrue(try reader.read(entry) == bodies[original.index], "\(label) \(entry.name)")
                }

                let direct = root.appendingPathComponent("direct." + format.testFileExtension)
                let writer = try ArchiveWriter.create(url: direct, format: format, options: options)
                for entry in survivors {
                    var rest = bodies[entry.index][...]
                    try writer.addEntry(path: entry.name, mode: ArchiveRepresentability.mode(for: entry), size: UInt64(rest.count),
                                        date: TestSupport.date, atime: nil, owners: format.isTar ? (0, 0) : nil) { count in
                        let bytes = rest.prefix(min(count, IOChunk.size))
                        rest = rest.dropFirst(bytes.count)
                        return Data(bytes)
                    }
                }
                try writer.finish()
                XCTAssertTrue(try Data(contentsOf: output) == Data(contentsOf: direct), label)
            }
        }
    }

    /// 参照先を全て退避してから link を運ぶ並びでも、通常の 256 FD 制限で参照先の数だけ展開できる。
    func testHundredsOfHardLinkTargetsFitTheDefaultDescriptorLimit() throws {
        let root = try directory("descriptors"), count = 300
        let bodies = (0..<count).map { Data("payload \($0)".utf8) }
        let source = try archive(bodies.indices.map { file("target-\($0)", bodies[$0]) }
                                 + bodies.indices.map { link("link-\($0)", to: "target-\($0)") }, in: root)
        let output = root.appendingPathComponent("output.zip")
        let rewriter = try ArchiveRewriter.open(url: source, output: output, format: .zip)
        try withLimit(RLIMIT_NOFILE, 256) { try rewriter.commit() }
        let reader = try ArchiveReader.open(url: output)
        XCTAssertEqual(reader.entries.count, count * 2)
        for entry in reader.entries { XCTAssertEqual(try reader.read(entry), bodies[entry.index % count], entry.name) }
    }

    /// 4 MiB を退避した時の通知で取り消す。残りを退避せずに止まり、作業ディレクトリも出力も残さない。
    func testCancellationDuringBufferingLeavesNothingBehind() async throws {
        for inPlace in [false, true] {
            for cancelsTask in [false, true] {
                let root = try directory("cancel-\(inPlace)-\(cancelsTask)")
                let output = root.appendingPathComponent("output.tar")
                let source = try archive([file("target", Data(repeating: 0x61, count: 9 * Self.mib + 1)), link("hard", to: "target")], in: root)
                let before = try Data(contentsOf: source)
                try await Task {
                    let rewriter = try ArchiveRewriter.open(url: source, output: inPlace ? nil : output, format: .tar)
                    try rewriter.remove(entriesAt: [0])
                    var completed: [UInt64] = []
                    XCTAssertThrowsError(try rewriter.commit(progress: { update in
                        guard update.completedBytes > 0 else { return }
                        completed.append(update.completedBytes)
                        guard cancelsTask else { throw CancellationError() }
                        withUnsafeCurrentTask { $0?.cancel() }
                    })) { XCTAssertTrue($0 is CancellationError, "\($0)") }
                    XCTAssertEqual(completed, [UInt64(4 * Self.mib)])
                    XCTAssertThrowsError(try rewriter.commit()) { XCTAssertEqual($0 as? RewriterError, .invalidState) }
                }.value
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["source"])
                XCTAssertEqual(try Data(contentsOf: source), before)
            }
        }
    }

    /// 退避の書込の失敗は FileHandle の error のまま返す。縮む内容なので、1 MiB の制限を超えるのは退避だけ。
    func testBufferWriteFailureKeepsTheFileHandleError() throws {
        let previous = signal(SIGXFSZ, SIG_IGN)
        defer { signal(SIGXFSZ, previous) }
        for unknownSize in [false, true] {
            let root = try directory("write-failure-\(unknownSize)")
            let rewriter = try buffered(Data(count: 3 * Self.mib), unknownSize: unknownSize,
                                        output: root.appendingPathComponent("output.tar.gz"), format: .tarGzip, in: root)
            try withLimit(RLIMIT_FSIZE, rlim_t(Self.mib)) {
                XCTAssertThrowsError(try rewriter.commit()) {
                    let error = $0 as NSError
                    XCTAssertEqual(error.domain, NSCocoaErrorDomain, "\(error)")
                    XCTAssertEqual((error.userInfo[NSUnderlyingErrorKey] as? NSError)?.code, Int(EFBIG), "\(error)")
                }
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["source"])
        }
    }

    /// 退避先を作れない時の operation は "create entry buffer" のまま返す。
    func testBufferCreationFailureKeepsItsOperation() throws {
        for unknownSize in [false, true] {
            let root = try directory("create-failure-\(unknownSize)")
            let rewriter = try buffered(Data([1, 2, 3]), unknownSize: unknownSize,
                                        output: root.appendingPathComponent("output.tar"), format: .tar, in: root)
            XCTAssertThrowsError(try rewriter.commit(progress: { _ in
                let work = try XCTUnwrap(Self.workDirectory(in: root))
                try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: work.path)
            })) { XCTAssertEqual($0 as? WriterError, .io(operation: "create entry buffer", code: EACCES)) }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["source"])
        }
    }
}
