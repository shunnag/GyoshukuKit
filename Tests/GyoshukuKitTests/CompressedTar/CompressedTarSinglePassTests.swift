import Foundation
import Darwin
import Synchronization
@_spi(TarEditLayout) import KaitoKit
import XCTest
@_spi(Testing) @testable import GyoshukuKit

/// 運ぶ chunk の無い保存（fullEncode）の出力・進捗・後始末。
final class CompressedTarSinglePassTests: XCTestCase {
    private typealias Format = CompressedTarTestSupport.Format
    private enum Stop: Error { case requested }

    private struct Fixture: Sendable {
        let format: Format
        let options: WriterOptions
        let root: URL, source: URL, output: URL
        let original: Data
        /// 項目 0 を "renamed" に変えた後の image と、その part。
        let image: TarImageSource
        let parts: [Range<UInt64>]
    }

    /// commit の間の出来事。stage と進捗は呼出側の thread、符号化は worker から記録する。
    private final class Record: Sendable {
        private let storage = Mutex<(events: [String], encoded: [Int])>(([], []))
        let writes = IOEvents(), verificationReads = IOEvents()
        var events: [String] { storage.withLock { $0.events } }
        var encoded: [Int] { storage.withLock { $0.encoded } }
        var progress: [String] { events.filter { $0.contains("/") } }
        func add(_ event: String) { storage.withLock { $0.events.append(event) } }
        @discardableResult
        func encode(_ count: Int) -> Int { storage.withLock { $0.encoded.append(count); return $0.encoded.count } }
        func count(_ event: String) -> Int { events.filter { $0 == event }.count }
    }

    /// 縮まない本文を一つ持つ書庫。片を小さくし、符号化結果の合計が「並列数 × 片 × 2」を超えるようにする。
    private func fixture(_ label: String, _ format: Format, mebibytes: Int = 5, threads: Int = 2) throws -> Fixture {
        let root = try TestSupport.directory("compressed-tar-single-pass-\(label)-\(format)-\(threads)")
        let work = try TestSupport.directory("compressed-tar-single-pass-\(label)-\(format)-\(threads)-work")
        addTeardownBlock { for url in [root, work] { try? FileManager.default.removeItem(at: url) } }
        let raw = work.appendingPathComponent("input.tar"), expected = work.appendingPathComponent("expected.tar")
        let writer = try ArchiveWriter.create(url: raw, format: .tar)
        try writer.add(data: Data([1]), as: "first", modificationDate: TestSupport.date)
        try writer.add(data: TestCorpus.random(mebibytes << 20 + 129), as: "random", modificationDate: TestSupport.date)
        try writer.add(data: Data(repeating: 65, count: 300_000), as: "last", modificationDate: TestSupport.date)
        try writer.finish()
        let source = root.appendingPathComponent("source." + format.testFileExtension)
        try CompressedTarTestSupport.compress(raw, to: source, format: format)
        let plain = try TarUpdater.open(url: raw, output: expected)
        try plain.rename(entryAt: 0, to: "renamed"); try plain.commit()
        let tar = try FileByteSource(url: expected)
        let layout = try TarLayout.walk(source: tar, range: 0..<tar.length) { _, _, _ in }
        let image = TarImageSource(spans: [.init(source: tar, offset: 0, range: 0..<tar.length, isOld: true)], length: tar.length,
            members: layout.units.map { .init(start: $0.groupStart, data: $0.dataStart, end: $0.paddedEnd) },
            terminalStart: layout.membersEnd)
        let options = WriterOptions(bzip2Level: 1, prefersSpeed: true, compressionThreads: threads)
        let limits = Self.withPieceSize { CompressedTarSplicePlan.limits(format, options: options) }
        return Fixture(format: format, options: options, root: root, source: source, output: root.appendingPathComponent("output"),
                       original: try Data(contentsOf: source), image: image,
                       parts: CompressedTarSplicePlan.cuts(0..<image.length, image: image, limits: limits))
    }

