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

    // 計測（opt-in）。全 member の改名と、先頭を消して全体を詰める編集の commit を、clone と逐次の両方で測る。
    // 時間は観測なしの三回で、原本の読取・書込・照合の量は別の一回で数える。
    func testRenameAllCommitTimingsAndSourceReads() throws {
        let count = try OptInGate.count("GYOSHUKU_TAR_RENAME_ALL_ENTRIES", minimum: 2)
        let root = try TestSupport.directory("tar-rename-all-\(count)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try TarEditTestSupport.fixture(root, count: count, size: 1024), output = root.appendingPathComponent("out.tar")
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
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
            for operation in ["rename", "rename-add", "add-rename", "delete-first"] { try measure(operation, sequential: sequential) }
        }
    }
}
