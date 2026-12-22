import CryptoKit
import Foundation
import Synchronization
import XCTest
@testable import GyoshukuKit

@MainActor
final class LH5EncoderTests: XCTestCase {
    func testRunRegistrationWithFullHistoryAndRingWrapMatchesOriginalBitstream() throws {
        var input = Data()
        for index in 0..<80 {
            for count in [1, 2, 3, 9, 10, 11, 12, 255, 256, 257, 258] {
                input.append(Data(repeating: 0x41, count: count))
                input.append(contentsOf: [UInt8(index), UInt8(truncatingIfNeeded: count), 0x41])
            }
        }
        input.append(Data(repeating: 0x41, count: 513))
        let cases: [(LHACompressionMethod, Int, String)] = [
            (.lh5, 1, "fa5630e6f6776fb6360e67e3db7bea697fa9ff5380a31988f679f2eb13539d00"),
            (.lh5, 6, "403d639ef42fcfbbc21aaa960f40da9b28619a435202f0b3ea0a34d0f3d4dcbb"),
            (.lh5, 9, "565c87b5e7f14d514acd73d55340f68b14f316c994200c3abf96bca7a1b41f10"),
            (.lh6, 1, "09c586188249140487eb4cfce92b2b1842bc82d618fc3ffa9674046f62812d82"),
            (.lh6, 6, "1c0ce3c4d7f58e37d44ba72cf7041094bb37d249f80264b8ecdf4d868178e94a"),
            (.lh6, 9, "e9c42645d17749bd85e982c3c33891abe0e814a1d516bc78cd97178f7af75075"),
            (.lh7, 1, "49e57ef509ac65c057db288d542824cd469c9fb14fa937bbe377f7ab9b6e220a"),
            (.lh7, 6, "7dc6ad6c55f202c975def65029ed1fdaa54a4d232fb593744c8870b914b7f6d9"),
            (.lh7, 9, "86cd998d99896ddafd67430a40d35e15cb48313890f64f19e68771e2aaf3d6d8")
        ]
        for (method, level, expected) in cases {
            var bits = LH5Encoder.Bits()
            let configuration = LH5Encoder.Configuration(method: method, level: level)
            try LH5Encoder.write(input, startingAt: method.windowSize, configuration: configuration, to: &bits)
            let digest = SHA256.hash(data: bits.finish()).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(digest, expected, "\(method) level=\(level)")
        }
    }

    // 同じ thread で続けて圧縮しても、前の入力の一致表が次の出力へ影響しない。大きさ・方式・level・履歴を混ぜる。
    func testConsecutiveInputsOnOneThreadMatchFreshThreads() throws {
        let sources = Self.sources
        let configurations: [(LHACompressionMethod, Int)] = [
            (.lh5, 1), (.lh7, 6), (.lh6, 9), (.lh5, 9), (.lh5, 6), (.lh6, 1), (.lh7, 9), (.lh7, 1), (.lh6, 6)
        ]
        // 大きい入力の後と小さい入力の後の両方に、小さい入力を置く。
        let sizes = [70_000, 2048, 3, 16_384, 1, 17, 16_385, 8193, 2, 4096, 40_000, 2048]
        var digest = SHA256(), index = 0
        for (method, level) in configurations {
            for size in sizes {
                let source = sources[index % sources.count]
                let start = index * 4099 % (source.count - size + 1)
                let limit = min(size, method.windowSize)
                let offset = [0, limit, 1, limit / 2, max(0, limit - 1), 0, 0][index % 7]
                let input = EncoderInput(data: source.subdata(in: start..<(start + size)), offset: offset,
                                         configuration: .init(method: method, level: level))
                digest.update(data: try assertMatchesFreshThread(input, "\(index): \(method) level=\(level) size=\(size) offset=\(offset)"))
                index += 1
            }
        }
        // 比較する両側が同じように変わることを防ぐため、表を入力ごとに作っていた時の出力も固定する。
        XCTAssertEqual(digest.finalize().map { String(format: "%02x", $0) }.joined(),
                       "be53300e009e07edf79bbb35d3938bf705813aa98f6aace7993a3282d06ab92b")
    }

