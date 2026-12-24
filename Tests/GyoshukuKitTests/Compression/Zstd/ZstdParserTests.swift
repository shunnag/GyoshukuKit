// Independent implementation from RFC 8878; no zstd source consulted.
import CryptoKit
import Foundation
import XCTest
@testable import GyoshukuKit

/// 最適パーサが1位置ごとに持つ一致長・literal 数・三つの repeat を、block と window の上限まで伸ばして固定する。
final class ZstdParserTests: XCTestCase {
    private static let block = ZstdFrameEncoder.blockSize
    /// 段階13〜19の window の大きさ。一致の距離と repeat の最大でもある。
    private static let window = 1 << 23
    private static let levels = 13...19

    private static func parser(_ level: Int) throws -> ZstdParser {
        let properties = try ZstdEncoderProperties.preset(level)
        XCTAssertEqual(properties.windowSize, window)
        return ZstdParser(properties: properties)
    }
    /// 入力は window をちょうど埋める履歴から始まる。その後ろの一つの block を読む。
    private static func parse(_ input: Data, with parser: ZstdParser, position: Int = window, repeats: ZstdRepeatOffsets) -> [[Int]] {
        input.withUnsafeBytes { raw in
            let bytes = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            return parser.parse(bytes + position, count: min(block, input.count - position), position: position, repeats: repeats)
                .map { [$0.literals, $0.length, $0.distance] }
        }
    }
    /// 先頭だけが乱数で、残りが 0 の履歴。
    private static func history(random count: Int) -> Data {
        var result = TestCorpus.random(count)
        result.append(Data(repeating: 0, count: window - count))
        return result
    }
    /// 同じ3 byte が二度現れない block。中に一致が無いので、literal が block の終わりまで続く。
    private static let distinct: Data = {
        var random = TestCorpus.XorShift64(state: 0x4C49_5445_5241_4C53)
        var seen = Set<Int>(), result = [UInt8]()
        while result.count < block {
            let byte = UInt8(truncatingIfNeeded: random.next() >> 24)
            if result.count >= 2 {
                let key = Int(result[result.count - 2]) << 16 | Int(result[result.count - 1]) << 8 | Int(byte)
                guard seen.insert(key).inserted else { continue }
            }
            result.append(byte)
        }
        return Data(result)
    }()
    /// window いっぱいからの4種の距離の写しを短い乱数で区切り、履歴の後ろに二つの block を作る。
    private static func copies(after history: Data) -> Data {
        var random = TestCorpus.XorShift64(state: 0x5749_4E44_4F57_3233)
        let lengths = [3, 4, 5, 8, 17, 31, 32, 33, 34, 35, 40, 66, 67, 130, 131, 258, 259, 700, 1030, 4100]
        let end = window + 2 * block
        var bytes = [UInt8](history)
        while bytes.count < end {
            // 四回に一回は literal を置かず、RFC の特別な repeat の規則も通す。
            for _ in 0..<(random.next() % 4 == 0 ? 0 : 1 + random.next() % 24) {
                bytes.append(UInt8(truncatingIfNeeded: random.next() >> 24))
            }
            let distance = window - Int(random.next() % 4), length = lengths[Int(random.next() % UInt64(lengths.count))]
            for _ in 0..<length { bytes.append(bytes[bytes.count - distance]) }
        }
        return Data(bytes.prefix(end))
    }

    func testLongestMatchAtTheWholeWindow() throws {
        var input = Self.history(random: Self.block)
        input.append(input.prefix(Self.block))
        let w = Self.window
        for level in Self.levels {
            // literal が無い時、直近の repeat と同じ距離は新しい距離として、二番目と三番目は repeat として値付けする。
            for repeats in [ZstdRepeatOffsets(a: w, b: w - 1, c: w - 2), ZstdRepeatOffsets(a: w - 2, b: w, c: w - 1),
                            ZstdRepeatOffsets(a: w - 1, b: w - 2, c: w)] {
                let sequences = Self.parse(input, with: try Self.parser(level), repeats: repeats)
                XCTAssertEqual(sequences, [[0, Self.block, w]], "level \(level), \(repeats)")
            }
        }
    }

    func testLongestLiteralRunKeepsTheLargestRepeats() throws {
        let history = Self.history(random: Self.block), w = Self.window
        var unmatched = history, matched = history
        unmatched.append(Self.distinct)
        // 最後の3 byte だけを、window いっぱいの距離から写す。
        matched.append(Self.distinct.prefix(Self.block - 3))
        matched.append(history.subdata(in: (Self.block - 3)..<Self.block))
        for level in Self.levels {
            for repeats in [ZstdRepeatOffsets(a: w, b: w - 1, c: w - 2), ZstdRepeatOffsets(a: w - 2, b: w, c: w - 1),
                            ZstdRepeatOffsets(a: w - 1, b: w - 2, c: w)] {
                XCTAssertEqual(Self.parse(unmatched, with: try Self.parser(level), repeats: repeats), [], "level \(level), \(repeats)")
                XCTAssertEqual(Self.parse(matched, with: try Self.parser(level), repeats: repeats), [[Self.block - 3, 3, w]],
                               "level \(level), \(repeats)")
            }
        }
    }

