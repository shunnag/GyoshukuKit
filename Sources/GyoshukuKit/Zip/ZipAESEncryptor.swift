import Foundation
@_spi(ZipRawLayout) internal import KaitoKit
private import CommonCrypto

/// WinZip AES-256: 圧縮 chunk ごとに CTR 暗号化し、暗号文だけを HMAC へ加える。
final class ZipAESEncryptor {
    /// 書込は常に AES-256。
    static let strength: UInt8 = 3

    // salt は投入側で確保し、PBKDF2 だけを圧縮 worker へ渡す。
    // 書込と再暗号化の出力の鍵は全てここで導出する。計算は読取と同じ KaitoKit の PBKDF2-HMAC-SHA1。
    struct KeyInput: Sendable {
        let password: Data
        let salt: Data

        func derive() throws -> KeyMaterial {
            do {
                return KeyMaterial(material: try .derive(passwordBytes: password, salt: salt, strength: ZipAESEncryptor.strength))
            } catch is KaitoError {
                // KaitoKit は CommonCrypto の status を文言にだけ残す。固定の引数で起こり得るのは引数の誤りだけ。
                throw WriterError.io(operation: "derive ZIP key", code: Int32(kCCParamError))
            }
        }
    }

    struct KeyMaterial: Sendable {
        let material: ZipAESKeyMaterial
        var bytes: Data { material.bytes }
        var salt: Data { material.salt }

        func encryptor() throws -> ZipAESEncryptor { try ZipAESEncryptor(material: bytes, salt: salt) }
    }

    let prefix: Data
    private let key: Data
    private var hmac = CCHmacContext()
    private var counterLow: UInt64 = 0
    private var counterHigh: UInt64 = 0
    private var pending = [UInt8](repeating: 0, count: 16)
    private var pendingOffset = 16
    // counter block と鍵 stream の作業領域。必要になった長さまで伸ばし（最大 IOChunk.size）、呼出しをまたいで使い回す。
    private var counters: [UInt8] = []
    private var keystream: [UInt8] = []
    private var finished = false

    init(material: Data, salt: Data) throws {
        guard material.count == 66, salt.count == 16 else { throw WriterError.invalidOption("ZIP AES material") }
        key = Data(material.prefix(32))
        prefix = salt + material.suffix(2)
        material.subdata(in: 32..<64).withUnsafeBytes {
            CCHmacInit(&hmac, CCHmacAlgorithm(kCCHmacAlgSHA1), $0.baseAddress, Int($0.count))
        }
    }

    func encrypt(_ input: Data) throws -> Data {
        guard !finished else { throw WriterError.invalidState }
        guard !input.isEmpty else { return Data() }
        var result = input
        try result.withUnsafeMutableBytes { try encrypt(inPlace: $0) }
        return result
    }

    /// buffer をその場で暗号化する。throw した後は、buffer の内容もこの instance も使わない。
    func encrypt(inPlace buffer: UnsafeMutableRawBufferPointer) throws {
        guard !finished else { throw WriterError.invalidState }
        guard !buffer.isEmpty else { return }
        var offset = 0
        if pendingOffset < 16 {
            let count = min(buffer.count, 16 - pendingOffset)
            pending.withUnsafeBytes { Self.xor(buffer, offset: 0, $0, start: pendingOffset, count: count) }
            pendingOffset += count
            offset = count
        }
        while offset < buffer.count {
            try Task.checkCancellation()
            let count = min(IOChunk.size, buffer.count - offset)
            let length = (count + 15) / 16 * 16
            try makeKeystream(length)
            keystream.withUnsafeBytes { stream in
                Self.xor(buffer, offset: offset, stream, start: 0, count: count)
                pendingOffset = count % 16
                if pendingOffset == 0 { pendingOffset = 16 }
                else {
                    pending.withUnsafeMutableBytes {
                        $0.copyMemory(from: UnsafeRawBufferPointer(rebasing: stream[(length - 16)..<length]))
                    }
                }
            }
            offset += count
        }
        CCHmacUpdate(&hmac, buffer.baseAddress, Int(buffer.count))
    }

    /// 続きの counter から length byte（16 の倍数、IOChunk.size 以下）の鍵 stream を keystream の先頭に作る。
    private func makeKeystream(_ length: Int) throws {
        if keystream.count < length {
            // 短い呼出しが続く stream で少しずつ確保し直さないよう、倍に伸ばす。
            let capacity = min(IOChunk.size, max(length, keystream.count * 2))
            counters = [UInt8](repeating: 0, count: capacity)
            keystream = [UInt8](repeating: 0, count: capacity)
        }
        try counters.withUnsafeMutableBytes { bytes in
            for offset in stride(from: 0, to: length, by: 16) {
                // WinZip は 128 bit little-endian、最初の counter は 1。
                counterLow &+= 1
                if counterLow == 0 {
                    counterHigh &+= 1
                    if counterHigh == 0 { throw WriterError.sizeOverflow }
                }
                bytes.storeBytes(of: counterLow.littleEndian, toByteOffset: offset, as: UInt64.self)
                bytes.storeBytes(of: counterHigh.littleEndian, toByteOffset: offset + 8, as: UInt64.self)
            }
            try keystream.withUnsafeMutableBytes {
                try EncryptionPrimitives.ecb(UnsafeRawBufferPointer(rebasing: bytes[..<length]),
                                             into: UnsafeMutableRawBufferPointer(rebasing: $0[..<length]), key: key)
            }
        }
    }

    private static func xor(_ output: UnsafeMutableRawBufferPointer, offset: Int,
                            _ stream: UnsafeRawBufferPointer, start: Int, count: Int) {
        var index = 0
        while index + 8 <= count {
            let word = output.loadUnaligned(fromByteOffset: offset + index, as: UInt64.self)
                ^ stream.loadUnaligned(fromByteOffset: start + index, as: UInt64.self)
            output.storeBytes(of: word, toByteOffset: offset + index, as: UInt64.self)
            index += 8
        }
        while index < count {
            output[offset + index] ^= stream[start + index]
            index += 1
        }
    }

    func finish() throws -> Data {
        guard !finished else { throw WriterError.invalidState }
        finished = true
        var digest = Data(count: Int(CC_SHA1_DIGEST_LENGTH))
        digest.withUnsafeMutableBytes { CCHmacFinal(&hmac, $0.baseAddress) }
        return Data(digest.prefix(10))
    }
}
