import Foundation
import XCTest
@testable import GyoshukuKit

final class LH5EncoderBenchmarkTests: XCTestCase {
    func testSingleThreadBenchmark() throws {
        try OptInGate.flag("GYOSHUKU_LH5_BENCHMARK")
        guard CodecBenchmark.requireRelease() else { return }
        let directory = try TestSupport.directory("lh5-encoder-benchmark")
        let repeats = CodecBenchmark.repeats("GYOSHUKU_LH5_BENCHMARK_REPEATS", default: 3)
        let levels = CodecBenchmark.levels("GYOSHUKU_LH5_BENCHMARK_LEVELS", in: 1...9, default: [1, 6, 9])
        let corpora = CodecBenchmark.corpora("GYOSHUKU_LH5_BENCHMARK_CORPORA", default: ["text", "binary", "random", "small"])
        let standard = try CodecBenchmark.standardCorpora(size: 4 << 20), text = standard[0].data
        // 小さい member では、入力ごとに表を用意する時間が探索を上回る。開始位置をずらし、同じ本文を続けない。
        let memberSize = min(text.count, max(1, OptInGate.integer("GYOSHUKU_LH5_BENCHMARK_MEMBER_BYTES", default: 2048)))
        let memberCount = max(1, OptInGate.integer("GYOSHUKU_LH5_BENCHMARK_MEMBERS", default: 10_000))
        let members = (0..<memberCount).map { index in
            let start = index * 4099 % (text.count - memberSize + 1)
            return text.subdata(in: start..<(start + memberSize))
        }
        let inputs = standard.map { ($0.name, [$0.data]) } + [("small", members)]
        TestSupport.report("LH5-BENCH\tcorpus\tlevel\tbytes\tbest_s\tbest_MBps\tmedian_s\tmedian_MBps")
        for (name, members) in inputs where corpora.contains(name) {
            let inputBytes = members.reduce(0) { $0 + $1.count }
            for level in levels {
                let configuration = LH5Encoder.Configuration(level: level)
                var reference: [Data]?
                let result = try CodecBenchmark.measure(repeats: repeats) { iteration in
                    let (encoded, seconds) = try CodecBenchmark.timed {
                        try members.map { try LH5Encoder.encode($0, configuration: configuration) }
                    }
                    if let reference { XCTAssertEqual(encoded, reference) }
                    else {
                        reference = encoded
                        for index in stride(from: 0, to: members.count, by: 100) {
                            _ = try LH5Stream(encoded[index], size: members[index].count)
                        }
                    }
                    if iteration == 0 {
                        try Data(encoded.joined()).write(to: directory.appendingPathComponent("\(name)-\(level).lh5"))
                    }
                    return seconds
                }
                let bytes = reference?.reduce(0) { $0 + $1.count } ?? 0
                CodecBenchmark.row(tag: "LH5-BENCH", columns: [name, "\(level)", "\(bytes)"], bytes: inputBytes,
                                   best: result.best, median: result.median)
            }
        }
    }
}
