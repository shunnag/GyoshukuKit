import Foundation
import CommonCrypto
import CryptoKit
import XCTest
@_spi(ZipRawLayout) import KaitoKit
@_spi(Testing) @testable import GyoshukuKit

/// ZIP の暗号の部品（鍵導出・AES-CTR・ZipCrypto・暗号ヘッダー）を、製品の実装を使わない参照と、
/// 最適化前の出力の hash で固定する。
final class ZipCryptoPrimitivesTests: XCTestCase {
    private var originalTimeZone: String?

    override func setUp() {
        super.setUp()
        // ZIP の DOS timestamp はローカル時刻なので、固定 hash を生成した JST に揃える。
        originalTimeZone = getenv("TZ").map { String(cString: $0) }
        XCTAssertEqual(setenv("TZ", "Asia/Tokyo", 1), 0)
        NSTimeZone.resetSystemTimeZone()
    }

    override func tearDown() {
        if let originalTimeZone { XCTAssertEqual(setenv("TZ", originalTimeZone, 1), 0) }
        else { XCTAssertEqual(unsetenv("TZ"), 0) }
        NSTimeZone.resetSystemTimeZone()
        super.tearDown()
    }

    // MARK: 鍵導出

    func testDerivedKeyMaterialMatchesCommonCrypto() throws {
        // 63 / 64 / 65 byte は HMAC の block 長の境界で、65 byte 以上は先に SHA-1 で縮める。
        let passwords = ["", "a", EncryptionTestSupport.password, "古い-password", "caf\u{e9}", "cafe\u{301}",
                         String(repeating: "x", count: 63), String(repeating: "x", count: 64),
                         String(repeating: "x", count: 65), String(repeating: "長い password ", count: 100)]
        let salts = [Data(repeating: 0, count: 16), Data(0..<16), Data(repeating: 0xff, count: 16), TestCorpus.random(16)]
        for password in passwords.map({ Data($0.utf8) }) {
            for salt in salts {
                let context = "password=\(password.count) byte, salt=\(salt.map { $0 })"
                let expected = try referenceKeyMaterial(password: password, salt: salt)
                let keys = try ZipAESEncryptor.KeyInput(password: password, salt: salt).derive()
                XCTAssertEqual(keys.bytes, expected, context)
                XCTAssertEqual(keys.salt, salt, context)
                XCTAssertEqual(try keys.encryptor().prefix, salt + expected.suffix(2), context)
            }
        }
    }

    /// 呼出側は 16 byte の salt だけを渡す。導出の失敗は、読取側の KaitoError ではなく書込の error で返す。
    func testDerivationFailureIsWriterError() {
        for count in [0, 8, 15, 17] {
            XCTAssertThrowsError(try ZipAESEncryptor.KeyInput(password: Data("password".utf8), salt: Data(count: count)).derive()) {
                XCTAssertEqual($0 as? WriterError, .io(operation: "derive ZIP key", code: Int32(kCCParamError)), "salt=\(count) byte")
            }
        }
    }

    // MARK: ZipCrypto

    func testZipCryptoCiphertextMatchesReferenceForRandomLengthsAndKeyStates() throws {
        var random = TestCorpus.XorShift64(state: 0x6B8B_4567_327B_23C6)
        for round in 0..<60 {
            let password = String((0..<(1 + random.next() % 40)).map { _ in Character(UnicodeScalar(UInt8(33 + random.next() % 94))) })
            let size = round == 0 ? IOChunk.size + 1 : Int(random.next() % 5_000)
            // 開始 index が 0 でない slice と、呼出しをまたぐ鍵の状態も確かめる。
            let input = Data((0..<(size + 3)).map { _ in UInt8(truncatingIfNeeded: random.next() >> 32) }).dropFirst(3)
            let original = [UInt8](input)
            var encryptor = ZipCryptoEncryptor(password: password)
            var reference = ReferenceZipCrypto(password: Data(password.utf8))
            var offset = input.startIndex
            while offset < input.endIndex {
                let count = min(Int(random.next() % UInt64(size)), input.endIndex - offset)
                let chunk = input[offset..<(offset + count)]
                XCTAssertEqual(encryptor.encrypt(chunk), reference.encrypt(chunk), "round=\(round), offset=\(offset)")
                offset += count
            }
            XCTAssertEqual(encryptor.encrypt(Data()), Data())
            XCTAssertEqual(encryptor.encrypt(Data([0x5a])), reference.encrypt(Data([0x5a])), "round=\(round)")
            XCTAssertEqual([UInt8](input), original, "round=\(round): 入力を書き換えない")
        }
    }

