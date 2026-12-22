import Foundation
import KaitoKit
import Synchronization
import XCTest
@_spi(Testing) @testable import GyoshukuKit

final class TarEditPlanTests: XCTestCase {
    /// 末尾追加を編集に対していつ行うか。
    private enum Addition: CaseIterable { case none, afterEdits, beforeEdits }

    /// 一つの commit の結果と、その間に観測した I/O。
    private struct Outcome {
        var bytes = Data()
        var strategy: TarUpdater.CommitStrategy?
        var progress: [ArchiveUpdater.CommitProgress] = []
        let sourceReads = IOEvents(), writes = IOEvents(), verificationReads = IOEvents()
    }

    private func commit(_ source: URL, to output: URL, sequential: Bool, edits: (TarUpdater) throws -> Void) throws -> Outcome {
        var outcome = Outcome()
        try TarUpdater.$testingDisablesClone.withValue(sequential) {
            let editor = try TarUpdater.open(url: source, output: output)
            try edits(editor)
            try ArchiveFileSource.$readObserver.withValue(outcome.sourceReads.read) {
                try ZipCopyEngine.$writeObserver.withValue(outcome.writes.write) {
                    try SegmentedArchiveOutput.$verificationReadObserver.withValue(outcome.verificationReads.write) {
                        try editor.commit { outcome.progress.append($0) }
                    }
                }
            }
            outcome.strategy = editor.lastCommitStrategy
        }
        outcome.bytes = try Data(contentsOf: output)
        try FileManager.default.removeItem(at: output)
        return outcome
    }

    private func addOne(_ editor: TarUpdater) throws {
        try editor.add(data: Data([7]), as: "added", modificationDate: TestSupport.date, permissions: 0o644)
    }

    // 同じ長さの名前、pax が要る長い名前、変えない member、削除を混ぜた 60 member の編集。
    private static let mixedCount = 60, mixedRemoved = [5, 40]
    private static let mixedRenamed: [Int: String] = {
        var renamed: [Int: String] = [:]
        for index in 0..<mixedCount where !mixedRemoved.contains(index) && index % 4 != 3 {
            renamed[index] = String(format: "edit-%06d", index) + (index % 4 == 1 ? String(repeating: "名", count: 60) : "")
        }
        return renamed
    }()
    private func applyMixedEdits(_ editor: TarUpdater, _ addition: Addition) throws {
        if addition == .beforeEdits { try addOne(editor) }
        try editor.remove(entriesAt: Self.mixedRemoved)
        for (index, name) in Self.mixedRenamed.sorted(by: { $0.key < $1.key }) { try editor.rename(entryAt: index, to: name) }
        if addition == .afterEdits { try addOne(editor) }
    }

    func testContiguousSourcesMergeAndHeaderOnlyPatches() throws {
        let root = try TestSupport.directory("p2-plan")
        let source = try TarEditTestSupport.fixture(root)
        let (layout, disk, reader) = try TarEditTestSupport.scan(source)
        let plan = try TarEditPlan.make(layout: layout, source: disk, names: reader.entries.map(\.name), rawNames: reader.entries.map { Data($0.rawName.bytes) },
                                        hardLinkTargets: [:], dataTargets: [:], removed: [2], renamed: [4: "new"])
        XCTAssertEqual(plan.changed.count, 1)
        XCTAssertEqual(plan.prefix.count, 4)
        XCTAssertEqual(plan.unitOffsets[2], nil)
        XCTAssertEqual(plan.membersEnd, layout.membersEnd - (layout.member(2).paddedEnd - layout.member(2).groupStart))
    }

