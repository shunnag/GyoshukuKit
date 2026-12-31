import Foundation
import XCTest
@testable import GyoshukuKit

final class LZMAWriterConfigurationTests: XCTestCase {
    func testFinderBufferMemoryAndSingleStreamEnablement() throws {
        // 二つの block / offset、stack、管理余裕と pairBuffer 2,192 byte を含む。
        XCTAssertEqual(LZMAMatchFinderPipeline.memorySize, 18_520_216)
        for threads in [1, 2, 16, 36] {
            let options = WriterOptions(lzmaLevel: 6, memoryLimit: 1 << 30, compressionThreads: threads)
            let sequential = try LZMAWriterConfiguration(options: options, raw: true)
            let parallel = try LZMAWriterConfiguration(options: options, raw: true, parallelFinder: true)
            XCTAssertEqual(parallel.finderThreads, threads == 1 ? 1 : 2)
            let extra = threads == 1 ? 0 : LZMAMatchFinderPipeline.memorySize
            XCTAssertEqual(parallel.encoderMemory, sequential.encoderMemory + extra)
            XCTAssertEqual(parallel.memoryPerThread, sequential.memoryPerThread + UInt64(extra))
            XCTAssertEqual(try LZMAWriterConfiguration.singleStream(options: options).finderThreads, parallel.finderThreads)
            XCTAssertEqual(try LZMAWriterConfiguration(options: options, parallelFinder: true).finderThreads, 1)
            XCTAssertEqual(try LZMAWriterConfiguration.singleStream(options: options, lzip: true).finderThreads, 1)
            var tight = options
            tight.memoryLimit = sequential.memoryPerThread
            XCTAssertEqual(try LZMAWriterConfiguration(options: tight, raw: true, parallelFinder: true).finderThreads, 1)
        }
    }

    func testRawSlackMemoryAndDerivedPendingBounds() throws {
        // 64-bit 通常 preset の raw予約を固定し、slack と range最大16 MiBの計上を検査する。
        let rawMemory = [19_344_681, 25_242_921, 33_107_241, 48_835_881, 65_613_101,
                         113_847_597, 113_847_597, 206_122_285, 390_671_661, 692_661_549]
        let lzipThreads = [60, 54, 48, 39, 32, 19, 19, 10, 5, 2]
        let lzipPendingMiB = [960, 864, 768, 624, 512, 456, 456, 480, 480, 384]
        for level in 0...9 {
            let options = WriterOptions(lzmaLevel: level, memoryLimit: 3 << 30, compressionThreads: 64)
            let raw = try LZMAWriterConfiguration(options: options, raw: true, physicalMemory: 8 << 30)
            XCTAssertEqual(raw.encoderMemory, rawMemory[level], "level \(level)")
            XCTAssertEqual(raw.memoryPerThread, UInt64(rawMemory[level] + 524288), "level \(level)")
            let lzip = try LZMAWriterConfiguration(options: options, raw: true, lzip: true, physicalMemory: 8 << 30)
            XCTAssertEqual(lzip.threads, lzipThreads[level], "level \(level)")
            XCTAssertEqual(options.maximumPendingInputBytes(for: .tarLzip, physicalMemory: 8 << 30),
                           UInt64(lzipPendingMiB[level]) << 20, "level \(level)")
            var insufficient = options
            let legacy = try LZMAEncodingEngine.$testingLegacyRawWindowSlack.withValue(true) {
                try LZMAWriterConfiguration(options: options, raw: true, physicalMemory: 8 << 30)
            }
            insufficient.memoryLimit = legacy.memoryPerThread - 1
            XCTAssertThrowsError(try LZMAWriterConfiguration(options: insufficient, raw: true, physicalMemory: 8 << 30))
        }
        // この固定予算では、ZIP / 7z の入力上界は予約追加後も48 MiBを保つ。
        let options = WriterOptions(compressionMethod: .lzma, sevenZipMethod: .lzma, lzmaLevel: 6,
                                    memoryLimit: 399_732_158, compressionThreads: 64)
        for format in [ArchiveFormat.zip, .sevenZip] {
            XCTAssertEqual(options.maximumPendingInputBytes(for: format, physicalMemory: 8 << 30), 48 << 20)
        }
        // 三つの通常/専用状態とfinder一組が入る旧境界から、新境界は8,792 byte増える。
        for (budget, pending) in [(UInt64(418_250_183), UInt64(48 << 20)), (418_258_975, 64 << 20)] {
            var boundary = options
            boundary.memoryLimit = budget
            for format in [ArchiveFormat.zip, .sevenZip] {
                XCTAssertEqual(boundary.maximumPendingInputBytes(for: format, physicalMemory: 8 << 30), pending,
                               "\(format) budget \(budget)")
            }
        }
    }

