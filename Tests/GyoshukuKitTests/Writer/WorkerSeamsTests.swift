import Darwin
import Foundation
import Synchronization
import XCTest
@testable import GyoshukuKit

/// 一括追加の間だけの状態（項目数・失敗の帰属先）が届く範囲と、試験の差替えを worker へ渡す経路を固定する。
final class WorkerSeamsTests: XCTestCase {
    private static let piece = 256 << 10

    private static var thread: mach_port_t { pthread_mach_thread_np(pthread_self()) }

    /// 補助 finder を使うかの判断一つ。項目数は判断した thread から見えた値。
    private struct Choice: Equatable, CustomStringConvertible {
        let onCaller: Bool
        let batchCount: Int
        let assists: Bool
        var description: String { "\(onCaller ? "caller" : "worker"):\(batchCount):\(assists)" }

        static func caller(_ batchCount: Int, _ assists: Bool) -> Self { .init(onCaller: true, batchCount: batchCount, assists: assists) }
        static func worker(_ batchCount: Int, _ assists: Bool) -> Self { .init(onCaller: false, batchCount: batchCount, assists: assists) }
    }

    private final class Choices: Sendable {
        private let caller = WorkerSeamsTests.thread
        private let values = Mutex<[Choice]>([])
        func record(_ batchCount: Int, _ assists: Bool) {
            let choice = Choice(onCaller: WorkerSeamsTests.thread == caller, batchCount: batchCount, assists: assists)
            values.withLock { $0.append(choice) }
        }
        /// 前回の呼出しの後の判断を返す。
        func take() -> [Choice] {
            values.withLock { values in
                defer { values = [] }
                return values
            }
        }
        func observe<T>(_ body: () throws -> T) rethrows -> T {
            try LZMAWriterConfiguration.$testingAssistance.withValue(record, operation: body)
        }
    }

    private static func root(_ label: String) throws -> URL { try TestSupport.directory("worker-seams-\(label)") }

    private static func file(_ url: URL, size: Int) throws -> URL {
        try LZMAEncoderCorpus.text(size: size).write(to: url)
        return url
    }

    private static func files(_ root: URL, _ prefix: String, count: Int, size: Int = 200 << 10) throws -> [ArchiveAddition] {
        try (0..<count).map { index in
            let name = "\(prefix)\(index)"
            return ArchiveAddition(path: name, source: .contents(of: try file(root.appendingPathComponent(name), size: size)))
        }
    }

    /// 一括追加が項目別の追加へ戻す directory。中の file は一つ。
    private static func folders(_ root: URL, _ prefix: String, count: Int, size: Int = 200 << 10) throws -> [ArchiveAddition] {
        try (0..<count).map { index in
            let url = root.appendingPathComponent("\(prefix)\(index)")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            _ = try file(url.appendingPathComponent("file"), size: size)
            return ArchiveAddition(path: "\(prefix)\(index)", source: .contents(of: url))
        }
    }

    // 補助 finder の条件を満たす、辞書の小さい自前 encoder。
    private static func options(_ solid: SevenZipSolidMode = .off, threads: Int = 4) -> WriterOptions {
        WriterOptions(compressionMethod: .xz, sevenZipMethod: .lzma2, sevenZipSolid: solid, lzmaLevel: 4,
                      useCompressionHeuristic: false, compressionThreads: threads)
    }

    private static func writer(_ root: URL, _ format: ArchiveFormat, options: WriterOptions) throws -> ArchiveWriter {
        try ArchiveWriter.create(url: root.appendingPathComponent("\(UUID().uuidString).\(format)"), format: format,
                                 options: options, lzmaChunkSize: piece)
    }

    // MARK: 一括追加の項目数

