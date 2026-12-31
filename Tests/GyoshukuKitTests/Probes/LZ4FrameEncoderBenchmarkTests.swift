import Foundation
import XCTest
@testable import GyoshukuKit

final class LZ4FrameEncoderBenchmarkTests: XCTestCase {
    func testSingleThreadBenchmark() throws {
        try OptInGate.flag("GYOSHUKU_LZ4_BENCHMARK")
        guard CodecBenchmark.requireRelease() else { return }
        let directory = try TestSupport.directory("lz4-encoder-benchmark")
        let repeats = CodecBenchmark.repeats("GYOSHUKU_LZ4_BENCHMARK_REPEATS", default: 5)
        let corpora = CodecBenchmark.corpora("GYOSHUKU_LZ4_BENCHMARK_CORPORA", default: ["text", "random"])
        let inputs = [("text", LZMAEncoderCorpus.text(size: 16 << 20)), ("random", TestCorpus.random(16 << 20))]
        TestSupport.report("LZ4-BENCH\tcorpus\tbytes\tbest_s\tbest_MBps\tmedian_s\tmedian_MBps")
        for (name, input) in inputs where corpora.contains(name) {
            var reference: Data?
            let result = try CodecBenchmark.measure(repeats: repeats) { _ in
                let encoder = try LZ4FrameEncoder(contentSize: UInt64(input.count), blockChecksums: true, threads: 1)
                var encoded = Data()
                let seconds = try CodecBenchmark.timed { try encoder.write(input, finish: true) { encoded.append($0) } }.seconds
                if let reference { XCTAssertEqual(encoded, reference) }
                else {
                    reference = encoded
                    let url = directory.appendingPathComponent("\(name).lz4")
                    try encoded.write(to: url)
                    try StreamEncoderTestSupport.assertKaito(url, equals: input)
                }
                return seconds
            }
            CodecBenchmark.row(tag: "LZ4-BENCH", columns: [name, "\(reference?.count ?? 0)"], bytes: input.count,
                               best: result.best, median: result.median)
        }
    }
}
