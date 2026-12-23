import Foundation
import Synchronization
import XCTest
@testable import GyoshukuKit

/// 7z の項目窓と folder 窓が一つの job へ渡す codec 数を固定する。
final class SevenZipThreadShareTests: XCTestCase {
    /// 計算だけの表。行は「窓 方式 要求数 codec 数 専用数 長さ 片数 最低数 : 予約済み,待ち件数=codec 数/通常窓の予約」、
    /// `wait` は先行 job を待つ組。値は、窓ごとに式を持っていた 2415abe の式で作った。
    /// 要求数に比例して 128 まで伸び、固定の上限が無いことも示す。
    func testSharesMatchTheSeparateWindowFormulas() throws {
        let methods: [Substring: SevenZipCompressionMethod] = ["lzma": .lzma, "lzma2": .lzma2, "ppmd": .ppmd, "bzip2": .bzip2]
        for row in Self.shares.split(separator: "\n") {
            let halves = row.split(separator: ":"), head = halves[0].split(separator: " ")
            let numbers = [head[2], head[3], head[4], head[6], head[7]].compactMap { Int($0) }
            guard numbers.count == 5 else { XCTFail(String(row)); continue }
            let share = SevenZipThreadShare(method: try XCTUnwrap(methods[head[1]]), isLongPole: head[5] == "long",
                requestedThreads: numbers[0], codecThreads: numbers[1], longPoleThreads: numbers[2])
            let pieces = numbers[3], minimum = numbers[4]
            // 単一 stream の片数は表の入力ではなく、この型が決める。
            if head[1] == "lzma" || head[1] == "ppmd" { XCTAssertEqual(share.finderThreads, pieces, String(row)) }
            let actual = halves[1].split(separator: " ").map { cell in
                let input = cell.prefix { $0 != "=" }, values = input.split(separator: ",").compactMap { Int($0) }
                guard !share.mustWait(assigned: values[0], minimum: minimum) else { return "\(input)=wait" }
                let threads = share.threads(pieces: pieces, assigned: values[0], pending: values[1])
                return "\(input)=\(threads)/\(share.normalThreads(threads))"
            }
            XCTAssertEqual(actual, halves[1].split(separator: " ").map(String.init), String(row))
        }
    }

