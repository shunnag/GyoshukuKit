import CryptoKit
import Darwin
import Foundation
import Synchronization
import XCTest
@testable import GyoshukuKit

/// ZIP の項目ごとの経路（方式・先読みの上限・一括の窓へ流せるか・先行できるか）と、項目窓の job の種類を固定する。
final class ZipEntryRouteTests: XCTestCase {
    private static let mib = 1 << 20
    private static let regular = FileMode.regular | 0o644

    // MARK: 経路の判定

    /// 一括追加が一つの項目について読む判定。
    private struct Decision: Equatable, CustomStringConvertible {
        var method: CompressionMethod
        var singleBlockLimit: Int
        var streams: Bool
        var early: Bool
        var description: String { "\(method) \(singleBlockLimit)\(streams ? " stream" : "")\(early ? " early" : "")" }
    }

    /// 経路を一つの値にまとめる前（ccb98aa）の ZipWriter の判定の写し。呼出しごとに違う try? の fallback も当時のまま残し、
    /// 現行の実装に合わせて直さない。
    private struct Legacy {
        let options: WriterOptions
        let deflateBlockSize: Int
        let hasEntryPipeline: Bool

        init(options: WriterOptions, deflateBlockSize: Int = DeflateBlock.size) {
            self.options = options
            self.deflateBlockSize = min(deflateBlockSize, options.deflatePieceSize)
            hasEntryPipeline = EntryCompressionConfiguration(options: options).threads > 1
                && options.compressionMethod != .deflate && options.compressionMethod != .stored
        }

        private var encryptsWithZipCrypto: Bool { options.password != nil && options.zipEncryption == .zipCrypto }

        func method(name: String, mode: UInt16, size: UInt64) -> CompressionMethod {
            guard size > 0, mode.isRegularFileMode else { return .stored }
            if options.useCompressionHeuristic,
               CompressedContent.extensions.contains((name as NSString).pathExtension.lowercased()) { return .stored }
            return options.compressionMethod
        }

        func singleBlockLimit(_ method: CompressionMethod, size: UInt64) -> Int {
            if method == .stored, hasEntryPipeline { return DeflateBlock.size }
            switch options.compressionMethod {
            case .bzip2:
                return !hasEntryPipeline ? 0 : min(EntryCompressionConfiguration.inputLimit,
                    ParallelBzip2StreamEncoder.entryWindowLimit(level: options.bzip2Level))
            case .xz where options.prefersSpeed:
                return !hasEntryPipeline ? 0 : min(EntryCompressionConfiguration.inputLimit,
                    (try? LZMAWriterConfiguration(options: options, size: size).pieceSize) ?? EntryCompressionConfiguration.inputLimit)
            case .zstd where options.prefersSpeed:
                return !hasEntryPipeline ? 0 : min(EntryCompressionConfiguration.inputLimit,
                    (try? ZstdWriterConfiguration(options: options, streaming: true).chunkSize) ?? EntryCompressionConfiguration.inputLimit)
            case .lzma, .xz, .zstd, .ppmd:
                return !hasEntryPipeline ? 0 : EntryCompressionConfiguration.inputLimit
            case .stored, .deflate: break
            }
            return method == .deflate ? deflateBlockSize : DeflateBlock.size
        }

        func supportsBatchStream(_ method: CompressionMethod, size: UInt64) -> Bool {
            if method == .deflate || options.compressionMethod == .stored { return true }
            guard hasEntryPipeline, method != .bzip2 else { return false }
            if method == .xz {
                return ((try? LZMAWriterConfiguration(options: options, size: size).pieceSize) ?? Int.max) <= EntryCompressionConfiguration.inputLimit
            }
            if method == .zstd, options.prefersSpeed {
                guard let configuration = try? ZstdWriterConfiguration.zip(options: options) else { return false }
                return configuration.streaming || configuration.chunkSize <= EntryCompressionConfiguration.inputLimit
            }
            return true
        }

        func supportsEarlyEntry(_ method: CompressionMethod, size: UInt64) -> Bool {
            guard options.resolvedCompressionThreads >= 4, hasEntryPipeline, !encryptsWithZipCrypto,
                  size > UInt64(EntryCompressionConfiguration.inputLimit) else { return false }
            return method == .lzma || method == .ppmd || (method == .zstd && !options.prefersSpeed)
        }

        private func prefersPieceParallelism(_ method: CompressionMethod, size: UInt64) -> Bool {
            guard options.prefersSpeed else { return false }
            switch method {
            case .xz: return size > UInt64((try? LZMAWriterConfiguration(options: options, size: size).pieceSize) ?? Int.max)
            case .zstd:
                guard let configuration = try? ZstdWriterConfiguration.zip(options: options), !configuration.streaming else { return false }
                return size > UInt64(configuration.chunkSize)
            default: return false
            }
        }

