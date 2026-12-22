import CryptoKit
import Darwin
import Foundation
import KaitoKit
import Synchronization
import XCTest
@_spi(Testing) @testable import GyoshukuKit

/// ZIP の追加・検証・commit で省く作業（header の直列化、extra の複製、Calendar の生成）が、省かない計算と同じ値になることを確かめる。
/// 期待値は直列化した byte、`LegacyZipRebuild` の extra の走査、その場で作った Calendar から取る。
final class ZipRecordLengthTests: XCTestCase {
    // MARK: 計測（opt-in）

    // n 件の書庫を開き、同じ数の小さい項目を追加して commit する。append は旧 CD を運ぶだけ、mixed は先頭を消して全 record を詰め直す。
    // 比べる二つの build が同じ byte を書いたことを確かめられるように、出力の SHA-256 も並べる（計測の外で取る）。
    func testAppendScaleProbe() throws {
        let count = try OptInGate.count("GYOSHUKU_ZIP_APPEND_ENTRIES", minimum: 2)
        let directory = try TestSupport.directory("zip-append-scale-\(count)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let options = WriterOptions(compressionMethod: .stored)
        let source = try ZipEditTestSupport.fixture(directory, count: count, payloadSize: 1, options: options)
        let names = (0..<count).map { String(format: "added-%06d.txt", $0) }, body = Data([2])
        let output = directory.appendingPathComponent("out.zip")
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        ScaleProbe.report(tag: "ZIP-APPEND", columns: ["case", "round", "entries", "open_ms", "add_ms", "commit_ms", "sha256"])
        for round in 0..<3 {
            for (name, strategy) in [("append", ArchiveUpdater.CommitStrategy.appendOnly), ("mixed", .rebuildThenAppend)] {
                let start = now()
                let updater = try ArchiveUpdater.open(url: source, output: output, options: options)
                let opened = now()
                if strategy != .appendOnly { try updater.remove(entriesAt: [0]) }
                for name in names { try updater.add(data: body, as: name, modificationDate: TestSupport.date) }
                let added = now()
                try updater.commit()
                let end = now()
                XCTAssertEqual(updater.lastCommitStrategy, strategy, name)
                let digest = SHA256.hash(data: try Data(contentsOf: output, options: .mappedIfSafe))
                ScaleProbe.report(tag: "ZIP-APPEND", columns: [name, "\(round)", "\(count)"]
                    + [opened - start, added - opened, end - added].map { String(format: "%.3f", $0 * 1000) }
                    + [digest.map { String(format: "%02x", $0) }.joined()])
                try FileManager.default.removeItem(at: output)
            }
        }
    }
}
