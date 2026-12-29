import Foundation
import XCTest

/// 共有の生成器への置換えが、写しと同じ byte 列・同じ値の列を出すことを SHA-256 で比べる移行用の試験。
/// 左辺は置き換える前の式の写し。全ての呼出し側を置き換えたら除く。
final class SharedGeneratorMigrationTests: XCTestCase {
    private func assertSame(_ old: Data, _ new: Data, _ label: String, line: UInt = #line) {
        XCTAssertEqual(old.count, new.count, label, line: line)
        XCTAssertEqual(old.sha256Hex, new.sha256Hex, label, line: line)
        TestSupport.report("GENERATOR-MIGRATION\t\(label)\t\(old.count)\t\(old.sha256Hex)\t\(new.sha256Hex)")
    }

    private func bytes(_ values: [Int]) -> Data {
        values.withUnsafeBytes { Data($0) }
    }

    func testRepeatedPatterns() {
        let seven = Data((0..<1024).map { UInt8(truncatingIfNeeded: ($0 * 31) ^ ($0 >> 3)) })
        let mixed = TestCorpus.random(8192) + Data(repeating: 0x61, count: 8192)
        let starvation = TestCorpus.random(16 << 10) + Data(repeating: 65, count: 48 << 10)
        let deflate = TestCorpus.random(16 * 1024) + Data(String(repeating: "parallel deflate and bzip2\n", count: 700).utf8)
        let line = Data("LHA static Huffman text 日本語\n".utf8)
        var patterns = [("7z", seven), ("batch", mixed), ("starvation", starvation), ("deflate", deflate), ("lha", line),
                        ("tar", TestCorpus.random(8192)), ("tar-member", TestCorpus.random(4096))]
        for index in 0..<7 {
            patterns.append(("large-\(index)", Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 * 13 + index) })))
        }
        for (name, pattern) in patterns {
            for size in [0, 1, 13, pattern.count - 1, pattern.count, pattern.count + 1, 32 << 10, (512 << 10) + 7, 7 * 1024 * 1024 / 2,
                         (4 << 20) + 137] {
                // 残りの大きさで切りながら足す写し。
                var trimmed = Data()
                while trimmed.count < size { trimmed.append(pattern.prefix(min(pattern.count, size - trimmed.count))) }
                assertSame(trimmed, TestCorpus.repeating(pattern: pattern, size: size), "repeat-\(name)-\(size)")
                // 丸ごと足して最後に切る写し。
                var whole = Data()
                while whole.count < size { whole.append(pattern) }
                assertSame(Data(whole.prefix(size)), TestCorpus.repeating(pattern: pattern, size: size), "whole-\(name)-\(size)")
            }
        }
    }

    func testXorShiftBytesAndZstdCorpus() {
        // FilterSpeedDifferentialTests の seed と、GzipWriterTests の本文。
        for (seed, count) in [(0xDE17_A, 2053), (0x86BC_0123, 100), (0xA64B_C, 100), (0xC16_1234, 16_400),
                              (0xB175_5678, 100), (0x12_16_2A, 524_291), (0x12345678, 800_003)] as [(UInt64, Int)] {
            var state = seed
            func next() -> UInt64 { state ^= state << 13; state ^= state >> 7; state ^= state << 17; return state }
            let old = Data((0..<count).map { _ in UInt8(truncatingIfNeeded: next()) })
            var random = TestCorpus.XorShift64(state: seed)
            assertSame(old, random.data(count), "xorshift-\(seed)")
            // byte 列の後に続けて引く値も同じ。
            XCTAssertEqual(next(), random.next())
        }
        let text = LZMAEncoderCorpus.text(size: 4 << 20), binary = TestCorpus.random(300_001)
        assertSame(Self.zstdMixed(text: text, binary: binary), ZstdEncoderCorpus.mixed(text: text, binary: binary), "zstd-mixed")
    }

    func testLinearCongruentialValues() {
        func step(_ state: inout UInt64) -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
        let limits = [191, 255, 3000, 291, 12, 5, 2000, 30, 3, 1600, 256, 80, 64, 4, 1]
        // 7z と LHA は 64 bit のまま、tar は Int にしてから割る。
        for (name, seed) in [("7z", 0x5A24BEEF), ("lha", 0x20260926), ("tar", 0x70a8e122)] as [(String, UInt64)] {
            var state = seed, random = TestCorpus.LCG(state: seed)
            var old: [Int] = [], new: [Int] = []
            for index in 0..<200_000 {
                let limit = limits[index % limits.count]
                old.append(name == "tar" ? Int(step(&state) >> 32) % limit : Int((step(&state) >> 32) % UInt64(limit)))
                new.append(random.next(below: limit))
            }
            assertSame(bytes(old), bytes(new), "lcg-\(name)")
        }
        // ZipRecordLengthTests は上位 31 bit を使う。
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15, random = TestCorpus.LCG(state: 0x9E37_79B9_7F4A_7C15)
        assertSame(bytes((0..<200_000).map { Int(step(&state) >> 33) % (1 + $0 % 40) }),
                   bytes((0..<200_000).map { Int(random.next() >> 33) % (1 + $0 % 40) }), "lcg-zip")
        // CompressedTarRepeatEditTests は一 step から二つの値を取る。
        state = 17; random = TestCorpus.LCG(state: 17)
        assertSame(bytes((0..<50).flatMap { _ in let seed = step(&state); return [Int((seed >> 16) % 97), Int((seed >> 32) % 4)] }),
                   bytes((0..<50).flatMap { _ in let seed = random.next(); return [Int((seed >> 16) % 97), Int((seed >> 32) % 4)] }), "lcg-repeat")
        for mebibytes in [1, 2] {
            assertSame(Self.pseudoSource(mebibytes: mebibytes), TestCorpus.pseudoSource(mebibytes: mebibytes), "source-\(mebibytes)")
        }
    }

    private static func pseudoSource(mebibytes: Int) -> Data {
        var state: UInt64 = 0x4D59_5DF4_D0F3_3173
        func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state
        }
        let halfSize = 512 * 1024
        var result = Data()
        for _ in 0..<mebibytes {
            var block = Data()
            while block.count < halfSize {
                let line = Data("let item_\(String(next(), radix: 16)) = lookup(0x\(String(next(), radix: 16)));\n".utf8)
                block.append(line.prefix(halfSize - block.count))
            }
            result.append(block)
            result.append(block)
        }
        return result
    }

    private static func zstdMixed(text: Data, binary: Data) -> Data {
        let payloadSize = (256 << 10) - 512
        var result = Data(); result.reserveCapacity(16 << 20)
        var state: UInt64 = 0x726F_756E_6433_0001
        for section in 0..<64 {
            let kind = section % 4
            var header = Data(repeating: 0, count: 512)
            func field(_ value: String, at offset: Int) {
                header.replaceSubrange(offset..<(offset + value.utf8.count), with: value.utf8)
            }
            field("section-\(section)." + (kind == 1 ? "txt" : kind == 2 ? "bin" : "jpg-like"), at: 0)
            field("0000644", at: 100); field("0000000", at: 108); field("0000000", at: 116)
            field(String(format: "%011o", payloadSize), at: 124); field("00000000000", at: 136)
            field("        ", at: 148); field("0", at: 156); field("ustar", at: 257); field("00", at: 263)
            field(String(format: "%06o", header.reduce(0) { $0 + Int($1) }) + "\0 ", at: 148)
            result.append(header)
            if kind == 1 || kind == 2 {
                let source = kind == 1 ? text : binary
                var offset = ((section / 4) * payloadSize) % source.count, remaining = payloadSize
                while remaining > 0 {
                    let n = min(remaining, source.count - offset)
                    result.append(source.subdata(in: offset..<(offset + n)))
                    remaining -= n; offset = 0
                }
            } else {
                for _ in 0..<payloadSize {
                    state ^= state << 13; state ^= state >> 7; state ^= state << 17
                    result.append(UInt8(truncatingIfNeeded: state))
                }
            }
        }
        return result
    }
}
