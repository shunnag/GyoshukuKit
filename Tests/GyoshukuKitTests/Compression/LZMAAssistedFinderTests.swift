import Foundation
import Synchronization
import XCTest
@testable import GyoshukuKit

final class LZMAAssistedFinderTests: XCTestCase {
    func testSplitChainAcrossNormalizationAndCyclicWrap() throws {
        var properties = LZMAEncoderProperties.preset(3)
        properties.dictSize = 4096
        var reference = try LZMAMatchFinder(properties: properties, dictionary: properties.dictSize)
        defer { reference.release() }
        var consumer = try LZMAMatchFinder(properties: properties, dictionary: properties.dictSize)
        defer { consumer.release() }
        reference.position = UInt32.max - 65536 - 8201
        reference.cyclic = reference.cyclicSize - 12
        consumer.position = reference.position
        consumer.cyclic = reference.cyclic
        var producer = consumer
        let expected = try lzmaAllocate(LZMAMatch.self, count: 274)
        defer { free(expected) }
        let actual = try lzmaAllocate(LZMAMatch.self, count: 274)
        defer { free(actual) }
        let data = TestCorpus.random(18057, alphabetMask: 7)
        data.withUnsafeBytes { bytes in
            let window = bytes.baseAddress!.assumingMemoryBound(to: UInt8.self)
            let heads = (0..<(data.count - 3)).map { index in
                let values = producer.updateHeads(window + index, available: data.count - index)
                producer.advance(.heads)
                return values
            }
            let skip = 8160..<12403
            let links = heads[skip].map { $0.2 }
            for index in heads.indices {
                let available = data.count - index
                let count = reference.matches(window + index, available: available, into: expected, record: !skip.contains(index))
                if index == skip.lowerBound {
                    links.withUnsafeBufferPointer { consumer.skipChain($0.baseAddress!, count: $0.count) }
                }
                if skip.contains(index) { continue }
                let found = consumer.matches(window + index, available: available, into: actual, heads: heads[index])
                XCTAssertEqual(count, found)
                for match in 0..<min(count, found) {
                    XCTAssertEqual(expected[match].length, actual[match].length)
                    XCTAssertEqual(expected[match].distance, actual[match].distance)
                }
            }
        }
        XCTAssertEqual(reference.cyclic, consumer.cyclic)
        XCTAssertEqual(reference.position, producer.position)
        XCTAssertEqual(reference.position, consumer.position)
        XCTAssertEqual(memcmp(reference.hash, producer.hash, reference.hashCount * MemoryLayout<UInt32>.stride), 0)
        XCTAssertEqual(memcmp(reference.son, consumer.son, reference.cyclicSize * MemoryLayout<UInt32>.stride), 0)
    }

    func testLZMA2PackBoundariesCompactionAndRetry() throws {
        let prefix = Data(repeating: 17, count: 98304) + TestCorpus.random(173051)
        let body = Data(repeating: 0, count: (2 << 20) + 273) + LZMAEncoderCorpus.text(size: 83769)
        let activity = Mutex((starts: 0, live: 0))
        try LZMAMatchFinderPipeline.$testingWorkerActivity.withValue({ active in
            activity.withLock { counts in
                if active { counts.starts += 1; counts.live += 1 } else { counts.live -= 1 }
            }
        }) {
            for level in [0, 3, 6] {
                var properties = LZMAEncoderProperties.preset(level)
                properties.dictSize = 4096
                for input in [prefix + body, body + prefix] {
                    let reference = try LZMA2Encoder(properties: properties, expectedSize: UInt64(input.count))
                    let expected = try reference.push(input) + reference.finish()
                    let before = activity.withLock { $0.starts }
                    let encoder = try LZMA2Encoder(properties: properties, expectedSize: UInt64(input.count), finderThreads: 2)
                    var result = try encoder.push(input.prefix(LZMA2Encoder.unpackLimit))
                    XCTAssertThrowsError(try encoder.finish())
                    XCTAssertEqual(activity.withLock { $0.live }, 0)
                    XCTAssertThrowsError(try encoder.push(input))
                    result.append(try encoder.push(input.dropFirst(LZMA2Encoder.unpackLimit)))
                    result.append(try encoder.finish())
                    XCTAssertEqual(result, expected, "level \(level)")
                    XCTAssertEqual(activity.withLock { $0.live }, 0)
                    XCTAssertEqual(activity.withLock { $0.starts }, before + 2)
                }
            }
        }
    }

    func testAssistanceRequiresFreeEncoderBudgetAndNonUniformInput() throws {
        var options = WriterOptions(lzmaLevel: 6, compressionThreads: 2)
        let configuration = try LZMAWriterConfiguration(options: options)
        XCTAssertNotNil(configuration.assistedEncoder)
        options.prefersSpeed = true
        XCTAssertNotNil(try LZMAWriterConfiguration(options: options, size: 2 << 20).assistedEncoder)
        XCTAssertNil(try LZMAWriterConfiguration(options: options, size: (2 << 20) + 1).assistedEncoder)
        options.prefersSpeed = false
        options.memoryLimit = 2 * configuration.memoryPerThread - 1
        XCTAssertNil(try LZMAWriterConfiguration(options: options).assistedEncoder)
        options.memoryLimit = nil
        options.compressionThreads = 1
        XCTAssertNil(try LZMAWriterConfiguration(options: options).assistedEncoder)
        XCTAssertNil(try LZMAWriterConfiguration(options: WriterOptions(compressionThreads: 2)).assistedEncoder)
        XCTAssertFalse(LZMAWriterConfiguration.worthAssisting(nil, threads: 2))
        XCTAssertFalse(LZMAWriterConfiguration.worthAssisting(Data(repeating: 0x73, count: 1 << 20), threads: 2))
        let data = TestCorpus.random((128 << 10) + 1)
        XCTAssertFalse(LZMAWriterConfiguration.worthAssisting(data.dropFirst(2), threads: 2))
        XCTAssertTrue(LZMAWriterConfiguration.worthAssisting(data.dropFirst(), threads: 2))
        LZMAWriterConfiguration.$batchCount.withValue(8) {
            XCTAssertFalse(LZMAWriterConfiguration.worthAssisting(data, threads: 15))
            XCTAssertTrue(LZMAWriterConfiguration.worthAssisting(data, threads: 16))
        }
    }

    func testAssistantHoldsSecondSlotUntilWorkCompletes() throws {
        let start = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let second = DispatchSemaphore(value: 0)
        let pipeline = OrderedChunkPipeline<Int, Int, Void>(threads: 2) { value in
            second.signal()
            return value
        }
        defer { resume.signal(); pipeline.abandon() }
        var values: [Int] = []
        let emit: (Void, Int?) throws -> Void = { _, result in values.append(try XCTUnwrap(result)) }
        try pipeline.submit(11, tag: (), assistedEncoder: { value in
            start.signal()
            guard resume.wait(timeout: .now() + 5) == .success else { throw WriterError.invalidState }
            return value * 2
        }, emit: emit)
        XCTAssertEqual(start.wait(timeout: .now() + 5), .success)
        try pipeline.submit(13, tag: (), emit: emit)
        XCTAssertEqual(second.wait(timeout: .now() + 0.05), .timedOut)
        resume.signal()
        try pipeline.finish(emit: emit)
        XCTAssertEqual(values, [22, 13])
    }
}