        /// 項目別の add が入力を読み切り、項目窓へ渡す条件。
        func entersEntryWindow(_ method: CompressionMethod, mode: UInt16, size: UInt64) -> Bool {
            hasEntryPipeline && !(encryptsWithZipCrypto && mode.isRegularFileMode && (method == .stored || size == 0))
                && size <= (method == .stored ? DeflateBlock.size : EntryCompressionConfiguration.inputLimit)
                && !prefersPieceParallelism(method, size: size)
                && !(method == .bzip2 && size > UInt64(ParallelBzip2StreamEncoder.entryWindowLimit(level: options.bzip2Level)))
        }

        /// 項目窓の一枠が入力全体を保持する上限。項目別の add と一括追加の submit が別々に求めていた。
        func slotLimit(_ method: CompressionMethod) -> Int {
            method == .stored ? DeflateBlock.size : EntryCompressionConfiguration.inputLimit
        }

        /// submitLarge が片か独立 frame に分ける条件。
        func splitsIntoPieces(_ method: CompressionMethod) -> Bool {
            hasEntryPipeline && (method == .xz
                || (method == .zstd && (try? ZstdWriterConfiguration.zip(options: options).streaming) == false))
        }

        func decision(name: String, mode: UInt16, size: UInt64) -> Decision {
            let chosen = method(name: name, mode: mode, size: size)
            return .init(method: chosen, singleBlockLimit: singleBlockLimit(chosen, size: size),
                         streams: supportsBatchStream(chosen, size: size), early: supportsEarlyEntry(chosen, size: size))
        }
    }

    /// 製品の経路のうち、一括追加が読む判定。名前から求める入口も同じ値を返す。
    private func decision(_ writer: ZipWriter, name: String, mode: UInt16, size: UInt64) throws -> Decision {
        let route = writer.route(name: name, mode: mode, size: size)
        let method = try writer.makeEntry(name: name, mode: mode, size: size, date: TestSupport.date, atime: nil, owners: nil).method
        XCTAssertEqual(route.method, method, name)
        XCTAssertEqual(route.singleBlockLimit, writer.singleBlockLimit(name: name, mode: mode, size: size), name)
        XCTAssertEqual(route.supportsEarlyEntry, writer.supportsEarlyEntry(name: name, mode: mode, size: size), name)
        return .init(method: route.method, singleBlockLimit: route.singleBlockLimit, streams: route.supportsBatchStream,
                     early: route.supportsEarlyEntry)
    }

    /// 経路の残りの欄を、項目別の add と一括追加の submit / submitLarge がその場で求めていた値と比べる。
    private func checkWindow(_ writer: ZipWriter, _ legacy: Legacy, name: String, mode: UInt16, size: UInt64, _ context: String) {
        let route = writer.route(name: name, mode: mode, size: size)
        XCTAssertEqual(route.usesEntryWindow, legacy.entersEntryWindow(route.method, mode: mode, size: size), context)
        XCTAssertEqual(route.slotLimit, legacy.slotLimit(route.method), context)
        XCTAssertEqual(route.streamed, mode.isRegularFileMode && size > UInt64(legacy.slotLimit(route.method)), context)
        XCTAssertEqual(route.splitsIntoPieces, legacy.splitsIntoPieces(route.method), context)
    }

    private func makeWriter(_ root: URL, _ options: WriterOptions, deflateBlockSize: Int = DeflateBlock.size) throws -> ZipWriter {
        let url = root.appendingPathComponent("output")
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        return ZipWriter(output: try FileHandle(forWritingTo: url), url: url, options: options, deflateBlockSize: deflateBlockSize,
                         deflateEncoder: DeflateBlock.encode, salt: { Data(repeating: 0x37, count: 16) })
    }

    private static var configurations: [(String, WriterOptions)] {
        [("stored", .init(compressionMethod: .stored)),
         ("deflate", .init()),
         ("deflate speed", .init(prefersSpeed: true)),
         ("bzip2", .init(compressionMethod: .bzip2)),
         ("bzip2 level 1", .init(compressionMethod: .bzip2, bzip2Level: 1)),
         ("lzma", .init(compressionMethod: .lzma, lzmaLevel: 0)),
         ("xz", .init(compressionMethod: .xz)),
         ("xz speed", .init(compressionMethod: .xz, prefersSpeed: true)),
         ("xz level 0 speed", .init(compressionMethod: .xz, lzmaLevel: 0, prefersSpeed: true)),
         // 辞書 32 MiB の片は 96 MiB で、設定は解決できても項目窓の一枠に入らない。速さ優先では 256 MiB を超える項目だけがそうなる。
         ("xz level 8", .init(compressionMethod: .xz, lzmaLevel: 8)),
         ("xz level 8 speed", .init(compressionMethod: .xz, lzmaLevel: 8, prefersSpeed: true)),
         ("zstd", .init(compressionMethod: .zstd)),
         ("zstd speed", .init(compressionMethod: .zstd, prefersSpeed: true)),
         ("zstd level 6 speed", .init(compressionMethod: .zstd, zstdLevel: 6, prefersSpeed: true)),
         ("ppmd", .init(compressionMethod: .ppmd, ppmdMemoryMiB: 1)),
         // 項目窓が二枠に満たない予算では、設定は有効なまま窓だけが無くなる。
         ("xz small budget", .init(compressionMethod: .xz, memoryLimit: 64 << 20)),
         ("zstd small budget", .init(compressionMethod: .zstd, prefersSpeed: true, memoryLimit: 16 << 20))]
    }

