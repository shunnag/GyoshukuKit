import Compression
import Foundation
import XCTest
@testable import GyoshukuKit

final class StreamEncoderProtocolTests: XCTestCase {
    private typealias Write = (Data, Bool, (Data) throws -> Void) throws -> Void

    private static let appleEncoders: [(name: String, algorithm: compression_algorithm, make: @Sendable () throws -> Write)] = [
        ("brotli", COMPRESSION_BROTLI, { let encoder = try AppleCompressionStreamEncoder(algorithm: .brotli); return { try encoder.write($0, finish: $1, emit: $2) } }),
        ("lzfse", COMPRESSION_LZFSE, { let encoder = try AppleCompressionStreamEncoder(algorithm: .lzfse); return { try encoder.write($0, finish: $1, emit: $2) } })
    ]

    private static let inputs: [(name: String, data: Data)] = [
        ("empty", Data()), ("one", Data([0xA7])), ("short", Data("逐次 stream の入力。".utf8)),
        ("zeros", Data(repeating: 0, count: 65_536)), ("source", EncoderTestCorpus.shortSource),
        ("random", TestCorpus.random(2 * IOChunk.size + 17)),
        ("mixed", TestCorpus.random(IOChunk.size) + EncoderTestCorpus.shortSource + Data(repeating: 0x61, count: 3 * IOChunk.size + 1))
    ]

    /// 終端と同時の入力、終端だけの呼出し、空 write と非ゼロ startIndex の slice を挟む分割。
    private static func plans(_ input: Data) -> [[(data: Data, finish: Bool)]] {
        var pieces: [(data: Data, finish: Bool)] = [(Data(), false)]
        for start in stride(from: 0, to: input.count, by: 65_537) {
            pieces.append((input[start..<min(start + 65_537, input.count)], false))
            pieces.append((Data(), false))
        }
        return [[(input, true)], [(input, false), (Data(), true)], pieces + [(Data(), true)]]
    }

    func testAppleEncodersEmitTheSameChunksAsDirectStreamCalls() throws {
        for (name, algorithm, make) in Self.appleEncoders {
            for (label, input) in Self.inputs {
                for (index, plan) in Self.plans(input).enumerated() {
                    let write = try make(), reference = ReferenceAppleStreamEncoder(algorithm)
                    var total = 0
                    for (step, call) in plan.enumerated() {
                        var chunks: [Data] = []
                        try write(call.data, call.finish) { chunks.append($0) }
                        XCTAssertEqual(chunks, reference.write(call.data, finish: call.finish), "\(name) \(label) plan \(index) call \(step)")
                        total += chunks.reduce(0) { $0 + $1.count }
                    }
                    // 空入力でも終端を必ず出力する。
                    XCTAssertGreaterThan(total, 0, "\(name) \(label) plan \(index)")
                }
            }
        }
    }

    func testAppleEncodersAreTerminalAfterFinishFailureAndCancellation() async throws {
        for (name, _, make) in Self.appleEncoders {
            let finished = try make()
            try finished(Data(), true) { _ in }
            for finish in [false, true] {
                XCTAssertThrowsError(try finished(Data(), finish) { _ in XCTFail(name) }) {
                    XCTAssertEqual($0 as? WriterError, .invalidState, name)
                }
            }
            let failed = try make()
            XCTAssertThrowsError(try failed(Data([1]), true) { _ in throw CocoaError(.fileWriteUnknown) }) {
                XCTAssertEqual(($0 as? CocoaError)?.code, .fileWriteUnknown, name)
            }
            XCTAssertThrowsError(try failed(Data(), true) { _ in XCTFail(name) }) {
                XCTAssertEqual($0 as? WriterError, .invalidState, name)
            }
            try await Task.detached {
                let cancelled = try make()
                withUnsafeCurrentTask { $0?.cancel() }
                // 空の write でも取消しを先に返す。
                XCTAssertThrowsError(try cancelled(Data(), false) { _ in XCTFail(name) }) {
                    XCTAssertTrue($0 is CancellationError, "\(name): \($0)")
                }
                XCTAssertThrowsError(try cancelled(Data(), true) { _ in XCTFail(name) }) {
                    XCTAssertEqual($0 as? WriterError, .invalidState, name)
                }
            }.value
        }
    }

