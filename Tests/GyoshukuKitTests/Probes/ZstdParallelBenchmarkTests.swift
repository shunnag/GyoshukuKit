import Foundation
import XCTest
@testable import GyoshukuKit

/// 公開 writer の file I/O・frame 組立・checksum・finish を含む opt-in 計測。
final class ZstdParallelBenchmarkTests: XCTestCase {
    func testWritersAtOneFourEightTwelveThreads() throws {
        try OptInGate.flag("GYOSHUKU_ZSTD_PARALLEL_BENCHMARK")
        guard CodecBenchmark.requireRelease() else { return }
        let directory = try TestSupport.directory("zstd-parallel-benchmark")
        let seed = LZMAEncoderCorpus.text(size: 4 << 20) + (try CodecBenchmark.systemBinaries(tag: "ZSTD-BENCH"))
        let input = TestCorpus.repeating(pattern: seed, size: 256 << 20)
        let source = directory.appendingPathComponent("input.bin")
        try input.write(to: source)
        for tar in [false, true] {
            var baseline: Data?
            for threads in [1, 4, 8, 12] {
                let url = directory.appendingPathComponent("threads-\(threads)." + (tar ? "tar.zst" : "zst"))
                let fastest = try CodecBenchmark.measure(repeats: 5) { run in
                    if run > 0 { try FileManager.default.removeItem(at: url) }
                    return try CodecBenchmark.timed {
                        let options = WriterOptions(zstdLevel: 3, compressionThreads: threads)
                        if tar {
                            let writer = try ArchiveWriter.create(url: url, format: .tarZstd, options: options)
                            try writer.add(contentsOf: source, as: "input.bin")
                            try writer.finish()
                        } else {
                            try SingleStreamCompressor.compress(file: source, to: url, format: .zstd, options: options)
                        }
                    }.seconds
                }.best
                let output = try Data(contentsOf: url)
                if let baseline { XCTAssertEqual(output, baseline) } else { baseline = output }
                try ReferenceTool.run("/opt/homebrew/bin/zstd", ["-t", url.path], in: directory, log: "verify-\(tar)-\(threads)")
                CodecBenchmark.row(tag: "ZSTD-PARALLEL", columns: [tar ? "tar.zst" : ".zst", "\(threads)", "\(input.count)", "\(output.count)"],
                                   bytes: input.count, seconds: fastest)
            }
        }
    }
}