    /// 二つ目の block は、一つ目の統計で変わった価格を使う。
    func testCopiesAtTheLargestDistancesMatchPinnedSequences() throws {
        let sources = 2 * Self.block + 4
        let input = Self.copies(after: Self.history(random: sources)), w = Self.window
        for (level, pinned) in zip(Self.levels, Self.pinnedSequences) {
            let parser = try Self.parser(level)
            func blocks() -> [[Int]] {
                input.withUnsafeBytes { raw in
                    let bytes = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                    for i in 0..<sources { parser.finder.insert(bytes + i, position: i, available: 8) }
                }
                var repeats = ZstdRepeatOffsets(a: w, b: w - 1, c: w - 2), result: [[Int]] = []
                for position in [w, w + Self.block] {
                    let sequences = Self.parse(input, with: parser, position: position, repeats: repeats)
                    parser.updatePrices(sequences.map { ZstdSequence(literals: $0[0], length: $0[1], distance: $0[2]) }, repeats: repeats)
                    for sequence in sequences { _ = repeats.value(distance: sequence[2], literals: sequence[0]) }
                    result += sequences
                }
                return result
            }
            let sequences = blocks()
            XCTAssertEqual(Set(sequences.map { $0[2] }).intersection((w - 3)...w).count, 4, "level \(level)")
            var hash = SHA256()
            for value in sequences.joined() { withUnsafeBytes(of: UInt64(value).littleEndian) { hash.update(bufferPointer: $0) } }
            XCTAssertEqual(Self.hex(hash.finalize()), pinned, "level \(level), \(sequences.count) sequences")
            // 変わった価格を残した parser も、表を戻せば最初と同じ列を選ぶ。
            parser.resetPrices(); parser.finder.clear()
            XCTAssertEqual(blocks(), sequences, "level \(level)")
        }
    }

    func testFramesOverTheWholeWindowAndRepricedBlocksMatchPinnedOutput() throws {
        let directory = try TestSupport.directory("zstd-parser-frames"), tool = "/opt/homebrew/bin/zstd"
        // 履歴の乱数は短くする。3 byte の辞書に最初の位置が残り、window いっぱいの距離の一致も見付かる。
        let inputs = [("window", Self.copies(after: Self.history(random: 8 << 10))), ("text", LZMAEncoderCorpus.text(size: (256 << 10) + 17))]
        for (level, pinned) in zip(Self.levels, Self.pinnedFrames) {
            var hash = SHA256()
            for (name, input) in inputs {
                let frame = try ZstdFrameEncoder.encode(input, level: level)
                withUnsafeBytes(of: UInt64(frame.count).littleEndian) { hash.update(bufferPointer: $0) }
                hash.update(data: frame)
                guard level == 13 || level == 19 else { continue }
                let label = "\(name)-\(level)", url = directory.appendingPathComponent(label + ".zst")
                try frame.write(to: url)
                try StreamEncoderTestSupport.assertCLI(tool, arguments: ["-dc"], url: url, input: input, in: directory, label: label)
                try StreamEncoderTestSupport.assertKaito(url, equals: input)
            }
            XCTAssertEqual(Self.hex(hash.finalize()), pinned, "level \(level)")
        }
    }

    private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    /// node を縮める前（ccb98aa）の出力。sequence の三つの値を順に繋いだ SHA-256 と、frame の長さと byte 列を順に繋いだ SHA-256。
    private static let pinnedSequences = [
        "e6f2daea7e37c4618d6b4c7c7b15855edfbde010ed199c6e11dc057fad27f2c7",
        "e6f2daea7e37c4618d6b4c7c7b15855edfbde010ed199c6e11dc057fad27f2c7",
        "e6f2daea7e37c4618d6b4c7c7b15855edfbde010ed199c6e11dc057fad27f2c7",
        "3b46413558b2a4534c3bc328205552fc4f4011dd6f227bc89f6f783f2fd38086",
        "096762f3edde139464e2df7d76186075285d0c2de6d7b914e9917e959cfb6ff8",
        "096762f3edde139464e2df7d76186075285d0c2de6d7b914e9917e959cfb6ff8",
        "23d6b678b8634cb11b4def82864def67ec5ccdc998cbed726d47c7f8b78280b5",
    ]
    private static let pinnedFrames = [
        "6fe1bcc726c184468d15c53c89b2948ee781777f271b32fc0ae3ce704b2b4ad8",
        "de702d438ace7a479ad310198d919e725e31b39dd2e2e7317300ccf14c781808",
        "660cd31308aa1d1e849ab485a4f13139c53d62ecc018e925eeae7b051559a5af",
        "22d9a0c50eaa04da19384cadebca473096b64f8836e9d813d18d25f39e728fc7",
        "43c3a72c94229d528fb826eecf64df62e0dc99402d6b82efcc366f2201bb99da",
        "43c3a72c94229d528fb826eecf64df62e0dc99402d6b82efcc366f2201bb99da",
        "7d9c388c7925d2b2a6a185b2c2e9bcd2cb9a41413ea140115b04c94779bbbe56",
    ]
}
