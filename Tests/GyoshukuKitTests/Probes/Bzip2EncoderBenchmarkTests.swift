import Foundation
import XCTest
@testable import GyoshukuKit

final class Bzip2EncoderBenchmarkTests: XCTestCase {
    func testThroughput() throws {
        try OptInGate.flag("GYOSHUKU_BZIP2_BENCHMARK")
        guard CodecBenchmark.requireRelease() else { return }
        let repeats = CodecBenchmark.repeats("GYOSHUKU_BZIP2_BENCHMARK_REPEATS", default: 3)
        let inputs = [
            ("text", LZMAEncoderCorpus.text(size: 4 << 20)),
            ("runs127", CodecBenchmark.runs127(size: 4 << 20)),
            ("repeated", Data(repeating: 0x5A, count: 4 << 20)),
        ]
        TestSupport.report("BZIP2-ENC\tcorpus\tlevel\tbytes\tbest_s\tbest_MBps\tmedian_s\tmedian_MBps")
        for (name, input) in inputs {
            for level in [1, 9] {
                let expected = try Bzip2StreamEncoder.encode(input, level: level)
                let result = try CodecBenchmark.measure(repeats: repeats) { _ in
                    var encoded = Data()
                    let seconds = try CodecBenchmark.timed {
                        let encoder = try ParallelBzip2StreamEncoder(level: level, threads: 1, size: 0)
                        try encoder.write(input, finish: true) { encoded.append($0) }
                    }.seconds
                    XCTAssertEqual(encoded, expected)
                    return seconds
                }
                CodecBenchmark.row(tag: "BZIP2-ENC", columns: [name, "\(level)", "\(expected.count)"], bytes: input.count,
                                   best: result.best, median: result.median, secondsDigits: 9)
            }
        }
    }
}
