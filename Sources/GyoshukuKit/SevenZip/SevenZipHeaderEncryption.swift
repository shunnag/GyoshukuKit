import Foundation

/// 圧縮しない header の暗号化。平文 header を AES だけの folder に収め、それを指す EncodedHeader を返す。
/// writer と、元の header が圧縮されていない書庫の updater が使う。
enum SevenZipHeaderEncryption {
    /// `aes` は呼出側が直前に作る。IV を引く順と、password が無い時の error は writer と updater で異なる。
    /// 取消しはここでは調べない。writer は `write` の中で 256 KiB ごとに調べる。
    static func wrap(_ plain: Data, aes: SevenZipAESEncryptor, packOffset: UInt64, write: (Data) throws -> Void) throws -> Data {
        var packedSize: UInt64 = 0
        func output(_ bytes: Data) throws {
            try write(bytes)
            packedSize = try checkedAdd(packedSize, UInt64(bytes.count))
        }
        for offset in stride(from: 0, to: plain.count, by: IOChunk.size) {
            let start = plain.startIndex + offset
            try output(aes.encrypt(plain[start..<min(start + IOChunk.size, plain.endIndex)]))
        }
        try output(aes.finish())
        return SevenZipRecords.encodedHeader(packOffset: packOffset, packedSize: packedSize, unpackedSize: UInt64(plain.count),
                                             crc: SevenZipRecords.checksum(plain), properties: aes.properties)
    }
}
