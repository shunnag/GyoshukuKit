import Foundation
private import Darwin

// 名前の検証・衝突検査・ディスク探索は ArchiveWriter と共有し、ここでは tar だけを扱う。
final class TarWriter {
    @TaskLocal static var additionAttribution: AdditionAttribution?
    private typealias TypeFlag = TarRecords.TypeFlag
    private let output: FileHandle
    private let url: URL
    private let compressor: (any TarCompressor)?
    private let usesCompressionHeuristic: Bool
    private var position: UInt64 = 0
    // 出力へ書き終えた位置。溜めている byte は position にだけ含まれる。
    private var writtenEnd: UInt64
    // 追加した member の区切りを memberLayouts に残す。圧縮 tar の更新が splice の計画に使う。
    private let recordsMemberLayout: Bool
    // 書き出した範囲を ZipCopyEngine.writeObserver に知らせる。updater の末尾追加だけが立てる。
    private let observesWrites: Bool
    // 書き出す直前に byte 数を渡す。圧縮 tar の更新が作業ファイルの書込量を数える。
    private let willWrite: ((Int) throws -> Void)?
    private(set) var memberLayouts: [(groupStart: UInt64, dataStart: UInt64, end: UInt64)] = []
    private var finished = false
    private var aborted = false
    private var outputBuffer = Data()
    private var bufferedAttribution: AdditionAttribution?
    private struct FileID: Hashable { let device: Int64; let inode: UInt64 }
    private var hardLinks: [FileID: (path: String, signature: [Int64])] = [:]

    init(output: FileHandle, url: URL, compressor: (any TarCompressor)?,
         startPosition: UInt64 = 0, recordsMemberLayout: Bool = false, observesWrites: Bool = false,
         willWrite: ((Int) throws -> Void)? = nil, usesCompressionHeuristic: Bool = false) {
        self.output = output
        self.url = url
        self.compressor = compressor
        self.usesCompressionHeuristic = usesCompressionHeuristic
        self.position = startPosition
        writtenEnd = startPosition
        self.recordsMemberLayout = recordsMemberLayout
        self.observesWrites = observesWrites
        self.willWrite = willWrite
    }

    deinit { abort() }

    var pendingInputBytes: UInt64 { compressor?.pendingInputBytes ?? 0 }

    func finishAdditions(didEmit: ((UInt64) throws -> Void)?) throws {
        try compressor?.finishAdditions(didEmit: didEmit, emit: emit)
        try flushOutput()
    }

    func hardLinkTarget(device: Int64, inode: UInt64, signature: [Int64]) throws -> String? {
        guard let previous = hardLinks[FileID(device: device, inode: inode)] else { return nil }
        guard previous.signature == signature else { throw WriterError.sourceChanged(previous.path) }
        return previous.path
    }

    func rememberHardLink(device: Int64, inode: UInt64, signature: [Int64], path: String) {
        hardLinks[FileID(device: device, inode: inode)] = (path, signature)
    }

    func add(
        name: String, mode: UInt16, size: UInt64, date: Date, owners: (UInt32, UInt32)?,
        hardLink: String?, read: (Int) throws -> Data
    ) throws {
        try Task.checkCancellation()
        var entry = TarRecords.Entry(name: Data(name.utf8), mode: mode, size: size,
                                     mtime: try TarRecords.timestamp(date), uid: owners?.0 ?? 0, gid: owners?.1 ?? 0)
        if mode.isDirectoryMode {
            entry.type = TypeFlag.directory
            entry.size = 0
        } else if mode.isSymlinkMode {
            // link は payload ではない。readlink 由来の byte をそのまま linkname / pax に置く。
            guard size <= UInt64(PATH_MAX) else { throw WriterError.invalidPath(name) }
            entry.link = try read(Int(size))
            guard entry.link.count == Int(size), !entry.link.contains(0), try read(1).isEmpty else {
                throw WriterError.sourceChanged(name)
            }
            entry.type = TypeFlag.symlink
            entry.size = 0
        } else if let hardLink {
            entry.type = TypeFlag.hardLink
            entry.link = Data(hardLink.utf8)
            entry.size = 0
        }
        let headers = entry.headers()
        let bodyLength = entry.type == TypeFlag.regular ? try checkedAdd(size, UInt64(TarRecords.padding(size))) : 0
        let groupStart = position
        let dataStart = try checkedAdd(position, UInt64(headers.count))
        _ = try checkedAdd(dataStart, bodyLength)
        compressor?.setStoresCompressedContent(usesCompressionHeuristic && entry.type == TypeFlag.regular
            && size > 0 && CompressedContent.contains(name))
        compressor?.beginMember(headerLength: UInt64(headers.count), bodyLength: bodyLength)
        try write(headers)
        if entry.type == TypeFlag.regular {
            var remaining = size
            while remaining > 0 {
                try Task.checkCancellation()
                let requested = Int(min(UInt64(IOChunk.size), remaining))
                let chunk = try read(requested)
                guard !chunk.isEmpty, chunk.count <= requested else { throw WriterError.sourceChanged(name) }
                try write(chunk)
                remaining -= UInt64(chunk.count)
            }
            guard try read(1).isEmpty else { throw WriterError.sourceChanged(name) }
            try write(Data(count: TarRecords.padding(size)))
        }
        if recordsMemberLayout { memberLayouts.append((groupStart, dataStart, position)) }
        // updater への項目別の追加は戻る前に書き終える。書込の失敗をその呼出しで返し、commit の進捗が数えない書込を残さない。
        // 一括追加の分は ArchiveWriter が通知の前と最後に flushOutput を呼ぶ。
        if observesWrites, Self.additionAttribution == nil { try flushOutput() }
    }