    func testPieceSizesMemoryBudgetAndPendingInputBounds() throws {
        // 固定予算の値は別表に保持し、実装の解決結果から期待値を作らない。
        // 3 GiB / 物理8 GiB。探索buffer縮小後はlevel 2 / 4 / 5 / 6が一枠増える。
        let resolvedThreads = [64, 64, 63, 48, 39, 25, 25, 14, 5, 2]
        let zipMiB = [1040, 1040, 1024, 784, 640, 416, 416, 240, 576, 576]
        let sevenMiB = [1024, 1024, 1008, 768, 624, 400, 400, 224, 480, 384]
        for level in 0...9 {
            let options = WriterOptions(compressionMethod: .xz, lzmaLevel: level, memoryLimit: 3 << 30, compressionThreads: 64)
            let configuration = try LZMAWriterConfiguration(options: options, physicalMemory: 8 << 30)
            let piece = level == 9 ? 192 << 20 : level == 8 ? 96 << 20 : 16 << 20
            XCTAssertEqual(configuration.pieceSize, piece)
            XCTAssertEqual(configuration.threads, resolvedThreads[level], "level \(level)")
            XCTAssertLessThanOrEqual(UInt64(configuration.threads) * configuration.memoryPerThread, configuration.memoryBudget)
            XCTAssertEqual(options.maximumPendingInputBytes(for: .zip, physicalMemory: 8 << 30), UInt64(zipMiB[level]) << 20, "level \(level)")
            XCTAssertEqual(options.maximumPendingInputBytes(for: .sevenZip, physicalMemory: 8 << 30), UInt64(sevenMiB[level]) << 20, "level \(level)")
        }
        let options = WriterOptions(lzmaLevel: 9, memoryLimit: .max, compressionThreads: 64)
        let configuration = try LZMAWriterConfiguration(options: options, physicalMemory: 4 << 30)
        XCTAssertEqual(configuration.memoryBudget, 2 << 30)
        XCTAssertEqual(configuration.threads, 1)
        let zipRaw = WriterOptions(compressionMethod: .lzma, memoryLimit: 4 << 30, compressionThreads: 12)
        XCTAssertEqual(zipRaw.maximumPendingInputBytes(for: .zip, physicalMemory: 16 << 30), 192 << 20)
        let sevenRaw = WriterOptions(sevenZipMethod: .lzma, memoryLimit: 4 << 30, compressionThreads: 12)
        XCTAssertEqual(sevenRaw.maximumPendingInputBytes(for: .sevenZip, physicalMemory: 16 << 30), 192 << 20)
        XCTAssertNil(WriterOptions().lzmaLevel)
        XCTAssertFalse(WriterOptions().lzmaExtreme)
        for threads in [Int.min, 0, 1025, Int.max] {
            let options = WriterOptions(compressionMethod: .xz, compressionThreads: threads)
            XCTAssertEqual(options.maximumPendingInputBytes(for: .zip), UInt64(max(1, min(WriterOptions.compressionThreadsRange.upperBound, threads)) + 1) * UInt64(16 << 20))
        }
    }

