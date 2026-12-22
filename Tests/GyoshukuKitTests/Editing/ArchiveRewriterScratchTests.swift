import Darwin
import Foundation
import KaitoKit
import Synchronization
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

    /// 同じ entry を通常ファイルとして writer へ直接書いた書庫の byte。bodies は open 時の index 順。
    private func direct(_ entries: [ArchiveEntry], bodies: [Data], format: GyoshukuKit.ArchiveFormat, options: WriterOptions,
                        in root: URL) throws -> Data {
        let url = root.appendingPathComponent("direct." + format.testFileExtension)
        let writer = try ArchiveWriter.create(url: url, format: format, options: options)
        for entry in entries {
            var rest = bodies[entry.index][...]
            try writer.addEntry(path: entry.name, mode: ArchiveRepresentability.mode(for: entry), size: UInt64(rest.count),
                                date: TestSupport.date, atime: nil, owners: format.isTar ? (0, 0) : nil) { count in
                let bytes = rest.prefix(min(count, IOChunk.size))
                rest = rest.dropFirst(bytes.count)
                return Data(bytes)
            }
        }
        try writer.finish()
        return try Data(contentsOf: url)
    }

    /// rewriter の作業ディレクトリの中身。まだ無ければ nil。
    private static func workContents(in root: URL) throws -> [String]? {
        try workDirectory(in: root).map { try FileManager.default.contentsOfDirectory(atPath: $0.path) }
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

                XCTAssertTrue(try Data(contentsOf: output) == direct(survivors, bodies: bodies, format: format, options: options, in: root), label)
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

    /// 退避が作った ScratchFile。fd の番号は閉じた後に使い回されるので inode と組にする。
    private struct Scratch: Equatable {
        let descriptor: Int32
        let inode: ino_t
        let links: nlink_t
        let size: off_t

        init?(_ descriptor: Int32) {
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { return nil }
            self.descriptor = descriptor
            inode = info.st_ino
            links = info.st_nlink
            size = info.st_size
        }

        /// 今も同じファイルを開いていれば、その状態。閉じていれば nil。
        var current: Scratch? { Scratch(descriptor).flatMap { $0.inode == inode ? $0 : nil } }
    }

    /// 退避は書いている間も、後の link が読むまでの間も名前を持たない。参照先が複数でも一つのファイルを共有する。
    func testHardLinkTargetBuffersShareOneAnonymousFile() throws {
        for inPlace in [false, true] {
            let root = try directory("anonymous-\(inPlace)")
            let size = 5 * Self.mib + 1, small = Data([4, 5, 6])
            let source = try archive([file("a", Data(repeating: 0x61, count: size)), file("b", small),
                                      link("a1", to: "a"), link("b1", to: "b"), link("a2", to: "a"), link("a3", to: "a")], in: root)
            let output = root.appendingPathComponent("output.tar")
            let rewriter = try ArchiveRewriter.open(url: source, output: inPlace ? nil : output, format: .tar)
            try rewriter.remove(entriesAt: [0, 1])
            let created = Mutex<[Scratch?]>([])
            // tar の writer は scratch を作らないので、観測できるのは退避だけ。
            let named = inPlace ? ["source"] : []
            var sizes: [off_t] = []
            func inspect() throws {
                XCTAssertEqual(try Self.workContents(in: root), named)
                let scratch = try XCTUnwrap(created.withLock { $0 }.first??.current)
                XCTAssertEqual(scratch.links, 0)
                sizes.append(scratch.size)
            }
            try ScratchFile.$testingCreated.withValue({ fd in created.withLock { $0.append(Scratch(fd)) } }) {
                try rewriter.commit(progress: { update in
                    if update.completedBytes == UInt64(4 * Self.mib) { try inspect() }
                }, didCarry: { _, _ in try inspect() })
            }
            XCTAssertEqual(sizes, [off_t(4 * Self.mib)] + Array(repeating: off_t(size + small.count), count: 4))
            XCTAssertEqual(created.withLock { $0.count }, 1)
            XCTAssertNil(created.withLock { $0 }.first??.current)
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), inPlace ? ["source"] : ["source", "output.tar"])
            let reader = try ArchiveReader.open(url: inPlace ? source : output)
            XCTAssertEqual(try reader.entries.map { try reader.read($0).count }, [size, small.count, size, size])
        }
    }

    /// 参照先の合計がファイルの上限を超える前に次のファイルへ移る。移った後も、前のファイルの参照先を読める。
    func testHardLinkTargetBuffersRollOverBeforeTheFileSizeLimit() throws {
        XCTAssertEqual(ArchiveRewriter.bufferFileLimit, 4_294_967_295)
        let random = TestCorpus.random(2_500_003)
        let a = Data(random.prefix(700_001)), b = Data(random.dropFirst(700_001).prefix(299_999)), c = Data([7])
        let big = random, d = Data(random.suffix(300_007)), e = Data(random.suffix(500_000).prefix(400_001))
        // e は d と同じファイルへ退避する。その前に、閉じていてはならない前のファイルを読む。
        let members = [file("a", a), link("a1", to: "a"), file("b", b), link("a2", to: "a"), file("empty", Data()), file("c", c),
                       link("b1", to: "b"), link("c1", to: "c"), file("big", big), link("a3", to: "a"), file("d", d),
                       link("big1", to: "big"), link("b2", to: "b"), link("d1", to: "d"), link("c2", to: "c"), file("e", e),
                       link("d2", to: "d"), link("a4", to: "a"), link("e1", to: "e"), link("empty1", to: "empty"), link("big2", to: "big")]
        let bodies = [a, a, b, a, Data(), c, b, c, big, a, d, big, b, d, c, e, d, a, e, Data(), big]
        let targets = [0, 2, 4, 5, 8, 10, 15]
        // a と b でちょうど 1,000,000 byte。上限が 1 byte 小さければ b から次のファイルへ移り、big はどちらでも単独で上限を超える。
        for (limit, expected) in [(1_000_000, [1_000_000, 1, 2_500_003, 700_008]), (999_999, [700_001, 300_000, 2_500_003, 700_008])] {
            let root = try directory("rollover-\(limit)")
            let source = try archive(members, in: root)
            let survivors = try ArchiveReader.open(url: source).entries.filter { !targets.contains($0.index) }
            let output = root.appendingPathComponent("output.tar"), options = AdditionProgressTestSupport.options
            let rewriter = try ArchiveRewriter.open(url: source, output: output, format: .tar, options: options)
            try rewriter.remove(entriesAt: targets)
            // tar の writer は scratch を作らないので、観測できるのは退避だけ。
            let created = Mutex<[Scratch?]>([])
            var sizes: [Int] = []
            try ArchiveRewriter.$testingBufferFileLimit.withValue(UInt64(limit)) {
                try ScratchFile.$testingCreated.withValue({ fd in created.withLock { $0.append(Scratch(fd)) } }) {
                    try rewriter.commit { _, _ in
                        XCTAssertEqual(try Self.workContents(in: root), [])
                        let open = try created.withLock { $0 }.map { try XCTUnwrap($0?.current) }
                        XCTAssertEqual(open.map(\.links), open.map { _ in 0 })
                        sizes = open.map { Int($0.size) }
                    }
                }
            }
            XCTAssertEqual(sizes, expected)
            XCTAssertEqual(created.withLock { $0 }.compactMap { $0?.current }, [])
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["source", "output.tar"])
            XCTAssertTrue(try Data(contentsOf: output) == direct(survivors, bodies: bodies, format: .tar, options: options, in: root))
        }
    }

    /// 一つずつならファイルの上限に収まる参照先は、合計が上限を超えても退避できる。出力は縮むので上限に触れない。
    func testHardLinkTargetsMayExceedTheFileSizeLimitInTotal() throws {
        let previous = signal(SIGXFSZ, SIG_IGN)
        defer { signal(SIGXFSZ, previous) }
        let root = try directory("total"), count = 3, body = Data(count: 700_001)
        let source = try archive((0..<count).map { file("target-\($0)", body) }
                                 + (0..<count).map { link("link-\($0)", to: "target-\($0)") }, in: root)
        let output = root.appendingPathComponent("output.tar.gz")
        let rewriter = try ArchiveRewriter.open(url: source, output: output, format: .tarGzip)
        try rewriter.remove(entriesAt: Array(0..<count))
        try ArchiveRewriter.$testingBufferFileLimit.withValue(UInt64(Self.mib)) {
            try withLimit(RLIMIT_FSIZE, rlim_t(Self.mib)) { try rewriter.commit() }
        }
        let reader = try ArchiveReader.open(url: output)
        XCTAssertEqual(reader.entries.map(\.name), (0..<count).map { "link-\($0)" })
        for entry in reader.entries { XCTAssertTrue(try reader.read(entry) == body, entry.name) }
    }

    /// 退避を通らない書庫は scratch を作らない。
    func testRewriteWithoutBufferedEntriesCreatesNoScratch() throws {
        let root = try directory("unbuffered")
        let source = try archive([file("a", Data([1])), link("a1", to: "a")], in: root)
        let created = Mutex(0)
        try ScratchFile.$testingCreated.withValue({ _ in created.withLock { $0 += 1 } }) {
            try ArchiveRewriter.open(url: source, output: root.appendingPathComponent("output.tar"), format: .tar).commit()
        }
        XCTAssertEqual(created.withLock { $0 }, 0)
    }

    /// サイズの分からない entry も名前を持たず、取り消しても成功しても閉じる。
    func testUnknownSizeBufferIsAnonymousAndClosed() async throws {
        for cancels in [false, true] {
            let root = try directory("unknown-\(cancels)")
            let data = TestCorpus.random(700_001)
            let output = root.appendingPathComponent("output.tar")
            // rewriter は Task の中で開く。gzip は fixture として先に作る。
            _ = try buffered(data, unknownSize: true, output: output, format: .tar, in: root)
            let created = Mutex<[Scratch?]>([])
            try await Task {
                let rewriter = try ArchiveRewriter.open(url: root.appendingPathComponent("source"), output: output, format: .tar)
                try ScratchFile.$testingCreated.withValue({ fd in
                    created.withLock { $0.append(Scratch(fd)) }
                    XCTAssertEqual(try? Self.workContents(in: root), [])
                    if cancels { withUnsafeCurrentTask { $0?.cancel() } }
                }) {
                    guard cancels else { return try rewriter.commit() }
                    XCTAssertThrowsError(try rewriter.commit()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
                }
            }.value
            XCTAssertEqual(created.withLock { $0.map { $0?.links } }, [0])
            XCTAssertNil(created.withLock { $0 }.first??.current)
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), cancels ? ["source"] : ["source", "output.tar"])
            if !cancels {
                let reader = try ArchiveReader.open(url: output)
                XCTAssertTrue(try reader.read(reader.entries[0]) == data)
            }
        }
    }

    /// 退避先の容量不足は、名前付きの一時ファイルを作れない時と同じ WriterError で返す。
    func testFreeSpaceFaultDuringBufferingKeepsTheErrorType() throws {
        for unknownSize in [false, true] {
            let root = try directory("space-\(unknownSize)")
            let rewriter = try buffered(Data([1, 2, 3]), unknownSize: unknownSize,
                                        output: root.appendingPathComponent("output.tar"), format: .tar, in: root)
            try ScratchFile.$testingFreeSpaceReserve.withValue(.max) {
                XCTAssertThrowsError(try rewriter.commit()) {
                    XCTAssertEqual($0 as? WriterError, .io(operation: "create entry buffer", code: ENOSPC))
                }
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["source"])
        }
        // 退避の無い同じ形式の書込は、この注入に触れない。
        let root = try directory("space-unbuffered")
        let source = try archive([file("a", Data([1])), link("a1", to: "a")], in: root)
        try ScratchFile.$testingFreeSpaceReserve.withValue(.max) {
            try ArchiveRewriter.open(url: source, output: root.appendingPathComponent("output.tar"), format: .tar).commit()
        }
    }
}
