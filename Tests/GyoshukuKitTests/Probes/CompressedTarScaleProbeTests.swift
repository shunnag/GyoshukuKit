import Foundation
import CryptoKit
import Darwin
@_spi(TarEditLayout) import KaitoKit
import XCTest
@_spi(Testing) @testable import GyoshukuKit

final class CompressedTarScaleProbeTests: XCTestCase {
    func testMixedNewAndOldLayouts() throws {
        try OptInGate.flag("GYOSHUKU_SCALE_PROBES")
        let corpus = try OptInGate.path("GYOSHUKU_SCALE_CORPUS").appendingPathComponent("arc")
        let root = try TestSupport.directory("compressed-tar-scale")
        let raw = corpus.appendingPathComponent("mixed.tar")
        let options = WriterOptions(compressionThreads: 8)
        // 合計 3 分待っても下がらない負荷は、そのまま記録し、時間の閾値は変えない。
        var loadWaitBudget = 180
        ScaleProbe.report(tag: "TAR-SCALE", columns: ["layout", "codec", "operation", "stage", "wall_ms", "plan_ms", "encode_worker_ms",
            "copy_ms", "selfcheck_ms", "reencoded_bytes", "reencoded_old_bytes", "carried_bytes", "carried_chunks", "encoded_chunks",
            "scratch_bytes", "output_bytes", "load1", "load5", "load15", "limit_ms", "load_wait_s"])
        for format in CompressedTarTestSupport.formats {
            let suffix = format == .tarGzip ? "tgz" : format == .tarBzip2 ? "tbz" : "txz"
            let fresh: URL
            if let directory = OptInGate.value("GYOSHUKU_SCALE_NEW_ARCHIVES") {
                fresh = URL(fileURLWithPath: directory).appendingPathComponent("mixed-8.\(suffix)")
            } else {
                fresh = root.appendingPathComponent("fresh.\(suffix)")
                let writer = try ArchiveRewriter.open(url: raw, output: fresh, format: format, options: options)
                try writer.commit()
            }
            try XCTAssertByteSourcesEqual(CompressedTarTestSupport.open(fresh).tarEditingSnapshot()!.image, FileByteSource(url: raw))
            for layout in ["new", "old"] {
                let source = layout == "new" ? fresh : corpus.appendingPathComponent("mixed.\(suffix)")
                let reader = try CompressedTarTestSupport.open(source)
                let base = reader.tarEditingSnapshot()!
                let small = reader.entries.filter { $0.kind == .file && $0.name.hasPrefix("small/") }
                let entry = try XCTUnwrap(small.isEmpty ? nil : small[small.count / 2])
                let operations = ["append", "delete-small", "rename-same", "rename-different"] + (format == .tarXZ ? ["rename-text256"] : [])
                for operation in operations {
                    let output = root.appendingPathComponent("\(layout)-\(operation).\(suffix)")
                    let updater = try CompressedTarUpdater.open(reader: reader.reopen(), output: output, format: format, options: options)
                    if operation == "append" {
                        try updater.add(data: Data(repeating: 65, count: 4096), as: "added.txt", modificationDate: TestSupport.date)
                    } else if operation == "delete-small" { try updater.remove(entriesAt: [entry.index]) }
                    else if operation == "rename-text256" {
                        let text = try XCTUnwrap(reader.entries.first { $0.name == "text256.txt" })
                        try updater.rename(entryAt: text.index, to: "renamed-text256.txt")
                    } else {
                        let name = operation == "rename-same" ? "r" + entry.name.dropFirst() : "renamed/" + String(repeating: "n", count: 160)
                        try updater.rename(entryAt: entry.index, to: String(name))
                    }
                    let (load, waited) = try ScaleProbe.waitForLoad(below: 4, budget: &loadWaitBudget)
                    let started = ProcessInfo.processInfo.systemUptime
                    let result = try updater.commit(progress: nil)
                    let elapsed = ProcessInfo.processInfo.systemUptime - started
                    let statistics = try XCTUnwrap(updater.lastCommitStatistics)
                    let verifyStart = ProcessInfo.processInfo.systemUptime
                    let verified = try CompressedTarTestSupport.spliceVerifiedReader(output, base: base, result: result)
                    let k5 = ProcessInfo.processInfo.systemUptime - verifyStart
                    let limit: Double
                    if format == .tarGzip { limit = layout == "new" ? 0.6 : 0.9 }
                    else if format == .tarBzip2 { limit = layout == "new" ? 1.2 : 1.8 }
                    else if operation == "append" || operation == "rename-text256" { limit = layout == "new" ? 1.0 : .infinity }
                    else { limit = layout == "new" ? 1.5 : .infinity }
                    let stats = [statistics.planningSeconds, statistics.encodingSeconds, statistics.copyingSeconds, statistics.selfCheckSeconds]
                        .map { String(format: "%.3f", $0 * 1000) }
                    let bytes = [result.reencodedImageBytes, result.reencodedOldImageBytes, result.carriedCompressedBytes].map(String.init)
                    let counts = ["\(statistics.carriedChunks)", "\(statistics.reencodedChunks)", "\(statistics.scratchBytes)", "\(result.output.size)"]
                    let loads = load.map { String(format: "%.2f", $0) }
                    for (stage, seconds) in [("commit", elapsed), ("k5", k5)] {
                        ScaleProbe.report(tag: "TAR-SCALE", columns: [layout, suffix, operation, stage, String(format: "%.3f", seconds * 1000)]
                            + stats + bytes + counts + loads + [String(format: "%.3f", limit * 1000), "\(waited)"])
                    }
                    ScaleProbe.threshold(elapsed, limit: limit, "\(layout) \(suffix) \(operation), load \(load)")
                    XCTAssertLessThanOrEqual(statistics.scratchBytes, UInt64((operation == "append" ? 4096 : 0) + 1048576))
                    if layout == "new", operation == "append" { XCTAssertEqual(result.reencodedOldImageBytes, 0) }
                    let full = try CompressedTarTestSupport.open(output)
                    XCTAssertEqual(verified.entries.map(\.name), full.entries.map(\.name))
                    try XCTAssertByteSourcesEqual(verified.tarEditingSnapshot()!.image, full.tarEditingSnapshot()!.image)
                    try FileManager.default.removeItem(at: output)
                }
            }
        }
    }
}


