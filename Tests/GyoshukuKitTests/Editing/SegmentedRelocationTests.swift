import Foundation
import CryptoKit
import Darwin
import Synchronization
import XCTest
@_spi(SevenZipEditLayout) import KaitoKit
@_spi(Testing) @testable import GyoshukuKit

/// 追加の後の予約で prefix の長さが変わり、書き終えた追加の範囲を commit が新しい位置へ動かす経路。
final class SegmentedRelocationTests: XCTestCase {
    /// copy buffer の大きさ。動かす距離と追加の長さを、これより短い・等しい・長い値から選ぶ。
    private static let step = 64
    private static let distances = [1, step - 1, step, step + 1, 200]
    private static let lengths = [0, 1, 40, step, step + 1, 130, 500]
    /// 追加を始めた位置。原本はその後ろにも続き、clone 出力では追加が上書きする。
    private static let start = 2000
    private static let source = TestCorpus.random(4000)
    private static let addition = Data((0..<500).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })
    private static let terminal = Data([0xE0, 0xE1, 0xE2])

    private enum Direction: CaseIterable { case down, up }

    /// 先頭の 100 byte を動かさず、その後を distance だけ詰める、または literal を挟んでずらす prefix。
    private static func prefix(_ direction: Direction, _ distance: Int) -> [OutputSegment] {
        direction == .down ? [.source(0..<100), .source(UInt64(100 + distance)..<UInt64(start))]
            : [.source(0..<100), .literal(length: UInt64(distance), bytes: { Data(repeating: 0xCC, count: distance) }), .source(100..<UInt64(start))]
    }

    private static func bytes(_ prefix: [OutputSegment]) throws -> Data {
        try prefix.reduce(into: Data()) { result, segment in
            switch segment {
            case .source(let range): result += source[Int(range.lowerBound)..<Int(range.upperBound)]
            case .literal(_, let bytes): result += try bytes()
            default: XCTFail("unexpected segment")
            }
        }
    }

    /// 書く原本の範囲は書込と V5 の両側の読取で 3 倍、動かす追加は 2 倍に数える。
    private static func units(_ prefix: [OutputSegment], length: Int, sequential: Bool) -> UInt64 {
        var total = UInt64(length * 2 + terminal.count), offset: UInt64 = 0
        for segment in prefix {
            switch segment {
            case .source(let range): if sequential || range.lowerBound != offset { total += segment.length * 3 }
            default: total += segment.length
            }
            offset += segment.length
        }
        return total
    }

    private struct Outcome {
        var bytes = Data(), scratches = 0
        let writes = IOEvents(), reads = IOEvents()
    }

    private static func archive(_ root: URL) throws -> URL {
        let url = root.appendingPathComponent("source.bin")
        try source.write(to: url)
        return url
    }

    /// 原本の先頭 2000 byte の後ろへ length byte を追加した出力。
    private static func appended(_ url: URL, to output: URL, length: Int, sequential: Bool) throws -> SegmentedArchiveOutput {
        let snapshot = try ArchiveSourceSnapshot(url: url, directory: output.deletingLastPathComponent(), pathExtension: "bin", disablesClone: sequential)
        let result = SegmentedArchiveOutput(snapshot: snapshot, output: output, pathExtension: "bin", sequential: sequential)
        guard sequential || result.isCloneMode else { throw XCTSkip("clone unavailable") }
        let handle = try result.beginAppend(at: UInt64(start), prefix: [.source(0..<UInt64(start))])
        try handle.write(contentsOf: addition.prefix(length))
        try handle.close()
        return result
    }

    private static func plan(_ prefix: [OutputSegment], length: Int) -> SegmentCommitPlan {
        SegmentCommitPlan(prefix: prefix, appended: UInt64(start)..<UInt64(start + length), terminal: terminal,
                          finalLength: prefix.reduce(UInt64(length + terminal.count)) { $0 + $1.length }, formatVerificationUnits: 0)
    }

    /// 追加の後に prefix を差し替えて commit し、byte・戦略・進捗・後始末を確かめる。
    private func relocate(_ url: URL, _ prefix: [OutputSegment], length: Int, sequential: Bool, _ label: String) throws -> Outcome {
        var outcome = Outcome()
        let work = try TestSupport.work(in: url.deletingLastPathComponent()), path = work.appendingPathComponent("output.bin")
        defer { try? FileManager.default.removeItem(at: work) }
        let output = try Self.appended(url, to: path, length: length, sequential: sequential), plan = Self.plan(prefix, length: length)
        let scratches = Mutex(0)
        var progress: [ArchiveUpdater.CommitProgress] = []
        let meter = CommitProgressMeter(total: output.units(for: plan)) { progress.append($0) }
        try meter.start()
        let strategy = try ScratchFile.$testingCreated.withValue({ _ in scratches.withLock { $0 += 1 } }) {
            try ZipCopyEngine.$testingBufferSize.withValue(Self.step) {
                try ZipCopyEngine.$writeObserver.withValue(outcome.writes.write) {
                    try SegmentedArchiveOutput.$verificationReadObserver.withValue(outcome.reads.write) {
                        try output.commit(plan, meter: meter) { _, _ in }
                    }
                }
            }
        }
        // finish が足す前に、書いた byte と照合で読んだ byte だけで total に届いている。
        XCTAssertEqual(meter.completed, meter.total, label)
        try meter.finish()
        outcome.bytes = try Data(contentsOf: path)
        outcome.scratches = scratches.withLock { $0 }
        XCTAssertEqual(strategy, .relocatedAppend, label)
        XCTAssertEqual(outcome.bytes, try Self.bytes(prefix) + Self.addition.prefix(length) + Self.terminal, label)
        XCTAssertEqual(meter.total, Self.units(prefix, length: length, sequential: sequential), label)
        XCTAssertEqual(meter.total, outcome.writes.bytes + outcome.reads.bytes, label)
        XCTAssertEqual(progress.first?.completedBytes, 0, label)
        XCTAssertEqual(progress.last?.completedBytes, meter.total, label)
        XCTAssertEqual(Set(progress.map(\.totalBytes)), [meter.total], label)
        XCTAssertEqual(progress.map(\.completedBytes), progress.map(\.completedBytes).sorted(), label)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), ["output.bin"], label)
        XCTAssertEqual(try Data(contentsOf: url), Self.source, label)
        return outcome
    }

    /// 距離と追加の長さの組は、重なる・接する・離れる範囲と、一度・端数付きの数回で運ぶ範囲を全て含む。
    func testBothDirectionsAcrossDistancesAndLengths() throws {
        let url = try Self.archive(TestSupport.directory("relocation-matrix"))
        for direction in Direction.allCases {
            for distance in Self.distances {
                for length in Self.lengths {
                    for sequential in [false, true] {
                        _ = try relocate(url, Self.prefix(direction, distance), length: length, sequential: sequential,
                                         "\(direction) \(distance) \(length) \(sequential)")
                    }
                }
            }
        }
        // 動かさない区間が、追加を始めた位置でちょうど終わる。
        for length in Self.lengths {
            _ = try relocate(url, [.source(0..<UInt64(Self.start)), .literal(length: 50, bytes: { Data(count: 50) })], length: length, sequential: false, "touching \(length)")
        }
    }

    /// 逐次出力の prefix は先頭から書き直すので、追加はいつも scratch へ退避する。
    func testScratchIsUsedWhenCloneIsDisabled() throws {
        let url = try Self.archive(TestSupport.directory("relocation-sequential"))
        for direction in Direction.allCases {
            for length in [0, 40, 500] {
                let outcome = try relocate(url, Self.prefix(direction, 65), length: length, sequential: true, "\(direction) \(length)")
                XCTAssertEqual(outcome.scratches, 1)
            }
        }
    }

    /// 追加が上書きした原本の範囲を、同じ位置の区間として含む prefix。commit は clone 上で書かず、V5 も読まないので、
    /// 追加の前の byte へ戻さなければ、壊れた出力がどの照合にも掛からない。
    func testSourceBytesUnderTheAppendAreRestored() throws {
        let url = try Self.archive(TestSupport.directory("relocation-restored"))
        let gap = OutputSegment.literal(length: 10, bytes: { Data(repeating: 0xDD, count: 10) })
        let shapes: [(String, [OutputSegment])] = [
            ("whole", [.source(0..<4000)]),
            ("one byte past", [.source(0..<2001)]),
            ("crossing", [.source(0..<1000), gap, .source(1010..<2060)]),
            ("beyond", [.source(10..<1990), .literal(length: 120, bytes: { Data(repeating: 0xDD, count: 120) }), .source(2100..<2200)]),
            ("last", [.source(0..<2000), gap, .source(2500..<3000), .source(2510..<2600)])
        ]
        for (name, prefix) in shapes {
            for length in Self.lengths {
                for sequential in [false, true] {
                    let outcome = try relocate(url, prefix, length: length, sequential: sequential, "\(name) \(length) \(sequential)")
                    XCTAssertEqual(outcome.scratches, 1, "\(name) \(length) \(sequential)")
                }
            }
        }
    }

    /// commit の書込のどれで取り消しても、出力・snapshot・scratch を残さず、原本を変えない。
    func testCancellationAtEveryWriteLeavesOnlyTheSource() async throws {
        let root = try TestSupport.directory("relocation-cancel"), url = try Self.archive(root)
        let before = try ZipEditTestSupport.info(url)
        for direction in Direction.allCases {
            var index = 0, completed = false
            while !completed {
                let work = try TestSupport.work(in: root), writes = Mutex(0), target = index
                let task = Task {
                    let output = try Self.appended(url, to: work.appendingPathComponent("output.bin"), length: 500, sequential: false)
                    let plan = Self.plan(Self.prefix(direction, 65), length: 500)
                    let meter = CommitProgressMeter(total: output.units(for: plan), progress: nil)
                    try ZipCopyEngine.$testingBufferSize.withValue(Self.step) {
                        try ZipCopyEngine.$writeObserver.withValue({ _, _ in
                            if writes.withLock({ $0 += 1; return $0 }) == target + 1 { withUnsafeCurrentTask { $0?.cancel() } }
                        }) { _ = try output.commit(plan, meter: meter) { _, _ in } }
                    }
                }
                let result = await task.result
                completed = writes.withLock { $0 } <= target
                if completed { XCTAssertNoThrow(try result.get()) }
                else {
                    XCTAssertThrowsError(try result.get(), "\(direction) \(index)") { XCTAssertTrue($0 is CancellationError, "\(direction) \(index): \($0)") }
                }
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), completed ? ["output.bin"] : [], "\(direction) \(index)")
                try FileManager.default.removeItem(at: work)
                index += 1
            }
            XCTAssertGreaterThan(index, 500 / Self.step + 1)
        }
        let after = try ZipEditTestSupport.info(url)
        XCTAssertEqual(try Data(contentsOf: url), Self.source)
        XCTAssertEqual(after.st_ino, before.st_ino)
        XCTAssertEqual(after.st_mtimespec.tv_sec, before.st_mtimespec.tv_sec)
        XCTAssertEqual(after.st_mtimespec.tv_nsec, before.st_mtimespec.tv_nsec)
    }

    /// 動かす区切りの書込の列。下げる時は先頭から、上げる時は末尾から進み、端数は最後に来る。
    private static func steps(_ direction: Direction, _ distance: Int, length: Int) -> [Range<UInt64>] {
        let target = direction == .down ? start - distance : start + distance
        return stride(from: 0, to: length, by: step).map { moved in
            let count = min(step, length - moved), offset = direction == .down ? moved : length - moved - count
            return UInt64(target + offset)..<UInt64(target + offset + count)
        }
    }

    /// clone 出力では scratch を作らず、追加を区切りごとに一度だけ書いて読み戻す。下げる時は prefix の後、上げる時は prefix の前に動かす。
    func testCloneMovesTheAppendInsideTheOutput() throws {
        let url = try Self.archive(TestSupport.directory("relocation-inside"))
        for direction in Direction.allCases {
            for distance in Self.distances {
                for length in Self.lengths {
                    let label = "\(direction) \(distance) \(length)", steps = Self.steps(direction, distance, length: length)
                    let outcome = try relocate(url, Self.prefix(direction, distance), length: length, sequential: false, label)
                    let target = UInt64(direction == .down ? Self.start - distance : Self.start + distance), end = target + UInt64(length)
                    let writes = outcome.writes.ranges
                    XCTAssertEqual(outcome.scratches, 0, label)
                    XCTAssertEqual(writes.last, end..<(end + UInt64(Self.terminal.count)), label)
                    XCTAssertEqual(Array(direction == .down ? writes.dropLast().suffix(steps.count) : writes.prefix(steps.count)), steps, label)
                    let prefix = direction == .down ? writes.dropLast(steps.count + 1) : writes.dropLast().dropFirst(steps.count)
                    XCTAssertTrue(prefix.allSatisfy { $0.lowerBound >= 100 && $0.upperBound <= target }, label)
                    XCTAssertEqual(Array(outcome.reads.ranges.prefix(steps.count)), steps, label)
                }
            }
        }
        let touching = try relocate(url, [.source(0..<UInt64(Self.start)), .literal(length: 50, bytes: { Data(count: 50) })], length: 500, sequential: false, "touching")
        XCTAssertEqual(touching.scratches, 0)
    }

    /// 動かしている途中の失敗。出力・snapshot を残さず、原本の byte と inode、更新日時を変えない。
    private func assertFailedMove(_ url: URL, _ direction: Direction, distance: Int, _ label: String,
                                  onWrite: @escaping @Sendable (URL, UInt64, Int) -> Void = { _, _, _ in },
                                  onRead: @escaping @Sendable (URL, UInt64, Int) -> Void = { _, _, _ in },
                                  check: (any Error) -> Void) throws {
        let work = try TestSupport.work(in: url.deletingLastPathComponent()), path = work.appendingPathComponent("output.bin")
        defer { try? FileManager.default.removeItem(at: work) }
        let before = try ZipEditTestSupport.info(url)
        let output = try Self.appended(url, to: path, length: 500, sequential: false), plan = Self.plan(Self.prefix(direction, distance), length: 500)
        let meter = CommitProgressMeter(total: output.units(for: plan), progress: nil)
        XCTAssertThrowsError(try ZipCopyEngine.$testingBufferSize.withValue(Self.step) {
            try ZipCopyEngine.$writeObserver.withValue({ onWrite(path, $0, $1) }) {
                try SegmentedArchiveOutput.$verificationReadObserver.withValue({ onRead(path, $0, $1) }) {
                    try output.commit(plan, meter: meter) { _, _ in XCTFail("format verification ran: \(label)") }
                }
            }
        }, label, check)
        let after = try ZipEditTestSupport.info(url)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), [], label)
        XCTAssertEqual(try Data(contentsOf: url), Self.source, label)
        XCTAssertEqual(after.st_ino, before.st_ino, label)
        XCTAssertEqual(after.st_mtimespec.tv_sec, before.st_mtimespec.tv_sec, label)
        XCTAssertEqual(after.st_mtimespec.tv_nsec, before.st_mtimespec.tv_nsec, label)
    }

    /// 一つ目の区切りを読み戻した直後に出力が縮むと、次の区切りの読取で失敗する。
    func testFaultAfterTheFirstMovedStepLeavesOnlyTheSource() throws {
        let url = try Self.archive(TestSupport.directory("relocation-fault"))
        for direction in Direction.allCases {
            for distance in Self.distances {
                let reads = Mutex(0)
                try assertFailedMove(url, direction, distance: distance, "\(direction) \(distance)", onRead: { path, _, _ in
                    if reads.withLock({ $0 += 1; return $0 }) == 1 { XCTAssertEqual(truncate(path.path, 0), 0) }
                }, check: { XCTAssertEqual($0 as? UpdaterError, .sourceChanged) })
                XCTAssertEqual(reads.withLock { $0 }, 1)
            }
        }
    }

    /// 動かした先の byte は、区切りごとに読み戻して比べる。どの区切りの端が壊れても公開しない。
    func testEveryMovedStepIsReadBack() throws {
        let url = try Self.archive(TestSupport.directory("relocation-read-back"))
        for direction in Direction.allCases {
            for distance in [1, 65, 200] {
                for (index, step) in Self.steps(direction, distance, length: 500).enumerated() {
                    for offset in [step.lowerBound, step.upperBound - 1] {
                        try assertFailedMove(url, direction, distance: distance, "\(direction) \(distance) \(index)", onWrite: { path, written, _ in
                            guard written == step.lowerBound else { return }
                            let fd = open(path.path, O_RDWR)
                            defer { close(fd) }
                            var byte: UInt8 = 0
                            XCTAssertEqual(pread(fd, &byte, 1, off_t(offset)), 1)
                            byte ^= 1
                            XCTAssertEqual(pwrite(fd, &byte, 1, off_t(offset)), 1)
                        }, check: { XCTAssertEqual($0 as? UpdaterRouteError, .outputVerificationFailed(reason: "relocated bytes")) })
                    }
                }
            }
        }
    }

    // MARK: 形式ごとの session

    private struct Session {
        let bytes: Data
        let relocated: Bool
        let scratches: Int
    }

    /// 一つの書庫を編集して commit し、出力と、その間に作った scratch の数を返す。
    private func session(_ source: URL, _ format: GyoshukuKit.ArchiveFormat, sequential: Bool, options: WriterOptions = WriterOptions(),
                         _ edits: (any ArchiveEditing) throws -> Void) throws -> Session {
        let work = try TestSupport.work(in: source.deletingLastPathComponent())
        defer { try? FileManager.default.removeItem(at: work) }
        let output = work.appendingPathComponent("output." + format.testFileExtension), before = try Data(contentsOf: source)
        let scratches = Mutex(0)
        var progress: [ArchiveUpdater.CommitProgress] = []
        func run(_ editor: any ArchiveEditing, _ commit: (((ArchiveUpdater.CommitProgress) throws -> Void)?) throws -> Void) throws {
            try edits(editor)
            try ScratchFile.$testingCreated.withValue({ _ in scratches.withLock { $0 += 1 } }) { try commit { progress.append($0) } }
        }
        // 形式の境界と揃わない大きさで、一つの追加を何度にも分けて運ぶ。
        let relocated: Bool = try ZipCopyEngine.$testingBufferSize.withValue(1000) {
            switch format {
            case .tar:
                let editor = try TarUpdater.$testingDisablesClone.withValue(sequential) { try TarUpdater.open(url: source, output: output, options: options) }
                try run(editor, editor.commit(progress:))
                return editor.lastCommitStrategy == .relocatedAppend
            case .sevenZip:
                let editor = try SevenZipUpdater.$testingDisablesClone.withValue(sequential) { try SevenZipUpdater.open(url: source, output: output, options: options) }
                try run(editor, editor.commit(progress:))
                return editor.lastCommitStrategy == .relocatedAppend
            default:
                let editor = try LHAUpdater.$testingDisablesClone.withValue(sequential) { try LHAUpdater.open(url: source, output: output, options: options) }
                try run(editor, editor.commit(progress:))
                return editor.lastCommitStrategy == .relocatedAppend
            }
        }
        XCTAssertEqual(progress.first?.completedBytes, 0)
        XCTAssertEqual(progress.last?.completedBytes, progress.last?.totalBytes)
        XCTAssertEqual(Set(progress.map(\.totalBytes)).count, 1)
        XCTAssertEqual(try Data(contentsOf: source), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: work.path), [output.lastPathComponent])
        return Session(bytes: try Data(contentsOf: output), relocated: relocated, scratches: scratches.withLock { $0 })
    }

    /// clone と逐次の出力を比べる。逐次は常に scratch から先頭順に書くので、clone の再配置の期待値になる。
    /// 退避の scratch は、clone では追加を出力の中で動かせない時（movesInside が false）だけ作る。
    @discardableResult
    private func assertSameOutput(_ source: URL, _ format: GyoshukuKit.ArchiveFormat, options: WriterOptions = WriterOptions(), names: [String], label: String, movesInside: Bool = true,
                                  _ edits: (any ArchiveEditing) throws -> Void) throws -> (clone: Session, sequential: Session) {
        let clone = try session(source, format, sequential: false, options: options, edits)
        let sequential = try session(source, format, sequential: true, options: options, edits)
        XCTAssertTrue(clone.relocated && sequential.relocated, label)
        XCTAssertEqual(clone.bytes, sequential.bytes, label)
        XCTAssertEqual(clone.scratches, sequential.scratches - (movesInside ? 1 : 0), label)
        let output = source.deletingLastPathComponent().appendingPathComponent("result-\(label)." + format.testFileExtension)
        try clone.bytes.write(to: output)
        let reader = try ArchiveReader.open(url: output)
        XCTAssertEqual(reader.entries.map(\.name), names, label)
        XCTAssertEqual(try reader.read(XCTUnwrap(reader.entries.last)), Self.payload, label)
        return (clone, sequential)
    }

    private static let payload = TestCorpus.random(20_000)
    private static func add(_ editor: any ArchiveEditing) throws {
        try editor.add(data: payload, as: "added", modificationDate: TestSupport.date, permissions: 0o644)
    }

    func testTarSessionsMatchSequentialOutput() throws {
        let root = try TestSupport.directory("relocation-tar"), source = try TarEditTestSupport.fixture(root, size: 100)
        let names = (0..<6).map { String(format: "file-%06d", $0) }, long = String(repeating: "n", count: 150)
        try assertSameOutput(source, .tar, names: names.dropFirst() + ["added"], label: "down") {
            try Self.add($0); try $0.remove(entriesAt: [0])
        }
        try assertSameOutput(source, .tar, names: [names[0], long] + names[2...] + ["added"], label: "up") {
            try Self.add($0); try $0.rename(entryAt: 1, to: long)
        }
        // 1,024 byte の member を除いた後に、改名で同じ長さの pax が増え、後ろの member は原本と同じ位置へ戻る。
        let restored = try assertSameOutput(source, .tar, names: [long, names[1]] + names[3...] + ["added"], label: "restored", movesInside: false) {
            try $0.remove(entriesAt: [2]); try Self.add($0); try $0.rename(entryAt: 0, to: long)
        }
        let (layout, _, _) = try TarEditTestSupport.scan(source), last = layout.member(5)
        XCTAssertEqual(restored.clone.bytes[Int(last.groupStart)..<Int(last.paddedEnd)],
                       try Data(contentsOf: source)[Int(last.groupStart)..<Int(last.paddedEnd)])
        XCTAssertEqual(restored.clone.scratches, 1)
    }

    func testLHASessionsMatchSequentialOutput() throws {
        let root = try TestSupport.directory("relocation-lha"), source = try LHAUpdateSupport.generated(root)
        let names = (0..<6).map { String(format: "file-%06d", $0) }
        try assertSameOutput(source, .lha, names: names.dropFirst() + ["added"], label: "down") {
            try Self.add($0); try $0.remove(entriesAt: [0])
        }
        try assertSameOutput(source, .lha, names: [names[0], "a-longer-name-than-before"] + names[2...] + ["added"], label: "up") {
            try Self.add($0); try $0.rename(entryAt: 1, to: "a-longer-name-than-before")
        }
    }

    func testSevenZipSessionsMatchSequentialOutput() throws {
        let root = try TestSupport.directory("relocation-7z"), source = try SevenZipEditSupport.source(root)
        let original = try SevenZipEditSupport.reader(source).entries.map(\.name)
        try assertSameOutput(source, .sevenZip, names: original.dropFirst() + ["added"], label: "down") {
            try Self.add($0); try $0.remove(entriesAt: [0])
        }
        // よく縮む solid folder の残りを Copy で作り直すと、folder が元より長くなる。
        let solid = root.appendingPathComponent("solid.7z")
        let writer = try ArchiveWriter.create(url: solid, format: .sevenZip, options: .init(sevenZipSolid: .on(), compressionThreads: 1))
        for index in 0..<3 { try writer.add(data: Data(repeating: UInt8(index), count: 5000), as: "zeros-\(index)", modificationDate: TestSupport.date) }
        try writer.finish()
        let grown = try assertSameOutput(solid, .sevenZip, options: .init(sevenZipMethod: .copy, compressionThreads: 1),
                                         names: ["zeros-1", "zeros-2", "added"], label: "up") {
            try Self.add($0); try $0.remove(entriesAt: [0])
        }
        let result = root.appendingPathComponent("result-up.7z")
        let old = try XCTUnwrap(SevenZipEditModel.read(SevenZipEditSupport.reader(solid))), new = try XCTUnwrap(SevenZipEditModel.read(SevenZipEditSupport.reader(result)))
        XCTAssertGreaterThan(new.packs[0].length, old.packs[0].length)
        XCTAssertGreaterThan(UInt64(grown.clone.bytes.count), new.mainPackEnd)
    }

    // 計測（opt-in）。大きい file を一つ追加した後の予約で prefix の長さを変え、commit の時間と書いた量、出力の SHA-256 を出す。
    // remove は追加を前へ、rename は後ろへ動かす。SHA-256 は計測の外で取り、変更の前後の出力を比べる。
    func testLargeRelocatedAppendCommitTimings() throws {
        let size = try OptInGate.count("GYOSHUKU_RELOCATED_APPEND_MIB", minimum: 1)
        // 入力、scratch、出力の新旧の範囲。
        try TestSupport.requireScratchBytes(UInt64(size) << 22)
        let rounds = max(1, OptInGate.integer("GYOSHUKU_RELOCATED_APPEND_ROUNDS", default: 3))
        let root = try TestSupport.directory("relocated-append-\(size)")
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("input.bin")
        FileManager.default.createFile(atPath: input.path, contents: nil)
        let file = try FileHandle(forWritingTo: input)
        var block = TestCorpus.random(1 << 20)
        for index in 0..<size {
            // 塊ごとに先頭を変え、順序や位置の取違えも SHA-256 に出す。
            withUnsafeBytes(of: UInt64(index).littleEndian) { block.replaceSubrange(0..<8, with: $0) }
            try file.write(contentsOf: block)
        }
        try file.synchronize()
        try file.close()
        try FileManager.default.setAttributes([.modificationDate: TestSupport.date, .posixPermissions: 0o644], ofItemAtPath: input.path)
        let tar = try TarEditTestSupport.fixture(root, size: 65536), sevenZip = try SevenZipEditSupport.source(root)
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        ScaleProbe.report(tag: "RELOCATED-APPEND", columns: ["format", "op", "round", "mib", "add_ms", "commit_ms", "packs_ms", "verification_ms",
            "written_bytes", "strategy", "output_bytes", "sha256"])
        for round in 0..<rounds {
            for (format, operation) in [("tar", "remove"), ("tar", "rename"), ("7z", "remove")] {
                let output = root.appendingPathComponent("output." + format), writes = IOEvents(), verification = Mutex(0.0)
                let editor: any ArchiveEditing = format == "tar" ? try TarUpdater.open(url: tar, output: output)
                    : try SevenZipUpdater.open(url: sevenZip, output: output, options: .init(sevenZipMethod: .copy))
                let start = now()
                try editor.add(contentsOf: input, as: "input.bin")
                if operation == "remove" { try editor.remove(entriesAt: [0]) } else { try editor.rename(entryAt: 0, to: String(repeating: "n", count: 150)) }
                let edited = now()
                try SegmentedArchiveOutput.$testingVerificationElapsed.withValue({ seconds in verification.withLock { $0 = seconds } }) {
                    try ZipCopyEngine.$writeObserver.withValue(writes.write) { try editor.commit() }
                }
                let commit = now() - edited, statistics = (editor as? SevenZipUpdater)?.lastCommitStatistics
                // 7z は updater が共有部品の照合時間を自分の統計へ取り込む。
                let checked = statistics.map { $0.v2Seconds + $0.selfCheckSeconds } ?? verification.withLock { $0 }
                let strategy = (editor as? TarUpdater)?.lastCommitStrategy.map { "\($0)" } ?? (editor as? SevenZipUpdater)?.lastCommitStrategy.map { "\($0)" } ?? "-"
                XCTAssertEqual(strategy, "relocatedAppend")
                let result = try FileHandle(forReadingFrom: output)
                var hash = SHA256(), length = 0
                while try autoreleasepool(invoking: {
                    guard let bytes = try result.read(upToCount: 4 << 20), !bytes.isEmpty else { return false }
                    hash.update(data: bytes); length += bytes.count
                    return true
                }) {}
                try result.close()
                let times = [edited - start, commit, statistics?.packsSeconds ?? (commit - checked), checked].map { String(format: "%.3f", $0 * 1000) }
                let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
                ScaleProbe.report(tag: "RELOCATED-APPEND", columns: [format, operation, "\(round)", "\(size)"] + times
                    + ["\(writes.bytes)", strategy, "\(length)", digest])
                try FileManager.default.removeItem(at: output)
            }
        }
    }
}
