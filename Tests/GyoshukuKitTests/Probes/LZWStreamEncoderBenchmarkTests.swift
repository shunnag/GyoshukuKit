import Foundation
import XCTest
@testable import GyoshukuKit

final class LZWStreamEncoderBenchmarkTests: XCTestCase {
    func testDictionaryThroughput() throws {
        try OptInGate.flag("GYOSHUKU_LZW_BENCHMARK")
        guard CodecBenchmark.requireRelease() else { return }
        let repeats = CodecBenchmark.repeats("GYOSHUKU_LZW_BENCHMARK_REPEATS", default: 5)
        let inputs = try CodecBenchmark.standardCorpora(size: 4 << 20)
        TestSupport.report("LZW-BENCH\tcorpus\tmaxbits\tbytes\tbest_s\tbest_MBps\tmedian_s\tmedian_MBps")
        for (name, input) in inputs {
            for maxbits in [12, 16] {
                var expected: Data?
                let result = try CodecBenchmark.measure(repeats: repeats) { iteration in
                    let encoder = try LZWStreamEncoder(maxbits: maxbits)
                    var encoded = Data()
                    let seconds = try CodecBenchmark.timed { try encoder.write(input, finish: true) { encoded.append($0) } }.seconds
                    if let expected {
                        XCTAssertEqual(encoded, expected)
                    } else {
                        let reference = try ReferenceLZWStreamEncoder(maxbits: maxbits)
                        var referenceOutput = Data()
                        try reference.write(input, finish: true) { referenceOutput.append($0) }
                        XCTAssertEqual(encoded, referenceOutput)
                        expected = encoded
                    }
                    if iteration == 0 {
                        let directory = try TestSupport.directory("lzw-encoder-benchmark")
                        try encoded.write(to: directory.appendingPathComponent("\(name)-\(maxbits).Z"))
                    }
                    return seconds
                }
                CodecBenchmark.row(tag: "LZW-BENCH", columns: [name, "\(maxbits)", "\(expected?.count ?? 0)"], bytes: input.count,
                                   best: result.best, median: result.median)
            }
        }
    }
}