    func testSequentialCompressorKeepsEachEncoderStreamAndStates() throws {
        let kinds: [(ArchiveFormat, compression_algorithm?)] = [(.tarBrotli, COMPRESSION_BROTLI), (.tarLZFSE, COMPRESSION_LZFSE), (.tarCompress, nil)]
        for (format, algorithm) in kinds {
            for (label, input) in Self.inputs {
                let compressor = try StreamCompressor.make(format: format, options: .init())
                var output = Data()
                for start in stride(from: 0, to: input.count, by: IOChunk.size) {
                    try compressor.write(input[start..<min(start + IOChunk.size, input.count)], finish: false) { output.append($0) }
                    // 逐次 codec は未圧縮の入力を溜めず、追加の区切りでも何も出力しない。
                    XCTAssertEqual(compressor.pendingInputBytes, 0)
                    try compressor.finishAdditions(didEmit: { _ in XCTFail("\(format)") }) { _ in XCTFail("\(format)") }
                }
                try compressor.write(Data(), finish: true) { output.append($0) }
                var expected = Data()
                if let algorithm {
                    let reference = ReferenceAppleStreamEncoder(algorithm)
                    for start in stride(from: 0, to: input.count, by: IOChunk.size) {
                        for chunk in reference.write(input[start..<min(start + IOChunk.size, input.count)], finish: false) { expected.append(chunk) }
                    }
                    for chunk in reference.write(Data(), finish: true) { expected.append(chunk) }
                } else {
                    try LZWStreamEncoder(maxbits: 16).write(input, finish: true) { expected.append($0) }
                }
                XCTAssertEqual(output, expected, "\(format) \(label)")
                XCTAssertThrowsError(try compressor.write(Data(), finish: true) { _ in XCTFail("\(format)") }) {
                    XCTAssertEqual($0 as? WriterError, .invalidState, "\(format)")
                }
            }
            let failed = try StreamCompressor.make(format: format, options: .init())
            XCTAssertThrowsError(try failed.write(Data([1]), finish: true) { _ in throw CocoaError(.fileWriteUnknown) }) {
                XCTAssertEqual(($0 as? CocoaError)?.code, .fileWriteUnknown, "\(format)")
            }
            let abandoned = try StreamCompressor.make(format: format, options: .init())
            abandoned.abandon()
            for compressor in [failed, abandoned] {
                XCTAssertThrowsError(try compressor.write(Data([1]), finish: false) { _ in XCTFail("\(format)") }) {
                    XCTAssertEqual($0 as? WriterError, .invalidState, "\(format)")
                }
            }
        }
    }

    // 一回の大きい write の途中で取り消しても、後続の block を圧縮・出力せずに終わる。
    func testParallelLZFSEWriteStopsAtTheNextBlockAfterCancellation() async throws {
        for threads in [1, 3] {
            try await Task.detached {
                let input = Data(repeating: 17, count: 8 * ParallelLZFSECompressor.blockSize + 1)
                let encoder = try ParallelLZFSECompressor(threads: threads)
                var emitted = 0
                XCTAssertThrowsError(try encoder.write(input, finish: false) { _ in
                    emitted += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                }) { XCTAssertTrue($0 is CancellationError, "\($0)") }
                XCTAssertEqual(emitted, 1, "threads \(threads)")
                XCTAssertEqual(encoder.pendingInputBytes, 0)
                XCTAssertThrowsError(try encoder.write(Data(), finish: true) { _ in XCTFail("取消し後の出力") }) {
                    XCTAssertEqual($0 as? WriterError, .invalidState)
                }
                let late = try ParallelLZFSECompressor(threads: threads)
                XCTAssertThrowsError(try late.write(input, finish: true) { _ in XCTFail("取消し後の出力") }) {
                    XCTAssertTrue($0 is CancellationError, "\($0)")
                }
                XCTAssertEqual(late.pendingInputBytes, 0)
            }.value
        }
    }
}
