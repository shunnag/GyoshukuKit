import Foundation
import XCTest
@testable import GyoshukuKit

final class ReviewFixSourceLifetimeTests: XCTestCase {
    private let payload = Data(repeating: 0x61, count: (17 << 20) + 7)

    private func source(_ root: URL) throws -> URL {
        let url = root.appendingPathComponent("source")
        try payload.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        try AdditionProgressTestSupport.timestamp(url)
        return url
    }

    private func options(_ method: SevenZipCompressionMethod, threads: Int) -> WriterOptions {
        .init(sevenZipMethod: method, bzip2Level: 1, ppmdMemoryMiB: 1, lzmaLevel: 0, compressionThreads: threads)
    }

    private func checkWriter(batch: Bool) throws {
        let root = try TestSupport.directory("review-source-\(batch)")
        defer { try? FileManager.default.removeItem(at: root) }
        for method: SevenZipCompressionMethod in [.lzma, .ppmd, .bzip2] {
            let input = try source(root)
            let baseline = root.appendingPathComponent(UUID().uuidString)
            let old = try ArchiveWriter.create(url: baseline, format: .sevenZip, options: options(method, threads: 1))
            try old.add(data: Data([1]), as: "prior", modificationDate: TestSupport.date)
            // mainと同じ同期readの入口を基準にする。
            try old.add(contentsOf: input, as: "large", read: { try FileRead.readChunk($0.fileDescriptor, upTo: $1) })
            try old.finish()
            let expected = try Data(contentsOf: baseline)
            for rewrite in [false, true] {
                let input = try source(root), output = root.appendingPathComponent(UUID().uuidString)
                let writer = try ArchiveWriter.create(url: output, format: .sevenZip, options: options(method, threads: 4))
                try writer.add(data: Data([1]), as: "prior", modificationDate: TestSupport.date)
                if batch { try writer.add([.init(path: "large", source: .contents(of: input))], events: nil) }
                else { try writer.add(contentsOf: input, as: "large") }
                if rewrite { try Data([9]).write(to: input) }
                else { try FileManager.default.removeItem(at: input) }
                try writer.finishAdditions(progress: nil)
                try writer.finish()
                XCTAssertEqual(try Data(contentsOf: output), expected, "\(method), rewrite=\(rewrite)")
                try TestSupport.assertKaitoKitRoundTrip(output, expected: [
                    .init(name: "prior", data: Data([1])), .init(name: "large", data: payload)
                ])
            }
        }
    }

    func testPerItemReadsLargeSourcesBeforeReturning() throws { try checkWriter(batch: false) }
    func testBatchReadsLargeSourcesBeforeReturning() throws { try checkWriter(batch: true) }

    func testUpdaterAndRecursiveAddsOwnLargeSourceBytes() throws {
        let root = try TestSupport.directory("review-updater-source")
        defer { try? FileManager.default.removeItem(at: root) }
        for batch in [false, true] {
            let input = try source(root), base = root.appendingPathComponent(UUID().uuidString)
            let writer = try ArchiveWriter.create(url: base, format: .sevenZip, options: options(.lzma, threads: 1))
            try writer.add(data: Data([1]), as: "prior", modificationDate: TestSupport.date)
            try writer.finish()
            let output = root.appendingPathComponent(UUID().uuidString)
            let updater = try SevenZipUpdater.open(url: base, output: output, options: options(.lzma, threads: 4))
            if batch { try updater.add([.init(path: "large", source: .contents(of: input))], events: nil) }
            else { try updater.add(contentsOf: input, as: "large") }
            try FileManager.default.removeItem(at: input)
            try updater.commit()
            try TestSupport.assertKaitoKitRoundTrip(output, expected: [
                .init(name: "prior", data: Data([1])), .init(name: "large", data: payload)
            ])
        }
        let tree = try TestSupport.work(in: root), input = try source(tree)
        let output = root.appendingPathComponent("recursive.7z")
        let writer = try ArchiveWriter.create(url: output, format: .sevenZip, options: options(.lzma, threads: 4))
        try writer.add(contentsOf: tree, as: "tree")
        try FileManager.default.removeItem(at: input)
        try writer.finish()
        try TestSupport.assertKaitoKitRoundTrip(output, expected: [
            .init(name: "tree/", kind: .directory, permissions: 0o755, date: nil),
            .init(name: "tree/source", data: payload)
        ])
    }
}