extension CompressedTarScaleProbeTests {
    func testXZPackingArchives() throws {
        let archives = try OptInGate.path("GYOSHUKU_P14_ARCHIVES")
        let assertsTime = ScaleProbe.assertsThresholds(alias: "GYOSHUKU_P14_ASSERT")
        let root = try TestSupport.directory("xz-packing-scale")
        defer { try? FileManager.default.removeItem(at: root) }
        let options = WriterOptions(compressionThreads: 8)
        var loadWaitBudget = 180, sequence = 0
        ScaleProbe.report(tag: "TAR-XZ-PACKING", columns: ["archive", "operation", "commit_ms", "k5_ms", "open_ms", "strategy",
            "reencoded_bytes", "reencoded_old_bytes", "carried_bytes", "carried_chunks", "reencoded_chunks", "encodingSeconds",
            "selfCheckSeconds", "load1", "load5", "load15", "load_wait_s"])

        // 親 commit へこのファイルだけを写しても実行できる API に限る。
        func run(_ source: URL, name: String, operation: String) throws -> URL {
            let reader = try CompressedTarTestSupport.open(source)
            let base = try XCTUnwrap(reader.tarEditingSnapshot())
            let prefix = name.contains("mixed") ? "small/" : name.contains("payload") ? "payload/" : "mid/"
            let files = reader.entries.filter { $0.kind == .file }
            let small = files.filter { $0.name.hasPrefix(prefix) }
            let candidates = operation.contains("small") ? small : files
            let middle = try XCTUnwrap(candidates.isEmpty ? nil : candidates[candidates.count / 2])
            let output = root.appendingPathComponent("\(sequence)-\(name)-\(operation).tar.xz")
            sequence += 1
            let updater = try CompressedTarUpdater.open(reader: reader.reopen(), output: output, format: .tarXZ, options: options)
            switch operation {
            case "append":
                try updater.add(data: Data(repeating: 65, count: 4096), as: "p14-added.txt", modificationDate: TestSupport.date)
            case "rename-folder":
                let folder = try XCTUnwrap(reader.entries.first { $0.kind == .directory && $0.name == prefix })
                try updater.rename(entryAt: folder.index, to: "r" + prefix.dropFirst())
            case "rename-text256":
                let text = try XCTUnwrap(files.first { $0.name == "text256.txt" })
                try updater.rename(entryAt: text.index, to: "renamed-text256.txt")
            default:
                if operation.hasPrefix("delete") { try updater.remove(entriesAt: [middle.index]) }
                else { try updater.rename(entryAt: middle.index, to: "renamed/" + middle.name) }
            }
            let (load, waited) = try ScaleProbe.waitForLoad(below: 4, budget: &loadWaitBudget)
            let started = ProcessInfo.processInfo.systemUptime
            let result = try updater.commit(progress: nil)
            let commit = ProcessInfo.processInfo.systemUptime - started
            let statistics = try XCTUnwrap(updater.lastCommitStatistics)
            let k5Start = ProcessInfo.processInfo.systemUptime
            let verified = try CompressedTarTestSupport.spliceVerifiedReader(output, base: base, result: result)
            let k5 = ProcessInfo.processInfo.systemUptime - k5Start
            let openStart = ProcessInfo.processInfo.systemUptime
            let full = try CompressedTarTestSupport.open(output)
            let open = ProcessInfo.processInfo.systemUptime - openStart
            XCTAssertEqual(verified.entries.map(\.name), full.entries.map(\.name))
            XCTAssertEqual(verified.entries.map(\.kind), full.entries.map(\.kind))
            let times = [commit, k5, open].map { String(format: "%.3f", $0 * 1000) }
            let bytes = [result.reencodedImageBytes, result.reencodedOldImageBytes, result.carriedCompressedBytes].map(String.init)
            let counts = ["\(statistics.carriedChunks)", "\(statistics.reencodedChunks)"]
            let seconds = [statistics.encodingSeconds, statistics.selfCheckSeconds].map { String(format: "%.6f", $0) }
            let loads = load.map { String(format: "%.2f", $0) }
            ScaleProbe.report(tag: "TAR-XZ-PACKING", columns: [name, operation] + times + ["\(result.strategy)"] + bytes
                + counts + seconds + loads + ["\(waited)"])
            if let limit = Self.xzPackingCommitLimit(name: name, operation: operation) {
                ScaleProbe.threshold(commit, limit: limit, assert: assertsTime, "\(name) \(operation), load \(load)")
            }
            return output
        }

        for name in ["mixed", "payload", "mid", "old-mixed", "old-payload", "old-mid"] {
            let source = archives.appendingPathComponent(name + ".tar.xz")
            if name.hasPrefix("old-"), !FileManager.default.fileExists(atPath: source.path) { continue }
            if name == "old-mixed" {
                let first = try run(source, name: name, operation: "delete-small")
                let second = try run(first, name: name, operation: "delete-small-second")
                try FileManager.default.removeItem(at: first)
                try FileManager.default.removeItem(at: second)
                let folder = try run(source, name: name, operation: "rename-folder")
                try FileManager.default.removeItem(at: folder)
                continue
            }
            let operations: [String]
            if name.hasPrefix("old-") { operations = ["delete-middle", "rename-middle", "rename-folder"] }
            else {
                operations = ["append", "delete-middle", "rename-middle", "rename-folder"]
                    + (name == "mixed" ? ["delete-small", "rename-small", "rename-text256"] : [])
            }
            for operation in operations {
                let output = try run(source, name: name, operation: operation)
                try FileManager.default.removeItem(at: output)
            }
        }
    }