    /// 境界の前後の大きさ。順に 128 KiB・256 KiB・512 KiB の片、BZip2 level 1 / 9 の窓、stored の 1 MiB、XZ の最小片、項目窓の 16 MiB。
    private static let boundarySizes: [UInt64] = [128 << 10, 256 << 10, 512 << 10, 499_905, 4_499_905, 1 << 20, 2 << 20, 16 << 20]
        .flatMap { [$0 - 1, $0, $0 + 1] } + [0, 1, 32 << 20, (32 << 20) + 1, (256 << 20) + 1, 1 << 40]

    func testDecisionsMatchLegacyAcrossOptionsModesAndThresholds() throws {
        let root = try TestSupport.directory("zip-entry-route-matrix")
        defer { try? FileManager.default.removeItem(at: root) }
        // 分解形と合成形、NFC で K になる KELVIN SIGN も含む。予約後の名前と追加時の path は同じ判定になる。
        let names = ["a.png", "A.PNG", "folder/a.tar.GZ", "png", ".png", "a.png.txt", "te\u{301}.zip", "a.m\u{212A}v", "a.p\u{301}ng", "a.b/c"]
        try EntryCompressionConfiguration.$testingEntryThreadLimit.withValue(4) {
            for (label, base) in Self.configurations {
                for threads in [1, 2, 3, 4, 16] {
                    for encryption in [nil, .aes256, .zipCrypto] as [ZipEncryption?] {
                        for heuristic in [true, false] {
                            var options = base
                            options.compressionThreads = threads
                            options.useCompressionHeuristic = heuristic
                            options.password = encryption == nil ? nil : "secret"
                            options.zipEncryption = encryption ?? .aes256
                            let writer = try makeWriter(root, options), legacy = Legacy(options: options)
                            func check(_ name: String, _ mode: UInt16, _ size: UInt64) throws {
                                let context = "\(label), t=\(threads), \(String(describing: encryption)), heuristic=\(heuristic), \(name), \(mode), \(size)"
                                XCTAssertEqual(try decision(writer, name: name, mode: mode, size: size),
                                               legacy.decision(name: name, mode: mode, size: size), context)
                                checkWindow(writer, legacy, name: name, mode: mode, size: size, context)
                            }
                            if base.lzmaLevel == 8, threads == 4 {
                                // memory の少ない host で項目窓が無くなり、片の幅と関係なく流せないだけの行にしない。
                                XCTAssertTrue(legacy.hasEntryPipeline, label)
                                let size: UInt64 = (256 << 20) + 1
                                XCTAssertGreaterThan(try LZMAWriterConfiguration(options: options, size: size).pieceSize,
                                                     EntryCompressionConfiguration.inputLimit, label)
                                XCTAssertFalse(try decision(writer, name: "a.txt", mode: Self.regular, size: size).streams, label)
                            }
                            for size in Self.boundarySizes { try check("a.txt", Self.regular, size) }
                            for name in names {
                                for size: UInt64 in [0, 1, (16 << 20) + 1] {
                                    try check(name, Self.regular, size)
                                    let normalized = try ArchiveWriter.normalizedPath(name, directory: false, format: .zip)
                                    XCTAssertEqual(writer.route(name: normalized, mode: Self.regular, size: size),
                                                   writer.route(name: name, mode: Self.regular, size: size), name)
                                }
                            }
                            for mode in [FileMode.defaultSymlink, FileMode.defaultDirectory] {
                                for size: UInt64 in [0, 5, 4096] { try check("a.png", mode, size); try check("a", mode, size) }
                            }
                            writer.abort()
                        }
                    }
                }
            }
        }
    }