    // 保持した header 群は一度しか原本から読まず、上限を超えた分だけが要るたびに読み直す。byte は変わらない。
    func testPlanReadsEachRenamedHeaderOnceWithinTheCacheLimit() throws {
        let root = try TestSupport.directory("tar-plan-cache")
        let count = 200, source = try TarEditTestSupport.fixture(root, count: count, size: 100)
        let (layout, disk, reader) = try TarEditTestSupport.scan(source)
        // 先頭だけは pax を要し、header 群が 2048 byte になる。
        let renamed = Dictionary(uniqueKeysWithValues: (0..<count).map { ($0, String(format: "edit-%06d", $0) + ($0 == 0 ? String(repeating: "n", count: 600) : "")) })
        func make(limit: Int?) throws -> (plan: TarEditPlan, literals: [Data], reads: Int) {
            let reads = IOEvents()
            let (plan, literals) = try reads.measureReads {
                let plan = try TarEditPlan.$testingHeaderCacheLimit.withValue(limit ?? TarEditPlan.testingHeaderCacheLimit) {
                    try TarEditPlan.make(layout: layout, source: disk, names: reader.entries.map(\.name), rawNames: reader.entries.map { Data($0.rawName.bytes) },
                                         hardLinkTargets: [:], dataTargets: [:], removed: [], renamed: renamed)
                }
                // 追加開始時の書込と commit の比較に当たる三回の取出し。
                let rounds = try (0..<3).map { _ in
                    try plan.prefix.compactMap { segment -> Data? in
                        guard case .literal(_, let bytes) = segment else { return nil }
                        return try bytes()
                    }
                }
                XCTAssertEqual(Set(rounds).count, 1)
                return (plan, rounds[0])
            }
            return (plan, literals, reads.events.count)
        }
        let regenerated = try make(limit: 0), cached = try make(limit: nil), capped = try make(limit: 1024 + 511)
        XCTAssertEqual(regenerated.plan.changed.count, count)
        XCTAssertEqual([regenerated.reads, cached.reads, capped.reads], [4 * count, count, 4 * count - 3 * 2])
        XCTAssertEqual(regenerated.plan.changed.compactMap(\.header), [])
        XCTAssertEqual(cached.plan.changed.map(\.header), regenerated.literals)
        // 入らない先頭を飛ばして、続く二つだけが上限に収まる。
        XCTAssertEqual(capped.plan.changed.filter { $0.header != nil }.map(\.index), [1, 2])
        for plan in [cached, capped] {
            XCTAssertEqual(plan.literals, regenerated.literals)
            XCTAssertEqual(plan.plan.changed.map(\.headerLength), regenerated.literals.map { UInt64($0.count) })
            XCTAssertEqual(plan.plan.changed.map(\.outputOffset), regenerated.plan.changed.map(\.outputOffset))
        }
    }

    // 上限 0 は従来どおり毎回生成する経路。上限内・途中で上限を超える計画のどちらも、同じ書込・照合・進捗で同じ書庫になる。
    func testCommitsMatchRegenerationWithinAndBeyondTheCacheLimit() throws {
        let root = try TestSupport.directory("tar-plan-cache-commit"), output = root.appendingPathComponent("out.tar")
        let source = try TarEditTestSupport.fixture(root, count: Self.mixedCount, size: 700)
        let (layout, _, _) = try TarEditTestSupport.scan(source)
        let starts = Self.mixedRenamed.keys.sorted().map { layout.member($0).groupStart }
        for addition in Addition.allCases {
            for sequential in [false, true] {
                func run(limit: Int) throws -> (outcome: Outcome, headerReads: [Int]) {
                    let outcome = try TarEditPlan.$testingHeaderCacheLimit.withValue(limit) {
                        try commit(source, to: output, sequential: sequential) { try applyMixedEdits($0, addition) }
                    }
                    return (outcome, starts.map { start in outcome.sourceReads.events.count { $0.offset == start } })
                }
                // 512 byte の header 一つと、その次の pax 付きの header 群だけが収まる上限。
                let regenerated = try run(limit: 0), cached = try run(limit: TarEditPlan.testingHeaderCacheLimit), capped = try run(limit: 2048 + 511)
                for result in [cached, capped] {
                    let label = "\(addition) \(sequential)"
                    XCTAssertEqual(result.outcome.bytes, regenerated.outcome.bytes, label)
                    XCTAssertEqual(result.outcome.strategy, regenerated.outcome.strategy, label)
                    XCTAssertEqual(result.outcome.progress, regenerated.outcome.progress, label)
                    XCTAssertEqual(result.outcome.writes.ranges, regenerated.outcome.writes.ranges, label)
                    XCTAssertEqual(result.outcome.verificationReads.ranges, regenerated.outcome.verificationReads.ranges, label)
                }
                XCTAssertTrue(zip(cached.headerReads, regenerated.headerReads).allSatisfy { $0 >= 1 && $0 < $1 })
                XCTAssertEqual(Array(capped.headerReads.prefix(2)), Array(cached.headerReads.prefix(2)))
                XCTAssertEqual(Array(capped.headerReads.dropFirst(2)), Array(regenerated.headerReads.dropFirst(2)))
            }
        }
    }

