import Foundation
import XCTest
@testable import GyoshukuKit

final class Bzip2BlockScannerBenchmarkTests: XCTestCase {
    func testThroughput() throws {
        try OptInGate.flag("GYOSHUKU_BZIP2_BENCHMARK")
        guard CodecBenchmark.requireRelease() else { return }
        let repeats = CodecBenchmark.repeats("GYOSHUKU_BZIP2_BENCHMARK_REPEATS", default: 20)
        let inputs = [
            ("text", LZMAEncoderCorpus.text(size: 4 << 20)),
            ("alternating", Data((0..<(4 << 20)).map { UInt8($0 & 1) })),
            ("runs127", CodecBenchmark.runs127(size: 4 << 20)),
            ("repeated", Data(repeating: 0x5A, count: 4 << 20)),
            ("random", TestCorpus.random(4 << 20)),
        ]
        TestSupport.report("BZIP2-SCAN\tcorpus\tlevel\tblocks\tbest_s\tbest_MBps\tmedian_s\tmedian_MBps")
        for (name, input) in inputs {
            for level in [1, 9] {
                var expectedBlocks: Int?
                let result = CodecBenchmark.measure(repeats: repeats) { _ in
                    var scanner = Bzip2BlockScanner(level: level)
                    let (cut, seconds) = CodecBenchmark.timed { scanner.scan(input, target: Int.max) }
                    XCTAssertNil(cut)
                    XCTAssertEqual(scanner.position, input.count)
                    if let expectedBlocks {
                        XCTAssertEqual(scanner.finalBlockCount, expectedBlocks)
                    } else {
                        expectedBlocks = scanner.finalBlockCount
                    }
                    return seconds
                }
                CodecBenchmark.row(tag: "BZIP2-SCAN", columns: [name, "\(level)", "\(expectedBlocks ?? 0)"], bytes: input.count,
                                   best: result.best, median: result.median, secondsDigits: 9)
            }
        }
    }
}
