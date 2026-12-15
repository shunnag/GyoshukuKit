import Foundation
@testable import GyoshukuKit
import KaitoKit
import XCTest

final class ParallelLZFSETests: XCTestCase {
    func testSingleStreamIndependentOfThreadsAndWriteBoundaries() throws {
        let dir = try TestSupport.directory("parallel-lzfse")
        let size = ParallelLZFSECompressor.blockSize
        let bytes = TestCorpus.random(size) + Data(repeating: 17, count: size) + TestCorpus.random(size + 1)
        for count in [0, 1, size - 1, size, size + 1, bytes.count] {
            let payload = bytes.prefix(count)
            let source = dir.appendingPathComponent("\(count).bin")
            try payload.write(to: source)
            var first: Data?
            for threads in [1, 3] {
                let options = WriterOptions(prefersSpeed: true, compressionThreads: threads)
                let destination = dir.appendingPathComponent("\(count)-\(threads).bin.lzfse")
                try SingleStreamCompressor.compress(file: source, to: destination, format: .lzfse, options: options)
                let packed = try Data(contentsOf: destination)
                if let first { XCTAssertEqual(first, packed) } else { first = packed }
                let reader = try ArchiveReader.open(url: destination)
                XCTAssertEqual(try reader.read(XCTUnwrap(reader.entries.first)), payload)
                try SingleStreamTestSupport.assertCLI(destination, format: .lzfse, input: payload,
                                                      in: dir, label: "\(count)-\(threads)")
                let encoder = try ParallelLZFSECompressor(threads: threads)
                var fragmented = Data()
                for start in stride(from: 0, to: count, by: 13097) {
                    try encoder.write(payload[start..<min(start + 13097, count)], finish: false) { fragmented.append($0) }
                    XCTAssertLessThanOrEqual(encoder.pendingInputBytes, UInt64(threads * size))
                }
                try encoder.write(Data(), finish: true) { fragmented.append($0) }
                XCTAssertEqual(fragmented, packed)
                XCTAssertEqual(encoder.pendingInputBytes, 0)
                XCTAssertThrowsError(try encoder.write(Data(), finish: true) { _ in XCTFail() })
            }
        }
    }

    func testTarPendingInputAndFinalPadding() throws {
        let dir = try TestSupport.directory("parallel-tar-lzfse")
        let size = ParallelLZFSECompressor.blockSize
        let options = WriterOptions(prefersSpeed: true, compressionThreads: 2)
        XCTAssertEqual(WriterOptions().maximumPendingInputBytes(for: .tarLZFSE), 0)
        let limit = options.maximumPendingInputBytes(for: .tarLZFSE)
        XCTAssertEqual(limit, UInt64(options.resolvedCompressionThreads * size))
        let destination = dir.appendingPathComponent("payload.tar.lzfse")
        let writer = try ArchiveWriter.create(url: destination, format: .tarLZFSE, options: options)
        let payload = TestCorpus.random(size * 3 + 37)
        try writer.add(data: payload, as: "payload.bin")
        let pending = writer.pendingInputBytes
        XCTAssertGreaterThan(pending, 0)
        XCTAssertLessThanOrEqual(pending, limit)
        var completed: [UInt64] = []
        try writer.finishAdditions { progress in
            XCTAssertEqual(progress.totalBytes, pending)
            completed.append(progress.completedBytes)
        }
        XCTAssertEqual(completed, completed.sorted())
        XCTAssertEqual(completed.last, pending)
        XCTAssertEqual(writer.pendingInputBytes, 0)
        try writer.finish()
        let reader = try ArchiveReader.open(url: destination)
        XCTAssertEqual(reader.format, .tar)
        XCTAssertEqual(try reader.read(XCTUnwrap(reader.entries.first)), payload)
    }

    func testFailureAbandonsPendingBlocks() throws {
        enum SinkError: Error { case stopped }
        let encoder = try ParallelLZFSECompressor(threads: 2)
        let bytes = Data(repeating: 17, count: 2 * ParallelLZFSECompressor.blockSize + 1)
        XCTAssertThrowsError(try encoder.write(bytes, finish: false) { _ in throw SinkError.stopped }) {
            XCTAssertTrue($0 is SinkError)
        }
        XCTAssertEqual(encoder.pendingInputBytes, 0)
        XCTAssertThrowsError(try encoder.finishAdditions(didEmit: nil) { _ in XCTFail() })
        XCTAssertThrowsError(try encoder.write(Data(), finish: true) { _ in XCTFail() })
    }
}