    // 三項目は四並列の半分を超えるので補助せず、二項目と項目別の追加は補助する。
    func testCallerThreadChoosesTheAssistantFromTheBatchCount() throws {
        let root = try Self.root("choices")
        defer { try? FileManager.default.removeItem(at: root) }
        for format: ArchiveFormat in [.sevenZip, .tarXZ, .tarLzip, .zip] {
            let make = format == .zip ? Self.folders : Self.files
            let three = try make(root, "\(format)-a", 3, 200 << 10), two = try make(root, "\(format)-b", 2, 200 << 10)
            let choices = Choices()
            // ZIP の directory の中の XZ は項目窓の上限を超え、呼出側の thread が片を投入する。
            try EntryCompressionConfiguration.$testingInputLimit.withValue(128 << 10) {
                try choices.observe {
                    let writer = try LZMAWriterConfiguration.$testingPieceSize.withValue(Self.piece) {
                        try Self.writer(root, format, options: Self.options())
                    }
                    try writer.add(three, events: nil)
                    let first = choices.take()
                    try writer.add(two, events: nil)
                    let second = choices.take()
                    try writer.add(data: LZMAEncoderCorpus.text(size: 200 << 10), as: "single", modificationDate: TestSupport.date)
                    let single = choices.take()
                    try writer.finish()
                    let end = choices.take()
                    if format.isTar {
                        // member は次の member か終端が来た時に一片として投入する。
                        XCTAssertEqual(first, [.caller(3, false), .caller(3, false)], "\(format)")
                        XCTAssertEqual(second, [.caller(2, true), .caller(2, true)], "\(format)")
                        XCTAssertEqual(single, [.caller(1, true)], "\(format)")
                        XCTAssertEqual(end, [.caller(1, true), .caller(1, false)], "\(format)")
                    } else {
                        XCTAssertEqual(first, [.caller(3, false), .caller(3, false), .caller(3, false)], "\(format)")
                        XCTAssertEqual(second, [.caller(2, true), .caller(2, true)], "\(format)")
                        XCTAssertEqual(single, [.caller(1, true)], "\(format)")
                        XCTAssertEqual(end, [], "\(format)")
                    }
                }
            }
        }
    }

    // folder の worker が片を投入する時は、一括追加の中でも項目数を 1 とみなす。
    func testFolderWorkersDoNotSeeTheBatchCount() throws {
        let root = try Self.root("folder-workers")
        defer { try? FileManager.default.removeItem(at: root) }
        let items = try Self.files(root, "item", count: 3, size: 2 * Self.piece)
        let started = Mutex<Set<String>>([]), changed = DispatchSemaphore(value: 0)
        let choices = Choices()
        try choices.observe {
            let writer = try SevenZipWriter.$testingWorkerRead.withValue({ name, _ in
                if started.withLock({ $0.insert(name).inserted }) { changed.signal() }
            }) {
                try Self.writer(root, .sevenZip, options: Self.options(.on(blockSize: UInt64(2 * Self.piece)), threads: 8))
            }
            // 呼出側が未着手の folder を引き受けないよう、投入した worker の開始を待つ。
            try writer.add(items) { event in
                guard case .didFinish = event else { return }
                XCTAssertEqual(changed.wait(timeout: .now() + 10), .success)
            }
            try writer.finish()
        }
        XCTAssertEqual(started.withLock { $0 }, ["item0", "item1", "item2"])
        XCTAssertEqual(choices.take(), Array(repeating: .worker(1, true), count: 6))
    }

