import Foundation
private import AppleArchive
private import Darwin
private import System

/// Apple Archive（`.aar`、LZFSE 並列圧縮 `pbze`）の writer。
/// 出力先の `O_EXCL` 作成・名前予約・衝突検査は `ArchiveWriter` が担い、ここでは AppleArchive stream の
/// 符号化と排他クリーンアップだけを行う。
final class AppleArchiveWriter {
    private static var keyTYP: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("TYP") }
    private static var keyPAT: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("PAT") }
    private static var keyLNK: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("LNK") }
    private static var keyMOD: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("MOD") }
    private static var keyMTM: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("MTM") }
    private static var keyUID: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("UID") }
    private static var keyGID: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("GID") }
    private static var keyDAT: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("DAT") }

    private let output: FileHandle
    private let url: URL
    private let sink: FileHandleWriteByteStream
    private var byteStream: ArchiveByteStream?
    private var compressedStream: ArchiveByteStream?
    private var encodeStream: ArchiveStream?
    private var finished = false
    private var aborted = false

    init(output: FileHandle, url: URL, threads: Int) throws {
        self.output = output
        self.url = url
        self.sink = FileHandleWriteByteStream(handle: output)
        guard let byteStream = ArchiveByteStream.customStream(instance: sink) else {
            throw WriterError.compression(-1)
        }
        guard let compressedStream = ArchiveByteStream.compressionStream(
            using: .lzfse,
            writingTo: byteStream,
            threadCount: max(1, threads)
        ) else {
            try? byteStream.close()
            throw WriterError.compression(-1)
        }
        guard let encodeStream = ArchiveStream.encodeStream(
            writingTo: compressedStream,
            threadCount: max(1, threads)
        ) else {
            try? compressedStream.close()
            try? byteStream.close()
            throw WriterError.compression(-1)
        }
        self.byteStream = byteStream
        self.compressedStream = compressedStream
        self.encodeStream = encodeStream
    }

    deinit { abort() }

    var pendingInputBytes: UInt64 { 0 }

    func finishAdditions(didEmit: ((UInt64) throws -> Void)?) throws {}

    static let maximumSymlinkTargetBytes = Int(PATH_MAX)

    static func decodeSymlinkTarget(_ bytes: Data, name: String) throws -> String {
        guard !bytes.contains(0) else { throw WriterError.sourceChanged(name) }
        guard bytes.count <= maximumSymlinkTargetBytes, let target = String(data: bytes, encoding: .utf8) else {
            throw WriterError.invalidPath(name)
        }
        return target
    }

    func add(
        name: String, mode: UInt16, size: UInt64, date: Date,
        owners: (UInt32, UInt32)?, read: (Int) throws -> Data
    ) throws {
        try Task.checkCancellation()
        guard let encodeStream, !finished, !aborted else { throw WriterError.invalidState }
        let seconds = try TarRecords.timestamp(date)
        let cleanName = name.hasSuffix("/") ? String(name.dropLast()) : name

        let header = ArchiveHeader()
        if mode.isDirectoryMode {
            header.append(.uint(key: Self.keyTYP, value: UInt64(ArchiveHeader.EntryType.directory.rawValue)))
            header.append(.string(key: Self.keyPAT, value: cleanName))
        } else if mode.isSymlinkMode {
            guard size <= UInt64(Self.maximumSymlinkTargetBytes) else { throw WriterError.invalidPath(name) }
            let linkBytes = try read(Int(size))
            guard linkBytes.count == Int(size) else { throw WriterError.sourceChanged(name) }
            let target = try Self.decodeSymlinkTarget(linkBytes, name: name)
            guard try read(1).isEmpty else { throw WriterError.sourceChanged(name) }
            header.append(.uint(key: Self.keyTYP, value: UInt64(ArchiveHeader.EntryType.link.rawValue)))
            header.append(.string(key: Self.keyPAT, value: cleanName))
            header.append(.string(key: Self.keyLNK, value: target))
        } else {
            header.append(.uint(key: Self.keyTYP, value: UInt64(ArchiveHeader.EntryType.regularFile.rawValue)))
            header.append(.string(key: Self.keyPAT, value: cleanName))
        }

        header.append(.uint(key: Self.keyMOD, value: UInt64(mode & 0o7777)))
        header.append(.timespec(key: Self.keyMTM, value: timespec(tv_sec: Int(seconds), tv_nsec: 0)))
        if let owners {
            header.append(.uint(key: Self.keyUID, value: UInt64(owners.0)))
            header.append(.uint(key: Self.keyGID, value: UInt64(owners.1)))
        }
        if mode.isRegularFileMode {
            header.append(.blob(key: Self.keyDAT, size: size))
        }

        do {
            try encodeStream.writeHeader(header)
        } catch {
            if let underlying = sink.lastError { throw underlying }
            throw WriterError.compression(-1)
        }

        if mode.isRegularFileMode {
            var remaining = size
            while remaining > 0 {
                try Task.checkCancellation()
                let requested = Int(min(UInt64(IOChunk.size), remaining))
                let chunk = try read(requested)
                guard !chunk.isEmpty, UInt64(chunk.count) <= remaining else {
                    throw WriterError.sourceChanged(name)
                }
                do {
                    try chunk.withUnsafeBytes { bytes in
                        try encodeStream.writeBlob(key: Self.keyDAT, from: bytes)
                    }
                } catch {
                    if let underlying = sink.lastError { throw underlying }
                    throw WriterError.compression(-1)
                }
                remaining -= UInt64(chunk.count)
            }
            guard try read(1).isEmpty else { throw WriterError.sourceChanged(name) }
        }
    }

    func finish() throws {
        guard !finished else { return }
        guard !aborted else { throw WriterError.invalidState }
        try Task.checkCancellation()
        do {
            if let encodeStream {
                try encodeStream.close()
                self.encodeStream = nil
            }
            if let compressedStream {
                try compressedStream.close()
                self.compressedStream = nil
            }
            if let byteStream {
                try byteStream.close()
                self.byteStream = nil
            }
        } catch {
            if let underlying = sink.lastError { throw underlying }
            throw WriterError.compression(-1)
        }
        try Task.checkCancellation()
        try output.synchronize()
        try Task.checkCancellation()
        try output.close()
        finished = true
    }

    func abort() {
        guard !finished, !aborted else { return }
        aborted = true
        encodeStream?.cancel()
        compressedStream?.cancel()
        byteStream?.cancel()
        try? encodeStream?.close()
        try? compressedStream?.close()
        try? byteStream?.close()
        encodeStream = nil
        compressedStream = nil
        byteStream = nil
        ArchiveOwnedFile.remove(url: url, descriptor: output.fileDescriptor)
        try? output.truncate(atOffset: 0)
    }
}