    private static let shares = """
        entry lzma 1 1 0 normal 1 1 : 0,0=1/1 0,3=1/1 0,1=1/1 1,4=wait
        entry lzma 2 2 0 normal 1 1 : 0,0=1/1 0,3=1/1 1,1=1/1 1,3=1/1 2,4=wait
        entry lzma 4 4 2 normal 1 1 : 0,0=1/1 0,3=1/1 1,1=1/1 1,3=1/1 2,4=wait
        entry lzma 10 10 2 normal 1 1 : 0,0=1/1 0,3=1/1 4,1=1/1 7,3=1/1 8,4=wait
        entry lzma 36 36 2 normal 1 1 : 0,0=1/1 0,3=1/1 17,1=1/1 33,3=1/1 34,4=wait
        entry lzma 128 128 2 normal 1 1 : 0,0=1/1 0,3=1/1 63,1=1/1 125,3=1/1 126,4=wait
        entry lzma 36 3 0 normal 1 1 : 0,0=1/1 0,3=1/1 1,1=1/1 2,3=1/1 3,4=wait
        entry ppmd 1 1 0 normal 1 1 : 0,0=1/1 0,3=1/1 0,1=1/1 1,4=wait
        entry ppmd 2 3 1 normal 1 1 : 0,0=1/1 0,3=1/1 1,1=1/1 1,3=1/1 2,4=wait
        entry ppmd 4 5 1 normal 1 1 : 0,0=1/1 0,3=1/1 2,1=1/1 3,3=1/1 4,4=wait
        entry ppmd 10 11 1 normal 1 1 : 0,0=1/1 0,3=1/1 5,1=1/1 9,3=1/1 10,4=wait
        entry ppmd 36 37 1 normal 1 1 : 0,0=1/1 0,3=1/1 18,1=1/1 35,3=1/1 36,4=wait
        entry ppmd 128 129 1 normal 1 1 : 0,0=1/1 0,3=1/1 64,1=1/1 127,3=1/1 128,4=wait
        folder lzma2 1 1 0 normal 1 1 : 0,0=1/1 0,3=1/1 0,1=1/1 1,4=wait
        folder lzma2 2 2 0 normal 2 1 : 0,0=2/2 0,3=1/1 1,1=1/1 1,3=1/1 2,4=wait
        folder lzma2 4 4 0 normal 4 1 : 0,0=4/4 0,3=1/1 2,1=2/2 3,3=1/1 4,4=wait
        folder lzma2 10 10 0 normal 10 1 : 0,0=10/10 0,3=2/2 5,1=5/5 9,3=1/1 10,4=wait
        folder lzma2 36 36 0 normal 36 1 : 0,0=36/36 0,3=9/9 18,1=18/18 35,3=1/1 36,4=wait
        folder lzma2 128 128 0 normal 128 1 : 0,0=128/128 0,3=32/32 64,1=64/64 127,3=1/1 128,4=wait
        folder lzma2 128 20 0 normal 128 1 : 0,0=20/20 0,3=20/20 10,1=10/10 19,3=1/1 20,4=wait
        folder bzip2 4 4 0 normal 12 1 : 0,0=4/4 0,3=1/1 2,1=2/2 3,3=1/1 4,4=wait
        folder bzip2 36 36 0 normal 12 1 : 0,0=12/12 0,3=9/9 18,1=12/12 35,3=1/1 36,4=wait
        folder bzip2 128 128 0 normal 12 1 : 0,0=12/12 0,3=12/12 64,1=12/12 127,3=1/1 128,4=wait
        entry lzma 1 1 0 long 1 1 : 0,0=1/1 0,3=1/1 0,1=1/1 1,4=wait
        entry lzma 2 2 0 long 2 2 : 0,0=2/2 0,3=2/2 1,1=wait 1,3=wait 2,4=wait
        entry lzma 4 4 2 long 2 2 : 0,0=2/0 0,3=2/0 1,1=2/0 1,3=2/0 2,4=2/0
        entry lzma 10 10 2 long 2 2 : 0,0=2/0 0,3=2/0 4,1=2/0 7,3=2/0 8,4=2/0
        entry lzma 36 36 2 long 2 2 : 0,0=2/0 0,3=2/0 17,1=2/0 33,3=2/0 34,4=2/0
        entry lzma 128 128 2 long 2 2 : 0,0=2/0 0,3=2/0 63,1=2/0 125,3=2/0 126,4=2/0
        entry lzma 36 3 0 long 2 2 : 0,0=2/2 0,3=2/2 1,1=2/2 2,3=wait 3,4=wait
        entry ppmd 1 1 0 long 1 1 : 0,0=1/1 0,3=1/1 0,1=1/1 1,4=wait
        entry ppmd 2 3 1 long 1 1 : 0,0=1/0 0,3=1/0 1,1=1/0 1,3=1/0 2,4=1/0
        entry ppmd 4 5 1 long 1 1 : 0,0=1/0 0,3=1/0 2,1=1/0 3,3=1/0 4,4=1/0
        entry ppmd 10 11 1 long 1 1 : 0,0=1/0 0,3=1/0 5,1=1/0 9,3=1/0 10,4=1/0
        entry ppmd 36 37 1 long 1 1 : 0,0=1/0 0,3=1/0 18,1=1/0 35,3=1/0 36,4=1/0
        entry ppmd 128 129 1 long 1 1 : 0,0=1/0 0,3=1/0 64,1=1/0 127,3=1/0 128,4=1/0
        entry bzip2 1 1 0 long 40 1 : 0,0=1/1 0,3=1/1 0,1=1/1 1,4=wait
        entry bzip2 2 2 0 long 40 1 : 0,0=2/2 0,3=2/2 1,1=1/1 1,3=1/1 2,4=wait
        entry bzip2 4 4 0 long 40 3 : 0,0=4/4 0,3=4/4 2,1=wait 3,3=wait 4,4=wait
        entry bzip2 10 10 0 long 40 9 : 0,0=10/10 0,3=10/10 5,1=wait 9,3=wait 10,4=wait
        entry bzip2 36 36 0 long 40 35 : 0,0=36/36 0,3=36/36 18,1=wait 35,3=wait 36,4=wait
        entry bzip2 128 128 0 long 40 40 : 0,0=40/40 0,3=40/40 64,1=40/40 127,3=wait 128,4=wait
        entry bzip2 36 5 0 long 40 4 : 0,0=5/5 0,3=5/5 2,1=wait 4,3=wait 5,4=wait
        folder lzma2 1 1 0 long 1 1 : 0,0=1/1 0,3=1/1 0,1=1/1 1,4=wait
        folder lzma2 2 2 0 long 2 1 : 0,0=2/2 0,3=2/2 1,1=1/1 1,3=1/1 2,4=wait
        folder lzma2 4 4 0 long 4 2 : 0,0=4/4 0,3=4/4 2,1=2/2 3,3=wait 4,4=wait
        folder lzma2 10 10 0 long 10 5 : 0,0=10/10 0,3=10/10 5,1=5/5 9,3=wait 10,4=wait
        folder lzma2 36 36 0 long 36 18 : 0,0=36/36 0,3=36/36 18,1=18/18 35,3=wait 36,4=wait
        folder lzma2 128 128 0 long 128 64 : 0,0=128/128 0,3=128/128 64,1=64/64 127,3=wait 128,4=wait
        folder lzma2 128 20 0 long 128 10 : 0,0=20/20 0,3=20/20 10,1=10/10 19,3=wait 20,4=wait
        folder bzip2 4 4 0 long 40 2 : 0,0=4/4 0,3=4/4 2,1=2/2 3,3=wait 4,4=wait
        folder bzip2 36 36 0 long 40 18 : 0,0=36/36 0,3=36/36 18,1=18/18 35,3=wait 36,4=wait
        folder bzip2 128 128 0 long 40 40 : 0,0=40/40 0,3=40/40 64,1=40/40 127,3=wait 128,4=wait
        """