    func endMembers() throws -> UInt64 {
        guard compressor == nil, !finished, !aborted else { throw WriterError.invalidState }
        try Task.checkCancellation()
        try flushOutput()
        finished = true
        return position
    }

    func finish() throws {
        try Task.checkCancellation()
        // 終端の二 block を必ず置き、その後を従来の blocking factor 20 までゼロで埋める。
        compressor?.beginEndOfArchive()
        try write(Data(count: TarRecords.endOfArchiveSize))
        let padding = (UInt64(TarRecords.recordSize) - position % UInt64(TarRecords.recordSize)) % UInt64(TarRecords.recordSize)
        try write(Data(count: Int(padding)))
        if let compressor { try compressor.write(Data(), finish: true, emit: emit) }
        try flushOutput()
        try Task.checkCancellation()
        try output.synchronize()
        try Task.checkCancellation()
        try output.close()
        finished = true
    }

    func abort() {
        guard !finished, !aborted else { return }
        aborted = true
        outputBuffer = Data()
        bufferedAttribution = nil
        compressor?.abandon()
        // tar は途中まででも読めるため、失敗時には終端を省くだけでは不十分。
        // 別名の hard link も無効化し、出力先が置換されていれば別人のファイルは消さない。
        ArchiveOwnedFile.remove(url: url, descriptor: output.fileDescriptor)
        try? output.truncate(atOffset: 0)
    }

    private func write(_ data: Data) throws {
        try Task.checkCancellation()
        let next = try checkedAdd(position, UInt64(data.count))
        if let compressor { try compressor.write(data, finish: false, emit: emit) } else { try emit(data) }
        position = next
    }

    private func emit(_ data: Data) throws {
        try Task.checkCancellation()
        // 圧縮器は自分でまとめた片を渡すので、溜めるのは非圧縮の tar だけ。
        guard compressor == nil else { return try writeOut(data) }
        // 長さ 0 の padding を溜めた扱いにすると、次の項目の書込の失敗が書き終えた項目へ帰属する。
        guard !data.isEmpty else { return }
        if data.count >= IOChunk.size {
            try flushOutput()
            // 書き出しの通知で取り消されたら、続く本文は書かない。
            try Task.checkCancellation()
            try writeOut(data)
        } else {
            if outputBuffer.count + data.count > IOChunk.size { try flushOutput() }
            if bufferedAttribution == nil { bufferedAttribution = Self.additionAttribution }
            outputBuffer.append(data)
        }
    }

    // 計上は byte が出力に届く前に済ませ、通知は書いた後に、書いた範囲の先頭から行う。
    private func writeOut(_ data: Data) throws {
        try willWrite?(data.count)
        try output.write(contentsOf: data)
        if observesWrites { ZipCopyEngine.writeObserver?(writtenEnd, data.count) }
        writtenEnd += UInt64(data.count)
    }

    func flushOutput() throws {
        guard !outputBuffer.isEmpty else { return }
        try Task.checkCancellation()
        do { try writeOut(outputBuffer) }
        catch {
            if let entry = bufferedAttribution { throw additionFailure(error, index: entry.index, addition: entry.addition) }
            throw error
        }
        outputBuffer.removeAll(keepingCapacity: true)
        bufferedAttribution = nil
    }

    func flushOutput(ifBufferedBefore index: Int) throws {
        guard let bufferedAttribution, bufferedAttribution.index < index else { return }
        try flushOutput()
    }
}
