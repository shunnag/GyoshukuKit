import Foundation
import XCTest
@testable import GyoshukuKit

/// release専用。入力準備とbyte照合は計測外、初期化・join・compactは計測に含める。
final class LZMAMultithreadedBenchmarkTests: XCTestCase {
    func testSequentialVersusMultithreadedBenchmark() throws {
        try OptInGate.flag("GYOSHUKU_LZMA_MT_BENCHMARK")
        guard CodecBenchmark.requireRelease() else { return }
        let repeats = CodecBenchmark.repeats("GYOSHUKU_LZMA_MT_BENCHMARK_REPEATS", default: 3)
        let binaryURL = try XCTUnwrap(Bundle(for: Self.self).executableURL)
        var corpora: [(String, String, Data)] = [
            ("text", "LZMAEncoderCorpus.text", LZMAEncoderCorpus.text(size: 4 << 20)),
            ("binary", binaryURL.path, try Data(contentsOf: binaryURL)),
            ("random", "xorshift64star:D137923A6E259B41", TestCorpus.random(16 << 20))
        ]
        if let path = OptInGate.value("GYOSHUKU_LZMA_MT_BENCHMARK_FILE") {
            corpora.append(("file", path, try Data(contentsOf: URL(fileURLWithPath: path))))
        }
        for (name, source, input) in corpora {
            var samples = [[Double](), [Double]()]
            var expected: Data?
            for iteration in 0..<repeats {
                for threads in iteration.isMultiple(of: 2) ? [1, 2] : [2, 1] {
                    let (output, seconds) = try CodecBenchmark.timed {
                        try LZMAEncoder.encode(input, properties: .preset(6), finderThreads: threads)
                    }
                    samples[threads - 1].append(seconds)
                    if let expected { XCTAssertEqual(output, expected, name) } else { expected = output }
                }
            }
            let sequential = samples[0].min()!, parallel = samples[1].min()!
            let result: [String: Any] = ["corpus": name, "source": source, "level": 6,
                "input_bytes": input.count, "output_bytes": expected!.count, "repeats": repeats,
                "sequential_seconds": sequential, "mt_seconds": parallel,
                "sequential_MBps": CodecBenchmark.throughput(bytes: input.count, seconds: sequential),
                "mt_MBps": CodecBenchmark.throughput(bytes: input.count, seconds: parallel), "speedup": sequential / parallel,
                "sequential_samples": samples[0], "mt_samples": samples[1]]
            let json = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
            TestSupport.report("LZMA-MT-BENCH\t" + String(decoding: json, as: UTF8.self))
        }
    }
}
