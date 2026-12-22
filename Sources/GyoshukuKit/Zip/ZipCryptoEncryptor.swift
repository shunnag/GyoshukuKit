import Foundation
private import Darwin

// PKWARE traditional encryption。鍵の更新には暗号化前の byte と未補数の CRC を使う。
struct ZipCryptoEncryptor {
    private var key0: UInt32 = 0x1234_5678
    private var key1: UInt32 = 0x2345_6789
    private var key2: UInt32 = 0x3456_7890
    private static let table: [UInt32] = (0..<256).map { value in
        var crc = UInt32(value)
        for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xEDB8_8320) }
        return crc
    }

    init(password: String) {
        Self.table.withUnsafeBufferPointer { table in
            for byte in password.utf8 { Self.update(&key0, &key1, &key2, byte, table) }
        }
    }

    /// 暗号化する前の 12 byte の暗号ヘッダー。乱数 11 byte に、復号側が password の照合に使う CRC の最上位 byte を続ける。
    /// 乱数は呼出しごとに 1 度だけ取る。CRC の確定後、local header を書く前に呼ぶ。
    static func header(crc: UInt32) throws -> Data {
        var header = try EncryptionPrimitives.testingRandomBytes?(11) ?? EncryptionPrimitives.random(count: 11)
        header.append(UInt8(truncatingIfNeeded: crc >> 24))
        return header
    }

    mutating func encrypt(_ input: Data) -> Data {
        var result = input
        result.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            Self.table.withUnsafeBufferPointer { table in
                // 鍵は register に置き、表の参照も 1 度だけ借りて、最後に書き戻す。
                var key0 = self.key0, key1 = self.key1, key2 = self.key2
                for index in 0..<bytes.count {
                    let plain = bytes[index]
                    let temporary = key2 | 2
                    bytes[index] = plain ^ UInt8(truncatingIfNeeded: (temporary &* (temporary ^ 1)) >> 8)
                    Self.update(&key0, &key1, &key2, plain, table)
                }
                (self.key0, self.key1, self.key2) = (key0, key1, key2)
            }
        }
        return result
    }

    @inline(__always)
    private static func update(_ key0: inout UInt32, _ key1: inout UInt32, _ key2: inout UInt32, _ byte: UInt8,
                               _ table: UnsafeBufferPointer<UInt32>) {
        key0 = (key0 >> 8) ^ table[Int(UInt8(truncatingIfNeeded: key0) ^ byte)]
        key1 = (key1 &+ (key0 & 0xFF)) &* 134_775_813 &+ 1
        key2 = (key2 >> 8) ^ table[Int(UInt8(truncatingIfNeeded: key2) ^ UInt8(truncatingIfNeeded: key1 >> 24))]
    }
}

// CRC が確定するまで圧縮結果だけを同じ volume の匿名ファイルへ置く。
// mode 0600 で排他的に作成し、内容を書く前に unlink。異常終了でも名前付き payload を残さない。
final class ZipCryptoSpool {
    private var descriptor: Int32
    private(set) var size: UInt64 = 0

    init(nextTo output: URL) throws {
        let path = output.deletingLastPathComponent()
            .appendingPathComponent(".gyoshuku-zipcrypto-\(UUID().uuidString)").path
        let fd = Darwin.open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw WriterError.io(operation: "create ZipCrypto spool", code: errno) }
        guard unlink(path) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw WriterError.io(operation: "unlink ZipCrypto spool", code: code)
        }
        descriptor = fd
    }

    deinit {
        if descriptor >= 0 { Darwin.close(descriptor) }
    }

    func write(_ data: Data) throws {
        let next = try checkedAdd(size, UInt64(data.count))
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let actual = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if actual < 0, errno == EINTR { continue }
                guard actual > 0 else { throw WriterError.io(operation: "write ZipCrypto spool", code: actual == 0 ? EIO : errno) }
                offset += actual
            }
        }
        size = next
    }

    func copy(encryptor: inout ZipCryptoEncryptor, emit: (Data) throws -> Void) throws {
        guard lseek(descriptor, 0, SEEK_SET) == 0 else { throw WriterError.io(operation: "seek ZipCrypto spool", code: errno) }
        var remaining = size
        while remaining > 0 {
            try Task.checkCancellation()
            var chunk = Data(count: Int(min(UInt64(IOChunk.size), remaining)))
            let actual = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if actual < 0, errno == EINTR { continue }
            guard actual > 0 else { throw WriterError.io(operation: "read ZipCrypto spool", code: actual == 0 ? EIO : errno) }
            chunk.removeSubrange(actual..<chunk.count)
            try emit(encryptor.encrypt(chunk))
            remaining -= UInt64(actual)
        }
    }

    func close() throws {
        guard descriptor >= 0 else { return }
        let fd = descriptor
        descriptor = -1
        guard Darwin.close(fd) == 0 else { throw WriterError.io(operation: "close ZipCrypto spool", code: errno) }
    }
}
