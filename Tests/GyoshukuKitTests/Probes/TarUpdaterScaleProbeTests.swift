import Foundation
import Darwin
import Synchronization
import KaitoKit
import XCTest
@_spi(Testing) @testable import GyoshukuKit

final class TarUpdaterScaleProbeTests: XCTestCase {
    func testReleaseScaleTimingsAndIO() throws {
        let count = try OptInGate.count("GYOSHUKU_TAR_SCALE_ENTRIES", minimum: 3)
        let root = try TestSupport.directory("p2-scale-\(count)")
        let source = try TarEditTestSupport.fixture(root, count: count, size: 1024)
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        ScaleProbe.report(tag: "TAR-SCALE", columns: ["editor", "op", "entries", "open_ms", "remove_ms", "rename_ms", "add_ms",
            "commit_ms", "verification_ms", "copy_engine_writes", "verification_reads", "output_bytes"])
        for operation in ["delete-first", "delete-last", "rename-same", "rename-diff", "append", "replace"] {
            for rewrite in [false, true] {
                let output = root.appendingPathComponent("\(operation)-\(rewrite).tar")
                let start = now()
                let editor: any ArchiveEditing = rewrite
                    ? try ArchiveRewriter.open(url: source, output: output, format: .tar)
                    : try TarUpdater.open(url: source, output: output)
                let openTime = now() - start
                var remove = 0.0, rename = 0.0, add = 0.0
                if operation.hasPrefix("delete") || operation == "replace" {
                    let time = now()
                    try editor.remove(entriesAt: [operation == "delete-last" ? count - 1 : operation == "replace" ? count / 2 : 0])
                    remove = now() - time
                }
                if operation.hasPrefix("rename") {
                    let time = now()
                    try editor.rename(entryAt: count / 2, to: operation == "rename-same" ? "edit-000000" : String(repeating: "n", count: 150))
                    rename = now() - time
                }
                if operation == "append" || operation == "replace" {
                    let time = now()
                    try editor.add(data: Data(count: 1024), as: "added", modificationDate: TestSupport.date, permissions: 0o644)
                    add = now() - time
                }
                let writes = IOEvents(), reads = IOEvents(), verification = Mutex(0.0)
                let time = now()
                try SegmentedArchiveOutput.$testingVerificationElapsed.withValue({ elapsed in verification.withLock { $0 = elapsed } }) {
                    try ZipCopyEngine.$writeObserver.withValue(writes.write) {
                        try SegmentedArchiveOutput.$verificationReadObserver.withValue(reads.write) { try editor.commit() }
                    }
                }
                let commit = now() - time
                let values = [openTime, remove, rename, add, commit, verification.withLock { $0 }].map { String(format: "%.3f", $0 * 1000) }
                ScaleProbe.report(tag: "TAR-SCALE", columns: [rewrite ? "rewriter" : "updater", operation, "\(count)"] + values
                    + ["\(writes.bytes)", "\(reads.bytes)", "\(try ArchiveFileSource(url: output).length)"])
                try FileManager.default.removeItem(at: output)
            }
        }
    }

    // 1 KiB の file を並べた木と、64 MiB を少し超える file 四つの末尾追加。時間は観測なしの回で、書込の回数は別の回で測る。
    // 長さ 0 の通知は書込ではないので数えない。
    func testSmallMemberAppendTimingsAndWriteCalls() throws {
        let count = try OptInGate.count("GYOSHUKU_TAR_APPEND_ENTRIES", minimum: 1)
        let root = try TestSupport.directory("tar-append-scale-\(count)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try TarEditTestSupport.fixture(root), tree = root.appendingPathComponent("tree")
        let body = Data(repeating: 0x61, count: 1024)
        var files: [ArchiveAddition] = []
        for index in 0..<count {
            try autoreleasepool {
                let name = String(format: "%03d/%06d", index / 1000, index), url = tree.appendingPathComponent(name)
                if index % 1000 == 0 {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                }
                try body.write(to: url)
                files.append(.init(path: "flat/" + name, source: .contents(of: url)))
            }
        }
        let large = try (0..<4).map { index in
            let url = try AdditionProgressTestSupport.file(root, "large-\(index)", size: 64 << 20 | 1)
            return ArchiveAddition(path: url.lastPathComponent, source: .contents(of: url))
        }
        let folder = [ArchiveAddition(path: "tree", source: .contents(of: tree))]
        let folderEntries = count + (count + 999) / 1000 + 1
        // 項目ごとに通知する一括追加は、通知の前に毎回書き出す。flat-events は KaitoFinder の取り込みと同じ形。
        // flat-singles は一括追加を使わず、項目別に追加する。
        enum Mode { case batch, events, singles }
        let cases = [("tree", folder, Mode.batch, folderEntries), ("tree-events", folder, .events, folderEntries),
                     ("flat", files, .batch, count), ("flat-events", files, .events, count), ("flat-singles", files, .singles, count),
                     ("large", large, .batch, large.count), ("large-events", large, .events, large.count)]
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        func append(_ additions: [ArchiveAddition], _ mode: Mode, to output: URL) throws -> [Double] {
            let start = now()
            let editor = try TarUpdater.open(url: source, output: output)
            let opened = now()
            if mode == .singles { try BatchAdditionTestSupport.singles(editor, additions) }
            else { try editor.add(additions, events: mode == .events ? { _ in } : nil) }
            let added = now()
            try editor.commit()
            let end = now()
            return [opened - start, added - opened, end - added, end - opened]
        }
        let output = root.appendingPathComponent("out.tar")
        ScaleProbe.report(tag: "TAR-APPEND", columns: ["case", "round", "entries", "open_ms", "add_ms", "commit_ms", "add_commit_ms"])
        for round in 0..<3 {
            for (name, additions, mode, entries) in cases {
                let times = try append(additions, mode, to: output)
                ScaleProbe.report(tag: "TAR-APPEND", columns: [name, "\(round)", "\(entries)"] + times.map { String(format: "%.3f", $0 * 1000) })
                try FileManager.default.removeItem(at: output)
            }
        }
        ScaleProbe.report(tag: "TAR-APPEND-IO", columns: ["case", "entries", "write_calls", "written_bytes", "output_bytes"])
        for (name, additions, mode, entries) in cases {
            let writes = IOEvents()
            _ = try ZipCopyEngine.$writeObserver.withValue(writes.write) { try append(additions, mode, to: output) }
            ScaleProbe.report(tag: "TAR-APPEND-IO", columns: [name, "\(entries)", "\(writes.events.count { $0.count > 0 })", "\(writes.bytes)",
                "\(try ArchiveFileSource(url: output).length)"])
            XCTAssertEqual(try ArchiveReader.open(url: output).entries.count, 6 + entries, name)
            try FileManager.default.removeItem(at: output)
        }
    }
}