    func testZipCryptoHeaderIsElevenRandomBytesAndCheckByte() throws {
        let log = DrawLog()
        try EncryptionPrimitives.$testingRandomBytes.withValue({ log.draw($0) }) {
            XCTAssertEqual(try ZipCryptoEncryptor.header(crc: 0xA1B2_C3D4), DrawLog.bytes(1, count: 11) + Data([0xA1]))
            XCTAssertEqual(try ZipCryptoEncryptor.header(crc: 0x00FF_FFFF), DrawLog.bytes(2, count: 11) + Data([0]))
        }
        XCTAssertEqual(log.draws.map(\.count), [11, 11])
        let first = try ZipCryptoEncryptor.header(crc: 0x5A00_0000), second = try ZipCryptoEncryptor.header(crc: 0x5A00_0000)
        XCTAssertEqual([first.count, second.count], [12, 12])
        XCTAssertEqual([first.last, second.last], [0x5A, 0x5A])
        XCTAssertNotEqual(first, second)
    }

    /// 乱数は 1 項目に 11 byte を 1 度だけ、圧縮の後・local header の前に取る。payload は参照の暗号文と一致する。
    func testZipCryptoHeaderIsDrawnOncePerEntryBetweenCompressionAndLocalHeader() throws {
        let root = try TestSupport.directory("zipcrypto-header-draws")
        let text = Data(String(repeating: "ZipCrypto header order\n", count: 3_000).utf8)
        let items: [(name: String, mode: UInt16, data: Data)] = [
            ("first.txt", 0o100644, text), ("dir/", FileMode.defaultDirectory, Data()),
            ("empty", 0o100644, Data()), ("link", FileMode.defaultSymlink, Data("first.txt".utf8)),
            ("one", 0o100644, Data([7])), ("last.txt", 0o100644, text)
        ]
        // deflate は項目ごとの spool、bzip2 の複数 worker は圧縮済みの項目窓を通る。
        for (label, method, threads) in [("stream", CompressionMethod.deflate, 1), ("window", .bzip2, 4)] {
            func archive(_ name: String, password: String?, log: DrawLog) throws -> URL {
                let url = root.appendingPathComponent("\(label)-\(name).zip")
                XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
                let writer = ZipWriter(output: try FileHandle(forWritingTo: url), url: url,
                    options: .init(compressionMethod: method, useCompressionHeuristic: false, password: password,
                                   zipEncryption: .zipCrypto, compressionThreads: threads),
                    deflateBlockSize: DeflateBlock.size, deflateEncoder: DeflateBlock.encode,
                    salt: { XCTFail("ZipCrypto must not draw an AES salt"); return Data(count: 16) })
                log.writer = writer
                defer { log.writer = nil }
                try EncryptionPrimitives.$testingRandomBytes.withValue({ log.draw($0) }) {
                    for item in items {
                        var offset = 0
                        try writer.add(name: item.name, mode: item.mode, size: UInt64(item.data.count), date: TestSupport.date,
                                       atime: nil, owners: nil) { count in
                            let end = min(item.data.count, offset + count)
                            defer { log.bytesRead += end - offset; offset = end }
                            return item.data.subdata(in: offset..<end)
                        }
                    }
                    try writer.finish(existingCount: 0, comment: Data(), progress: nil, copyCentral: { _ in })
                }
                return url
            }
            let plainLog = DrawLog(), log = DrawLog()
            let plain = try archive("plain", password: nil, log: plainLog)
            let encrypted = try archive("encrypted", password: EncryptionTestSupport.password, log: log)
            XCTAssertTrue(plainLog.draws.isEmpty)
            XCTAssertEqual(log.draws.map(\.count), [11, 11, 11, 11], label)

            let plainBytes = try Data(contentsOf: plain), bytes = try Data(contentsOf: encrypted)
            let plainReader = try ReencryptionSupport.reader(plain)
            let reader = try ReencryptionSupport.reader(encrypted, password: EncryptionTestSupport.password)
            var ordinal = 0, bytesRead = 0
            for (index, item) in items.enumerated() {
                bytesRead += item.data.count
                let before = try XCTUnwrap(plainReader.zipRawRecordLayout(at: index))
                let after = try XCTUnwrap(reader.zipRawRecordLayout(at: index))
                let payload = plainBytes.subdata(in: Int(before.payloadRange.lowerBound)..<Int(before.payloadRange.upperBound))
                let actual = bytes.subdata(in: Int(after.payloadRange.lowerBound)..<Int(after.payloadRange.upperBound))
                guard item.mode.isRegularFileMode else { XCTAssertEqual(actual, payload, item.name); continue }
                let draw = log.draws[ordinal]
                ordinal += 1
                // 取った時点で local header はまだ書かれていない。
                XCTAssertEqual(draw.position, after.recordRange.lowerBound, "\(label) \(item.name)")
                if label == "stream" { XCTAssertEqual(draw.bytesRead, bytesRead, "\(label) \(item.name)") }
                var reference = ReferenceZipCrypto(password: Data(EncryptionTestSupport.password.utf8))
                let header = DrawLog.bytes(ordinal, count: 11) + Data([UInt8(CRC32.checksum(item.data) >> 24)])
                XCTAssertEqual(actual, reference.encrypt(header + payload), "\(label) \(item.name)")
            }
            XCTAssertEqual(ordinal, log.draws.count)
        }
    }