    /// xz の片を、詰める上限と同じ 4 MiB まで縮める。
    private static func withPieceSize<T>(_ body: () throws -> T) rethrows -> T {
        try LZMAWriterConfiguration.$testingPieceSize.withValue(4 << 20, operation: body)
    }

    /// 項目 0 を改名して保存する。hook は記録の後に呼ぶ。
    private static func commit(_ fixture: Fixture, record: Record, forcesFullEncode: Bool = true, fault: CompressedTarUpdater.Fault? = nil,
                               beforeCommit: () throws -> Void = {},
                               stage: @escaping @Sendable (CompressedTarUpdater.Stage) throws -> Void = { _ in },
                               willEncode: @escaping @Sendable (Int) throws -> Void = { _ in },
                               progress: @escaping (ArchiveUpdater.CommitProgress) throws -> Void = { _ in }) throws -> CompressedTarCommitResult {
        let editor = try CompressedTarUpdater.open(reader: CompressedTarTestSupport.open(fixture.source), output: fixture.output,
                                                   format: fixture.format, options: fixture.options)
        try editor.rename(entryAt: 0, to: "renamed")
        try beforeCommit()
        func run() throws -> CompressedTarCommitResult {
            try ZipCopyEngine.$testingBufferSize.withValue(65_536) {
                try ZipCopyEngine.$writeObserver.withValue(record.writes.write) {
                    try SegmentedArchiveOutput.$verificationReadObserver.withValue(record.verificationReads.write) {
                        try editor.commit { update in
                            record.add("\(update.completedBytes)/\(update.totalBytes)")
                            try progress(update)
                        }
                    }
                }
            }
        }
        return try withPieceSize {
            try CompressedTarUpdater.$testingForcesFullEncode.withValue(forcesFullEncode) {
                try CompressedTarUpdater.$testingFault.withValue(fault) {
                    try CompressedTarUpdater.$testingStage.withValue({ record.add("\($0)"); try stage($0) }) {
                        try CompressedTarSpliceOutput.$testingWillEncode.withValue({ try willEncode(record.encode($0.bytes.count)) }, operation: run)
                    }
                }
            }
        }
    }