    private static func xzPackingCommitLimit(name: String, operation: String) -> Double? {
        if name == "old-mixed" {
            if operation == "delete-small" { return 1.6 }
            if operation == "delete-small-second" { return 1.2 }
        }
        if name == "mixed" {
            if operation == "append" || operation == "rename-text256" { return 0.060 }
            if operation == "delete-small" || operation == "rename-small" { return 1.2 }
        }
        if name == "payload" || name == "mid" {
            if operation == "rename-folder" { return 0.100 }
            if operation == "delete-middle" || operation == "rename-middle" { return 0.060 }
        }
        // B との比と K5 の比は、交互の実測の中央値から判定する。
        return nil
    }
}

extension CompressedTarScaleProbeTests {
    // 運べる区切りの無い tar.gz / tar.bz2 の一項目の改名（fullEncode）。同じ part を一度だけ符号化した時間も測り、
    // commit の encodingSeconds との比を encode_ratio に出す。圧縮後が事前符号化の cache に収まる小さい入力では、比は 1 に近い。
    func testFullEncodeWithoutReusableChunks() throws {
        let mebibytes = try OptInGate.count("GYOSHUKU_TAR_FULL_ENCODE_MIB", minimum: 4)
        let repeats = max(1, OptInGate.integer("GYOSHUKU_TAR_FULL_ENCODE_REPEATS", default: 3))
        let root = try TestSupport.directory("compressed-tar-full-encode")
        defer { try? FileManager.default.removeItem(at: root) }
        let options = WriterOptions(compressionThreads: WriterOptions().resolvedCompressionThreads)
        let raw = root.appendingPathComponent("input.tar"), expected = root.appendingPathComponent("expected.tar")
        // 圧縮率の違う 4 MiB を順に置く。繰返しの間隔 16 MiB は、gzip の窓と bzip2 の block より長い。
        let bodies = [TestCorpus.pseudoSource(mebibytes: 4), TestCorpus.random(4 << 20, alphabetMask: 15),
                      TestCorpus.englishLike(size: 4 << 20), TestCorpus.random(4 << 20)]
        let writer = try ArchiveWriter.create(url: raw, format: .tar)
        for index in 0..<(mebibytes / 4) {
            try writer.add(data: bodies[index % bodies.count], as: String(format: "file-%05d", index), modificationDate: TestSupport.date)
        }
        try writer.finish()
        let plain = try TarUpdater.open(url: raw, output: expected)
        try plain.rename(entryAt: 0, to: "renamed"); try plain.commit()
        let tar = try FileByteSource(url: expected)
        let layout = try TarLayout.walk(source: tar, range: 0..<tar.length) { _, _, _ in }
        let image = TarImageSource(spans: [.init(source: tar, offset: 0, range: 0..<tar.length, isOld: true)], length: tar.length,
            members: layout.units.map { .init(start: $0.groupStart, data: $0.dataStart, end: $0.paddedEnd) },
            terminalStart: layout.membersEnd)
        var loadWaitBudget = 180
        ScaleProbe.report(tag: "TAR-FULL-ENCODE", columns: ["codec", "round", "threads", "strategy", "image_bytes", "parts", "commit_s",
            "commit_cpu_s", "plan_s", "encode_worker_s", "copy_s", "selfcheck_s", "once_s", "once_worker_s", "encode_ratio",
            "output_bytes", "sha256", "load1", "load5", "load15", "load_wait_s"])
        for (format, stream) in [(CompressedTarTestSupport.Format.tarGzip, SingleStreamFormat.gzip), (.tarBzip2, .bzip2)] {
            let source = root.appendingPathComponent("source." + format.testFileExtension)
            try SingleStreamCompressor.compress(file: raw, to: source, format: stream)
            if format == .tarGzip {
                // 空の member を足すと、image は同じで地図だけが無くなる。単一 stream の bzip2 には元から内部の区切りが無い。
                let empty = try GzipCompressor(level: 6, threads: 1), handle = try FileHandle(forWritingTo: source)
                try handle.seekToEnd()
                try empty.write(Data(), finish: true) { try handle.write(contentsOf: $0) }
                try handle.close()
            }
            let reader = try CompressedTarTestSupport.open(source)
            let parts = CompressedTarSplicePlan.cuts(0..<image.length, image: image,
                                                     limits: CompressedTarSplicePlan.limits(format, options: options))
            for round in 0..<repeats {
                let output = root.appendingPathComponent("output." + format.testFileExtension)
                let updater = try CompressedTarUpdater.open(reader: reader.reopen(), output: output, format: format, options: options)
                try updater.rename(entryAt: 0, to: "renamed")
                let (load, waited) = try ScaleProbe.waitForLoad(below: 4, budget: &loadWaitBudget)
                let cpu = Self.processorSeconds(), started = ProcessInfo.processInfo.systemUptime
                let result = try updater.commit(progress: nil)
                let commit = ProcessInfo.processInfo.systemUptime - started, commitCPU = Self.processorSeconds() - cpu
                let statistics = try XCTUnwrap(updater.lastCommitStatistics)
                guard case .fullEncode = result.strategy else { return XCTFail("\(format): \(result.strategy)") }
                XCTAssertEqual(result.reencodedImageBytes, image.length)
                XCTAssertEqual(statistics.reencodedChunks, parts.count)
                let onceStart = ProcessInfo.processInfo.systemUptime
                let once = try Self.encodeOnce(parts, image: image, format: format, options: options)
                let onceWall = ProcessInfo.processInfo.systemUptime - onceStart
                // 一度だけの符号化が commit と同じ仕事であることを、出力全体の一致で確かめる。
                let digest = SHA256.hash(data: try Data(contentsOf: output, options: .mappedIfSafe))
                XCTAssertEqual(once.digest, digest, "\(format)")
                let times = [commit, commitCPU, statistics.planningSeconds, statistics.encodingSeconds, statistics.copyingSeconds,
                             statistics.selfCheckSeconds, onceWall, once.seconds, statistics.encodingSeconds / once.seconds]
                ScaleProbe.report(tag: "TAR-FULL-ENCODE", columns: ["\(format)", "\(round)", "\(options.resolvedCompressionThreads)",
                    "\(result.strategy)", "\(image.length)", "\(parts.count)"] + times.map { String(format: "%.3f", $0) }
                    + ["\(result.output.size)", digest.map { String(format: "%02x", $0) }.joined()]
                    + load.map { String(format: "%.2f", $0) } + ["\(waited)"])
                try FileManager.default.removeItem(at: output)
            }
            try FileManager.default.removeItem(at: source)
        }
    }

