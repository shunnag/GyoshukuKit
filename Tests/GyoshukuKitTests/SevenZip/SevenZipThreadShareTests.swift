import Foundation
import Synchronization
import XCTest
@testable import GyoshukuKit

/// 7z の項目窓と folder 窓が一つの job へ渡す codec 数を固定する。
final class SevenZipThreadShareTests: XCTestCase {
    private struct Scenario {
        let name: String
        let method: SevenZipCompressionMethod
        var block: Int?
        var filter: SevenZipFilterMode = .none
        var medium = 64 << 10
        var long = (192 << 10) + 7
        var chunk = 4 << 10
        var budget: UInt64 = 4 << 30
        var threads = [1, 2, 4, 10, 36, 128]
    }

    private static let scenarios: [Scenario] = {
        let delta = SevenZipFilterMode.delta(distance: 4), block = 128 << 10
        // Deflate は 1 KiB 片にし、要求 128 でも片数で頭打ちにしない。
        return [
            .init(name: "entry-lzma", method: .lzma),
            .init(name: "entry-ppmd", method: .ppmd),
            .init(name: "entry-bzip2", method: .bzip2, long: (1 << 20) + 7),
            .init(name: "entry-lzma-memory", method: .lzma, budget: 64 << 20, threads: [4, 36]),
            .init(name: "entry-bzip2-memory", method: .bzip2, long: (1 << 20) + 7, budget: 128 << 20, threads: [4, 36]),
            .init(name: "file-lzma", method: .lzma, filter: delta),
            .init(name: "file-bzip2", method: .bzip2, filter: delta, long: (1 << 20) + 7),
            .init(name: "file-lzma2", method: .lzma2, filter: delta),
            .init(name: "solid-lzma", method: .lzma, block: block, filter: delta),
            .init(name: "solid-ppmd", method: .ppmd, block: block, filter: delta),
            .init(name: "solid-lzma2", method: .lzma2, block: block, filter: delta),
            .init(name: "solid-deflate", method: .deflate, block: block, filter: delta, chunk: 1 << 10),
            .init(name: "solid-copy", method: .copy, block: block, filter: delta),
            // filter の有無で BZip2 だけ予約の上限が変わる。
            .init(name: "solid-bzip2", method: .bzip2, block: 256 << 10, medium: 256 << 10, long: (1 << 20) + 7),
            .init(name: "solid-bzip2-filter", method: .bzip2, block: 256 << 10, filter: delta, medium: 256 << 10, long: (1 << 20) + 7),
            .init(name: "solid-lzma-memory", method: .lzma, block: block, filter: delta, budget: 64 << 20, threads: [4, 36]),
            .init(name: "solid-bzip2-memory", method: .bzip2, block: 256 << 10, filter: delta, medium: 256 << 10, long: (1 << 20) + 7,
                  budget: 512 << 20, threads: [4, 10])
        ]
    }()