    /// 製品は物理メモリの半分との小さい方を予算にするので、RAM が 4 GB 以上の host なら、この値が必ず先に効く。
    private static let memoryBudget: UInt64 = 2 << 30

    private struct Scenario {
        let name: String
        let method: SevenZipCompressionMethod
        var block: Int?
        var filter: SevenZipFilterMode = .none
        var medium = 64 << 10
        var long = (192 << 10) + 7
        var chunk = 4 << 10
        var budget = SevenZipThreadShareTests.memoryBudget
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
            // 4 KiB 片では要求 36 以上の一枠が予算の半分を越え、窓が消える。
            .init(name: "solid-lzma2", method: .lzma2, block: block, filter: delta, chunk: 8 << 10),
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
                    sevenZipFilter: scenario.filter, bzip2Level: 1, ppmdMemoryMiB: 1, lzmaLevel: 0,
                    memoryLimit: Self.memoryBudget, compressionThreads: threads)
                // 実機のメモリと core 数を期待値へ持ち込まない。窓だけが試験用の予算を見て、
                // 内側の codec は物理メモリを直に読むので、そちらは memoryLimit で抑える。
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
        file-bzip2 36: 0/1 1/1 2/1 2/1 2/1 2/1 3*11 3/1 3/1 2*11 3/1
        file-bzip2 128: -
        file-lzma2 1: -
        file-lzma2 2: 0/2 0/2 0/2 0/2 0/2 0/2 0*2 0/2 0/2 0*2 0/2
        file-lzma2 4: 0/4 0/4 0/4 0/4 0/4 0/4 0*4 0/4 0/4 0*4 0/4
        file-lzma2 10: 0/10 0/10 0/10 0/10 0/10 0/10 0*10 0/10 0/10 0*10 0/10
        file-lzma2 36: 0/16 1/16 2/4 2/12 2/12 2/12 1*24 1/12 1/16 1*20 1/16
        file-lzma2 128: 0/16 1/16 2/16 2/16 2/16 2/16 1*39 1/16 1/16 1*39 1/16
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
        solid-lzma2 10: 0/8 1/2 1/5 2/3 2/2 2/3 2*5 2/2 2/3 2*5 2/2
        solid-lzma2 36: 0/8 1/8 2/8 2/8 2/8 2/8 2*20 2/8 2/8 2*20 2/8
        solid-lzma2 128: 0/8 1/8 2/8 2/8 2/8 2/8 3*25 3/8 3/8 2*25 3/8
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
        solid-bzip2 36: 0/3 1/3 2/3 2/3 2/3 2/3 3*11 3/3 3/3 2*11 3/3
        solid-bzip2 128: -
        solid-bzip2-filter 1: -
        solid-bzip2-filter 2: 0/1 1/1 1/1 1/1 1/1 1/1 1*1 1/1 1/1 1*1 1/1
        solid-bzip2-filter 4: 0/1 1/1 2/1 3/1 3/1 3/1 2*2 2/1 2/1 2*2 2/1
        solid-bzip2-filter 10: 0/2 1/2 2/2 3/2 4/2 4/2 2*6 2/2 2/2 2*6 2/2
        solid-bzip2-filter 36: 0/3 1/3 2/3 2/3 2/3 2/3 3*11 3/3 3/3 2*11 3/3
        solid-bzip2-filter 128: -
        solid-lzma-memory 4: 0/1 1/1 2/1 2/1 2/1 2/1 1*2 1/1 1/1 1*2 1/1
        solid-lzma-memory 36: 0/1 1/1 2/1 2/1 2/1 2/1 1*2 1/1 1/1 1*2 1/1
        solid-bzip2-memory 4: 0/1 1/1 2/1 3/1 3/1 3/1 2*2 2/1 2/1 2*2 2/1
        solid-bzip2-memory 10: 0/3 1/3 1/3 1/3 1/3 1/3 1*7 1/3 1/3 1*7 1/3
        """
}