    /// ccb98aa の singleBlockLimit / supportsBatchStream / supportsEarlyEntry と方式の選択が返した値。threads 4、AES なし。
    /// 大きさは 0、1 MiB、1 MiB + 1、16 MiB、16 MiB + 1、40 MiB。
    private static let frozen: [String: [String]] = [
        "stored a.txt": ["stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream"],
        "stored a.png": ["stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream"],
        "deflate a.txt": ["stored 1048576", "deflate 1048576 stream", "deflate 1048576 stream", "deflate 1048576 stream", "deflate 1048576 stream", "deflate 1048576 stream"],
        "deflate a.png": ["stored 1048576", "stored 1048576", "stored 1048576", "stored 1048576", "stored 1048576", "stored 1048576"],
        "deflate speed a.txt": ["stored 1048576", "deflate 131072 stream", "deflate 131072 stream", "deflate 131072 stream", "deflate 131072 stream", "deflate 131072 stream"],
        "deflate speed a.png": ["stored 1048576", "stored 1048576", "stored 1048576", "stored 1048576", "stored 1048576", "stored 1048576"],
        "bzip2 a.txt": ["stored 1048576 stream", "bzip2 4499905", "bzip2 4499905", "bzip2 4499905", "bzip2 4499905", "bzip2 4499905"],
        "bzip2 a.png": ["stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream"],
        "bzip2 level 1 a.txt": ["stored 1048576 stream", "bzip2 499905", "bzip2 499905", "bzip2 499905", "bzip2 499905", "bzip2 499905"],
        "bzip2 level 1 a.png": ["stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream"],
        "lzma a.txt": ["stored 1048576 stream", "lzma 16777216 stream", "lzma 16777216 stream", "lzma 16777216 stream", "lzma 16777216 stream early", "lzma 16777216 stream early"],
        "lzma a.png": ["stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream"],
        "xz a.txt": ["stored 1048576 stream", "xz 16777216 stream", "xz 16777216 stream", "xz 16777216 stream", "xz 16777216 stream", "xz 16777216 stream"],
        "xz a.png": ["stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream"],
        "xz speed a.txt": ["stored 1048576 stream", "xz 2097152 stream", "xz 2097152 stream", "xz 2097152 stream", "xz 2097152 stream", "xz 3145728 stream"],
        "xz speed a.png": ["stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream"],
        "xz level 0 speed a.txt": ["stored 1048576 stream", "xz 2097152 stream", "xz 2097152 stream", "xz 2097152 stream", "xz 2097152 stream", "xz 3145728 stream"],
        "xz level 0 speed a.png": ["stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream"],
        "xz level 8 a.txt": ["stored 1048576 stream", "xz 16777216", "xz 16777216", "xz 16777216", "xz 16777216", "xz 16777216"],
        "xz level 8 a.png": ["stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream"],
        "xz level 8 speed a.txt": ["stored 1048576 stream", "xz 2097152 stream", "xz 2097152 stream", "xz 2097152 stream", "xz 2097152 stream", "xz 3145728 stream"],
        "xz level 8 speed a.png": ["stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream"],
        "zstd a.txt": ["stored 1048576 stream", "zstd 16777216 stream", "zstd 16777216 stream", "zstd 16777216 stream", "zstd 16777216 stream early", "zstd 16777216 stream early"],
        "zstd a.png": ["stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream"],
        "zstd speed a.txt": ["stored 1048576 stream", "zstd 262144 stream", "zstd 262144 stream", "zstd 262144 stream", "zstd 262144 stream", "zstd 262144 stream"],
        "zstd speed a.png": ["stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream"],
        "zstd level 6 speed a.txt": ["stored 1048576 stream", "zstd 524288 stream", "zstd 524288 stream", "zstd 524288 stream", "zstd 524288 stream", "zstd 524288 stream"],
        "zstd level 6 speed a.png": ["stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream"],
        "ppmd a.txt": ["stored 1048576 stream", "ppmd 16777216 stream", "ppmd 16777216 stream", "ppmd 16777216 stream", "ppmd 16777216 stream early", "ppmd 16777216 stream early"],
        "ppmd a.png": ["stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream", "stored 1048576 stream"],
        "xz small budget a.txt": ["stored 0", "xz 0", "xz 0", "xz 0", "xz 0", "xz 0"],
        "xz small budget a.png": ["stored 0", "stored 0", "stored 0", "stored 0", "stored 0", "stored 0"],
        "zstd small budget a.txt": ["stored 0", "zstd 0", "zstd 0", "zstd 0", "zstd 0", "zstd 0"],
        "zstd small budget a.png": ["stored 0", "stored 0", "stored 0", "stored 0", "stored 0", "stored 0"]
    ]

    func testFrozenDecisionsAtWindowBoundaries() throws {
        let root = try TestSupport.directory("zip-entry-route-frozen")
        defer { try? FileManager.default.removeItem(at: root) }
        let sizes: [UInt64] = [0, 1 << 20, (1 << 20) + 1, 16 << 20, (16 << 20) + 1, 40 << 20]
        try EntryCompressionConfiguration.$testingEntryThreadLimit.withValue(4) {
            for (label, base) in Self.configurations {
                var options = base
                options.compressionThreads = 4
                let writer = try makeWriter(root, options)
                for name in ["a.txt", "a.png"] {
                    let actual = try sizes.map { try decision(writer, name: name, mode: Self.regular, size: $0).description }
                    XCTAssertEqual(actual, Self.frozen["\(label) \(name)"], "FROZEN \"\(label) \(name)\": \(actual)")
                }
                writer.abort()
            }
        }
    }