    /// 全 part を commit と同じ符号化と並列数で一度だけ符号化し、worker の時間の和と、出力になる byte 列の digest を返す。
    private static func encodeOnce(_ parts: [Range<UInt64>], image: TarImageSource, format: CompressedTarTestSupport.Format,
                                   options: WriterOptions) throws -> (seconds: Double, digest: SHA256.Digest) {
        var seconds = 0.0, crc: UInt32 = 0, hash = SHA256()
        if format == .tarGzip { hash.update(data: GzipFraming.header(level: options.deflateLevel)) }
        let pipeline = OrderedChunkPipeline<CompressedTarSpliceOutput.Input, CompressedTarSpliceOutput.Encoded, UInt64>(
            threads: options.resolvedCompressionThreads) {
            try CompressedTarSpliceOutput.encode($0, format: format, options: options)
        }
        func collect(_ length: UInt64, _ encoded: CompressedTarSpliceOutput.Encoded?) {
            guard let encoded else { return }
            seconds += encoded.seconds
            crc = GzipFraming.combineCRC(crc, encoded.crc, length: length)
            hash.update(data: encoded.bytes)
        }
        for part in parts {
            try pipeline.waitForCapacity(emit: collect)
            let window = format == .tarGzip ? min(part.lowerBound, UInt64(DeflateBlock.windowSize)) : 0
            let input = CompressedTarSpliceOutput.Input(
                bytes: try TarLayout.bytes(image, at: part.lowerBound, count: Int(part.byteLength)),
                dictionary: try TarLayout.bytes(image, at: part.lowerBound - window, count: Int(window)),
                final: part.upperBound == image.length)
            try pipeline.submit(input, tag: part.byteLength, emit: collect)
        }
        try pipeline.finish(emit: collect)
        if format == .tarGzip { hash.update(data: GzipFraming.trailer(crc: crc, imageLength: image.length)) }
        return (seconds, hash.finalize())
    }

    /// この process の user と system の CPU 時間の和。
    private static func processorSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }
}