    // 変えた header を原本から作り直した byte と、そのまま運んだ範囲を並べて、出力の全 byte を確かめる。
    func testManyRenamesCommitExpectedBytesInEveryAdditionOrder() throws {
        let root = try TestSupport.directory("tar-plan-renames")
        let source = try TarEditTestSupport.fixture(root, count: Self.mixedCount, size: 700)
        let (layout, disk, _) = try TarEditTestSupport.scan(source)
        let single = root.appendingPathComponent("single.tar")
        let writer = try ArchiveWriter.create(url: single, format: .tar)
        try writer.add(data: Data([7]), as: "added", modificationDate: TestSupport.date, permissions: 0o644)
        try writer.finish()
        for addition in Addition.allCases {
            var expected = Data()
            for index in 0..<Self.mixedCount where !Self.mixedRemoved.contains(index) {
                let unit = layout.member(index)
                if let name = Self.mixedRenamed[index] {
                    expected += try TarHeaderRewrite.rewrite(source: disk, unit: unit, name: Data(name.utf8), link: nil, materializedSize: nil)
                    expected += try disk.bytes(at: unit.dataStart, count: Int(unit.paddedEnd - unit.dataStart))
                } else { expected += try disk.bytes(at: unit.groupStart, count: Int(unit.paddedEnd - unit.groupStart)) }
            }
            if addition != .none { expected += try Data(contentsOf: single).prefix(1024) }
            expected += Data(count: 1024)
            expected += Data(count: (10240 - expected.count % 10240) % 10240)
            for sequential in [false, true] {
                let result = try commit(source, to: root.appendingPathComponent("out.tar"), sequential: sequential) {
                    try applyMixedEdits($0, addition)
                }
                XCTAssertEqual(result.bytes, expected, "\(addition) \(sequential)")
                XCTAssertEqual(result.strategy, addition == .beforeEdits ? .relocatedAppend : sequential ? .sequential : .splice)
                XCTAssertEqual(result.progress.map(\.completedBytes), [0, result.writes.bytes + result.verificationReads.bytes])
                XCTAssertEqual(Set(result.progress.map(\.totalBytes)), [result.writes.bytes + result.verificationReads.bytes])
            }
        }
    }

    // 追加を始めた後に予約が変わらなければ、commit は header 群の計画を作り直さない。変わっていれば今の予約で作り直す。
    func testCommitReusesTheAppendPlanOnlyWhileReservationsAreEqual() throws {
        let root = try TestSupport.directory("tar-plan-reuse"), output = root.appendingPathComponent("out.tar")
        let count = 40, source = try TarEditTestSupport.fixture(root, count: count, size: 700)
        func rename(_ editor: TarUpdater, _ indices: Range<Int>) throws {
            for index in indices { try editor.rename(entryAt: index, to: String(format: "edit-%06d", index)) }
        }
        for sequential in [false, true] {
            let direct = try commit(source, to: output, sequential: sequential) { try rename($0, 0..<count); try addOne($0) }
            // 一度変えて戻した予約は、追加を始めた時と等しい。
            let restored = try commit(source, to: output, sequential: sequential) {
                try rename($0, 0..<count); try addOne($0)
                try $0.rename(entryAt: 0, to: "other"); try rename($0, 0..<1)
            }
            let late = try commit(source, to: output, sequential: sequential) {
                try rename($0, 0..<(count - 1)); try addOne($0); try rename($0, (count - 1)..<count)
            }
            XCTAssertEqual(direct.strategy, sequential ? .sequential : .splice)
            XCTAssertEqual(restored.strategy, direct.strategy)
            XCTAssertEqual(late.strategy, sequential ? .relocatedAppend : .splice)
            XCTAssertEqual(restored.bytes, direct.bytes)
            XCTAssertEqual(late.bytes, direct.bytes)
            XCTAssertEqual(restored.progress, direct.progress)
            XCTAssertEqual(restored.sourceReads.events.count, direct.sourceReads.events.count)
            // clone では原本の読取は header 群だけ。計画を作り直す分だけ多い。
            if !sequential { XCTAssertEqual(late.sourceReads.events.count, direct.sourceReads.events.count + count) }

            let removedBefore = try commit(source, to: output, sequential: sequential) {
                try rename($0, 0..<count); try $0.remove(entriesAt: [count - 1]); try addOne($0)
            }
            let removedAfter = try commit(source, to: output, sequential: sequential) {
                try rename($0, 0..<count); try addOne($0); try $0.remove(entriesAt: [count - 1])
            }
            XCTAssertEqual(removedAfter.strategy, .relocatedAppend)
            XCTAssertEqual(removedAfter.bytes, removedBefore.bytes)
            XCTAssertNotEqual(removedAfter.bytes, direct.bytes)
        }
    }

