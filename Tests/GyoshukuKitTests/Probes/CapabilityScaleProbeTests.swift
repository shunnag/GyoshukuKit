import Darwin
import Foundation
@_spi(SevenZipEditLayout) import KaitoKit
import XCTest
@_spi(Testing) @testable import GyoshukuKit

/// 書庫を開く・読み直すたびに行う編集可否の検査（`ArchiveRewriter.probe`、7z ではさらに `SevenZipUpdater.assess`）の
/// 経過時間を、小さい項目の多い書庫で工程ごとに測る。判定そのものは `RepresentabilityDifferentialTests` が照合する。
final class CapabilityScaleProbeTests: XCTestCase {
    private struct Shape: Sendable {
        let name: String
        let format: GyoshukuKit.ArchiveFormat
        var options = WriterOptions(compressionThreads: 1)
        let path: @Sendable (Int) -> String
        /// 一覧だけを NFD の名前に替えて測る。書庫は NFC のまま。
        var decomposes = false
    }

    private static func ascii(_ index: Int) -> String {
        String(format: "d%03d/s%d/f%07d.txt", index / 1000, index / 100 % 10, index)
    }
    private static func japanese(_ index: Int) -> String {
        String(format: "書類/プロジェクト%03d/第%d章/図版/原稿/ガイド%07d.txt", index / 1000, index / 100 % 10, index)
    }
    private static let shapes = [
        Shape(name: "7z", format: .sevenZip, options: .init(sevenZipMethod: .copy, compressionThreads: 1), path: ascii),
        Shape(name: "7z-solid", format: .sevenZip,
              options: .init(sevenZipMethod: .copy, sevenZipSolid: .on(), compressionThreads: 1), path: ascii),
        Shape(name: "7z-japanese", format: .sevenZip, options: .init(sevenZipMethod: .copy, compressionThreads: 1), path: japanese),
        Shape(name: "tar", format: .tar, path: ascii),
        Shape(name: "tar-japanese", format: .tar, path: japanese),
        Shape(name: "tar-nfd", format: .tar, path: japanese, decomposes: true),
        Shape(name: "lha", format: .lha, options: .init(lhaMethod: .stored, compressionThreads: 1), path: ascii),
        Shape(name: "lha-japanese", format: .lha, options: .init(lhaMethod: .stored, compressionThreads: 1), path: japanese)
    ]

    func testInspectionStages() throws {
        try OptInGate.flag("GYOSHUKU_SCALE_PROBES")
        func list(_ key: String) -> [String]? { OptInGate.value(key)?.split(separator: ",").map(String.init) }
        let selected = list("GYOSHUKU_CAPABILITY_SCALE_CASES")
        let counts = list("GYOSHUKU_CAPABILITY_SCALE_ENTRIES")?.compactMap { Int($0) } ?? [20_000, 180_000]
        let stages = list("GYOSHUKU_CAPABILITY_SCALE_STAGES")
        let repeats = OptInGate.integer("GYOSHUKU_CAPABILITY_SCALE_REPEATS", default: 9)
        // 書庫の置き場を渡すと、二つの build を同じ書庫で比べられる。
        let root = try OptInGate.value("GYOSHUKU_CAPABILITY_SCALE_DIR").map { URL(fileURLWithPath: $0) }
            ?? TestSupport.directory("capability-scale")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        ScaleProbe.report(tag: "CAPABILITY-SCALE-PROCESS", columns: ["pid=\(ProcessInfo.processInfo.processIdentifier)"])
        ScaleProbe.report(tag: "CAPABILITY-SCALE", columns: ["shape", "entries", "stage", "min_ms", "median_ms", "repeats"])
        ScaleProbe.report(tag: "CAPABILITY-SCALE-MEMORY", columns: ["shape", "entries", "footprint_before_mib",
            "peak_before_mib", "peak_after_mib"])
        for count in counts {
            for shape in Self.shapes where selected?.contains(shape.name) ?? true {
                try measure(shape, count: count, repeats: repeats, stages: stages, root: root)
            }
        }
    }

