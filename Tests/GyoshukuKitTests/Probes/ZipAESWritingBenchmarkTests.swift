import Foundation
import CryptoKit
import XCTest
@testable import GyoshukuKit

final class ZipAESWritingBenchmarkTests: XCTestCase {
    func testSmallEntriesAndLargeStoredEntry() throws {
        try OptInGate.flag("GYOSHUKU_ZIP_AES_BENCHMARK")
        let root = try TestSupport.directory("zip-aes-writing-" + label)
        let source = try sparseSource(in: root)
        defer { try? FileManager.default.removeItem(at: source) }
        let small = Data((0..<64).map { UInt8(truncatingIfNeeded: $0 * 17) })
        for workload in ["small-deflate", "small-stored", "stored-512MiB"] {
            for sample in 0..<3 {
                try AdditionProgressTestSupport.timestamp(source)
                let url = root.appendingPathComponent("\(workload)-\(sample).zip")
                let options = WriterOptions(compressionMethod: workload == "small-deflate" ? .deflate : .stored,
                    useCompressionHeuristic: false, password: EncryptionTestSupport.password, compressionThreads: 12)
                let start = DispatchTime.now().uptimeNanoseconds
                let writer = try ArchiveWriter.create(url: url, format: .zip, options: options,
                    zipSalt: { Data(repeating: 0x39, count: 16) }, lzmaChunkSize: nil)
                if workload == "stored-512MiB" {
                    try writer.add(contentsOf: source, as: "large.bin", ownerIDs: nil)
                } else {
                    for index in 0..<2_000 {
                        try writer.add(data: small, as: "file-\(index)", modificationDate: TestSupport.date)
                    }
                }
                try writer.finish()
                try report(workload, sample: sample, start: start, archive: url)
            }
        }
    }

    // ZipCrypto の鍵 stream は逐次なので、Stored の大項目では暗号化が律速になる。
    func testLargeStoredZipCryptoEntry() throws {
        try OptInGate.flag("GYOSHUKU_ZIP_AES_BENCHMARK")
        let root = try TestSupport.directory("zip-crypto-writing-" + label)
        let source = try sparseSource(in: root)
        defer { try? FileManager.default.removeItem(at: source) }
        for sample in 0..<3 {
            try AdditionProgressTestSupport.timestamp(source)
            let url = root.appendingPathComponent("zipcrypto-stored-512MiB-\(sample).zip")
            let options = WriterOptions(compressionMethod: .stored, useCompressionHeuristic: false,
                password: EncryptionTestSupport.password, zipEncryption: .zipCrypto, compressionThreads: 12)
            try EncryptionPrimitives.$testingRandomBytes.withValue({ Data(repeating: 0x39, count: $0) }) {
                let start = DispatchTime.now().uptimeNanoseconds
                let writer = try ArchiveWriter.create(url: url, options: options)
                try writer.add(contentsOf: source, as: "large.bin", ownerIDs: nil)
                try writer.finish()
                try report("zipcrypto-stored-512MiB", sample: sample, start: start, archive: url)
            }
        }
    }

    // 書庫の入出力を含めず、CTR と HMAC だけを 256 KiB ごとに 1 GiB 通す。列の最後は認証 tag。
    func testAESEncryptorThroughput() throws {
        try OptInGate.flag("GYOSHUKU_ZIP_AES_BENCHMARK")
        let chunk = TestCorpus.random(256 << 10)
        for sample in 0..<3 {
            let encryptor = try ZipAESEncryptor(material: Data(0..<66), salt: Data(repeating: 0x39, count: 16))
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<4_096 { _ = try encryptor.encrypt(chunk) }
            let tag = try encryptor.finish()
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            report("aes-ctr-1GiB", sample: sample, elapsed: elapsed, digest: tag)
        }
    }

    private var label: String { OptInGate.value("GYOSHUKU_ZIP_AES_BENCHMARK_RUN") ?? "run" }

    private func sparseSource(in root: URL) throws -> URL {
        let source = root.appendingPathComponent("source.bin")
        XCTAssertTrue(FileManager.default.createFile(atPath: source.path, contents: nil))
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: 512 << 20)
        try handle.close()
        return source
    }

    private func report(_ workload: String, sample: Int, start: UInt64, archive url: URL) throws {
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        let input = try FileHandle(forReadingFrom: url)
        var hash = SHA256()
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        try input.close()
        report(workload, sample: sample, elapsed: elapsed, digest: Data(hash.finalize()))
        try FileManager.default.removeItem(at: url)
    }

    private func report(_ workload: String, sample: Int, elapsed: Double, digest: Data) {
        let digest = digest.map { String(format: "%02x", $0) }.joined()
        TestSupport.report("ZIP_AES_WRITING\t\(label)\t\(workload)\t\(sample)\t\(elapsed)\t\(digest)")
    }
}