    func testZipCryptoHeaderDrawFailureLeavesNoLocalHeader() throws {
        let url = try TestSupport.directory("zipcrypto-header-failure").appendingPathComponent("archive.zip")
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        let writer = ZipWriter(output: try FileHandle(forWritingTo: url), url: url,
            options: .init(password: EncryptionTestSupport.password, zipEncryption: .zipCrypto, compressionThreads: 1),
            deflateBlockSize: DeflateBlock.size, deflateEncoder: DeflateBlock.encode, salt: { Data(count: 16) })
        let failure = WriterError.io(operation: "random", code: -1)
        try EncryptionPrimitives.$testingRandomBytes.withValue({ _ in throw failure }) {
            XCTAssertThrowsError(try writer.add(name: "file", mode: 0o100644, size: 0, date: TestSupport.date,
                                                atime: nil, owners: nil) { _ in Data() }) {
                XCTAssertEqual($0 as? WriterError, failure)
            }
        }
        XCTAssertEqual(writer.position, 0)
        XCTAssertTrue(writer.entries.isEmpty)
    }

    func testReencryptionDrawsOneZipCryptoHeaderPerEntryAndRejectsWrongLength() throws {
        let root = try TestSupport.directory("zipcrypto-header-reencryption")
        let source = try ReencryptionSupport.fixture(root)
        let log = DrawLog()
        try EncryptionPrimitives.$testingRandomBytes.withValue({ log.draw($0) }) {
            try ReencryptionSupport.convert(source, to: root.appendingPathComponent("output.zip"), current: nil,
                                            password: ReencryptionSupport.new, encryption: .zipCrypto)
        }
        XCTAssertEqual(log.draws.map(\.count), Array(repeating: 11, count: ReencryptionSupport.items.count))
        for difference in [-1, 1] {
            try EncryptionPrimitives.$testingRandomBytes.withValue({ Data(repeating: 1, count: $0 + difference) }) {
                try ReencryptionSupport.assertFailure(source, password: ReencryptionSupport.new, current: nil, encryption: .zipCrypto, check: {
                    XCTAssertEqual($0 as? UpdaterError, .reencryptionFailed(index: 0, name: "size-0",
                        reason: "暗号ヘッダーの長さが一致しません"))
                })
            }
        }
    }

    // MARK: AES-CTR