    // 取消しは一致表へ登録した途中で起きる。登録済みの位置が分からないまま、同じ thread の次の入力へ残さない。
    func testInputsAfterCancelledInputOnTheSameThreadMatchFreshThreads() async throws {
        let sources = Self.sources
        let large = LHATestSupport.random(4 << 20, alphabetMask: 63)
        for method in [LHACompressionMethod.lh5, .lh6, .lh7] {
            for (index, size) in [2048, 40_000].enumerated() {
                let configuration = LH5Encoder.Configuration(method: method, level: 9)
                let next = EncoderInput(data: sources[index].prefix(size), offset: 0, configuration: configuration)
                // 取消しの前にも同じ方式の表を使い、使い回す側にする。
                try assertMatchesFreshThread(next, "\(method) size=\(size): before")
                let started = DispatchSemaphore(value: 0)
                let task = Task { @MainActor in
                    started.signal()
                    return try LH5Encoder.encode(large, configuration: configuration)
                }
                Thread.detachNewThread {
                    started.wait()
                    Thread.sleep(forTimeInterval: 0.05)
                    task.cancel()
                }
                do {
                    _ = try await task.value
                    XCTFail("\(method): must stop in the middle of the input")
                } catch is CancellationError {}
                try assertMatchesFreshThread(next, "\(method) size=\(size): after")
                try assertMatchesFreshThread(next, "\(method) size=\(size): again")
            }
        }
    }

    func testBlocksAtEveryBitPositionMatchBitwiseSplice() throws {
        var random = TestCorpus.XorShift64(state: 0x4C48_3500_0000_0001)
        for method in [LHACompressionMethod.lh5, .lh6, .lh7] {
            let configuration = LH5Encoder.Configuration(method: method)
            var tails: Set<Int> = []
            // 4096 command ごとの取消し確認の前後も含める。
            for count in Array(1...40) + [600, 4095, 4096, 4097, 9000] {
                let commands = (0..<count).map { _ in
                    let value = Int(random.next() >> 40)
                    return value % 3 == 0
                        ? LH5Encoder.Command(symbol: 256 + value / 3 % 254, position: value / 762 % (method.windowSize >> (value % 14)))
                        : LH5Encoder.Command(symbol: value / 3 % 256, position: 0)
                }
                tails.insert(try assertBlock(commands, configuration: configuration, label: "\(method) count=\(count)"))
            }
            XCTAssertEqual(tails, Set(0..<8), "\(method)")
        }
    }

    // LH7 の一つの command が取りうる最大の 16 + 16 + 15 bit を、端数 bit の全ての幅から書く。
    func testWidestCommandsAtEveryBitPositionMatchBitwiseSplice() throws {
        func fibonacci(_ count: Int) -> [Int] {
            var values = [1, 1]
            while values.count < count { values.append(values[values.count - 1] + values[values.count - 2]) }
            return values
        }
        let symbols = fibonacci(21)
        let count = symbols.reduce(0, +)
        var positions = fibonacci(17)
        positions[16] += count - positions.reduce(0, +)
        for frequencies in [symbols, positions] { XCTAssertEqual(LH5Encoder.Huffman(frequencies).lengths.prefix(2), [16, 16]) }
        // どちらの列も少ない symbol から並べ、最長の符号を同じ command に揃える。位置 symbol 16 は 15 bit の値を伴う。
        let commandSymbols = symbols.enumerated().flatMap { repeatElement(509 - $0.offset, count: $0.element) }
        let positionSymbols = positions.enumerated().flatMap { repeatElement(16 - $0.offset, count: $0.element) }
        let commands = zip(commandSymbols, positionSymbols).enumerated().map { index, pair in
            let base = pair.1 == 0 ? 0 : 1 << (pair.1 - 1)
            let position = pair.1 == 0 ? 0 : base | ((index & 1 == 0 ? 0x7FFF : 0x5555) & (base - 1))
            return LH5Encoder.Command(symbol: pair.0, position: position)
        }
        XCTAssertEqual(commands[0].position, 65_535)
        try assertBlock(commands, configuration: .init(method: .lh7), label: "widest")
    }