    // EntryCompressionConfiguration の codec 状態と予算は外から見えない。三枠がちょうど入る予算と
    // 1 byte 足りない予算の両側で解決結果を固定し、全方式の (状態, 予算, 並列数) を確かめる。
    func testEntryReservationBoundariesForEveryZIPMethod() throws {
        let io = UInt64(18 << 20), ample = UInt64(1 << 40)
        let finder = UInt64(LZMAMatchFinderPipeline.memorySize)
        func lzma(_ options: WriterOptions, raw: Bool) throws -> UInt64 {
            try LZMAWriterConfiguration(options: options, raw: raw, physicalMemory: ample).memoryPerThread
        }
        let raw = WriterOptions(compressionMethod: .lzma), fast = WriterOptions(compressionMethod: .lzma, lzmaLevel: 1)
        let xz = WriterOptions(compressionMethod: .xz, lzmaLevel: 6), zstd = WriterOptions(compressionMethod: .zstd)
        // 方式、一枠の codec 状態、大項目用の finder 予約、memoryLimit が効くか、先行枠。
        let rows: [(name: String, options: WriterOptions, state: UInt64, finder: UInt64, limited: Bool, early: Int)] = [
            ("stored", .init(compressionMethod: .stored), 4 << 20, 0, false, 0),
            ("deflate", .init(compressionMethod: .deflate), 4 << 20, 0, false, 0),
            ("bzip2", .init(compressionMethod: .bzip2), ParallelBzip2StreamEncoder.memoryReservation(level: 9, threads: 1), 0, true, 0),
            ("lzma", raw, try lzma(raw, raw: true), finder, true, 1),
            ("lzma-1", fast, try lzma(fast, raw: true), finder, true, 1),
            ("xz-apple", .init(compressionMethod: .xz), 130 << 20, 0, true, 0),
            ("xz-6", xz, try lzma(xz, raw: false), 0, true, 0),
            ("zstd", zstd, try ZstdWriterConfiguration.zip(options: zstd, physicalMemory: ample).memoryPerThread, 0, true, 1),
            ("ppmd", .init(compressionMethod: .ppmd, ppmdMemoryMiB: 16), 18 << 20, 0, false, 1),
            // 検証前の不正な値は既定の16 MiBモデルとして見積もる。
            ("ppmd-invalid", .init(compressionMethod: .ppmd, ppmdOrder: 99), 18 << 20, 0, false, 1)
        ]
        EntryCompressionConfiguration.$testingEntryThreadLimit.withValue(64) {
            for row in rows {
                var options = row.options
                options.compressionThreads = 64
                func check(_ options: WriterOptions, physicalMemory: UInt64, threads: Int, _ label: String) {
                    let entry = EntryCompressionConfiguration(options: options, physicalMemory: physicalMemory)
                    XCTAssertEqual(entry.threads, threads, "\(row.name) \(label)")
                    XCTAssertEqual(entry.codecThreads, 1, "\(row.name) \(label)")
                    XCTAssertEqual(entry.longPoleThreads, row.finder > 0 ? 1 : 0, "\(row.name) \(label)")
                    XCTAssertEqual(entry.earlyLongPoleSlots, row.early, "\(row.name) \(label)")
                    XCTAssertEqual(entry.maximumPendingInputBytes, UInt64(threads + row.early) << 24, "\(row.name) \(label)")
                }
                let exact = 3 * (row.state + io) + row.finder
                for (budget, threads) in [(exact, 3), (exact - 1, 2)] {
                    check(options, physicalMemory: 2 * budget, threads: threads, "physical \(threads)")
                    var limited = options
                    limited.memoryLimit = budget
                    check(limited, physicalMemory: ample, threads: row.limited ? threads : 64, "limit \(threads)")
                }
            }
            // 解決できない設定は予算0として扱い、予約せず逐次にする。
            for options in [WriterOptions(compressionMethod: .lzma, lzmaLevel: 9, memoryLimit: 32 << 20, compressionThreads: 64),
                            .init(compressionMethod: .xz, lzmaLevel: 9, memoryLimit: 32 << 20, compressionThreads: 64),
                            .init(compressionMethod: .xz, lzmaLevel: 10, compressionThreads: 64),
                            .init(compressionMethod: .zstd, zstdLevel: 20, compressionThreads: 64)] {
                let entry = EntryCompressionConfiguration(options: options, physicalMemory: ample)
                XCTAssertEqual([entry.threads, entry.codecThreads, entry.longPoleThreads, entry.earlyLongPoleSlots], [1, 1, 0, 0])
                XCTAssertEqual(entry.maximumPendingInputBytes, 0)
            }
            // I/O の予約は注入した入力上限にも従い、LHA も同じ値を加える。
            for limit in [1 << 20, 16 << 20] {
                EntryCompressionConfiguration.$testingInputLimit.withValue(limit) {
                    let io = UInt64(limit + (2 << 20))
                    for (short, threads) in [(UInt64(0), 3), (1, 2)] {
                        XCTAssertEqual(EntryCompressionConfiguration(options: .init(compressionThreads: 64),
                            physicalMemory: 2 * (3 * ((4 << 20) + io) - short)).threads, threads)
                        XCTAssertEqual(EntryCompressionConfiguration(lhaThreads: 4,
                            physicalMemory: 2 * (3 * ((32 << 20) + io) - short)).threads, threads)
                    }
                }
            }
        }
    }

