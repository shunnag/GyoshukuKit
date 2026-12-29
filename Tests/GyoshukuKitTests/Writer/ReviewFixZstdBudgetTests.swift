import Foundation
import XCTest
@testable import GyoshukuKit

final class ReviewFixZstdBudgetTests: XCTestCase {
    func testSpeedPriorityFallsBackToSingleFrameForItemAndBatch() throws {
        let root = try TestSupport.directory("review-zstd-budget")
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data(repeating: 0x61, count: (5 << 20) + 7), source = root.appendingPathComponent("source")
        try payload.write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: source.path)
        try AdditionProgressTestSupport.timestamp(source)
        var options = WriterOptions(compressionMethod: .zstd, prefersSpeed: true, useCompressionHeuristic: false)
        let single = try ZstdWriterConfiguration(options: options, streaming: true)
        let parallel = try ZstdWriterConfiguration(options: options)
        XCTAssertGreaterThan(parallel.memoryPerThread, single.memoryPerThread)
        for budget in [single.memoryPerThread, parallel.memoryPerThread - 1] {
            options.memoryLimit = budget
            XCTAssertTrue(try ZstdWriterConfiguration.zip(options: options).streaming)
            var expected: Data?
            for threads in [1, 4, 16] {
                options.compressionThreads = threads
                for batch in [false, true] {
                    let output = root.appendingPathComponent(UUID().uuidString)
                    let writer = try ArchiveWriter.create(url: output, options: options)
                    if batch { try writer.add([.init(path: "large", source: .contents(of: source))], events: nil) }
                    else { try writer.add(contentsOf: source, as: "large") }
                    try writer.finish()
                    let bytes = try Data(contentsOf: output)
                    if let expected { XCTAssertEqual(bytes, expected) } else { expected = bytes }
                    let zip = ZipBytes(data: bytes)
                    let cd = ZipBytes(data: try XCTUnwrap(ZipAdditionalCompressionSupport.centralRecords(output).first))
                    let start = zip.payloadRange(at: 0).lowerBound
                    let frame = bytes.subdata(in: start..<(start + Int(cd.u32(20))))
                    XCTAssertEqual(try ZstdWriterTestSupport.frames(frame).map(\.contentSize), [UInt64(payload.count)])
                    try TestSupport.assertKaitoKitRoundTrip(output, expected: [.init(name: "large", data: payload)])
                }
            }
        }
        options.memoryLimit = parallel.memoryPerThread
        XCTAssertFalse(try ZstdWriterConfiguration.zip(options: options).streaming)
    }
}
