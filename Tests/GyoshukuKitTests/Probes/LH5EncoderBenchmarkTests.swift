import Foundation
import XCTest
@testable import GyoshukuKit

final class LH5EncoderBenchmarkTests: XCTestCase {
    func testSingleThreadBenchmark() throws {
        try OptInGate.flag("GYOSHUKU_LH5_BENCHMARK")
        #if DEBUG
        XCTFail("Run LH5EncoderBenchmarkTests with -c release")
        #else
        let directory = try TestSupport.directory("lh5-encoder-benchmark")
        let environment = ProcessInfo.processInfo.environment
        let repeats = max(1, Int(environment["GYOSHUKU_LH5_BENCHMARK_REPEATS"] ?? "3") ?? 3)
        let levels = environment["GYOSHUKU_LH5_BENCHMARK_LEVELS"]?.split(separator: ",").compactMap { Int($0) }
            .filter { (1...9).contains($0) } ?? [1, 6, 9]
        let corpora = Set((environment["GYOSHUKU_LH5_BENCHMARK_CORPORA"] ?? "text,binary,random,small")
            .split(separator: ",").map(String.init))
        let binary = try Data(contentsOf: URL(fileURLWithPath: "/usr/lib/dyld"), options: .mappedIfSafe)
        let text = LZMAEncoderCorpus.text(size: 4 << 20)
        // 小さい member では、入力ごとに表を用意する時間が探索を上回る。開始位置をずらし、同じ本文を続けない。
        let memberSize = min(text.count, max(1, Int(environment["GYOSHUKU_LH5_BENCHMARK_MEMBER_BYTES"] ?? "2048") ?? 2048))
        let memberCount = max(1, Int(environment["GYOSHUKU_LH5_BENCHMARK_MEMBERS"] ?? "10000") ?? 10_000)
        let members = (0..<memberCount).map { index in
            let start = index * 4099 % (text.count - memberSize + 1)
            return text.subdata(in: start..<(start + memberSize))
        }
        let inputs = [("text", [text]), ("binary", [binary]), ("random", [TestCorpus.random(4 << 20)]), ("small", members)]
        TestSupport.report("LH5-BENCH\tcorpus\tlevel\tbytes\tbest_s\tbest_MBps\tmedian_s\tmedian_MBps")
        for (name, members) in inputs where corpora.contains(name) {
            let inputBytes = members.reduce(0) { $0 + $1.count }
            for level in levels {
                let configuration = LH5Encoder.Configuration(level: level)
                var reference: [Data]?
                var durations: [Double] = []
                for iteration in 0..<repeats {
                    let start = ProcessInfo.processInfo.systemUptime
                    let encoded = try members.map { try LH5Encoder.encode($0, configuration: configuration) }
                    durations.append(ProcessInfo.processInfo.systemUptime - start)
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
                }
                let sorted = durations.sorted()
                let best = sorted[0], median = sorted[sorted.count / 2]
                let bytes = reference?.reduce(0) { $0 + $1.count } ?? 0
                TestSupport.report(String(format: "LH5-BENCH\t%@\t%d\t%d\t%.6f\t%.3f\t%.6f\t%.3f",
                    name, level, bytes, best, Double(inputBytes) / 1_000_000 / best,
                    median, Double(inputBytes) / 1_000_000 / median))
            }
        }
        #endif
    }
}