    /// 実際の writer が投入のたびに報告する「待ち件数/codec 数」。`*` は長い項目の枠、`-` は窓を使わない逐次経路。
    /// 期待値は、窓ごとに式を持っていた 2415abe の実測を凍結した。
    func testWriterReservationsStayFrozen() throws {
        let root = try TestSupport.directory("7z-thread-share")
        let pattern = Data((0..<1024).map { UInt8(truncatingIfNeeded: ($0 * 31) ^ ($0 >> 3)) })
        func payload(_ size: Int) -> Data {
            var data = Data(capacity: size)
            while data.count < size { data.append(pattern.prefix(size - data.count)) }
            return data
        }
        var actual: [String] = []
        for scenario in Self.scenarios {
            let medium = payload(scenario.medium), long = payload(scenario.long)
            var archive: Data?
            for threads in scenario.threads {
                let events = Mutex<[String]>([])
                let output = root.appendingPathComponent("\(scenario.name)-\(threads).7z")
                let options = WriterOptions(sevenZipMethod: scenario.method,
                    sevenZipSolid: scenario.block.map { .on(blockSize: UInt64($0), filesPerBlock: 1) } ?? .off,
                    sevenZipFilter: scenario.filter, bzip2Level: 1, ppmdMemoryMiB: 1, lzmaLevel: 0, compressionThreads: threads)
                // 実機のメモリと core 数を期待値へ持ち込まない。
                try EntryCompressionConfiguration.$testingInputLimit.withValue(64 << 10) {
                    try EntryCompressionConfiguration.$testingMemoryBudget.withValue(scenario.budget) {
                        try EntryCompressionConfiguration.$testingEntryThreadLimit.withValue(128) {
                            try SevenZipWriter.$testingWillSubmit.withValue({ _, pending, streamed, codecs in
                                events.withLock { $0.append("\(pending)\(streamed ? "*" : "/")\(codecs)") }
                            }) {
                                let writer = try ArchiveWriter.create(url: output, format: .sevenZip, options: options,
                                    lzmaChunkSize: scenario.chunk)
                                for (index, isLong) in [false, false, false, false, false, false, true, false, false, true, false].enumerated() {
                                    try writer.add(data: isLong ? long : medium, as: "\(index)", modificationDate: TestSupport.date)
                                }
                                try writer.finish()
                            }
                        }
                    }
                }
                actual.append("\(scenario.name) \(threads): " + events.withLock { $0.isEmpty ? "-" : $0.joined(separator: " ") })
                let bytes = try Data(contentsOf: output)
                if let archive { XCTAssertEqual(bytes, archive, "\(scenario.name), threads=\(threads)") } else { archive = bytes }
                try FileManager.default.removeItem(at: output)
            }
        }
        let expected = Self.reservations.split(separator: "\n").map(String.init)
        for line in Set(actual).symmetricDifference(expected).sorted() {
            XCTFail((actual.contains(line) ? "actual   " : "expected ") + line)
        }
        XCTAssertEqual(actual, expected)
    }