    func testMaximumLengthAndFullWindowDistance() throws {
        let seed = LHATestSupport.random(8192)
        let data = seed + seed.prefix(256) + Data([seed[256] ^ 0xFF]) + Data(repeating: 0xAB, count: 20_000)
        let encoded = try LH5Encoder.encode(data)
        let stream = try LH5Stream(encoded, size: data.count)
        XCTAssertTrue(stream.matches.contains { $0.offset == 8192 && $0.length == 256 && $0.distance == 8192 })
        XCTAssertEqual(stream.matches.map(\.length).max(), 256)
        try verify("lha-maximum-match", data: data, encoded: encoded)
    }

    func testMultipleBlocksWithoutBitAlignmentOrDictionaryReset() throws {
        let data = LHATestSupport.random(400_000, alphabetMask: 31)
        let encoded = try LH5Encoder.encode(data)
        XCTAssertLessThan(encoded.count, data.count)
        let stream = try LH5Stream(encoded, size: data.count)
        XCTAssertGreaterThan(stream.blocks.count, 1)
        XCTAssertTrue(stream.blocks.dropLast().allSatisfy { $0.count == 32_768 })
        XCTAssertTrue(stream.blocks.dropFirst().contains { $0.bitOffset % 8 != 0 })
        for block in stream.blocks.dropFirst() {
            XCTAssertTrue(stream.matches.contains { $0.offset >= block.outputOffset && $0.offset - $0.distance < block.outputOffset })
        }
        try verify("lha-multiple-blocks", data: data, encoded: encoded)
    }

    func testRepeatedByteCreatesConstantTreesAfterBlockBoundary() throws {
        let data = Data(repeating: 0xF0, count: 1 + 256 * (32_768 + 400))
        let encoded = try LH5Encoder.encode(data)
        let stream = try LH5Stream(encoded, size: data.count)
        XCTAssertEqual(stream.blocks.count, 2)
        XCTAssertEqual(stream.blocks.last?.commandConstant, 509)
        XCTAssertTrue(stream.blocks.allSatisfy { $0.positionConstant == 0 })
        try verify("lha-constant-match", data: data, encoded: encoded)
    }

    func testConstantLiteralAndConstantCodeLengthTrees() throws {
        for (index, data) in [Data(repeating: 0xA5, count: 1000), Data((0..<4096).map { UInt8(truncatingIfNeeded: $0) })].enumerated() {
            var bits = LH5Encoder.Bits()
            try LH5Encoder.writeBlock(data.map { .init(symbol: Int($0), position: 0) }, to: &bits)
            let encoded = bits.finish()
            let stream = try LH5Stream(encoded, size: data.count)
            if index == 0 {
                XCTAssertEqual(stream.blocks.first?.commandConstant, 0xA5)
                XCTAssertEqual(encoded.count, 7)
            } else {
                XCTAssertEqual(stream.blocks.first?.lengthConstant, 10) // 全 256 literal の長さは 8。
            }
            try verify("lha-constant-tree-\(index)", data: data, encoded: encoded)
        }
    }

    func testLengthLimitedCanonicalHuffmanWithSkewedFrequencies() throws {
        var frequencies = [Int](repeating: 0, count: 510)
        frequencies[0] = 1
        frequencies[1] = 1
        for index in 2..<21 { frequencies[index] = frequencies[index - 1] + frequencies[index - 2] }
        let tree = LH5Encoder.Huffman(frequencies)
        XCTAssertEqual(tree.lengths.max(), 16)
        XCTAssertEqual(tree.lengths.filter { $0 > 0 }.reduce(0) { $0 + (1 << (16 - $1)) }, 1 << 16)
        XCTAssertTrue(tree.lengths.dropFirst(21).allSatisfy { $0 == 0 })
        // LZSS の頻度変化を避け、実際の制限付き木を三つの decoder に渡す。
        var data = Data()
        for symbol in 0..<21 { data.append(Data(repeating: UInt8(symbol), count: frequencies[symbol])) }
        var bits = LH5Encoder.Bits()
        try LH5Encoder.writeBlock(data.map { .init(symbol: Int($0), position: 0) }, to: &bits)
        let encoded = bits.finish()
        XCTAssertEqual(try LH5Stream(encoded, size: data.count).maximumLength, 16)
        try verify("lha-limited-huffman", data: data, encoded: encoded)
    }