    func testEntryReservationBoundariesForEverySevenZipMethod() throws {
        let io = UInt64(18 << 20), ample = UInt64(1 << 40)
        let finder = UInt64(LZMAMatchFinderPipeline.memorySize)
        let raw = try LZMAWriterConfiguration(options: .init(), raw: true, physicalMemory: ample).memoryPerThread
        let own = try LZMAWriterConfiguration(options: .init(lzmaLevel: 6), physicalMemory: ample).memoryPerThread
        let bzip2 = ParallelBzip2StreamEncoder.memoryReservation(level: 9, threads: 1)
        let solid = SevenZipSolidMode.on(blockSize: 64 << 20)
        // folder の状態は片数倍。専用枠は単一 stream の一状態と I/O、LZMA はさらに finder。codecs は境界の両側の値。
        struct Row {
            let name: String, method: SevenZipCompressionMethod, options: WriterOptions
            var inner = false
            let folder: UInt64, dedicated: UInt64
            let limited: Bool, longPole: Int, early: Int, codecs: [Int]
        }
        let rows = [
            Row(name: "lzma2-apple", method: .lzma2, options: .init(), folder: 130 << 20, dedicated: 0,
                limited: true, longPole: 0, early: 0, codecs: [2, 2]),
            Row(name: "lzma2-6", method: .lzma2, options: .init(lzmaLevel: 6), folder: own, dedicated: 0,
                limited: true, longPole: 0, early: 0, codecs: [2, 2]),
            Row(name: "lzma2-solid", method: .lzma2, options: .init(sevenZipSolid: solid), inner: true, folder: 4 * (130 << 20), dedicated: 0,
                limited: true, longPole: 0, early: 0, codecs: [11, 11]),
            Row(name: "lzma", method: .lzma, options: .init(), folder: raw, dedicated: raw + io + finder,
                limited: true, longPole: 2, early: 1, codecs: [5, 5]),
            Row(name: "bzip2", method: .bzip2, options: .init(), folder: bzip2, dedicated: 0,
                limited: true, longPole: 0, early: 0, codecs: [2, 2]),
            Row(name: "ppmd", method: .ppmd, options: .init(ppmdMemoryMiB: 16), folder: 18 << 20, dedicated: (18 << 20) + io,
                limited: false, longPole: 1, early: 1, codecs: [4, 4]),
            Row(name: "deflate", method: .deflate, options: .init(), folder: 4 << 20, dedicated: 0,
                limited: false, longPole: 0, early: 0, codecs: [1, 2]),
            Row(name: "deflate-solid", method: .deflate, options: .init(sevenZipSolid: solid), inner: true, folder: 64 * (4 << 20), dedicated: 0,
                limited: false, longPole: 0, early: 0, codecs: [64, 64]),
            Row(name: "copy", method: .copy, options: .init(), folder: 4 << 20, dedicated: (4 << 20) + io,
                limited: false, longPole: 1, early: 0, codecs: [4, 8])
        ]
        EntryCompressionConfiguration.$testingEntryThreadLimit.withValue(64) {
            for row in rows {
                var options = row.options
                options.sevenZipMethod = row.method
                options.compressionThreads = 64
                func check(_ options: WriterOptions, physicalMemory: UInt64, threads: Int, codecs: Int?, _ label: String) {
                    let entry = EntryCompressionConfiguration(options: options, method: row.method,
                        physicalMemory: physicalMemory, innerParallelism: row.inner)
                    XCTAssertEqual(entry.threads, threads, "\(row.name) \(label)")
                    if let codecs { XCTAssertEqual(entry.codecThreads, codecs, "\(row.name) \(label)") }
                    XCTAssertEqual(entry.longPoleThreads, row.longPole, "\(row.name) \(label)")
                    XCTAssertEqual(entry.earlyLongPoleSlots, row.early, "\(row.name) \(label)")
                    XCTAssertEqual(entry.sevenZipMaximumPendingInputBytes, UInt64(threads + 1 + row.early) << 24, "\(row.name) \(label)")
                }
                let exact = 3 * (row.folder + io) + row.dedicated
                for (index, budget) in [exact, exact - 1].enumerated() {
                    let threads = 3 - index
                    check(options, physicalMemory: 2 * budget, threads: threads, codecs: row.codecs[index], "physical \(threads)")
                    var limited = options
                    limited.memoryLimit = budget
                    check(limited, physicalMemory: ample, threads: row.limited ? threads : 64,
                          codecs: row.limited ? row.codecs[index] : nil, "limit \(threads)")
                }
            }
            for method: SevenZipCompressionMethod in [.lzma, .lzma2] {
                let options = WriterOptions(sevenZipMethod: method, lzmaLevel: 9, memoryLimit: 32 << 20, compressionThreads: 64)
                let entry = EntryCompressionConfiguration(options: options, method: method, physicalMemory: ample)
                XCTAssertEqual([entry.threads, entry.codecThreads, entry.longPoleThreads, entry.earlyLongPoleSlots], [1, 1, 0, 0])
                XCTAssertEqual(entry.sevenZipMaximumPendingInputBytes, 0)
            }
        }
    }

