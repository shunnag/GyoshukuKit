// Swift translation guided by LZMA SDK 26.03 LzmaEnc.c/LzFind.c (public domain, Igor Pavlov)
import Foundation
import XCTest
@testable import GyoshukuKit

/// release でだけ計測する。入力準備と外部 oracle の復号は計測区間外。
final class LZMAEncoderBenchmarkTests: XCTestCase {
    func testSingleThreadBenchmark() throws {
        try OptInGate.flag("GYOSHUKU_LZMA_BENCHMARK")
        guard CodecBenchmark.requireRelease() else { return }
        let directory = try TestSupport.directory("lzma-encoder-benchmark")
        let repeats = CodecBenchmark.repeats("GYOSHUKU_LZMA_BENCHMARK_REPEATS", default: 5)
        let levels = CodecBenchmark.levels("GYOSHUKU_LZMA_BENCHMARK_LEVELS", in: 0...9, default: [1, 2, 3, 6, 9])
        let swiftOnly = OptInGate.isOn("GYOSHUKU_LZMA_BENCHMARK_SWIFT_ONLY")
        TestSupport.report("LZMA-BENCH-RUN\tpid=\(ProcessInfo.processInfo.processIdentifier)\trepeats=\(repeats)")
        let text = LZMAEncoderCorpus.text(size: 4 << 20)
        let binary = try CodecBenchmark.systemBinaries(tag: "LZMA-BENCH")
        TestSupport.report("LZMA-BENCH-CORPUS\ttext\t\(text.count)")
        TestSupport.report("LZMA-BENCH-CORPUS\tbinary\t\(binary.count)")
        TestSupport.report("LZMA-BENCH\tcorpus\tlevel\tencoder\tbytes\tMB/s\tseconds")
        for (name, input) in [("text", text), ("binary", binary)] {
            let url = directory.appendingPathComponent(name + ".bin")
            try input.write(to: url)
            var results: [Int: (bytes: Int, speed: Double, xzBytes: Int, xzSpeed: Double)] = [:]
            for level in levels {
                let p = LZMAEncoderProperties.preset(level)
                var bytes = Data()
                let elapsed = try CodecBenchmark.measure(repeats: repeats) { iteration in
                    let (encoded, seconds) = try CodecBenchmark.timed { try LZMA2Encoder.encode(input, properties: p) }
                    if iteration == 0 { bytes = encoded } else { XCTAssertEqual(encoded, bytes) }
                    return seconds
                }.best
                try bytes.write(to: directory.appendingPathComponent("\(name)-\(level).swift.raw"))
                let speed = CodecBenchmark.throughput(bytes: input.count, seconds: elapsed)
                report(name, level, "swift", bytes.count, elapsed, input.count)
                if swiftOnly { continue }
                let container = try LZMAEncoderCorpus.xz(bytes, input: input, properties: p)
                let compressedURL = directory.appendingPathComponent("\(name)-\(level).xz")
                try container.write(to: compressedURL)
                try ReferenceTool.run(ReferenceTool.xz, ["-t", compressedURL.path], in: directory, log: "\(name)-\(level)-verify")
                var xzBytes = 0
                let xzElapsed = try CodecBenchmark.measure(repeats: repeats) { _ in
                    let (oracle, seconds) = try CodecBenchmark.timed {
                        try ReferenceTool.run(ReferenceTool.xz, ["-\(level)", "-T1", "--format=raw", "-c", url.path],
                                              in: directory, log: "\(name)-\(level)-xz", standardOutput: "\(name)-\(level).raw")
                    }
                    xzBytes = oracle.bytes.count
                    return seconds
                }.best
                report(name, level, "xz", xzBytes, xzElapsed, input.count)
                results[level] = (bytes.count, speed, xzBytes, CodecBenchmark.throughput(bytes: input.count, seconds: xzElapsed))
                var appleBytes = 0
                let appleElapsed = try CodecBenchmark.measure(repeats: repeats) { _ in
                    let (apple, seconds) = try CodecBenchmark.timed { try LZMA2Compressor.encode(input) }
                    appleBytes = apple.payload.count
                    return seconds
                }.best
                report(name, level, "apple", appleBytes, appleElapsed, input.count)
            }
            for level in [6, 9] where results[level] != nil {
                let r = results[level]!
                TestSupport.report(String(format: "LZMA-BENCH-TARGET\t%@\t%d\tsize-gap=%.3f%%\tspeed/xz=%.3f", name, level,
                                          100 * (Double(r.bytes) / Double(r.xzBytes) - 1), r.speed / r.xzSpeed))
            }
            if let one = results[1], let six = results[6] {
                TestSupport.report(String(format: "LZMA-BENCH-TARGET\t%@\tlevel1/level6=%.3f", name, one.speed / six.speed))
            }
        }
    }
    private func report(_ name: String, _ level: Int, _ encoder: String, _ count: Int, _ seconds: Double, _ input: Int) {
        CodecBenchmark.row(tag: "LZMA-BENCH", columns: [name, "\(level)", encoder, "\(count)"], bytes: input, seconds: seconds)
    }
}