    // 窓を使わず呼出側の thread が folder を直接符号化する時は、その時点の項目数を見る。
    func testDirectFoldersSeeTheBatchCountOfTheirSubmission() throws {
        let root = try Self.root("direct-folders")
        defer { try? FileManager.default.removeItem(at: root) }
        let three = try Self.files(root, "a", count: 3, size: 2 * Self.piece)
        let two = try Self.files(root, "b", count: 2, size: 2 * Self.piece)
        let choices = Choices()
        try choices.observe {
            try SevenZipWriter.$testingOldDrain.withValue(true) {
                let writer = try Self.writer(root, .sevenZip, options: Self.options(.on(blockSize: UInt64(Self.piece))))
                try writer.add(three, events: nil)
                XCTAssertEqual(choices.take(), Array(repeating: .caller(3, false), count: 6))
                try writer.add(two, events: nil)
                XCTAssertEqual(choices.take(), Array(repeating: .caller(2, true), count: 4))
                try writer.add(data: LZMAEncoderCorpus.text(size: 2 * Self.piece), as: "single", modificationDate: TestSupport.date)
                XCTAssertEqual(choices.take(), Array(repeating: .caller(1, true), count: 2))
                try writer.finish()
                XCTAssertEqual(choices.take(), [])
            }
            // 一括追加が開いたままにした folder は、finish の時点で項目数 1 になる。
            let writer = try Self.writer(root, .sevenZip, options: Self.options(.on()))
            try writer.add(three, events: nil)
            XCTAssertEqual(choices.take(), [])
            try writer.finish()
            XCTAssertEqual(choices.take(), Array(repeating: .caller(1, true), count: 6))
        }
    }

    // MARK: 入れ子と並行

    // 同じ writer の通知の中の一括追加は自分の項目数を使い、戻れば外側の項目数へ戻る。
    func testNestedBatchOnTheSameWriterRestoresTheOuterCount() throws {
        let root = try Self.root("nested-same-writer")
        defer { try? FileManager.default.removeItem(at: root) }
        let outer = try Self.folders(root, "outer", count: 3), inner = try Self.files(root, "inner", count: 2)
        let choices = Choices()
        try choices.observe {
            let writer = try Self.writer(root, .sevenZip, options: Self.options())
            var nested = false
            try writer.add(outer) { event in
                guard case .progress(index: 1, _) = event, !nested else { return }
                nested = true
                // directory 自身は空の片、中の file は一片。
                XCTAssertEqual(choices.take(), [.caller(3, false), .caller(3, false)])
                try writer.add(inner, events: nil)
                XCTAssertEqual(choices.take(), [.caller(2, true), .caller(2, true)])
            }
            XCTAssertTrue(nested)
            XCTAssertEqual(choices.take(), Array(repeating: .caller(3, false), count: 4))
            try writer.finish()
        }
    }

    func testConcurrentWritersKeepTheirOwnBatchCount() throws {
        let root = try Self.root("concurrent")
        defer { try? FileManager.default.removeItem(at: root) }
        let counts = [3, 2], entered = counts.map { _ in DispatchSemaphore(value: 0) }, group = DispatchGroup()
        let results = Mutex<[Int: Result<[Choice], any Error>]>([:])
        for (side, count) in counts.enumerated() {
            let items = try Self.files(root, "side\(side)-", count: count)
            Thread.detachNewThread(in: group) {
                let result = Result<[Choice], any Error> {
                    let choices = Choices()
                    // 双方が一括追加の中にいる間だけ、項目を受け取り、終える。
                    func meet() {
                        entered[side].signal()
                        XCTAssertEqual(entered[1 - side].wait(timeout: .now() + 10), .success)
                    }
                    try choices.observe {
                        let writer = try Self.writer(root, .sevenZip, options: Self.options())
                        try writer.add(items) { event in
                            if event == .willStart(index: 0) || event == .didFinish(index: count - 1) { meet() }
                        }
                        try writer.finish()
                    }
                    return choices.take()
                }
                results.withLock { $0[side] = result }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 60), .success)
        XCTAssertEqual(try results.withLock { try $0[0]?.get() }, Array(repeating: .caller(3, false), count: 3))
        XCTAssertEqual(try results.withLock { try $0[1]?.get() }, Array(repeating: .caller(2, true), count: 2))
    }
}

private extension Thread {
    /// 終わりを group へ知らせる thread。TaskLocal も GCD の thread も共有しない。
    static func detachNewThread(in group: DispatchGroup, _ body: @escaping @Sendable () -> Void) {
        group.enter()
        detachNewThread {
            body()
            group.leave()
        }
    }
}