    func testInvalidLevelAndInsufficientMemoryFailBeforeCreatingOutput() throws {
        let directory = try TestSupport.directory("lzma-writer-options")
        for format in [ArchiveFormat.tarXZ, .sevenZip, .zip] {
            for level in [Int.min, -1, 10, Int.max] {
                let url = directory.appendingPathComponent("\(format)-\(level)")
                XCTAssertThrowsError(try ArchiveWriter.create(url: url, format: format, options: .init(lzmaLevel: level))) {
                    XCTAssertEqual($0 as? WriterError, .invalidOption("lzmaLevel"))
                }
                XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            }
            let url = directory.appendingPathComponent("\(format)-memory")
            let options = WriterOptions(compressionMethod: .xz, lzmaLevel: 9, memoryLimit: 768 << 20, compressionThreads: 64)
            XCTAssertThrowsError(try ArchiveWriter.create(url: url, format: format, options: options)) {
                XCTAssertEqual($0 as? WriterError, .invalidOption("memoryLimit"))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
        for raw in [false, true] {
            XCTAssertThrowsError(try LZMAWriterConfiguration(options: .init(lzmaLevel: 9, memoryLimit: 32 << 20), raw: raw)) {
                XCTAssertEqual($0 as? WriterError, .invalidOption("memoryLimit"))
            }
        }
        for format in [ArchiveFormat.zip, .sevenZip] {
            let url = directory.appendingPathComponent("\(format)-raw-memory")
            XCTAssertThrowsError(try ArchiveWriter.create(url: url, format: format,
                options: .init(compressionMethod: .lzma, sevenZipMethod: .lzma, memoryLimit: 32 << 20))) {
                XCTAssertEqual($0 as? WriterError, .invalidOption("memoryLimit"))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
        // Apple の既定経路は自前 encoder の予算で変えない。
        XCTAssertNoThrow(try WriterOptions(compressionMethod: .xz, memoryLimit: 1).validate(for: .tarXZ))
        XCTAssertNoThrow(try WriterOptions(compressionMethod: .stored, lzmaLevel: 9, memoryLimit: 1).validate(for: .zip))
    }
}