private final class FileHandleWriteByteStream: ArchiveByteStreamProtocol {
    private let handle: FileHandle
    private var offset: Int64 = 0
    private var cancelled = false
    private(set) var lastError: (any Error)?

    init(handle: FileHandle) {
        self.handle = handle
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        throw ArchiveError.ioError
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, atOffset offset: Int64) throws -> Int {
        throw ArchiveError.ioError
    }

    func write(from buffer: UnsafeRawBufferPointer) throws -> Int {
        guard !cancelled else { throw ArchiveError.ioError }
        guard !buffer.isEmpty else { return 0 }
        do {
            try Task.checkCancellation()
            let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: buffer.baseAddress!),
                            count: buffer.count, deallocator: .none)
            try handle.write(contentsOf: data)
            offset += Int64(buffer.count)
            return buffer.count
        } catch {
            lastError = error
            throw ArchiveError.ioError
        }
    }

    func write(from buffer: UnsafeRawBufferPointer, atOffset offset: Int64) throws -> Int {
        guard !cancelled, offset >= 0 else { throw ArchiveError.ioError }
        guard !buffer.isEmpty else { return 0 }
        do {
            try Task.checkCancellation()
            try handle.seek(toOffset: UInt64(offset))
            let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: buffer.baseAddress!),
                            count: buffer.count, deallocator: .none)
            try handle.write(contentsOf: data)
            self.offset = offset + Int64(buffer.count)
            return buffer.count
        } catch {
            lastError = error
            throw ArchiveError.ioError
        }
    }

    func seek(toOffset offset: Int64, relativeTo origin: FileDescriptor.SeekOrigin) throws -> Int64 {
        guard !cancelled else { throw ArchiveError.ioError }
        let target: Int64
        switch origin {
        case .start: target = offset
        case .current: target = self.offset + offset
        case .end:
            do {
                let end = try handle.seekToEnd()
                target = Int64(end) + offset
            } catch {
                lastError = error
                throw ArchiveError.ioError
            }
        default:
            throw ArchiveError.invalidValue
        }
        guard target >= 0 else { throw ArchiveError.invalidValue }
        do {
            try handle.seek(toOffset: UInt64(target))
            self.offset = target
            return target
        } catch {
            lastError = error
            throw ArchiveError.ioError
        }
    }

    func cancel() {
        cancelled = true
    }

    func close() throws {}
}