    private static let reservations = """
        entry-lzma 1: -
        entry-lzma 2: 0/1 1/1 1/1 1/1 1/1 1/1 0*2 0/1 1/1 0*2 0/1
        entry-lzma 4: 0/1 1/1 1/1 1/1 1/1 1/1 2*2 2/1 2/1 2*2 2/1
        entry-lzma 10: 0/1 1/1 2/1 3/1 4/1 5/1 6*2 7/1 8/1 2*2 3/1
        entry-lzma 36: 0/1 1/1 2/1 3/1 4/1 5/1 6*2 7/1 8/1 2*2 3/1
        entry-lzma 128: 0/1 1/1 2/1 3/1 4/1 5/1 6*2 7/1 8/1 2*2 3/1
        entry-ppmd 1: -
        entry-ppmd 2: 0/1 1/1 1/1 1/1 1/1 1/1 2*1 2/1 2/1 2*1 2/1
        entry-ppmd 4: 0/1 1/1 2/1 3/1 3/1 3/1 4*1 4/1 4/1 2*1 3/1
        entry-ppmd 10: 0/1 1/1 2/1 3/1 4/1 5/1 6*1 7/1 8/1 2*1 3/1
        entry-ppmd 36: 0/1 1/1 2/1 3/1 4/1 5/1 6*1 7/1 8/1 2*1 3/1
        entry-ppmd 128: 0/1 1/1 2/1 3/1 4/1 5/1 6*1 7/1 8/1 2*1 3/1
        entry-bzip2 1: -
        entry-bzip2 2: 0/1 1/1 1/1 1/1 1/1 1/1 1*1 1/1 1/1 1*1 1/1
        entry-bzip2 4: 0/1 1/1 2/1 3/1 3/1 3/1 1*3 1/1 1/1 1*3 1/1
        entry-bzip2 10: 0/1 1/1 2/1 3/1 4/1 5/1 1*9 1/1 1/1 1*9 1/1
        entry-bzip2 36: 0/1 1/1 2/1 3/1 4/1 5/1 6*11 7/1 8/1 2*11 3/1
        entry-bzip2 128: 0/1 1/1 2/1 3/1 4/1 5/1 6*11 7/1 8/1 2*11 3/1
        entry-lzma-memory 4: 0/1 1/1 2/1 2/1 2/1 2/1 1*2 1/1 1/1 1*2 1/1
        entry-lzma-memory 36: 0/1 1/1 2/1 2/1 2/1 2/1 1*2 1/1 1/1 1*2 1/1
        entry-bzip2-memory 4: 0/1 1/1 2/1 2/1 2/1 2/1 1*2 1/1 1/1 1*2 1/1
        entry-bzip2-memory 36: 0/1 1/1 2/1 2/1 2/1 2/1 1*2 1/1 1/1 1*2 1/1
        file-lzma 1: -
        file-lzma 2: 0/1 1/1 1/1 1/1 1/1 1/1 0*2 0/1 1/1 0*2 0/1
        file-lzma 4: 0/1 1/1 1/1 1/1 1/1 1/1 2*2 2/1 2/1 2*2 2/1
        file-lzma 10: 0/1 1/1 2/1 3/1 4/1 5/1 6*2 7/1 8/1 2*2 3/1
        file-lzma 36: 0/1 1/1 2/1 3/1 4/1 5/1 6*2 7/1 8/1 2*2 3/1
        file-lzma 128: 0/1 1/1 2/1 3/1 4/1 5/1 6*2 7/1 8/1 2*2 3/1
        file-bzip2 1: -
        file-bzip2 2: 0/1 1/1 1/1 1/1 1/1 1/1 1*1 1/1 1/1 1*1 1/1
        file-bzip2 4: 0/1 1/1 2/1 3/1 3/1 3/1 2*2 2/1 2/1 2*2 2/1
        file-bzip2 10: 0/1 1/1 2/1 3/1 4/1 5/1 5*5 5/1 5/1 2*8 2/1
        file-bzip2 36: 0/1 1/1 2/1 3/1 4/1 5/1 6*11 6/1 6/1 2*11 3/1
        file-bzip2 128: -
        file-lzma2 1: -
        file-lzma2 2: 0/2 0/2 0/2 0/2 0/2 0/2 0*2 0/2 0/2 0*2 0/2
        file-lzma2 4: 0/4 0/4 0/4 0/4 0/4 0/4 0*4 0/4 0/4 0*4 0/4
        file-lzma2 10: 0/10 0/10 0/10 0/10 0/10 0/10 0*10 0/10 0/10 0*10 0/10
        file-lzma2 36: 0/16 1/16 2/4 2/12 3/4 3/9 2*23 2/4 2/9 2*23 2/4
        file-lzma2 128: 0/16 1/16 2/16 3/16 4/16 5/16 3*49 4/14 4/16 2*49 3/16
        solid-lzma 1: -
        solid-lzma 2: 0/1 1/1 1/1 1/1 1/1 1/1 0*2 0/1 1/1 0*2 0/1
        solid-lzma 4: 0/1 1/1 1/1 1/1 1/1 1/1 2*2 2/1 2/1 2*2 2/1
        solid-lzma 10: 0/1 1/1 2/1 3/1 4/1 5/1 6*2 7/1 8/1 2*2 3/1
        solid-lzma 36: 0/1 1/1 2/1 3/1 4/1 5/1 6*2 7/1 8/1 2*2 3/1
        solid-lzma 128: 0/1 1/1 2/1 3/1 4/1 5/1 6*2 7/1 8/1 2*2 3/1
        solid-ppmd 1: -
        solid-ppmd 2: 0/1 1/1 1/1 1/1 1/1 1/1 2*1 2/1 2/1 2*1 2/1
        solid-ppmd 4: 0/1 1/1 2/1 3/1 3/1 3/1 4*1 4/1 4/1 2*1 3/1
        solid-ppmd 10: 0/1 1/1 2/1 3/1 4/1 5/1 6*1 7/1 8/1 2*1 3/1
        solid-ppmd 36: 0/1 1/1 2/1 3/1 4/1 5/1 6*1 7/1 8/1 2*1 3/1
        solid-ppmd 128: 0/1 1/1 2/1 3/1 4/1 5/1 6*1 7/1 8/1 2*1 3/1
        solid-lzma2 1: -
        solid-lzma2 2: 0/2 0/2 0/2 0/2 0/2 0/2 0*2 0/2 0/2 0*2 0/2
        solid-lzma2 4: 0/4 0/4 0/4 0/4 0/4 0/4 0*4 0/4 0/4 0*4 0/4
        solid-lzma2 10: 0/10 0/10 0/10 0/10 0/10 0/10 0*10 0/10 0/10 0*10 0/10
        solid-lzma2 36: 0/16 1/16 2/4 2/12 2/12 2/12 1*24 1/12 1/16 1*20 1/16
        solid-lzma2 128: 0/16 1/16 2/16 2/16 2/16 2/16 3*49 3/16 3/16 2*49 3/16
        solid-deflate 1: -
        solid-deflate 2: 0/2 0/2 0/2 0/2 0/2 0/2 0*2 0/2 0/2 0*2 0/2
        solid-deflate 4: 0/4 0/4 0/4 0/4 0/4 0/4 0*4 0/4 0/4 0*4 0/4
        solid-deflate 10: 0/10 0/10 0/10 0/10 0/10 0/10 0*10 0/10 0/10 0*10 0/10
        solid-deflate 36: 0/36 0/36 0/36 0/36 0/36 0/36 0*36 0/36 0/36 0*36 0/36
        solid-deflate 128: 0/64 1/64 1/64 1/64 1/64 1/64 1*64 1/64 1/64 1*64 1/64
        solid-copy 1: -
        solid-copy 2: 0/1 1/1 1/1 1/1 1/1 1/1 2*1 2/1 2/1 2*1 2/1
        solid-copy 4: 0/1 1/1 2/1 3/1 3/1 3/1 4*1 4/1 4/1 2*1 3/1
        solid-copy 10: 0/1 1/1 2/1 3/1 4/1 5/1 6*1 7/1 8/1 2*1 3/1
        solid-copy 36: 0/1 1/1 2/1 3/1 4/1 5/1 6*1 7/1 8/1 2*1 3/1
        solid-copy 128: 0/1 1/1 2/1 3/1 4/1 5/1 6*1 7/1 8/1 2*1 3/1
        solid-bzip2 1: -
        solid-bzip2 2: 0/2 0/2 0/2 0/2 0/2 0/2 0*2 0/2 0/2 0*2 0/2
        solid-bzip2 4: 0/3 1/1 1/2 2/1 2/1 2/1 2*2 2/1 2/1 2*2 2/1
        solid-bzip2 10: 0/3 1/3 2/3 3/1 3/2 4/1 3*6 3/1 3/2 2*7 2/1
        solid-bzip2 36: 0/3 1/3 2/3 3/3 4/3 5/3 6*11 6/3 6/3 2*11 3/3
        solid-bzip2 128: -
        solid-bzip2-filter 1: -
        solid-bzip2-filter 2: 0/1 1/1 1/1 1/1 1/1 1/1 1*1 1/1 1/1 1*1 1/1
        solid-bzip2-filter 4: 0/1 1/1 2/1 3/1 3/1 3/1 2*2 2/1 2/1 2*2 2/1
        solid-bzip2-filter 10: 0/2 1/2 2/2 3/2 4/2 4/2 2*6 2/2 2/2 2*6 2/2
        solid-bzip2-filter 36: 0/3 1/3 2/3 3/3 4/3 5/3 6*11 6/3 6/3 2*11 3/3
        solid-bzip2-filter 128: -
        solid-lzma-memory 4: 0/1 1/1 2/1 2/1 2/1 2/1 1*2 1/1 1/1 1*2 1/1
        solid-lzma-memory 36: 0/1 1/1 2/1 2/1 2/1 2/1 1*2 1/1 1/1 1*2 1/1
        solid-bzip2-memory 4: 0/1 1/1 2/1 3/1 3/1 3/1 2*2 2/1 2/1 2*2 2/1
        solid-bzip2-memory 10: 0/3 1/3 1/3 1/3 1/3 1/3 1*7 1/3 1/3 1*7 1/3
        """
}