    // 一括追加は小さい deflate block 幅の seam でも、方式ごとの幅を読む。
    func testDeflateBlockSizeSeamOnlyNarrowsDeflate() throws {
        let root = try TestSupport.directory("zip-entry-route-deflate-seam")
        defer { try? FileManager.default.removeItem(at: root) }
        for speed in [false, true] {
            let options = WriterOptions(prefersSpeed: speed, compressionThreads: 4)
            let writer = try makeWriter(root, options, deflateBlockSize: 7), legacy = Legacy(options: options, deflateBlockSize: 7)
            for (name, limit) in [("a.txt", 7), ("a.png", Self.mib)] {
                for size: UInt64 in [1, 7, 8, (1 << 20) + 1] {
                    let actual = try decision(writer, name: name, mode: Self.regular, size: size)
                    XCTAssertEqual(actual, legacy.decision(name: name, mode: Self.regular, size: size))
                    checkWindow(writer, legacy, name: name, mode: Self.regular, size: size, name)
                    XCTAssertEqual(actual.singleBlockLimit, limit)
                }
            }
            writer.abort()
        }
    }

    // 窓がある writer で片の設定を解決できないときの fallback は、判定ごとに違う（上限は項目窓の幅、流せるかは不可、片並列は使わない）。
    func testUnresolvablePieceKeepsEachFallback() throws {
        let root = try TestSupport.directory("zip-entry-route-fallback")
        defer { try? FileManager.default.removeItem(at: root) }
        try EntryCompressionConfiguration.$testingEntryThreadLimit.withValue(4) {
            for speed in [false, true] {
                let options = WriterOptions(compressionMethod: .xz, lzmaLevel: 0, prefersSpeed: speed, compressionThreads: 4)
                let writer = try makeWriter(root, options), legacy = Legacy(options: options)
                XCTAssertTrue(legacy.hasEntryPipeline)
                try LZMAWriterConfiguration.$testingPieceSize.withValue(1 << 40) {
                    XCTAssertThrowsError(try LZMAWriterConfiguration(options: options, size: 1)) {
                        XCTAssertEqual($0 as? WriterError, .invalidOption("memoryLimit"))
                    }
                    for size: UInt64 in [1, 16 << 20, (16 << 20) + 1] {
                        let route = writer.route(name: "a", mode: Self.regular, size: size)
                        XCTAssertEqual(route.method, .xz)
                        XCTAssertEqual(route.singleBlockLimit, 16 << 20)
                        XCTAssertFalse(route.supportsBatchStream)
                        XCTAssertFalse(route.supportsEarlyEntry)
                        XCTAssertEqual(route.usesEntryWindow, size <= 16 << 20)
                        XCTAssertEqual(legacy.singleBlockLimit(.xz, size: size), 16 << 20)
                        XCTAssertFalse(legacy.supportsBatchStream(.xz, size: size))
                        checkWindow(writer, legacy, name: "a", mode: Self.regular, size: size, "\(speed), \(size)")
                    }
                }
                writer.abort()
            }
        }
    }

