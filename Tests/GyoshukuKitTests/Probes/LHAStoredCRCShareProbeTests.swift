import Foundation
import Darwin
import XCTest
@testable import GyoshukuKit

/// 無圧縮の LHA の書込に CRC-16 が占める割合を測る。release 専用。
/// 書込の後に同じ file を writer と同じ大きさずつ読み直し、LHACRC16.update の呼出しだけを足す。
final class LHAStoredCRCShareProbeTests: XCTestCase {
    func testCRCShareOfStoredWrite() throws {
        try OptInGate.flag("GYOSHUKU_LHA_STORED_CRC_PROBE")
        #if DEBUG
        XCTFail("Run LHAStoredCRCShareProbeTests with -c release")
        #else
        let repeats = max(1, OptInGate.integer("GYOSHUKU_LHA_STORED_CRC_PROBE_REPEATS", default: 5))
        // 起動確認用だけに縮める。通常の測定では未設定にする。
        let bytes = max(1, OptInGate.integer("GYOSHUKU_LHA_STORED_CRC_PROBE_MIB", default: 256)) << 20
        let root = try TestSupport.directory("lha-stored-crc-share")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("random.bin"), output = root.appendingPathComponent("stored.lzh")
        try TestCorpus.random(bytes).write(to: source)
        func now() -> Double { ProcessInfo.processInfo.systemUptime }
        ScaleProbe.report(tag: "LHA-STORED-CRC", columns: ["round", "bytes", "create_ms", "add_ms", "finish_ms", "write_ms",
            "reread_ms", "CRC_ms", "CRC_add_pct", "CRC_write_pct", "CRC_MBps", "load1", "load5", "load15"])
        var shares: [Double] = []
        for round in 0..<repeats {
            try autoreleasepool {
                var load = [Double](repeating: 0, count: 3); _ = getloadavg(&load, 3)
                let start = now()
                let writer = try ArchiveWriter.create(url: output, format: .lha, options: WriterOptions(lhaMethod: .stored))
                let created = now()
                try writer.add(contentsOf: source, as: "random.bin")
                let added = now()
                try writer.finish()
                let finished = now()

                let input = try FileHandle(forReadingFrom: source)
                defer { try? input.close() }
                var crc: UInt16 = 0, crcSeconds = 0.0, count = 0
                let reread = now()
                while true {
                    let chunk = try FileRead.readChunk(input.fileDescriptor, upTo: IOChunk.size)
                    if chunk.isEmpty { break }
                    let before = now()
                    crc = LHACRC16.update(crc, chunk)
                    crcSeconds += now() - before
                    count += chunk.count
                }
                let rereadSeconds = now() - reread
                let share = 100 * crcSeconds / (finished - start)
                shares.append(share)
                let times = [created - start, added - created, finished - added, finished - start, rereadSeconds, crcSeconds]
                ScaleProbe.report(tag: "LHA-STORED-CRC", columns: ["\(round)", "\(count)"] + times.map { String(format: "%.3f", $0 * 1000) }
                    + [100 * crcSeconds / (added - created), share, Double(count) / 1_000_000 / crcSeconds].map { String(format: "%.1f", $0) }
                    + load.map { String(format: "%.2f", $0) })
                // 書庫の header が持つ CRC と一致すれば、writer と同じ byte を同じ関数に通している。
                let member = try LHAUpdateSupport.scan(output).0.member(0)
                XCTAssertEqual(member.method, LHARecords.Method.lh0)
                XCTAssertEqual(member.dataRange.byteLength, UInt64(bytes))
                XCTAssertEqual(count, bytes)
                XCTAssertEqual(member.crc16, crc)
                try FileManager.default.removeItem(at: output)
            }
        }
        ScaleProbe.report(tag: "LHA-STORED-CRC-MEDIAN", columns: [String(format: "CRC_write_pct=%.1f", shares.sorted()[repeats / 2])])
        #endif
    }
}