    // 追加の長さだけを差し替えた計画は、その長さで最初から作った計画と等しい。
    func testAddingLengthMatchesAFreshPlan() throws {
        let root = try TestSupport.directory("tar-plan-adding")
        let source = try TarEditTestSupport.fixture(root)
        let (layout, disk, reader) = try TarEditTestSupport.scan(source)
        for (removed, renamed) in [(Set<Int>(), [Int: String]()), ([2], [4: "new"])] {
            func make(_ length: UInt64) throws -> TarEditPlan {
                try TarEditPlan.make(layout: layout, source: disk, names: reader.entries.map(\.name), rawNames: reader.entries.map { Data($0.rawName.bytes) },
                                     hardLinkTargets: [:], dataTargets: [:], removed: removed, renamed: renamed, additionLength: length)
            }
            for from: UInt64 in [0, 1024] {
                for length: UInt64 in [0, 1024, 9216, 20480] {
                    let expected = try make(length), actual = try make(from).adding(length, layout: layout)
                    XCTAssertEqual(actual.isChanged, expected.isChanged)
                    XCTAssertEqual(actual.terminal, expected.terminal)
                    XCTAssertEqual(actual.boundaries.map(\.source), expected.boundaries.map(\.source))
                    XCTAssertEqual(actual.boundaries.map(\.output), expected.boundaries.map(\.output))
                    XCTAssertEqual(actual.membersEnd, expected.membersEnd)
                    XCTAssertEqual(actual.unitOffsets, expected.unitOffsets)
                }
            }
            XCTAssertThrowsError(try make(0).adding(.max, layout: layout)) { XCTAssertEqual($0 as? WriterError, .sizeOverflow) }
        }
    }

    // 計測（opt-in）。全 member の改名と、先頭を消して全体を詰める編集の commit を、clone と逐次の両方で測る。
    // 時間は観測なしの三回で、原本の読取・書込・照合の量は別の一回で数える。
    func testRenameAllCommitTimingsAndSourceReads() throws {
        let count = try OptInGate.count("GYOSHUKU_TAR_RENAME_ALL_ENTRIES", minimum: 2)
        let root = try TestSupport.directory("tar-rename-all-\(count)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try TarEditTestSupport.fixture(root, count: count, size: 1024), output = root.appendingPathComponent("out.tar")
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        let limit = OptInGate.integer("GYOSHUKU_TAR_HEADER_CACHE_BYTES", default: TarEditPlan.testingHeaderCacheLimit)
        func apply(_ operation: String, _ editor: TarUpdater) throws {
            if operation == "add-rename" { try addOne(editor) }
            if operation == "delete-first" { try editor.remove(entriesAt: [0]) }
            else { for index in 0..<count { try editor.rename(entryAt: index, to: String(format: "edit-%06d", index)) } }
            if operation == "rename-add" { try addOne(editor) }
        }
        func measure(_ operation: String, sequential: Bool) throws {
            let mode = sequential ? "sequential" : "clone"
            for round in 0..<3 {
                let verification = Mutex(0.0)
                let times = try TarUpdater.$testingDisablesClone.withValue(sequential) {
                    let editor = try TarUpdater.open(url: source, output: output)
                    let start = now()
                    try apply(operation, editor)
                    let edited = now()
                    try SegmentedArchiveOutput.$testingVerificationElapsed.withValue({ seconds in verification.withLock { $0 = seconds } }) {
                        try editor.commit()
                    }
                    return [edited - start, now() - edited]
                }
                ScaleProbe.report(tag: "TAR-RENAME-ALL", columns: [mode, operation, "\(round)", "\(count)"]
                    + (times + [verification.withLock { $0 }]).map { String(format: "%.3f", $0 * 1000) })
                try FileManager.default.removeItem(at: output)
            }
            let result = try commit(source, to: output, sequential: sequential) { try apply(operation, $0) }
            ScaleProbe.report(tag: "TAR-RENAME-ALL-IO", columns: [mode, operation, "\(count)", "\(result.sourceReads.events.count)",
                "\(result.sourceReads.bytes)", "\(result.writes.bytes)", "\(result.verificationReads.events.count)",
                "\(result.verificationReads.bytes)", result.strategy.map { "\($0)" } ?? "-"])
        }
        ScaleProbe.report(tag: "TAR-RENAME-ALL", columns: ["mode", "op", "round", "entries", "edit_ms", "commit_ms", "verification_ms"])
        ScaleProbe.report(tag: "TAR-RENAME-ALL-IO", columns: ["mode", "op", "entries", "commit_source_reads", "commit_source_bytes",
            "commit_written_bytes", "verification_reads", "verification_bytes", "strategy"])
        for sequential in [false, true] {
            for operation in ["rename", "rename-add", "add-rename", "delete-first"] {
                try TarEditPlan.$testingHeaderCacheLimit.withValue(limit) { try measure(operation, sequential: sequential) }
            }
        }
    }
}