    func testCommandLengthZeroRunBoundaries() throws {
        for run in [1, 2, 3, 18, 19, 20, 254] {
            let data = Data([0, UInt8(run + 1), 0, UInt8(run + 1)])
            var bits = LH5Encoder.Bits()
            try LH5Encoder.writeBlock(data.map { .init(symbol: Int($0), position: 0) }, to: &bits)
            let encoded = bits.finish()
            _ = try LH5Stream(encoded, size: data.count)
            try verify("lha-zero-run-\(run)", data: data, encoded: encoded)
        }
    }

    func testTenMiBCompressionTimeAndRoundTrip() throws {
        // 履歴と一致しにくい入力も探索させる。単色だけの計測では全履歴を走査する実装を見逃す。
        let data = LHATestSupport.random(10 * 1024 * 1024, alphabetMask: 63)
        let directory = try TestSupport.directory("lha-performance")
        let url = directory.appendingPathComponent("archive.lzh")
        let start = ContinuousClock.now
        let writer = try ArchiveWriter.create(url: url, format: .lha)
        try writer.add(data: data, as: "ten-mib.bin", modificationDate: TestSupport.date)
        try writer.finish()
        let elapsed = start.duration(to: .now)
        // 計測ではなく、一致探索が全履歴の走査へ退行したことを捕まえる緩い上限（debug build で 30 秒）。
        XCTAssertLessThan(elapsed, .seconds(30))
        TestSupport.report("LHA PERFORMANCE: 10 MiB in \(elapsed), debug build; bound 30 seconds")
        XCTAssertEqual(try LHABytes(Data(contentsOf: url)).members.first?.method, "-lh5-")
        try LHATestSupport.verify(url, expected: [.init(name: "ten-mib.bin", data: data)])
    }

    private struct EncoderInput: Sendable {
        let data: Data
        let offset: Int
        let configuration: LH5Encoder.Configuration

        func encode() throws -> Data {
            var bits = LH5Encoder.Bits()
            try LH5Encoder.write(data, startingAt: offset, configuration: configuration, to: &bits)
            return bits.finish()
        }
    }

    // 同じ語を違う位置に含む本文、衝突の多い少数の byte、長い run。前の入力の bucket を次の入力も使う。
    private static var sources: [Data] {
        var runs = Data()
        for index in 0..<400 { runs.append(Data(repeating: UInt8(index % 3), count: index) + Data([UInt8(index % 251)])) }
        return [LZMAEncoderCorpus.text(size: 100_000), LHATestSupport.random(100_000, alphabetMask: 7), runs]
    }