    private func measure(_ shape: Shape, count: Int, repeats: Int, stages: [String]?, root: URL) throws {
        let archive = try archive(shape, count: count, root: root)
        // 非 ASCII の深い path では 7z の header が既定の上限 16 MiB を超える。
        let limits = ReadLimits(maxEntrySize: .max, maxTotalUncompressedSize: .max, maxMetadataSize: 256 << 20,
                                maxTotalMetadataSize: 2 << 30)
        let reader = try ArchiveReader.open(url: archive, options: SevenZipEditModel.readerOptions(password: nil, readLimits: limits))
        XCTAssertEqual(reader.entries.count, count, shape.name)
        let format = shape.format
        let decomposed = shape.decomposes ? reader.entries.map(Self.decomposed) : []
        let inspect: () throws -> Void = {
            if shape.decomposes { return try ArchiveRewriter.probe(entries: decomposed, format: format) }
            try ArchiveRewriter.probe(reader: reader, format: format)
            if format == .sevenZip { XCTAssertEqual(SevenZipUpdater.assess(reader: reader)?.updatable, true) }
        }
        // peak は process の最大値なので、書庫を一つだけ選び、書庫を作り終えた後の process で読む。
        // 工程の準備が作る 7z の model を含めないよう、先に測る。
        if stages?.contains("inspect") ?? true {
            let before = try Self.footprint()
            try autoreleasepool { try inspect() }
            let after = try Self.footprint()
            ScaleProbe.report(tag: "CAPABILITY-SCALE-MEMORY", columns: [shape.name, "\(count)"]
                + [before.current, before.peak, after.peak].map { String(format: "%.1f", Double($0) / 1048576) })
        }
        var work: [(name: String, body: () throws -> Void)]
        if shape.decomposes {
            work = [("representability", { _ = try ArchiveRepresentability.validateRepresentability(entries: decomposed, format: format) })]
        } else {
            work = [("representability", {
                _ = try ArchiveRepresentability.validateRepresentability(entries: reader.entries, format: format, reader: reader)
            }), ("probe", { try ArchiveRewriter.probe(reader: reader, format: format) })]
            if format == .sevenZip {
                let model = try XCTUnwrap(SevenZipEditModel.read(reader))
                XCTAssertNil(model.rewriteReason(entries: reader.entries))
                XCTAssertEqual(SevenZipUpdater.assess(reader: reader)?.updatable, true)
                work += [("snapshot", { XCTAssertEqual(reader.sevenZipEditingSnapshot()?.files.count, count) }),
                         ("model", { XCTAssertEqual(SevenZipEditModel.read(reader)?.files.count, count) }),
                         ("reason", { XCTAssertNil(model.rewriteReason(entries: reader.entries)) }),
                         ("assess", { XCTAssertEqual(SevenZipUpdater.assess(reader: reader)?.updatable, true) })]
            }
        }
        work.append(("inspect", inspect))
        if let stages { work.removeAll { !stages.contains($0.name) } }
        var samples = [[Double]](repeating: [], count: work.count)
        // 一巡目は捨て、以後は工程を交互に測る。
        for round in 0...max(1, repeats) {
            for (index, item) in work.enumerated() {
                let start = ContinuousClock.now
                try autoreleasepool { try item.body() }
                let elapsed = start.duration(to: .now).components
                if round > 0 { samples[index].append(Double(elapsed.seconds) * 1e3 + Double(elapsed.attoseconds) / 1e15) }
            }
        }
        for (item, values) in zip(work, samples) {
            let sorted = values.sorted()
            ScaleProbe.report(tag: "CAPABILITY-SCALE", columns: [shape.name, "\(count)", item.name]
                + [sorted[0], sorted[sorted.count / 2]].map { String(format: "%.3f", $0) } + ["\(sorted.count)"])
        }
    }

    private func archive(_ shape: Shape, count: Int, root: URL) throws -> URL {
        let name = shape.decomposes ? "tar-japanese" : shape.name
        let url = root.appendingPathComponent("\(name)-\(count).\(shape.format.testFileExtension)")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let writer = try ArchiveWriter.create(url: url, format: shape.format, options: shape.options)
        for index in 0..<count {
            try autoreleasepool {
                try writer.add(data: Data("\(index)".utf8), as: shape.path(index), modificationDate: TestSupport.date)
            }
        }
        try writer.finish()
        return url
    }

    private static func decomposed(_ entry: ArchiveEntry) -> ArchiveEntry {
        // reader が作る名前と同じく、Foundation の文字列を包まない String にする。
        func nfd(_ text: String) -> String { String(decoding: Array(text.decomposedStringWithCanonicalMapping.utf8), as: UTF8.self) }
        return ArchiveEntry(index: entry.index, rawName: entry.rawName, name: nfd(entry.name),
                     pathComponents: entry.pathComponents.map(nfd), kind: entry.kind,
                     uncompressedSize: entry.uncompressedSize, compressedSize: entry.compressedSize,
                     modificationDate: entry.modificationDate, posixPermissions: entry.posixPermissions,
                     isEncrypted: entry.isEncrypted, solidGroup: entry.solidGroup, crc32: entry.crc32,
                     methodDescription: entry.methodDescription, formatSpecific: entry.formatSpecific)
    }

    private static func footprint() throws -> (current: UInt64, peak: UInt64) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { throw NSError(domain: NSMachErrorDomain, code: Int(status)) }
        return (info.phys_footprint, UInt64(max(0, info.ledger_phys_footprint_peak)))
    }
}