    // 項目窓へ渡した項目は出力位置を進めない。窓に入らない項目は、add が戻る前に header から書き始める。
    func testItemAdditionEntersEntryWindowOnlyAsBefore() throws {
        let root = try TestSupport.directory("zip-entry-route-window")
        defer { try? FileManager.default.removeItem(at: root) }
        let limit = Self.mib + (64 << 10), piece = 256 << 10
        let configurations: [(String, WriterOptions, [Int])] = [
            ("bzip2", .init(compressionMethod: .bzip2, bzip2Level: 1), [499_905]),
            ("bzip2 wide", .init(compressionMethod: .bzip2), [limit]),
            ("lzma", .init(compressionMethod: .lzma, lzmaLevel: 0), [limit]),
            ("ppmd", .init(compressionMethod: .ppmd, ppmdLevel: 1), [limit]),
            ("xz", .init(compressionMethod: .xz), [limit]),
            ("xz speed", .init(compressionMethod: .xz, prefersSpeed: true), [piece]),
            ("zstd", .init(compressionMethod: .zstd), [limit]),
            ("zstd speed", .init(compressionMethod: .zstd, prefersSpeed: true), [piece])
        ]
        var inside = 0, outside = 0
        try EntryCompressionConfiguration.$testingEntryThreadLimit.withValue(4) {
            try EntryCompressionConfiguration.$testingInputLimit.withValue(limit) {
                try LZMAWriterConfiguration.$testingPieceSize.withValue(piece) {
                    for (label, base, boundaries) in configurations {
                        for encryption in [nil, .aes256, .zipCrypto] as [ZipEncryption?] {
                            var options = base
                            options.compressionThreads = 4
                            options.password = encryption == nil ? nil : "secret"
                            options.zipEncryption = encryption ?? .aes256
                            let legacy = Legacy(options: options)
                            XCTAssertTrue(legacy.hasEntryPipeline, label)
                            var cases: [(String, UInt16, Int)] = [("empty", Self.regular, 0), ("folder/", FileMode.defaultDirectory, 0),
                                                                  ("link", FileMode.defaultSymlink, 3), ("a.png", Self.regular, 9),
                                                                  ("a.png", Self.regular, Self.mib), ("a.png", Self.regular, Self.mib + 1)]
                            cases += boundaries.flatMap { [$0, $0 + 1] }.map { ("a.txt", Self.regular, $0) }
                            for (name, mode, size) in cases {
                                let writer = try makeWriter(root, options)
                                var remaining = size
                                try writer.add(name: name, mode: mode, size: UInt64(size), date: TestSupport.date, atime: nil, owners: nil) {
                                    let count = min($0, remaining)
                                    remaining -= count
                                    return Data(repeating: 0x61, count: count)
                                }
                                let method = legacy.method(name: name, mode: mode, size: UInt64(size))
                                let expected = legacy.entersEntryWindow(method, mode: mode, size: UInt64(size))
                                let context = "\(label), \(String(describing: encryption)), \(name), \(size)"
                                checkWindow(writer, legacy, name: name, mode: mode, size: UInt64(size), context)
                                XCTAssertEqual(writer.position == 0, expected, context)
                                XCTAssertEqual(writer.pendingInputBytes, expected ? UInt64(size) : 0, context)
                                if expected { inside += 1 } else { outside += 1 }
                                writer.abort()
                            }
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(inside, 0)
        XCTAssertGreaterThan(outside, 0)
    }

    // MARK: 失敗の帰属

    // XZ の片の失敗は、後の項目の前に窓を空けるときにも受け取る。そこは項目ごとの catch の外なので、worker が付けた帰属だけが残る。
    func testXZPieceFailureReceivedBeforeLaterItemKeepsItsAttribution() throws {
        let root = try TestSupport.directory("zip-entry-route-piece-failure")
        defer { try? FileManager.default.removeItem(at: root) }
        let width = 64 << 10
        // 先頭の二片と小さい二項目で四枠が埋まり、index 3 の開始を通知する前に先頭の片を受け取る。
        let items = try [2 * width, 100, 100, 100].enumerated().map { index, size in
            let source = root.appendingPathComponent("source-\(index)")
            try Data(repeating: UInt8(index), count: size).write(to: source)
            return ArchiveAddition(path: "file-\(index)", source: .contents(of: source))
        }
        let pieces = Mutex(0)
        var started: [Int] = [], finished: [Int] = []
        try EntryCompressionConfiguration.$testingEntryThreadLimit.withValue(4) {
            try EntryCompressionConfiguration.$testingInputLimit.withValue(width) {
                try LZMAWriterConfiguration.$testingPieceSize.withValue(width) {
                    try ZipWriter.$testingBatchXZEncoder.withValue({ _ in
                        pieces.withLock { $0 += 1 }
                        throw WriterError.compression(-73)
                    }) {
                        let options = WriterOptions(compressionMethod: .xz, useCompressionHeuristic: false, compressionThreads: 4)
                        XCTAssertEqual(EntryCompressionConfiguration(options: options).threads, 4)
                        let writer = try ArchiveWriter.create(url: root.appendingPathComponent("archive"), options: options)
                        XCTAssertThrowsError(try writer.add(items, events: { event in
                            switch event {
                            case let .willStart(index): started.append(index)
                            case let .didFinish(index): finished.append(index)
                            default: break
                            }
                        })) { error in
                            let failure = error as? ArchiveAdditionError
                            XCTAssertEqual(failure?.index, 0, "\(error)")
                            XCTAssertEqual(failure?.sourceURL, items[0].sourceURL, "\(error)")
                            XCTAssertEqual(failure?.underlying as? WriterError, .compression(-73), "\(error)")
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(pieces.withLock { $0 }, 0)
        XCTAssertEqual(started, [0, 1, 2])
        XCTAssertEqual(finished, [])
    }

    // MARK: job の種類

    private struct Observation: Equatable {
        /// worker が全体を読んだ file と、stream で読み始めた file。
        var read: Set<Int> = [], streamed: Set<Int> = []
        var xzPieces = 0
        /// disk に置いた spool。小さい結果は memory に残る。
        var diskSpools = 0
        /// 最初の項目の通知より前に予約された入力。先行した長い項目だけが 0 より大きい。
        var early: UInt64 = 0
    }

    private struct Case {
        let name: String
        let options: WriterOptions
        let inputLimit: Int
        let files: [(String, Int)]
        let batch: Bool
        let expected: Observation
    }

    private static var cases: [Case] {
        let kib = 1 << 10
        let small = [("a", 70 * kib), ("b", 40 * kib), ("c.png", 10 * kib), ("d", 0), ("e", 70 * kib)]
        let long = [("a", 40 * kib), ("b", 200 * kib), ("c", 40 * kib)]
        return [
            // 項目別 API が読み終えた入力。待機する 64 KiB 以上の項目と、無圧縮・空の項目を含む。
            Case(name: "buffered", options: .init(compressionMethod: .zstd, compressionThreads: 4), inputLimit: 96 * kib,
                 files: small, batch: false, expected: Observation()),
            // 一括追加の小さい file は worker が全体を読む。
            Case(name: "file", options: .init(compressionMethod: .zstd, compressionThreads: 4), inputLimit: 96 * kib,
                 files: small, batch: true, expected: Observation(read: [0, 1, 2, 4])),
            // 一枠を超える file は worker が読みながら disk spool へ圧縮する。1 MiB を超える無圧縮の file も同じ。
            Case(name: "streamed", options: .init(compressionMethod: .lzma, lzmaLevel: 0, compressionThreads: 3), inputLimit: 96 * kib,
                 files: long + [("d.png", mib + 1)], batch: true,
                 expected: Observation(read: [0, 1, 2, 3], streamed: [1, 3], diskSpools: 2)),
            // 最長の file を先行させる。AES では元の投入位置へ鍵だけの job も置く。
            Case(name: "early", options: .init(compressionMethod: .ppmd, ppmdLevel: 1, compressionThreads: 4), inputLimit: 96 * kib,
                 files: long, batch: true,
                 expected: Observation(read: [0, 1, 2], streamed: [1], diskSpools: 1, early: UInt64(96 * kib))),
            Case(name: "xzPiece", options: .init(compressionMethod: .xz, lzmaLevel: 0, compressionThreads: 4), inputLimit: 96 * kib,
                 files: long, batch: true, expected: Observation(read: [0, 1, 2], streamed: [1], xzPieces: 4)),
            Case(name: "zstdFrame", options: .init(compressionMethod: .zstd, prefersSpeed: true, compressionThreads: 4), inputLimit: 256 * kib,
                 files: [("a", 40 * kib), ("b", 600 * kib), ("c", 40 * kib)], batch: true,
                 expected: Observation(read: [0, 1, 2], streamed: [1]))
        ]
    }

    /// ccb98aa が書いた書庫の SHA-256。
    private static let digests: [String: String] = [
        "buffered none": "d91e0ad4245e2c92426a0a539f32b37782d52138c294cf2d7cd58c27102680d3",
        "buffered aes256": "c2994fd396c6bad85520bb22cbf686a2bf7bb3b3f19f9f3e084ff8f84336db10",
        "buffered zipCrypto": "79ae6e7217faab6c7d863df2b647829e2bab754346a8c8ffe1638cb6f643c8c1",
        "file none": "d91e0ad4245e2c92426a0a539f32b37782d52138c294cf2d7cd58c27102680d3",
        "file aes256": "c2994fd396c6bad85520bb22cbf686a2bf7bb3b3f19f9f3e084ff8f84336db10",
        "file zipCrypto": "79ae6e7217faab6c7d863df2b647829e2bab754346a8c8ffe1638cb6f643c8c1",
        "streamed none": "44be1670692f89a89869beee56405c5c5837d0a20cd2315a0467e38cafebed9a",
        "streamed aes256": "d61987aff7984bc432cac955abbee46dd6fd74f76afb29b64ca579f2d4b7aef8",
        "streamed zipCrypto": "d9c68f1040fd9b5868317ef59086a1ce627b09c7f4fc988719f5a23311fcba34",
        "early none": "8f4b632b5348ede44026b2ec870a85a999887976e8bc757fab449db0bffae7be",
        "early aes256": "0801d314297614fac085da0ae58338109ba687388bbefad011bd553521f47d36",
        "early zipCrypto": "bd4359a323d554eb37204f1aac35017ff1fa87d83cff9d09a44a4cc51fab675c",
        "xzPiece none": "395535e1b49cbe396a86ed4a80edb1a333c4dcf313ed8538dac0ca00cd1f8546",
        "xzPiece aes256": "4ad3df9b23647d92ef61de42f98dac6989c8c247cd86ca2ab8f8be637e5e2410",
        "xzPiece zipCrypto": "bdf13ea0026e5c82aa19aa13f15ac0922bef37a908a88942c2ac49e7d45f4572",
        "zstdFrame none": "9b31c78ec511fba26fb27e145224ed357b0121d26faea94a8b36683428782793",
        "zstdFrame aes256": "0164da4dd0bab36522a9e3287a58af51d0606d394ce869eee6f1a9e60faaf98b",
        "zstdFrame zipCrypto": "cc837de9e1110d6c9e67d5624257d7a73e782682e2fae2ee6134a2a10dc4cdeb"
    ]

    func testEveryJobKindIsReachedAndKeepsItsBytes() throws {
        // ZIP の DOS timestamp を固定ハッシュ取得時の JST に揃える。
        let originalZone = getenv("TZ").map { String(cString: $0) }
        setenv("TZ", "Asia/Tokyo", 1)
        NSTimeZone.resetSystemTimeZone()
        defer {
            if let originalZone { setenv("TZ", originalZone, 1) } else { unsetenv("TZ") }
            NSTimeZone.resetSystemTimeZone()
        }
        let root = try TestSupport.directory("zip-entry-route-jobs")
        defer { try? FileManager.default.removeItem(at: root) }
        let pattern = TestCorpus.random(8192) + Data(repeating: 0x61, count: 8192)
        for c in Self.cases {
            let directory = try TestSupport.work(in: root)
            let items = try c.files.enumerated().map { index, file in
                var data = Data([UInt8(index)])
                while data.count < file.1 { data.append(pattern) }
                let source = directory.appendingPathComponent("source-\(index)")
                try data.prefix(file.1).write(to: source)
                XCTAssertEqual(chmod(source.path, 0o644), 0)
                return ArchiveAddition(path: file.0, source: .contents(of: source))
            }
            for encryption in [nil, .aes256, .zipCrypto] as [ZipEncryption?] {
                let key = "\(c.name) \(encryption.map { "\($0)" } ?? "none")"
                var options = c.options
                options.password = encryption == nil ? nil : "secret"
                options.zipEncryption = encryption ?? .aes256
                try EntryCompressionConfiguration.$testingInputLimit.withValue(c.inputLimit) {
                    try LZMAWriterConfiguration.$testingPieceSize.withValue(64 << 10) {
                        var sequential = options
                        sequential.compressionThreads = 1
                        let expected = try write(items, options: sequential, batch: false, in: directory).bytes
                        let actual = try write(items, options: options, batch: c.batch, in: directory)
                        XCTAssertEqual(actual.bytes, expected, key)
                        // ZipCrypto は一括追加も項目別の経路へ戻る。
                        if encryption != .zipCrypto { XCTAssertEqual(actual.observation, c.expected, key) }
                        let digest = SHA256.hash(data: actual.bytes).map { String(format: "%02x", $0) }.joined()
                        XCTAssertEqual(digest, Self.digests[key], "DIGEST \"\(key)\": \"\(digest)\"")
                    }
                }
            }
        }
    }

    private func write(_ items: [ArchiveAddition], options: WriterOptions, batch: Bool,
                       in directory: URL) throws -> (bytes: Data, observation: Observation) {
        try BatchAdditionTestSupport.resetDates(items)
        let output = directory.appendingPathComponent("archive")
        defer { try? FileManager.default.removeItem(at: output) }
        let seen = Mutex(Observation())
        // XZ 以外の writer は読まない seam なので、方式によらず差し替える。
        let encode = try LZMAWriterConfiguration(options: options).encoder
        try ZipWriter.$testingBatchXZEncoder.withValue({ input in
            seen.withLock { $0.xzPieces += 1 }
            return try encode(input)
        }) {
            try FileJob.$testingDuringWorkerRead.withValue({ index, _ in seen.withLock { _ = $0.read.insert(index) } }) {
                try FileJob.$testingEncoderStarted.withValue({ index in seen.withLock { _ = $0.streamed.insert(index) } }) {
                    try ScratchFile.$testingCreated.withValue({ _ in seen.withLock { $0.diskSpools += 1 } }) {
                        try EncryptionPrimitives.$testingRandomBytes.withValue({ Data(repeating: 0x17, count: $0) }) {
                            let writer = try ArchiveWriter.create(url: output, format: .zip, options: options,
                                zipSalt: { Data(repeating: 0x17, count: 16) }, lzmaChunkSize: nil)
                            if batch {
                                try writer.add(items, events: { event in
                                    if case .willStart(0) = event { seen.withLock { $0.early = writer.pendingInputBytes } }
                                })
                            } else {
                                try BatchAdditionTestSupport.singles(writer, items)
                                if options.compressionThreads != 1 { XCTAssertGreaterThan(writer.pendingInputBytes, 0) }
                            }
                            try writer.finish()
                        }
                    }
                }
            }
        }
        return (try Data(contentsOf: output), seen.withLock { $0 })
    }
}