    @discardableResult
    private func assertMatchesFreshThread(_ input: EncoderInput, _ label: String) throws -> Data {
        XCTAssertTrue(Thread.isMainThread)
        let actual = try input.encode()
        let result = Mutex<Result<Data, any Error>?>(nil), finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let expected = Result { try input.encode() }
            result.withLock { $0 = expected }
            finished.signal()
        }
        finished.wait()
        let expected = try XCTUnwrap(result.withLock { $0 }).get()
        XCTAssertTrue(actual == expected, label)
        return actual
    }

    /// block だけの bit 列を 1 byte ずつ継いだ結果と、端数の後へ直接書いた結果を比べる。戻り値は block の端数の幅。
    @discardableResult
    private func assertBlock(_ commands: [LH5Encoder.Command], configuration: LH5Encoder.Configuration, label: String) throws -> Int {
        var block = LH5Encoder.Bits()
        try LH5Encoder.writeBlock(commands, configuration: configuration, to: &block)
        let remainder = block.remainder
        XCTAssertLessThan(remainder.count, 8, label)
        XCTAssertLessThan(remainder.value, 1 << remainder.count, label)
        let bytes = block.takeCompleteBytes()
        XCTAssertEqual(block.remainder.count, remainder.count, label)
        XCTAssertEqual(block.remainder.value, remainder.value, label)
        XCTAssertTrue(block.takeCompleteBytes().isEmpty, label)
        let tail = block.finish()
        XCTAssertEqual(tail, remainder.count == 0 ? Data() : Data([UInt8(remainder.value << (8 - remainder.count))]), label)

        let size = commands.reduce(0) { $0 + ($1.symbol < 256 ? 1 : $1.symbol - 253) }
        let stream = try LH5Stream(bytes + tail, size: size, dictionaryBits: configuration.method.dictionaryBits)
        XCTAssertEqual(stream.blocks.map(\.count), [commands.count], label)
        let matches = commands.filter { $0.symbol >= 256 }
        XCTAssertEqual(stream.matches.map(\.length), matches.map { $0.symbol - 253 }, label)
        XCTAssertEqual(stream.matches.map(\.distance), matches.map { $0.position + 1 }, label)

        for start in 0..<8 {
            var actual = LH5Encoder.Bits(), expected = ReferenceLH5Bits()
            let prefix = 0x55 & ((1 << start) - 1)
            actual.write(prefix, count: start); expected.write(prefix, count: start)
            // 取り出さずに続ける block、取り出した後の block、block の後の append と write を続けて確かめる。
            for index in 0..<3 {
                try LH5Encoder.writeBlock(commands, configuration: configuration, to: &actual)
                expected.append(bytes, remainder: .init(value: remainder.value, count: remainder.count))
                XCTAssertEqual(actual.remainder.count, expected.remainder.count, "\(label) start=\(start)")
                XCTAssertEqual(actual.remainder.value, expected.remainder.value, "\(label) start=\(start)")
                if index == 1 { XCTAssertTrue(actual.takeCompleteBytes() == expected.takeCompleteBytes(), "\(label) start=\(start)") }
            }
            actual.append(bytes, remainder: remainder)
            expected.append(bytes, remainder: .init(value: remainder.value, count: remainder.count))
            actual.write(5, count: 3); expected.write(5, count: 3)
            XCTAssertTrue(actual.finish() == expected.finish(), "\(label) start=\(start)")
        }
        return remainder.count
    }

    private func verify(_ label: String, data: Data, encoded: Data) throws {
        let directory = try TestSupport.directory(label)
        let url = directory.appendingPathComponent("archive.lzh")
        let entry = try LHARecords.Entry(name: "encoded.bin", mode: 0o100644, size: UInt64(data.count), date: TestSupport.date)
        let header = try entry.header(method: "-lh5-", packedSize: UInt32(encoded.count), crc: LHATestSupport.crc(data))
        try (header + encoded + Data([0])).write(to: url)
        try LHATestSupport.verify(url, expected: [.init(name: "encoded.bin", data: data)])
    }
}

// テスト入力が本当に block 境界・最大距離・固定木を通ったことを、wire の bit 列から検査する。
// compressor の token や table は再利用せず、1 bit ずつ canonical code を探す。
struct LH5Stream {
    struct Block {
        let count: Int
        let bitOffset: Int
        let outputOffset: Int
        let commandConstant: Int?
        let positionConstant: Int?
        let lengthConstant: Int?
    }
    struct Match {
        let offset: Int
        let length: Int
        let distance: Int
    }
    var blocks: [Block] = []
    var matches: [Match] = []
    var maximumLength = 0