    /// 失敗した保存は出力も作業ファイルも残さず、原本に触れない。
    private func assertOnlySourceRemains(_ fixture: Fixture, _ context: String) throws {
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path), [fixture.source.lastPathComponent], context)
        XCTAssertTrue(try Data(contentsOf: fixture.source) == fixture.original, context)
    }

    /// part を一つずつ直接符号化して繋いだ書庫。
    private func assembled(_ fixture: Fixture) throws -> Data {
        let format = fixture.format, image = fixture.image
        var output = format == .tarGzip ? GzipFraming.header(level: fixture.options.deflateLevel) : format == .tarXZ ? XZFraming.streamHeader : Data()
        var crc: UInt32 = 0, records = Data()
        for part in fixture.parts {
            let window = format == .tarGzip ? min(part.lowerBound, UInt64(DeflateBlock.windowSize)) : 0
            let encoded = try CompressedTarSpliceOutput.encode(.init(
                bytes: TarLayout.bytes(image, at: part.lowerBound, count: Int(part.byteLength)),
                dictionary: TarLayout.bytes(image, at: part.lowerBound - window, count: Int(window)),
                final: part.upperBound == image.length), format: format, options: fixture.options)
            output.append(encoded.bytes)
            crc = GzipFraming.combineCRC(crc, encoded.crc, length: part.byteLength)
            records.append(XZFraming.vli(encoded.unpaddedSize)); records.append(XZFraming.vli(part.byteLength))
        }
        if format == .tarGzip { output.append(GzipFraming.trailer(crc: crc, imageLength: image.length)) }
        if format == .tarXZ {
            try XZFraming.emitIndexAndFooter(records: records, blockCount: UInt64(fixture.parts.count)) { output.append($0) }
        }
        return output
    }

    func testOutputEqualsPartsEncodedInOrder() throws {
        for format in CompressedTarTestSupport.formats {
            let fixture = try fixture("bytes", format), record = Record()
            let result = try Self.commit(fixture, record: record)
            XCTAssertEqual(result.strategy, .fullEncode(.noReusableChunk), "\(format)")
            let bytes = try Data(contentsOf: fixture.output)
            XCTAssertTrue(try bytes == assembled(fixture), "\(format)")
            XCTAssertEqual(result.reencodedImageBytes, fixture.image.length, "\(format)")
            XCTAssertEqual(result.carriedCompressedBytes, 0, "\(format)")
            XCTAssertEqual(result.segments.count, 1, "\(format)")
            // 先頭から隙間も書直しも無く書く。
            var end: UInt64 = 0
            for range in record.writes.ranges.drop(while: { $0.lowerBound != 0 || $0.upperBound < 65_536 }) {
                XCTAssertEqual(range.lowerBound, end, "\(format)")
                end = range.upperBound
            }
            XCTAssertEqual(end, UInt64(bytes.count), "\(format)")
        }
    }

    /// 進捗の値と、stage に対する順序。値は part の image 長と自己照合の読取りを順に数えたもの。
    func testProgressSequence() throws {
        for format in CompressedTarTestSupport.formats {
            let fixture = try fixture("progress", format), record = Record()
            _ = try Self.commit(fixture, record: record)
            let steps = fixture.parts.map(\.byteLength), checks = record.verificationReads.events.map { UInt64($0.count) }
            let total = (steps + checks).reduce(0, +)
            var expected = ["planned"] + steps.map { _ in "encoding" } + ["0/\(total)"], completed: UInt64 = 0, notified: UInt64 = 0
            func advance(_ count: UInt64) {
                completed += count
                if completed - notified >= 4 << 20, completed < total { notified = completed; expected.append("\(completed)/\(total)") }
            }
            steps.forEach(advance)
            expected.append("selfCheck")
            checks.forEach(advance)
            expected.append("\(total)/\(total)")
            XCTAssertEqual(record.events, expected, "\(format)")
            if format == .tarBzip2 {
                // 値そのものも固定する。自己照合の読取りは圧縮した長さで決まり、libbz2 は macOS のものなので、
                // OS の libbz2 の出力が変わったら採り直す。
                XCTAssertEqual(record.progress, ["0/10836940", "4501536/10836940", "9078981/10836940", "10836940/10836940"])
            }
        }
    }

    func testFaultsKeepTheirReasons() throws {
        // V1 は worker の失敗を包んで返す。
        func decoding(_ reason: String) -> String { "V1: \(TarUpdaterError.outputVerificationFailed(reason: reason))" }
        let faults: [(Format, [(CompressedTarUpdater.Fault, String)])] = [
            (.tarGzip, [(.trailerCRC, "V2 gzip framing"), (.flipEncodedByte, decoding("inflate status -3")), (.shiftLedger, "V0 coverage")]),
            (.tarBzip2, [(.flipEncodedByte, decoding("bzip2 length/end")), (.shiftLedger, "V0 coverage")]),
            (.tarXZ, [(.xzIndexLength, "V2 xz stream framing"), (.dropXZBlock, "V0 final coverage"),
                      (.flipEncodedByte, decoding("xz length/end")), (.shiftLedger, "V0 coverage")])]
        for (format, faults) in faults {
            let fixture = try fixture("fault", format)
            for (fault, expected) in faults {
                let record = Record()
                XCTAssertThrowsError(try Self.commit(fixture, record: record, fault: fault)) {
                    guard case TarUpdaterError.outputVerificationFailed(let reason) = $0 else { return XCTFail("\(format) \(fault): \($0)") }
                    XCTAssertEqual(reason, expected, "\(format) \(fault)")
                }
                try assertOnlySourceRemains(fixture, "\(format) \(fault)")
            }
        }
    }

    /// 符号化・記録・自己照合のどこで止めても、同じ error を返して後始末をする。
    func testStoppingRemovesTheOutput() async throws {
        enum Point: String, CaseIterable, Sendable {
            case encoder, encodingStage, encodingTask, firstProgress, firstProgressTask, laterProgress, lastProgress, selfCheck
        }
        for format in CompressedTarTestSupport.formats {
            let fixture = try fixture("stop", format)
            for point in Point.allCases {
                let record = Record(), context = "\(format) \(point)"
                try await Task {
                    XCTAssertThrowsError(try Self.commit(fixture, record: record, stage: { stage in
                        if stage == .selfCheck, point == .selfCheck { throw Stop.requested }
                        guard stage == .encoding, record.count("encoding") == 3 else { return }
                        if point == .encodingStage { throw Stop.requested }
                        if point == .encodingTask { withUnsafeCurrentTask { $0?.cancel() } }
                    }, willEncode: { if point == .encoder, $0 == 3 { throw Stop.requested } }, progress: { update in
                        let first = update.completedBytes == 0, last = update.completedBytes == update.totalBytes
                        if first, point == .firstProgressTask { withUnsafeCurrentTask { $0?.cancel() } }
                        if point == (first ? .firstProgress : last ? .lastProgress : .laterProgress) { throw Stop.requested }
                    }), context) {
                        if point == .encodingTask || point == .firstProgressTask { XCTAssertTrue($0 is CancellationError, "\(context): \($0)") }
                        else { XCTAssertTrue($0 is Stop, "\(context): \($0)") }
                    }
                }.value
                if [.encoder, .encodingStage, .encodingTask].contains(point) { XCTAssertEqual(record.progress, [], context) }
                if [.firstProgress, .firstProgressTask].contains(point) { XCTAssertEqual(record.progress.count, 1, context) }
                try assertOnlySourceRemains(fixture, context)
            }
        }
    }

    /// 出力がファイルの上限（1 MiB）を超えると、書込の error を返して途中の出力を消す。
    func testWriteFailureRemovesTheOutput() throws {
        let previous = signal(SIGXFSZ, SIG_IGN)
        defer { signal(SIGXFSZ, previous) }
        for format in CompressedTarTestSupport.formats {
            let fixture = try fixture("write-failure", format), record = Record()
            var saved = rlimit()
            XCTAssertEqual(getrlimit(RLIMIT_FSIZE, &saved), 0)
            var limited = saved
            limited.rlim_cur = 1 << 20
            XCTAssertEqual(setrlimit(RLIMIT_FSIZE, &limited), 0)
            defer { XCTAssertEqual(setrlimit(RLIMIT_FSIZE, &saved), 0) }
            XCTAssertThrowsError(try Self.commit(fixture, record: record)) {
                XCTAssertEqual($0 as? WriterError, .io(operation: "pwrite archive", code: EFBIG), "\(format)")
            }
            XCTAssertGreaterThanOrEqual(record.writes.bytes, 1 << 20, "\(format)")
            try assertOnlySourceRemains(fixture, "\(format)")
        }
    }

    /// open の後に出力の名前を取られたら、作成の error を返して他人の file に触れない。
    func testCreateFailureKeepsTheForeignFile() throws {
        for format in CompressedTarTestSupport.formats {
            let fixture = try fixture("create-failure", format), record = Record()
            XCTAssertThrowsError(try Self.commit(fixture, record: record, beforeCommit: { try Data([99]).write(to: fixture.output) })) {
                XCTAssertEqual($0 as? WriterError, .io(operation: "create compressed tar", code: EEXIST), "\(format)")
            }
            XCTAssertEqual(try Data(contentsOf: fixture.output), Data([99]), "\(format)")
            try FileManager.default.removeItem(at: fixture.output)
            try assertOnlySourceRemains(fixture, "\(format)")
        }
    }

    /// 符号化の間に原本が変わったら、最初の進捗を通知した直後に見つける。
    func testSourceChangeIsFoundAfterTheFirstProgress() throws {
        for format in CompressedTarTestSupport.formats {
            let fixture = try fixture("source-change", format), record = Record()
            XCTAssertThrowsError(try Self.commit(fixture, record: record, progress: { update in
                guard update.completedBytes == 0 else { return }
                try FileManager.default.setAttributes([.modificationDate: TestSupport.date], ofItemAtPath: fixture.source.path)
            })) { XCTAssertEqual($0 as? UpdaterError, .sourceChanged, "\(format)") }
            XCTAssertEqual(record.progress.count, 1, "\(format)")
            try assertOnlySourceRemains(fixture, "\(format)")
        }
    }

    /// 運ぶ chunk があれば、従来どおり符号化を終えて最初の進捗を通知した後に出力を作る。
    func testSpliceCreatesTheOutputAfterEncoding() throws {
        for format in CompressedTarTestSupport.formats {
            let fixture = try fixture("splice", format), record = Record()
            let output = fixture.output
            let result = try Self.commit(fixture, record: record, forcesFullEncode: false, stage: { stage in
                if stage == .encoding { XCTAssertFalse(FileManager.default.fileExists(atPath: output.path), "\(format)") }
            }, progress: { update in
                if update.completedBytes == 0 { XCTAssertFalse(FileManager.default.fileExists(atPath: output.path), "\(format)") }
            })
            guard case .splice(_, let reencoded) = result.strategy else { return XCTFail("\(format): \(result.strategy)") }
            XCTAssertEqual(record.count("encoding"), reencoded, "\(format)")
            // cache に収まらない橋は書出しでもう一度符号化する。
            XCTAssertGreaterThanOrEqual(record.encoded.count, reencoded, "\(format)")
        }
    }

    /// 全 part をちょうど一度ずつ符号化する。
    func testEachPartIsEncodedOnce() throws {
        for format in CompressedTarTestSupport.formats {
            for threads in [1, 3] {
                let fixture = try fixture("once", format, mebibytes: 9, threads: threads), record = Record()
                _ = try Self.commit(fixture, record: record)
                XCTAssertEqual(record.encoded.sorted(), fixture.parts.map { Int($0.byteLength) }.sorted(), "\(format) \(threads)")
                XCTAssertEqual(record.encoded.count, record.count("encoding"), "\(format) \(threads)")
            }
        }
    }

    /// 出力は符号化の前に作り、圧縮 byte を溜めずに書き進める。途中で取り消せば消える。
    func testOutputGrowsWhileEncoding() throws {
        for format in CompressedTarTestSupport.formats {
            let fixture = try fixture("growing", format), record = Record()
            let output = fixture.output, last = fixture.parts.count, sizes = Mutex<[off_t]>([])
            XCTAssertThrowsError(try Self.commit(fixture, record: record, stage: { stage in
                guard stage == .encoding else { return }
                if let size = try? ZipEditTestSupport.info(output).st_size { sizes.withLock { $0.append(size) } }
                if record.count("encoding") == last { throw CancellationError() }
            })) { XCTAssertTrue($0 is CancellationError, "\(format): \($0)") }
            let seen = sizes.withLock { $0 }
            XCTAssertEqual(seen.count, last, "\(format)")
            XCTAssertEqual(seen, seen.sorted(), "\(format)")
            XCTAssertGreaterThan(seen.last ?? 0, 0, "\(format)")
            XCTAssertEqual(record.progress, [], "\(format)")
            try assertOnlySourceRemains(fixture, "\(format)")
        }
    }

    /// 出力を作れない保存は、一つも符号化せず、進捗も通知しない。
    func testCreateFailureComesBeforeEncoding() throws {
        for format in CompressedTarTestSupport.formats {
            let fixture = try fixture("create-first", format), record = Record()
            XCTAssertThrowsError(try Self.commit(fixture, record: record, beforeCommit: { try Data([99]).write(to: fixture.output) }))
            XCTAssertEqual(record.events, ["planned"], "\(format)")
            XCTAssertEqual(record.encoded, [], "\(format)")
        }
    }
}