    /// 境界の長さを、一度に・細かく分けて・短い呼出しの後に続けて暗号化し、参照の暗号文・認証 tag と比べる。
    func testInPlaceAESMatchesReferenceAndDataAPIAcrossCalls() throws {
        let salt = Data(0..<16), material = TestCorpus.random(66)
        let sizes = [0, 1, 15, 16, 17, IOChunk.size - 1, IOChunk.size, IOChunk.size + 1]
        // 最後の列は一つの instance で続けて呼び、作業領域の伸長・再利用と counter の継続を確かめる。
        for calls in sizes.map({ [$0] }) + [[5, 11, 16, 1, 40_000, 7]] + [sizes + sizes.reversed()] {
            let reference = ZipAESEncryptorTests.OriginalCTR(material: material)
            let copying = try ZipAESEncryptor(material: material, salt: salt)
            let inPlace = try ZipAESEncryptor(material: material, salt: salt)
            for (call, size) in calls.enumerated() {
                let context = "calls=\(calls), call=\(call)"
                let input = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 29 &+ call) })
                let expected = try reference.encrypt(input)
                XCTAssertEqual(try copying.encrypt(input), expected, context)
                // 前後 1 byte を番兵にし、整列していない開始位置でも範囲の外を書かないことを確かめる。
                var bytes = [0xEE] + [UInt8](input) + [0xEE]
                try bytes.withUnsafeMutableBytes { try inPlace.encrypt(inPlace: UnsafeMutableRawBufferPointer(rebasing: $0[1..<(size + 1)])) }
                XCTAssertEqual(Data(bytes[1..<(size + 1)]), expected, context)
                XCTAssertEqual([bytes[0], bytes[size + 1]], [0xEE, 0xEE], context)
            }
            let tag = reference.finish()
            XCTAssertEqual(try copying.finish(), tag, "calls=\(calls)")
            XCTAssertEqual(try inPlace.finish(), tag, "calls=\(calls)")
            var byte: UInt8 = 0
            try withUnsafeMutableBytes(of: &byte) { buffer in
                XCTAssertThrowsError(try inPlace.encrypt(inPlace: buffer)) { XCTAssertEqual($0 as? WriterError, .invalidState) }
            }
        }
    }

    // MARK: 書庫全体の byte

    /// 鍵導出・AES-CTR・ZipCrypto・暗号ヘッダーを変える前（2415abe、Swift 6.4）の出力で固定した SHA-256。
    func testEncryptedArchivesMatchOutputBeforeOptimization() throws {
        let root = try TestSupport.directory("zip-crypto-primitives-golden")
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = [
            "stored plain": "54cb5b079e933d3bed06ccd0df0d14bea18caed552370bafcb8717710a74302b",
            "stored aes": "896ad29f79ebf95adf6f27d7c4a58819c8f54c8b2b96f07a7e2227ad205cb556",
            "stored zipcrypto": "ac305d3bd5c95810d73df1b3cefc16f5fbaa8a44567f148146306a16adb1ffa1",
            "stored plain → aes": "d8c11f75635523235af5188fcbde2806fc635aabb8a4b19a2d9ff9de30932c93",
            "stored plain → zipcrypto": "3ca67b0a2cfb5def8eb1d6d33f0a6f967dde6fa3aacc0906f200f3d40b934474",
            "stored aes → plain": "54cb5b079e933d3bed06ccd0df0d14bea18caed552370bafcb8717710a74302b",
            "stored aes → aes": "d8c11f75635523235af5188fcbde2806fc635aabb8a4b19a2d9ff9de30932c93",
            "stored aes → zipcrypto": "3ca67b0a2cfb5def8eb1d6d33f0a6f967dde6fa3aacc0906f200f3d40b934474",
            "stored zipcrypto → plain": "54cb5b079e933d3bed06ccd0df0d14bea18caed552370bafcb8717710a74302b",
            "stored zipcrypto → aes": "d8c11f75635523235af5188fcbde2806fc635aabb8a4b19a2d9ff9de30932c93",
            "stored zipcrypto → zipcrypto": "3ca67b0a2cfb5def8eb1d6d33f0a6f967dde6fa3aacc0906f200f3d40b934474",
            "deflate plain": "a4660fbf8de3cbd3332b43c1024cb6d713fe3e044fffc6f6638dbf227c471196",
            "deflate aes": "be46eb5dd0a93c948a3bd83c5bdcc8adf78dc2abe8bfb554b4ad5dba3d5ee59d",
            "deflate zipcrypto": "081b6dcb15294593bda27b41dbf436572aead73df4eed72afb7f6a01e5f54bf0",
            "deflate plain → aes": "511c170b5d2303c56fd34575dee1a9a95f4d71b85f1e01e9a789b84fef5c014e",
            "deflate plain → zipcrypto": "dca00c7053052a4b76ebe16335c66f9e3a8be8c3640c869a94840ba8102d2085",
            "deflate aes → plain": "a4660fbf8de3cbd3332b43c1024cb6d713fe3e044fffc6f6638dbf227c471196",
            "deflate aes → aes": "511c170b5d2303c56fd34575dee1a9a95f4d71b85f1e01e9a789b84fef5c014e",
            "deflate aes → zipcrypto": "dca00c7053052a4b76ebe16335c66f9e3a8be8c3640c869a94840ba8102d2085",
            "deflate zipcrypto → plain": "eebc00476ad8987a97a01972f16859be52de1800ba10b843a8ef431225768da6",
            "deflate zipcrypto → aes": "133ed33bbaf8e2f42fe6488b00ab3a93e83db63071ec0e5db241d4f82610a0c9",
            "deflate zipcrypto → zipcrypto": "6935768b84fe14e4e8e82cedc78aae748d1f1cfa1cfe794d58afbb96d1429f1d",
            "zstd plain": "857edda076615cf9740318b1e199d82a20388c3ab32999484965f3a960fb6ef0",
            "zstd aes": "4d67eaf1957f60cac7b62529a73c3ac9d762d9f5f176b4733bf0bd2ef00dc272",
            "zstd zipcrypto": "cab6cd80d27cb94729f4f93fb67963361c24a63e855362f3571e3fe2d76cde60",
            "zstd plain → aes": "0498f9c01329535fafbc7954068901b73f71bd4d6b490ef766cfff96891ab5fd",
            "zstd plain → zipcrypto": "5f802a4fc1a3d7e96a4f01a08e6ce7f923a4002a666b20ebedc5c1ac9110df09",
            "zstd aes → plain": "857edda076615cf9740318b1e199d82a20388c3ab32999484965f3a960fb6ef0",
            "zstd aes → aes": "0498f9c01329535fafbc7954068901b73f71bd4d6b490ef766cfff96891ab5fd",
            "zstd aes → zipcrypto": "5f802a4fc1a3d7e96a4f01a08e6ce7f923a4002a666b20ebedc5c1ac9110df09",
            "zstd zipcrypto → plain": "857edda076615cf9740318b1e199d82a20388c3ab32999484965f3a960fb6ef0",
            "zstd zipcrypto → aes": "0498f9c01329535fafbc7954068901b73f71bd4d6b490ef766cfff96891ab5fd",
            "zstd zipcrypto → zipcrypto": "5f802a4fc1a3d7e96a4f01a08e6ce7f923a4002a666b20ebedc5c1ac9110df09",
            "xz plain": "bdee56d2162b691f41a5238022eb7984aa8b249311664a59aee8beb4ff481234",
            "xz aes": "9365dd52abdb6019d135e07778b0d41d0e3f81eaa362f0bb24701ccf0cf5a494",
            "xz zipcrypto": "d3d5cff91aa7917a330f1fbc72ba6d71bbb8e055b32dbb300b770758937afc19",
            "xz plain → aes": "ad27ebb56045d48539a16413efaedfa481f5da8bb9daa480a8262cabc8bd2fdd",
            "xz plain → zipcrypto": "5dcf398363ef251d233c27bd9b22b6f63044b733de4b03843b09f7eb66193250",
            "xz aes → plain": "db3aa59b7e7ed613a407daf44ca694921b732f013036a6ecf36836d5d373630a",
            "xz aes → aes": "ad27ebb56045d48539a16413efaedfa481f5da8bb9daa480a8262cabc8bd2fdd",
            "xz aes → zipcrypto": "382aa32a164d579065124a6755937b28c7666cadc51b47e87d77bbcf5377ef27",
            "xz zipcrypto → plain": "bdee56d2162b691f41a5238022eb7984aa8b249311664a59aee8beb4ff481234",
            "xz zipcrypto → aes": "ad27ebb56045d48539a16413efaedfa481f5da8bb9daa480a8262cabc8bd2fdd",
            "xz zipcrypto → zipcrypto": "5dcf398363ef251d233c27bd9b22b6f63044b733de4b03843b09f7eb66193250"
        ]
        let methods: [CompressionMethod] = [.stored, .deflate, .zstd, .xz]
        for method in methods {
            var sources: [(label: String, password: String?, encryption: ZipEncryption, url: URL)] = []
            for (label, password, encryption) in [("plain", nil, ZipEncryption.aes256),
                ("aes", Optional(ReencryptionSupport.old), .aes256), ("zipcrypto", Optional(ReencryptionSupport.old), .zipCrypto)] {
                var digests: [String] = []
                for threads in [4, 1] {
                    let url = root.appendingPathComponent("\(method)-\(label)-\(threads).zip")
                    let log = DrawLog()
                    try EncryptionPrimitives.$testingRandomBytes.withValue({ log.draw($0) }) {
                        let writer = try ArchiveWriter.create(url: url, format: .zip, options: .init(compressionMethod: method,
                            useCompressionHeuristic: false, password: password, zipEncryption: encryption, compressionThreads: threads),
                            zipSalt: { log.draw(16) }, lzmaChunkSize: nil)
                        for item in goldenItems(method) {
                            try writer.add(data: item.data, as: item.name, modificationDate: TestSupport.date)
                        }
                        try writer.finish()
                    }
                    digests.append(try digest(url))
                    if threads == 1 { sources.append((label, password, encryption, url)) }
                }
                XCTAssertEqual(digests[0], digests[1], "\(method) \(label): 並列数に依らない")
                XCTAssertEqual(digests[1], expected["\(method) \(label)"], "\(method) \(label)")
            }
            for source in sources {
                for (target, password, encryption) in [("plain", nil, ZipEncryption.aes256),
                    ("aes", Optional(ReencryptionSupport.new), .aes256), ("zipcrypto", Optional(ReencryptionSupport.new), .zipCrypto)]
                    where source.password != nil || password != nil {
                    let output = root.appendingPathComponent("\(method)-\(source.label)-to-\(target).zip")
                    let log = DrawLog()
                    try EncryptionPrimitives.$testingRandomBytes.withValue({ log.draw($0) }) {
                        try ReencryptionSupport.convert(source.url, to: output, current: source.password, password: password,
                                                        encryption: encryption)
                    }
                    let label = "\(method) \(source.label) → \(target)"
                    XCTAssertEqual(try digest(output), expected[label], label)
                }
            }
        }
    }

    // MARK: 補助

    private func goldenItems(_ method: CompressionMethod) -> [ExpectedEntry] {
        var items = [0, 1, 12, 19, 20, 4_096].map {
            ExpectedEntry(name: "size-\($0)", data: Data(repeating: 0x41, count: $0))
        }
        items.append(ExpectedEntry(name: "text", data: Data(String(repeating: "保存した圧縮データ\n", count: 4_000).utf8)))
        if method == .stored || method == .deflate {
            // 再暗号化が 1 MiB ごとに分けて書く経路と、AES の 256 KiB ごとの counter の継続。
            items.append(ExpectedEntry(name: "large", data: TestCorpus.random(ZipReencryption.chunk + 17)))
        }
        return items
    }

    private func digest(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    private func referenceKeyMaterial(password: Data, salt: Data) throws -> Data {
        // 空でも pointer を渡せるように 1 byte 足し、長さは元の値を渡す。
        let password = [UInt8](password) + [0], salt = [UInt8](salt) + [0]
        var result = [UInt8](repeating: 0, count: 66)
        let status = password.withUnsafeBytes { bytes in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), bytes.baseAddress?.assumingMemoryBound(to: CChar.self),
                                 password.count - 1, salt, salt.count - 1, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                                 1_000, &result, result.count)
        }
        XCTAssertEqual(status, Int32(kCCSuccess))
        return Data(result)
    }

    /// APPNOTE 6.1 の式を、CRC の表を使わず 1 bit・1 byte ずつ計算する参照。製品の実装に合わせて変更しない。
    private struct ReferenceZipCrypto {
        private var key0: UInt32 = 0x1234_5678
        private var key1: UInt32 = 0x2345_6789
        private var key2: UInt32 = 0x3456_7890

        init(password: Data) { for byte in password { update(byte) } }

        mutating func encrypt(_ input: Data) -> Data {
            var result = Data()
            for plain in input {
                let temporary = UInt16(truncatingIfNeeded: key2 | 2)
                result.append(plain ^ UInt8(truncatingIfNeeded: (temporary &* (temporary ^ 1)) >> 8))
                update(plain)
            }
            return result
        }

        private mutating func update(_ byte: UInt8) {
            key0 = Self.crc(key0, byte)
            key1 = (key1 &+ (key0 & 0xFF)) &* 134_775_813 &+ 1
            key2 = Self.crc(key2, UInt8(key1 >> 24))
        }

        private static func crc(_ crc: UInt32, _ byte: UInt8) -> UInt32 {
            var value = crc ^ UInt32(byte)
            for _ in 0..<8 { value = value & 1 == 0 ? value >> 1 : (value >> 1) ^ 0xEDB8_8320 }
            return value
        }
    }

    /// 乱数を取った回数・長さと、その時点の書込位置・読んだ入力を記録する。task-local の hook は呼出し thread でだけ動く。
    private final class DrawLog: @unchecked Sendable {
        var writer: ZipWriter?
        var bytesRead = 0
        private(set) var draws: [(count: Int, position: UInt64, bytesRead: Int)] = []

        func draw(_ count: Int) -> Data {
            draws.append((count, writer?.position ?? 0, bytesRead))
            return Self.bytes(draws.count, count: count)
        }

        static func bytes(_ ordinal: Int, count: Int) -> Data {
            Data((0..<count).map { UInt8(truncatingIfNeeded: ordinal * 19 + $0) })
        }
    }
}