    init(_ data: Data, size: Int, dictionaryBits: Int = 13) throws {
        var bits = Cursor(bytes: Array(data))
        var produced = 0
        while produced < size {
            let start = bits.offset
            let count = try bits.read(16)
            guard count > 0 else { throw CocoaError(.fileReadCorruptFile) }
            let lengths = try bits.pt(symbols: 19, width: 5, special: true)
            let encodedCount = try bits.read(9)
            let commands: Tree
            if encodedCount == 0 {
                commands = Tree(constant: try bits.read(9))
            } else {
                var values: [Int] = []
                while values.count < encodedCount {
                    let symbol = try bits.symbol(lengths)
                    if symbol > 2 {
                        values.append(symbol - 2)
                    } else {
                        let run = symbol == 0 ? 1 : try bits.read(symbol == 1 ? 4 : 9) + (symbol == 1 ? 3 : 20)
                        values.append(contentsOf: repeatElement(0, count: run))
                    }
                }
                XCTAssertEqual(values.count, encodedCount)
                commands = try Tree(lengths: values)
            }
            let positions = try bits.pt(symbols: dictionaryBits + 1, width: dictionaryBits == 13 ? 4 : 5, special: false)
            maximumLength = max(maximumLength, lengths.maximum, commands.maximum, positions.maximum)
            blocks.append(Block(count: count, bitOffset: start, outputOffset: produced,
                                commandConstant: commands.constant, positionConstant: positions.constant,
                                lengthConstant: lengths.constant))
            for _ in 0..<count {
                let symbol = try bits.symbol(commands)
                if symbol < 256 {
                    produced += 1
                } else {
                    let length = symbol - 253
                    let position = try bits.symbol(positions)
                    let distance = position == 0 ? 1 : (1 << (position - 1)) + (try bits.read(position - 1)) + 1
                    XCTAssertTrue((3...256).contains(length))
                    XCTAssertTrue((1...(1 << dictionaryBits)).contains(distance))
                    matches.append(Match(offset: produced, length: length, distance: distance))
                    produced += length
                }
            }
        }
        XCTAssertEqual(produced, size)
        XCTAssertLessThan(data.count * 8 - bits.offset, 8)
        XCTAssertEqual(try bits.read(data.count * 8 - bits.offset), 0)
    }

    private struct Tree {
        var constant: Int?
        var symbols: [Int: Int] = [:]
        var maximum = 0

        init(constant: Int) { self.constant = constant }

        init(lengths: [Int]) throws {
            let sorted = lengths.indices.filter { lengths[$0] > 0 }.sorted {
                lengths[$0] == lengths[$1] ? $0 < $1 : lengths[$0] < lengths[$1]
            }
            var previous = 0
            var code = 0
            for symbol in sorted {
                let length = lengths[symbol]
                guard length <= 16 else { throw CocoaError(.fileReadCorruptFile) }
                code <<= length - previous
                symbols[(1 << length) | code] = symbol
                code += 1
                previous = length
            }
            maximum = previous
            XCTAssertEqual(code, 1 << previous)
        }
    }

    private struct Cursor {
        let bytes: [UInt8]
        var offset = 0

        mutating func read(_ count: Int) throws -> Int {
            guard count >= 0, count <= 16, offset + count <= bytes.count * 8 else { throw CocoaError(.fileReadCorruptFile) }
            var value = 0
            for _ in 0..<count {
                value = value * 2 + Int((bytes[offset / 8] >> (7 - offset % 8)) & 1)
                offset += 1
            }
            return value
        }

        mutating func symbol(_ tree: Tree) throws -> Int {
            if let symbol = tree.constant { return symbol }
            var key = 1
            for _ in 1...16 {
                key = key * 2 + (try read(1))
                if let symbol = tree.symbols[key] { return symbol }
            }
            throw CocoaError(.fileReadCorruptFile)
        }

        mutating func pt(symbols: Int, width: Int, special: Bool) throws -> Tree {
            let count = try read(width)
            if count == 0 { return Tree(constant: try read(width)) }
            guard count <= symbols else { throw CocoaError(.fileReadCorruptFile) }
            var values: [Int] = []
            while values.count < count {
                var length = try read(3)
                if length == 7 { while try read(1) == 1 { length += 1 } }
                values.append(length)
                if special, values.count == 3 {
                    values.append(contentsOf: repeatElement(0, count: try read(2)))
                }
            }
            XCTAssertEqual(values.count, count)
            return try Tree(lengths: values)
        }
    }
}
