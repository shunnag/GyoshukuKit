import Foundation
private import Darwin
internal import KaitoKit

/// ZIP / ZIP64、tar（10 種の stream 圧縮を含む）、7z、LHA、Apple Archive を新規作成する。既存の出力先は上書きしない。
///
/// thread-safe ではない。同じ instance の操作は呼出側が直列化する。
/// finish() が成功して初めて書庫が完成する。deinit は自動 finish しない。
/// add / finish が失敗した instance は再利用できない（追加を閉じた後の誤った add を除く）。
/// add は出力完了前に戻ることがあり、失敗は後続の add / finish で通知する。
/// add(contentsOf:) / 一括追加は、通常ファイルの読取と署名検査を済ませてから戻る。
/// ZIP の部分出力は呼出側で削除する。tar（圧縮 tar を含む）/ 7z / LHA / Apple Archive は失敗・未完了の破棄時に削除する。
///
/// 名前の検証・衝突検査・ディスク探索・一括追加の先読みをここで行い、record の直列化は形式ごとの
/// writer（ZipWriter / TarWriter / SevenZipWriter / LHAWriter / AppleArchiveWriter）に委ねる。
public final class ArchiveWriter {
    public let format: ArchiveFormat
    private let options: WriterOptions
    private let output: FileHandle
    private let outputURL: URL
    // format に対応する唯一の writer。下の三つは、その形式だけの操作に使う同じ instance。
    private let writer: any FormatWriter
    private let zipWriter: ZipWriter?
    private let tarWriter: TarWriter?
    private let sevenZipWriter: SevenZipWriter?
    private(set) var appendedPaths: [(String, Bool)] = []
    private var pendingBatch: [BatchEntry] = []
    private var names: Set<String> = []
    private var files: Set<String> = []
    private var requiredDirectories: Set<String> = []
    var existingPathCheck: ((String, Bool) throws -> Void)?
    private enum State { case writing, finished, failed }
    private var state = State.writing
    private var additionsClosed = false
    @TaskLocal static var testingAfterPreWalk: (@Sendable () throws -> Void)?
    // 一括追加が項目の lstat を呼ぶ直前。呼出しの thread で同期的に呼ぶ。
    @TaskLocal static var testingBeforeLstat: (@Sendable (Int, URL) throws -> Void)?
    @TaskLocal static var testingDisablesEarlyLongPoles = false

    init(output: FileHandle, url: URL, format: ArchiveFormat, options: WriterOptions,
         tarWriter: TarWriter? = nil, sevenZipWriter: SevenZipWriter? = nil, lhaWriter: LHAWriter? = nil,
         appleArchiveWriter: AppleArchiveWriter? = nil,
         deflateBlockSize: Int = DeflateBlock.size,
         deflateEncoder: @escaping DeflateBlock.Encoder = DeflateBlock.encode,
         zipSalt: @escaping () throws -> Data = { try EncryptionPrimitives.random(count: 16) }) {
        let options = options.resolvingCompressionThreads()
        self.output = output
        self.outputURL = url
        self.format = format
        self.options = options
        self.tarWriter = tarWriter
        self.sevenZipWriter = sevenZipWriter
        precondition((1...DeflateBlock.size).contains(deflateBlockSize))
        zipWriter = format == .zip
            ? ZipWriter(output: output, url: url, options: options, deflateBlockSize: deflateBlockSize,
                        deflateEncoder: deflateEncoder, salt: zipSalt) : nil
        let candidates: [(any FormatWriter)?] = [zipWriter, tarWriter, sevenZipWriter, lhaWriter, appleArchiveWriter]
        let writers = candidates.compactMap { $0 }
        precondition(writers.count == 1)
        writer = writers[0]
    }

    deinit {
        writer.abort()
        try? output.close()
    }

    // writer が閉じた後も rewriter が自分の出力だけを片付けられるよう、descriptor を渡す。
    func duplicateOutput() throws -> FileHandle {
        let fd = fcntl(output.fileDescriptor, F_DUPFD_CLOEXEC, 0)
        guard fd >= 0 else {
            let code = errno
            ArchiveOwnedFile.remove(url: outputURL, descriptor: output.fileDescriptor)
            throw WriterError.io(operation: "dup writer output", code: code)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// options を検証してから O_EXCL で出力を新規作成する。
    public static func create(
        url: URL, format: ArchiveFormat = .zip, options: WriterOptions = WriterOptions()
    ) throws -> ArchiveWriter {
        let options = options.resolvingCompressionThreads()
        // 従来の検証順を保ち、実際の切断幅は内側で既知サイズに合わせる。
        if format == .tarXZ || (format == .sevenZip && options.sevenZipMethod == .lzma2) {
            _ = try LZMAWriterConfiguration(options: options)
        }
        return try create(url: url, format: format, options: options, lzmaChunkSize: nil)
    }

    // 小さい入力でも複数 chunk と待機中の失敗を検証できるようにする。
    static func create(
        url: URL, format: ArchiveFormat, options: WriterOptions = WriterOptions(),
        deflateBlockSize: Int = DeflateBlock.size,
        deflateEncoder: @escaping DeflateBlock.Encoder = DeflateBlock.encode,
        bzip2Encoder: ParallelBzip2Compressor.Encoder? = nil,
        zipSalt: @escaping () throws -> Data = { try EncryptionPrimitives.random(count: 16) },
        lzmaChunkSize: Int?,
        xzPackingSize: Int? = nil,
        lzmaEncoder: LZMA2ChunkPipeline<Void>.Encoder? = nil,
        lh5Encoder: (@Sendable (Data) throws -> Data)? = nil
    ) throws -> ArchiveWriter {
        try FileRead.validateFileURL(url)
        let options = options.resolvingCompressionThreads()
        try options.validate(for: format)
        try Task.checkCancellation()
        let compressor: (any TarCompressor)?
        switch format {
        case .tarGzip:
            compressor = try GzipCompressor(level: options.deflateLevel, threads: options.resolvedCompressionThreads,
                                            blockSize: min(deflateBlockSize, options.deflatePieceSize), encoder: deflateEncoder)
        case .tarBzip2:
            compressor = try ParallelBzip2Compressor(level: options.bzip2Level, threads: options.resolvedCompressionThreads,
                                                     encoder: bzip2Encoder)
        case .tarXZ:
            let configuration = try LZMAWriterConfiguration(options: options)
            compressor = try ParallelXZCompressor(threads: configuration.threads,
                chunkSize: lzmaChunkSize ?? configuration.pieceSize, packingSize: xzPackingSize, allowsLightChunks: configuration.properties == nil,
                assistance: lzmaEncoder == nil ? configuration : nil, encoder: lzmaEncoder ?? configuration.encoder)
        case .tarZstd, .tarLZMA, .tarLzip, .tarLZ4, .tarBrotli, .tarLZFSE, .tarCompress:
            compressor = try StreamCompressor.make(format: format, options: options)
        default: compressor = nil
        }
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666) } ?? -1
        }
        guard fd >= 0 else { throw WriterError.io(operation: "create", code: errno) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let tar = format.isTar
            ? TarWriter(output: handle, url: url, compressor: compressor,
                        usesCompressionHeuristic: format == .tarXZ && options.usesDefaultLZMAHeuristic) : nil
        let sevenZip = format == .sevenZip
            ? try SevenZipWriter(output: handle, url: url, options: options,
                             chunkSize: lzmaChunkSize, encoder: lzmaEncoder) : nil
        let lha = format == .lha ? LHAWriter(output: handle, url: url,
                                            threads: options.resolvedCompressionThreads,
                                            method: options.lhaMethod, level: options.lhaLevel, encoder: lh5Encoder) : nil
        let appleArchive = format == .appleArchive
            ? try AppleArchiveWriter(output: handle, url: url, threads: options.resolvedCompressionThreads) : nil
        return ArchiveWriter(output: handle, url: url, format: format, options: options,
                             tarWriter: tar, sevenZipWriter: sevenZip, lhaWriter: lha,
                             appleArchiveWriter: appleArchive,
                             deflateBlockSize: deflateBlockSize, deflateEncoder: deflateEncoder, zipSalt: zipSalt)
    }

    /// ディレクトリは名前順で再帰追加する。symlink は辿らず target path を保存する。
    /// LHA は通常ファイルとディレクトリのみ対応し、symlink は拒否する。
    public func add(contentsOf url: URL, as path: String) throws {
        try add(contentsOf: url, as: path, ownerIDs: nil)
    }

    /// 通常ファイルの読取 byte を同期通知する。directory は名前順に事前走査して total を固定する。
    /// 圧縮の完了前に (total, total) になることがある。残りは finishAdditions が報告する。
    public func add(contentsOf url: URL, as path: String,
                    progress: ((ArchiveUpdater.CommitProgress) throws -> Void)?) throws {
        try add(contentsOf: url, as: path, ownerIDs: nil, progress: progress)
    }

    // test seam: 通常の source 読取と stat 検査を共有し、読取中の変更も決定的に検証できる。
    func add(contentsOf url: URL, as path: String, read: (FileHandle, Int) throws -> Data) throws {
        try performAddition { try addDisk(url, as: path, read: read) }
    }

    func add(contentsOf url: URL, as path: String, ownerIDs: ArchiveOwnerIDs?, expected: DiskSignature? = nil,
             progress: ((ArchiveUpdater.CommitProgress) throws -> Void)? = nil) throws {
        try performAddition {
            try validateOwnerIDs(ownerIDs)
            try addDisk(url, as: path, ownerIDs: ownerIDs, expected: expected, progress: progress) {
                try FileRead.readChunk($0.fileDescriptor, upTo: $1)
            }
        }
    }

    func add(contentsOf url: URL, as path: String, ownerIDs: ArchiveOwnerIDs?, expected: DiskSignature,
             meter: CommitProgressMeter?) throws {
        try performAddition {
            try validateOwnerIDs(ownerIDs)
            try addDisk(url, as: path, ownerIDs: ownerIDs, expected: expected, meter: meter) {
                try FileRead.readChunk($0.fileDescriptor, upTo: $1)
            }
        }
    }

    private func validateOwnerIDs(_ ids: ArchiveOwnerIDs?) throws {
        if ids != nil, format == .sevenZip || format == .lha { throw WriterError.unsupportedOption("ownerIDs") }
    }

    /// 明示的な空ディレクトリ。mode は 0755、mtime は現在時刻。
    public func addDirectory(_ path: String) throws {
        try addDirectory(path, modificationDate: nil, ownerIDs: nil)
    }

    func addDirectory(_ path: String, modificationDate: Date?, ownerIDs: ArchiveOwnerIDs?) throws {
        try performAddition {
            try validateOwnerIDs(ownerIDs)
            try addEntry(path: path, mode: FileMode.defaultDirectory, size: 0, date: modificationDate ?? Date(), atime: nil,
                         owners: ownerIDs.map { ($0.user, $0.group) }) { _ in Data() }
        }
    }

    /// メモリ上の内容を追加する。mode の既定は 0644。日付は秒単位に切り捨てる。
    /// ZIP は符号付き 32 bit 秒、tar と Apple Archive は符号付き 64 bit 秒に収まらない日付を拒否する。
    /// 7z は Windows FILETIME に収まらない日付を拒否する。
    /// LHA は符号なし 32 bit Unix 秒に収まらない日付と CP932 に往復できない名前を拒否する。
    public func add(
        data: Data, as path: String, modificationDate: Date? = nil, permissions: UInt16? = nil
    ) throws {
        try add(data: data, as: path, modificationDate: modificationDate, permissions: permissions, meter: nil)
    }

    func add(data: Data, as path: String, modificationDate: Date?, permissions: UInt16?, meter: CommitProgressMeter?) throws {
        try performAddition {
            var offset = 0
            try addEntry(
                path: path, mode: FileMode.regular | ((permissions ?? 0o644) & 0o7777), size: UInt64(data.count),
                date: modificationDate ?? Date(), atime: nil, owners: nil
            ) { requested in
                let count = min(requested, data.count - offset)
                try meter?.advance(UInt64(count))
                defer { offset += count }
                return data.subdata(in: (data.startIndex + offset)..<(data.startIndex + offset + count))
            }
        }
    }

    var pendingInputBytes: UInt64 { writer.pendingInputBytes }

    /// 受取済みの入力を出力し、追加を閉じる。終端は finish() が書く。
    /// total は呼出し時の待ちの入力 byte で、maximumPendingInputBytes(for:) 以下。
    /// 二度目は (0, 0) を二度通知する。閉じた後の誤った追加で writer は失敗状態にならない。
    public func finishAdditions(progress: ((ArchiveUpdater.CommitProgress) throws -> Void)?) throws {
        try perform {
            additionsClosed = true
            let meter = progress.map { CommitProgressMeter(total: pendingInputBytes, progress: $0) }
            try meter?.start()
            // 開始の通知の中で取り消された・失敗した writer は、待ちの入力を出力しない。
            guard state == .writing else { throw WriterError.invalidState }
            try Task.checkCancellation()
            try drainAdditions(meter: meter)
            // 最後の通知の時点で、溜めた出力も書き終えている。
            try writer.flushOutput()
            try meter?.finish()
        }
    }

    /// updater が commit の進捗と同じ meter で待ちの入力を出力する。失敗すれば公開の入口と同じく失敗状態になる。
    func finishAdditions(meter: CommitProgressMeter?) throws {
        try perform {
            additionsClosed = true
            try drainAdditions(meter: meter)
        }
    }

    // 失敗状態への遷移と出力の始末は、呼出側の perform が行う。
    private func drainAdditions(meter: CommitProgressMeter?) throws {
        try writer.finishAdditions(didEmit: meter.map { meter in { try meter.advance($0) } })
    }

    private func performAddition(_ body: () throws -> Void) throws {
        guard !additionsClosed else { throw WriterError.invalidState }
        // 末尾追加の通知の中から項目別に追加しても、外側の一括追加の項目として溜めず、その呼出しで書き終える。
        let appender = tarWriter?.observesWrites == true ? tarWriter : nil, outer = appender?.additionAttribution
        appender?.additionAttribution = nil
        defer { appender?.additionAttribution = outer }
        try perform(body)
    }

    // updater も同じ追加処理を使う。既存名は衝突検査にだけ使い、保存 byte は変更しない。
    func prepareAppend(at offset: UInt64, existingPaths: [(String, Bool)], recordBase: UInt64? = nil) throws {
        try zipWriter?.flushOutput()
        try output.seek(toOffset: offset)
        zipWriter?.prepareAppend(at: offset, recordBase: recordBase)
        replaceExistingPaths(existingPaths)
    }

    // 削除・改名を予約した後の add も、予約済みの名前集合で衝突を検査する。
    func replaceExistingPaths(_ paths: [(String, Bool)]) {
        names.removeAll(keepingCapacity: true)
        files.removeAll(keepingCapacity: true)
        requiredDirectories.removeAll(keepingCapacity: true)
        for (name, directory) in paths + appendedPaths + pendingBatch.map({ ($0.name, $0.mode.isDirectoryMode) }) {
            let key = name.hasSuffix("/") ? String(name.dropLast()) : name
            names.insert(key)
            if !directory { files.insert(key) }
            var prefix = ""
            for component in Self.pathComponents(key).dropLast() {
                prefix += prefix.isEmpty ? String(component) : "/" + component
                requiredDirectories.insert(prefix)
            }
        }
    }

    /// 形式ごとの終端 record を書き、出力を閉じる。成功後の再呼出しは何もしない。
    public func finish() throws {
        if state == .finished { return }
        try perform {
            try writer.finish()
            state = .finished
        }
    }

    // 旧 CD は一定量ずつ原本から運ぶ。local/central/EOCD の生成は writer と完全に共有する。
    func drainAppendedRecords() throws -> ZipWriter.AppendedRecords {
        var appended: ZipWriter.AppendedRecords = ([], 0)
        try perform { appended = try requireZipWriter().drainAppendedRecords() }
        return appended
    }

    // updater の末尾追加の入口。形式の writer に offset から書かせ、既存名は衝突検査にだけ使う。
    // 追加を閉じるのは endAppendedMembers（tar / LHA）と endSevenZipEntries（7z）。終端は updater が書く。
    static func tarAppend(output: FileHandle, url: URL, at offset: UInt64, options: WriterOptions,
                          existingPaths: [(String, Bool)], recordsMemberLayout: Bool = false,
                          willWrite: ((Int) throws -> Void)? = nil) throws -> ArchiveWriter {
        let tar = TarWriter(output: output, url: url, compressor: nil, startPosition: offset,
                            recordsMemberLayout: recordsMemberLayout, observesWrites: true, willWrite: willWrite)
        let writer = ArchiveWriter(output: output, url: url, format: .tar, options: options, tarWriter: tar)
        try writer.prepareAppend(at: offset, existingPaths: existingPaths)
        return writer
    }

    static func lhaAppend(output: FileHandle, url: URL, at offset: UInt64, options: WriterOptions,
                          existingPaths: [(String, Bool)],
                          encoder: (@Sendable (Data) throws -> Data)?) throws -> ArchiveWriter {
        let lha = LHAWriter(output: output, url: url, threads: options.resolvedCompressionThreads,
                            method: options.lhaMethod, level: options.lhaLevel,
                            recordsMembers: true, encoder: encoder)
        let writer = ArchiveWriter(output: output, url: url, format: .lha, options: options, lhaWriter: lha)
        try writer.prepareAppend(at: offset, existingPaths: existingPaths)
        return writer
    }

    static func sevenZipAppend(output: FileHandle, url: URL, at offset: UInt64,
                               options: WriterOptions, existingPaths: [(String, Bool)]) throws -> ArchiveWriter {
        let sevenZip = try SevenZipWriter(output: output, url: url, options: options, startPosition: offset)
        let writer = ArchiveWriter(output: output, url: url, format: .sevenZip,
                                   options: options, sevenZipWriter: sevenZip)
        try writer.prepareAppend(at: offset, existingPaths: existingPaths)
        return writer
    }

    /// tar / LHA の末尾追加を閉じ、最後の member の直後の位置を返す。終端は書かない。
    func endAppendedMembers() throws -> UInt64 {
        var end: UInt64 = 0
        try perform {
            switch writer {
            case let tarWriter as TarWriter: end = try tarWriter.endMembers()
            case let lhaWriter as LHAWriter: end = try lhaWriter.endMembers()
            default: throw WriterError.invalidState
            }
            state = .finished
        }
        return end
    }

    // tarAppend(recordsMemberLayout: true) と lhaAppend が記録した追加 member。endAppendedMembers の後に読む。
    var appendedTarMemberLayouts: [(groupStart: UInt64, dataStart: UInt64, end: UInt64)] { tarWriter?.memberLayouts ?? [] }
    var appendedLHAMemberRecords: [LHAWriter.MemberRecord] { (writer as? LHAWriter)?.memberRecords ?? [] }

    func endSevenZipEntries() throws -> [SevenZipWriter.AppendedEntry] {
        var records: [SevenZipWriter.AppendedEntry] = []
        try perform {
            guard let sevenZipWriter else { throw WriterError.invalidState }
            records = try sevenZipWriter.endEntries()
            state = .finished
        }
        return records
    }

    func finish(existingCount: UInt64, comment: Data,
                progress: ((UInt64, Int) throws -> Void)? = nil,
                copyCentral: (_ emit: (Data) throws -> Void) throws -> Void) throws {
        if state == .finished { return }
        try perform {
            try requireZipWriter().finish(existingCount: existingCount, comment: comment, progress: progress, copyCentral: copyCentral)
            state = .finished
        }
    }

    private func requireZipWriter() throws -> ZipWriter {
        guard let zipWriter else { throw WriterError.invalidState }
        return zipWriter
    }

    private func perform(_ body: () throws -> Void) throws {
        guard state == .writing else { throw WriterError.invalidState }
        do {
            try Task.checkCancellation()
            try autoreleasepool { try body() }
            // tar は項目をまたいで溜めるので、ここで書くのは ZIP だけ。
            try zipWriter?.flushOutput()
        } catch {
            state = .failed
            writer.abort()
            try? output.close()
            throw error
        }
    }

    private func addDisk(_ url: URL, as path: String, ownerIDs: ArchiveOwnerIDs? = nil,
                         expected: DiskSignature? = nil,
                         progress: ((ArchiveUpdater.CommitProgress) throws -> Void)? = nil,
                         meter suppliedMeter: CommitProgressMeter? = nil, sourceFailure: ((URL) -> Void)? = nil,
                         read: (FileHandle, Int) throws -> Data) throws {
        do {
            try Task.checkCancellation()
            try FileRead.validateFileURL(url)
            var info = stat()
            let status = url.withUnsafeFileSystemRepresentation { pointer in
                pointer.map { lstat($0, &info) } ?? -1
            }
            guard status == 0 else { throw WriterError.io(operation: "lstat", code: errno) }
            if let expected, !expected.matches(info) { throw WriterError.sourceChanged(url.path) }
            guard try !isOutputFile(info, url: url) else {
                throw WriterError.invalidPath("source contains output archive")
            }
            let session: CommitProgressMeter?
            if let progress {
                let total = try Self.inputByteCount(url, info: info, sourceFailure: sourceFailure)
                session = CommitProgressMeter(total: total, progress: progress)
                try session?.start()
            } else { session = nil }
            let meter = session ?? suppliedMeter
            let date = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))
            let atime = Date(timeIntervalSince1970: Double(info.st_atimespec.tv_sec))
            let owners = ownerIDs.map { ($0.user, $0.group) } ?? (options.preserveOwnerIDs ? (info.st_uid, info.st_gid) : nil)
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                try addEntry(path: path, mode: UInt16(info.st_mode), size: 0, date: date, atime: atime, owners: owners) { _ in Data() }
                try addDirectoryChildren(url, as: path, ownerIDs: ownerIDs, meter: meter, sourceFailure: sourceFailure, read: read)
            case S_IFLNK:
                var payload = try url.withUnsafeFileSystemRepresentation { pointer in
                    guard let pointer else { throw WriterError.io(operation: "readlink", code: errno) }
                    return try Self.symlinkTarget(at: pointer, url: url)
                }
                try addEntry(path: path, mode: FileMode.defaultSymlink, size: UInt64(payload.count), date: date, atime: atime,
                             owners: owners) { _ in
                    defer { payload = Data() }
                    return payload
                }
            case S_IFREG:
                try addRegularFile(url, as: path, info: info, date: date, atime: atime, owners: owners, meter: meter, read: read)
            default:
                throw WriterError.unsupportedFileType(url.path)
            }
            try session?.finish()
        } catch { sourceFailure?(url); throw error }
    }

    // directory の子と名前を名前順に返す。追加と進捗の事前走査は、同じ子を同じ順で訪れる。
    private static func sortedChildren(of url: URL) throws -> [(url: URL, name: String)] {
        try autoreleasepool {
            // 名前は一度だけ取得し、ソート中の Foundation 呼出しを避ける。
            try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                .map { child in autoreleasepool {
                    var name = child.lastPathComponent
                    name.makeContiguousUTF8()
                    return (url: child, name: name)
                } }
                .sorted(by: { $0.name < $1.name })
        }
    }

    // 子を名前順に addDisk へ渡す。
    private func addDirectoryChildren(_ url: URL, as path: String, ownerIDs: ArchiveOwnerIDs?, meter: CommitProgressMeter?,
                                      sourceFailure: ((URL) -> Void)?, read: (FileHandle, Int) throws -> Data) throws {
        let base = path.hasSuffix("/") ? String(path.dropLast()) : path
        for child in try Self.sortedChildren(of: url) {
            try autoreleasepool {
                try attributingBufferedWrites(to: child.url) {
                    try addDisk(child.url, as: base + "/" + child.name, ownerIDs: ownerIDs, meter: meter, sourceFailure: sourceFailure, read: read)
                }
            }
        }
    }

    // 書込を溜めるのは圧縮しない tar だけ。一括追加した folder の溜めた分が書けない時、sourceURL は最初の byte を渡した子孫になる。
    // 項目別の追加に帰属先は無く、失敗を包まない。
    private func attributingBufferedWrites(to url: URL, _ body: () throws -> Void) throws {
        guard format == .tar, let attribution = tarWriter?.additionAttribution else { return try body() }
        var addition = attribution.addition
        addition.source = .contents(of: url)
        try attributing(to: .init(index: attribution.index, addition: addition), body)
    }

    // lstat 済みの通常ファイルを開いて追加する。open 後と読取後の fstat が lstat の結果と違えば sourceChanged。
    private func addRegularFile(_ url: URL, as path: String, info: stat, date: Date, atime: Date, owners: (UInt32, UInt32)?,
                                meter: CommitProgressMeter?, read: (FileHandle, Int) throws -> Data) throws {
        // lstat と open の間に symlink へ置換されても辿らない。
        let fd = url.withUnsafeFileSystemRepresentation { pointer in
            pointer.map { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { throw WriterError.io(operation: "open source", code: errno) }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        let signature = DiskSignature(info)
        var opened = stat()
        guard fstat(fd, &opened) == 0 else { throw WriterError.io(operation: "fstat source", code: errno) }
        guard signature.matches(opened), info.st_size >= 0 else { throw WriterError.sourceChanged(url.path) }
        let hardLink = try tarWriter?.hardLinkTarget(device: Int64(info.st_dev), inode: UInt64(info.st_ino),
                                                    signature: Self.linkSignature(info))
        if let meter {
            try addEntry(path: path, mode: UInt16(info.st_mode), size: UInt64(info.st_size), date: date, atime: atime,
                         owners: owners, hardLink: hardLink) {
                let bytes = try read(input, $0)
                try meter.advance(UInt64(bytes.count))
                return bytes
            }
        } else {
            try addEntry(path: path, mode: UInt16(info.st_mode), size: UInt64(info.st_size), date: date, atime: atime,
                         owners: owners, hardLink: hardLink) { try read(input, $0) }
        }
        var after = stat()
        guard fstat(fd, &after) == 0 else { throw WriterError.io(operation: "fstat after read", code: errno) }
        // Finder tag や LaunchServices の xattr 更新でも変わるため ctime は比較しない。
        guard signature.matches(after) else { throw WriterError.sourceChanged(url.path) }
        if info.st_nlink > 1, hardLink == nil, let tarWriter {
            tarWriter.rememberHardLink(device: Int64(info.st_dev), inode: UInt64(info.st_ino),
                                      signature: Self.linkSignature(info),
                                      path: try Self.normalizedPath(path, directory: false, format: format))
        }
    }

    // source が書込み中の出力そのものか。仮 inode の FAT / exFAT では path と descriptor で照合する。
    private func isOutputFile(_ info: stat, url: URL) throws -> Bool {
        var destination = stat()
        guard fstat(output.fileDescriptor, &destination) == 0 else { throw WriterError.io(operation: "fstat output", code: errno) }
        return ArchiveOwnedFile.hasAssignedInode(destination.st_ino)
            ? info.st_dev == destination.st_dev && info.st_ino == destination.st_ino
            : ArchiveOwnedFile.matches(url: url, descriptor: output.fileDescriptor)
    }

    // readlink は NUL を付けない。target を UTF-8 へ再符号化せず byte のまま返す。
    // PATH_MAX に収まらない target は読取中の変更とみなす。
    private static func symlinkTarget(at path: UnsafePointer<CChar>, url: URL) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = readlink(path, &buffer, buffer.count)
        guard count >= 0 else { throw WriterError.io(operation: "readlink", code: errno) }
        guard count < buffer.count else { throw WriterError.sourceChanged(url.path) }
        return Data(buffer.prefix(count))
    }

    // open はせず、追加と同じ名前順で lstat する。symlink の target は数えない。
    static func inputByteCount(_ url: URL) throws -> UInt64 {
        var info = stat()
        try FileRead.validateFileURL(url)
        guard lstat(url.path, &info) == 0 else { throw WriterError.io(operation: "lstat", code: errno) }
        return try inputByteCount(url, info: info)
    }

    private static func inputByteCount(_ url: URL, info: stat, sourceFailure: ((URL) -> Void)? = nil) throws -> UInt64 {
        func walk(_ url: URL, info: stat) throws -> UInt64 {
            do {
                try Task.checkCancellation()
                if info.st_mode & S_IFMT == S_IFREG { return UInt64(max(0, info.st_size)) }
                guard info.st_mode & S_IFMT == S_IFDIR else { return 0 }
                var total: UInt64 = 0
                for child in try sortedChildren(of: url) {
                    try autoreleasepool {
                        var childInfo = stat()
                        guard lstat(child.url.path, &childInfo) == 0 else {
                            let code = errno
                            sourceFailure?(child.url)
                            throw WriterError.io(operation: "lstat", code: code)
                        }
                        total = try checkedAdd(total, walk(child.url, info: childInfo))
                    }
                }
                return total
            } catch { sourceFailure?(url); throw error }
        }
        let total = try walk(url, info: info)
        if info.st_mode & S_IFMT == S_IFDIR { try testingAfterPreWalk?() }
        return total
    }

    func reserveEntryName(_ path: String, directory: Bool) throws -> String {
        let name = try Self.normalizedPath(path, directory: directory, format: format)
        let key = directory ? String(name.dropLast()) : name
        try existingPathCheck?(name, directory)
        guard names.insert(key).inserted else {
            throw WriterError.duplicatePath(name)
        }
        // file とその子を同居させない。後から親 directory を明示追加することは許す。
        guard directory || !requiredDirectories.contains(key) else { throw WriterError.invalidPath(name) }
        var prefix = ""
        for component in Self.pathComponents(key).dropLast() {
            prefix += prefix.isEmpty ? String(component) : "/" + component
            guard !files.contains(prefix) else { throw WriterError.invalidPath(name) }
            requiredDirectories.insert(prefix)
        }
        if !directory { files.insert(key) }
        return name
    }

    // rewriter は展開 stream を同じ serializer に渡す。失敗時の破棄は呼出側が行う。
    func addEntry(
        path: String, mode: UInt16, size: UInt64, date: Date, atime: Date?, owners: (UInt32, UInt32)?,
        hardLink: String? = nil,
        read: (Int) throws -> Data
    ) throws {
        guard state == .writing, !additionsClosed else { throw WriterError.invalidState }
        let directory = mode.isDirectoryMode
        let name = try reserveEntryName(path, directory: directory)
        try addReservedEntry(name: name, mode: mode, size: size, date: date, atime: atime,
                             owners: owners, hardLink: hardLink, read: read)
    }

    // 形式ごとに受け取る情報が違う。予約済みの名前を渡し、成功した名前を appendedPaths に記録する。
    private func addReservedEntry(name: String, mode: UInt16, size: UInt64, date: Date, atime: Date?,
                                  owners: (UInt32, UInt32)?, hardLink: String?, read: (Int) throws -> Data) throws {
        switch writer {
        case let tarWriter as TarWriter:
            try tarWriter.add(name: name, mode: mode, size: size, date: date, owners: owners, hardLink: hardLink, read: read)
        case let appleArchiveWriter as AppleArchiveWriter:
            try appleArchiveWriter.add(name: name, mode: mode, size: size, date: date, owners: owners, read: read)
        case let sevenZipWriter as SevenZipWriter:
            try sevenZipWriter.add(name: name, mode: mode, size: size, date: date, read: read)
        case let lhaWriter as LHAWriter:
            try lhaWriter.add(name: name, mode: mode, size: size, date: date, read: read)
        default:
            try requireZipWriter().add(name: name, mode: mode, size: size, date: date, atime: atime, owners: owners, read: read)
        }
        appendedPaths.append((name, mode.isDirectoryMode))
    }

    private static func linkSignature(_ info: stat) -> [Int64] {
        // 同じ inode が後から変更されていれば、古い payload への hard link に置き換えない。
        // Finder tag や LaunchServices の xattr 更新でも変わるため ctime は比較しない。
        [info.st_size, Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec),
         Int64(info.st_mode)]
    }

    // 結合文字が / と同じ grapheme に入ることがある。filesystem の区切りは byte なので utf8 で分ける。
    static func pathComponents(_ path: String, omittingEmptySubsequences: Bool = true) -> [String] {
        path.utf8.split(separator: 47, omittingEmptySubsequences: omittingEmptySubsequences)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    static func normalizedPath(_ path: String, directory: Bool, format: ArchiveFormat) throws -> String {
        var name = path.precomposedStringWithCanonicalMapping
        if directory && !name.hasSuffix("/") { name += "/" }
        let body = directory ? String(name.dropLast()) : name
        let components = pathComponents(body, omittingEmptySubsequences: false)
        // tar と Apple Archive は POSIX のパスを使う。ZIP / 7z / LHA は Windows 向けの制約を保つ。
        guard !body.isEmpty, !body.utf8.contains(0),
              format.isTar || format == .appleArchive || (!body.utf8.contains(92) && !body.utf8.contains(58)),
              components.count <= ReadLimits().maxPathComponentCount,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              name.utf8.count <= Int(UInt16.max) else { throw WriterError.invalidPath(path) }
        return name
    }
}

// additionFailure と同じ分類。一括追加が、先に受け取った項目の失敗を確かめるかどうかに使う。
extension Error {
    /// 取消しと events の throw。呼出側が止めたので、他の項目の失敗を探さない。
    var isCallerAbort: Bool { self is CancellationError || self is AdditionEventFailure }
    /// additionFailure が包まずに返す error。呼出側の中止か、帰属の決まった項目の失敗。
    var isAdditionPassthrough: Bool { isCallerAbort || self is ArchiveAdditionError }
}

// 全ての名前の予約と出力は呼出側。worker は検証済みの内容だけを返す。
extension ArchiveWriter {
    private struct BatchEntry {
        let index: Int
        let addition: ArchiveAddition
        let name: String
        let mode: UInt16
        let size: UInt64
        let date: Date
        let atime: Date?
        let owners: (UInt32, UInt32)?
        let hardLink: String?
        let inline: Data
        let zip: ZipRecords.Entry?
        // ZIP の経路。準備で一度だけ決め、投入と受取も同じ値を読む。
        let route: ZipWriter.EntryRoute?
        /// ZIP の一つの job か block の上限を超え、stream・片・複数の block で窓へ渡す項目。
        var exceedsSingleBlock: Bool { route.map { size > UInt64($0.singleBlockLimit) } ?? false }
        var inputBytes: UInt64 { mode.isRegularFileMode ? size : 0 }
        var attribution: AdditionAttribution { AdditionAttribution(index: index, addition: addition) }
    }

    private enum BatchPreparation {
        // pipeline に渡す項目。job は worker が読む通常ファイルにだけある。
        case entry(BatchEntry, FileJob?)
        // directory・項目窓を超える他 codec・ZipCrypto の通常ファイルは項目別の addDisk へ戻す。
        case fallBackToDisk(URL, DiskSignature)
    }
    private struct BatchSourceIdentity: Hashable {
        let device: Int64
        let inode: UInt64
    }

    // 名前の予約・通知・準備の失敗は元のindexに残し、単一streamの最長入力だけを先行する。
    // 事前走査の失敗はここでは報告せず、従来のprepareBatchEntryで再検査する。
    private func earlyBatchSource(_ additions: [ArchiveAddition], expected: [DiskSignature?]?,
                                   limiter: SourcePrefetchLimiter) throws -> (file: FileJob, info: stat)? {
        guard !Self.testingDisablesEarlyLongPoles, options.resolvedCompressionThreads >= 4,
              zipWriter?.supportsEarlyEntry(name: "file", mode: FileMode.regular, size: .max) == true
                || sevenZipWriter?.supportsEarlyEntry(size: .max) == true else { return nil }
        var candidates: [(file: FileJob, info: stat)] = []
        var seen: Set<BatchSourceIdentity> = [], repeated: Set<BatchSourceIdentity> = []
        for (index, addition) in additions.enumerated() {
            try Task.checkCancellation()
            guard let url = addition.sourceURL, (try? FileRead.validateFileURL(url)) != nil else { continue }
            let path = url.withUnsafeFileSystemRepresentation { pointer in
                pointer.map { Array(UnsafeBufferPointer(start: $0, count: strlen($0) + 1)) } ?? []
            }
            var info = stat()
            guard !path.isEmpty, path.withUnsafeBufferPointer({ lstat($0.baseAddress!, &info) }) == 0 else { continue }
            // 再帰追加の中や別名の同一inodeを先に読むと、前方項目のZIP atimeも変わり得る。
            if info.st_mode & S_IFMT == S_IFDIR { return nil }
            guard info.st_mode & S_IFMT == S_IFREG else { continue }
            let identity = BatchSourceIdentity(device: Int64(info.st_dev), inode: UInt64(info.st_ino))
            if !seen.insert(identity).inserted { repeated.insert(identity) }
            guard info.st_size > 0,
                  expected?[index].map({ $0.matches(info) }) ?? true,
                  (try? isOutputFile(info, url: url)) == false else { continue }
            let size = UInt64(info.st_size)
            guard zipWriter?.supportsEarlyEntry(name: addition.path, mode: UInt16(info.st_mode), size: size) == true
                || sevenZipWriter?.supportsEarlyEntry(size: size) == true else { continue }
            candidates.append((FileJob(index: index, addition: addition, path: path, expected: DiskSignature(info),
                size: Int(size), deflate: false, limiter: limiter), info))
        }
        return candidates.filter { !repeated.contains(.init(device: Int64($0.info.st_dev), inode: UInt64($0.info.st_ino))) }
            .max { $0.info.st_size == $1.info.st_size ? $0.file.index > $1.file.index : $0.info.st_size < $1.info.st_size }
    }

    // 呼出しの thread で lstat と出力自身の検査を行い、名前を予約して BatchEntry と worker の読取 job を作る。
    private func prepareBatchEntry(index: Int, addition: ArchiveAddition, expected: DiskSignature?,
                                   limiter: SourcePrefetchLimiter, scanned: stat? = nil) throws -> BatchPreparation {
        var info = stat()
        var cPath: [CChar] = []
        var inline = Data()
        let date: Date
        let atime: Date?
        let mode: UInt16
        let size: UInt64
        let owners: (UInt32, UInt32)?
        // 拡張子は追加時の path で判定する。NFC にした予約後の名前でも結果は変わらない。
        let route: ZipWriter.EntryRoute?
        switch addition.source {
        case let .directory(explicitDate):
            date = explicitDate ?? Date(); atime = nil; mode = FileMode.defaultDirectory; size = 0
            route = zipWriter?.route(name: addition.path, mode: mode, size: size)
            owners = addition.ownerIDs.map { ($0.user, $0.group) }
        case let .contents(url):
            try FileRead.validateFileURL(url)
            cPath = url.withUnsafeFileSystemRepresentation { pointer in
                pointer.map { Array(UnsafeBufferPointer(start: $0, count: strlen($0) + 1)) } ?? []
            }
            try Self.testingBeforeLstat?(index, url)
            guard !cPath.isEmpty, cPath.withUnsafeBufferPointer({ lstat($0.baseAddress!, &info) }) == 0 else {
                throw WriterError.io(operation: "lstat", code: errno)
            }
            if let expected, !expected.matches(info) { throw WriterError.sourceChanged(url.path) }
            // early readで更新されたatimeをheaderへ持ち込まず、開始前の値を使う。
            if let scanned { info.st_atimespec = scanned.st_atimespec }
            guard try !isOutputFile(info, url: url) else { throw WriterError.invalidPath("source contains output archive") }
            mode = info.st_mode & S_IFMT == S_IFLNK ? FileMode.defaultSymlink : UInt16(info.st_mode)
            date = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))
            atime = Date(timeIntervalSince1970: Double(info.st_atimespec.tv_sec))
            owners = addition.ownerIDs.map { ($0.user, $0.group) }
                ?? (options.preserveOwnerIDs ? (info.st_uid, info.st_gid) : nil)
            let kind = info.st_mode & S_IFMT
            route = zipWriter?.route(name: addition.path, mode: mode, size: UInt64(max(0, info.st_size)))
            let threshold = route?.singleBlockLimit ?? DeflateBlock.size
            let stream = route?.supportsBatchStream == true
                || sevenZipWriter?.supportsStreamEntry(size: UInt64(max(0, info.st_size))) == true
                || sevenZipWriter?.hasEarlyEntry(index: index) == true
            if kind == S_IFDIR || (kind == S_IFREG && ((info.st_size > threshold && !stream) || zipWriter?.encryptsWithZipCrypto == true)) {
                return .fallBackToDisk(url, expected ?? DiskSignature(info))
            }
            if kind == S_IFLNK {
                inline = try cPath.withUnsafeBufferPointer { try Self.symlinkTarget(at: $0.baseAddress!, url: url) }
                size = UInt64(inline.count)
            } else if kind == S_IFREG, info.st_size >= 0 {
                size = UInt64(info.st_size)
            } else { throw WriterError.unsupportedFileType(url.path) }
        }
        let name = try reserveEntryName(addition.path, directory: mode.isDirectoryMode)
        var hardLink: String?
        if mode.isRegularFileMode, let tarWriter {
            hardLink = try tarWriter.hardLinkTarget(device: Int64(info.st_dev), inode: UInt64(info.st_ino),
                                                 signature: Self.linkSignature(info))
            if info.st_nlink > 1, hardLink == nil {
                tarWriter.rememberHardLink(device: Int64(info.st_dev), inode: UInt64(info.st_ino),
                                          signature: Self.linkSignature(info), path: name)
            }
        }
        let zip = try route.flatMap {
            try zipWriter?.makeEntry(name: name, mode: mode, size: size, date: date, atime: atime, owners: owners, method: $0.method)
        }
        let entry = BatchEntry(index: index, addition: addition, name: name, mode: mode, size: size,
                               date: date, atime: atime, owners: owners, hardLink: hardLink, inline: inline, zip: zip, route: route)
        let job = mode.isRegularFileMode ? FileJob(index: index, addition: addition, path: cPath,
            expected: DiskSignature(info), size: Int(size), deflate: route?.method == .deflate, limiter: limiter) : nil
        return .entry(entry, job)
    }

    // ZIP は圧縮窓、7z Copy・小項目と tar / LHA は有界の先読み窓へ渡す。
    private func submitBatchEntry(_ entry: BatchEntry, job: FileJob?,
                                  prefetch: OrderedChunkPipeline<FileJob, Prefetched, BatchEntry>?,
                                  emit: (ZipWriter.Tag, Prefetched?) throws -> Void,
                                  receiveStream: (BatchEntry, FileJob) throws -> Void,
                                  receive: (BatchEntry, Prefetched?) throws -> Void) throws {
        if let zipWriter {
            if let job, entry.exceedsSingleBlock {
                try zipWriter.submitLarge(entry.zip!, route: entry.route, file: job, attribution: entry.attribution, emit: emit)
            } else {
                try zipWriter.submit(job, entry: entry.zip!, route: entry.route, attribution: entry.attribution,
                                     weight: entry.inputBytes, emit: emit)
            }
        } else if let sevenZipWriter {
            if let job, sevenZipWriter.supportsStreamEntry(size: entry.size) || sevenZipWriter.hasEarlyEntry(index: entry.index) {
                try prefetch!.drain(emit: receive)
                try receiveStream(entry, job)
                return
            }
            if SevenZipWriter.prefetchesBatchEntry(size: entry.size, options: options) {
                try prefetch!.submit(job, tag: entry, weight: entry.inputBytes, emit: receive)
            } else {
                try prefetch!.drain(emit: receive)
                try receive(entry, job.map { try $0.run { _ in throw WriterError.invalidState } })
            }
        } else {
            try prefetch!.submit(job, tag: entry, weight: entry.inputBytes, emit: receive)
        }
    }

    /// 項目別 API と同じ byte を出力する、有界の並列先読み。
    /// ownerIDs と directory の日時を指定できる公開の入口。
    /// 名前の予約と通知は index 順。先行workerの失敗も最小の index に帰属し、events の throw と取消しは包まない。
    /// events は呼出しの thread で同期通知し、保持しない。
    /// 空配列は状態や取消しにかかわらず何もせず、events を通知せず、待ち入力も出力しない。
    /// finishAdditions / finish の動作と出力 byte は呼ばなかった場合と同じ。
    public func add(_ additions: [ArchiveAddition], events: ((ArchiveAdditionEvent) throws -> Void)?) throws {
        try add(additions, expected: nil, meter: nil, events: events)
    }

    func add(_ additions: [ArchiveAddition], expected: [DiskSignature?]?, meter: CommitProgressMeter?,
             events: ((ArchiveAdditionEvent) throws -> Void)?) throws {
        guard !additions.isEmpty else { return }
        guard !additionsClosed else { throw WriterError.invalidState }
        precondition(expected == nil || expected!.count == additions.count)
        let outer = sevenZipWriter?.batchCount ?? 1
        sevenZipWriter?.batchCount = additions.count
        defer { sevenZipWriter?.batchCount = outer }
        // 7z 以外の圧縮器は項目数を引数で受け取らないので、同じ値を TaskLocal でも渡す。
        try LZMAWriterConfiguration.$batchCount.withValue(additions.count) {
            try addBatch(additions, expected: expected, meter: meter, events: events)
        }
    }

    // stream worker の読取は通知を保持しない。完了した項目の順に、項目別の追加と同じ 4 MiB 間隔の通知を再現する。
    private func replayProgress(for entry: BatchEntry, events: ((ArchiveAdditionEvent) throws -> Void)?) throws {
        let progress = CommitProgressMeter(total: entry.inputBytes, progress: events.map { events in
            { try additionEvent(.progress(index: entry.index, $0), events) }
        })
        while progress.completed < entry.inputBytes {
            try progress.advance(min(CommitProgressMeter.notificationInterval, entry.inputBytes - progress.completed))
        }
        try progress.finish()
    }

    // 項目を受け取る間だけ、tar / 7z の writer に失敗の帰属先を持たせる。ZIP は引数で渡し、他の形式は使わない。
    // 通知の中の入れ子の追加から戻る時も、throw と取消しで抜ける時も、外側の値へ戻す。
    private func attributing(to attribution: AdditionAttribution, _ body: () throws -> Void) rethrows {
        let outer = tarWriter?.additionAttribution ?? sevenZipWriter?.additionAttribution
        func set(_ value: AdditionAttribution?) {
            tarWriter?.additionAttribution = value
            sevenZipWriter?.additionAttribution = value
        }
        set(attribution)
        defer { set(outer) }
        try body()
    }

    private func addBatch(_ additions: [ArchiveAddition], expected: [DiskSignature?]?, meter: CommitProgressMeter?,
                          events: ((ArchiveAdditionEvent) throws -> Void)?) throws {
        defer { sevenZipWriter?.clearBatchAttributions() }
        let limiter = SourcePrefetchLimiter(threads: options.resolvedCompressionThreads)
        let prefetch = format == .zip ? nil : OrderedChunkPipeline<FileJob, Prefetched, BatchEntry>(
            threads: options.resolvedCompressionThreads) { try $0.run { _ in throw WriterError.invalidState } }
        var blockProgress: CommitProgressMeter?
        var earlyFile: FileJob?
        func receive(_ entry: BatchEntry, _ result: Prefetched?) throws {
            do {
                try Task.checkCancellation()
                try additionEvent(.progress(index: entry.index, .init(completedBytes: 0, totalBytes: entry.inputBytes)), events)
                guard state == .writing, !additionsClosed else { throw WriterError.invalidState }
                if earlyFile?.index == entry.index { try earlyFile!.verifySource() }
                let data = result?.data ?? entry.inline
                if let zip = entry.zip, let zipWriter {
                    if let spool = result?.spool {
                        try zipWriter.emitComplete(zip, spool: spool, crc: result!.crc, attribution: entry.attribution, aes: result?.zipAES)
                    } else {
                        try zipWriter.emitComplete(zip, data: data, crc: result?.crc ?? updateCRC(0, data), attribution: entry.attribution, aes: result?.zipAES)
                    }
                    appendedPaths.append((entry.name, entry.mode.isDirectoryMode))
                } else if let sevenZipWriter {
                    try attributing(to: entry.attribution) {
                        try sevenZipWriter.add(name: entry.name, mode: entry.mode, date: entry.date,
                            prefetched: result ?? Prefetched(data: data, crc: updateCRC(0, data)))
                    }
                    appendedPaths.append((entry.name, entry.mode.isDirectoryMode))
                } else {
                    var offset = 0
                    try attributing(to: entry.attribution) {
                        try addReservedEntry(name: entry.name, mode: entry.mode, size: entry.size, date: entry.date,
                                             atime: entry.atime, owners: entry.owners, hardLink: entry.hardLink) { requested in
                            let count = min(requested, data.count - offset)
                            defer { offset += count }
                            if offset == 0, count == data.count { return data }
                            return data.subdata(in: offset..<(offset + count))
                        }
                    }
                }
                // 通知の時点と add の戻りでは実際の出力が揃っている。
                if events != nil || entry.index == additions.count - 1 {
                    try writer.flushOutput()
                }
                pendingBatch.removeFirst()
                do { try meter?.advance(entry.hardLink == nil ? entry.inputBytes : 0) }
                catch { throw AdditionEventFailure(underlying: error) }
                if entry.exceedsSingleBlock {
                    try replayProgress(for: entry, events: events)
                } else {
                    try additionEvent(.progress(index: entry.index, .init(completedBytes: entry.inputBytes, totalBytes: entry.inputBytes)), events)
                }
                try additionEvent(.didFinish(index: entry.index), events)
            } catch { throw additionFailure(error, index: entry.index, addition: entry.addition) }
        }
        func receiveStream(_ entry: BatchEntry, _ file: FileJob) throws {
            do {
                try Task.checkCancellation()
                try additionEvent(.progress(index: entry.index, .init(completedBytes: 0, totalBytes: entry.inputBytes)), events)
                guard state == .writing, !additionsClosed else { throw WriterError.invalidState }
                try attributing(to: entry.attribution) {
                    try sevenZipWriter!.add(name: entry.name, mode: entry.mode, date: entry.date, file: file)
                }
                // 長いworkerを先に投入してから入力の受取を確定し、同期の通知順を保つ。
                try sevenZipWriter!.drainPending()
                appendedPaths.append((entry.name, false))
                pendingBatch.removeFirst()
                do { try meter?.advance(entry.inputBytes) } catch { throw AdditionEventFailure(underlying: error) }
                try replayProgress(for: entry, events: events)
                try additionEvent(.didFinish(index: entry.index), events)
            } catch { throw additionFailure(error, index: entry.index, addition: entry.addition) }
        }
        // ZIP の pipeline は投入順に emit するので、一括追加の tag の帰属先は待ちの先頭の項目。
        func emit(_ tag: ZipWriter.Tag, _ result: Prefetched?) throws {
            if let attribution = tag.attribution {
                guard let entry = pendingBatch.first, entry.index == attribution.index else { throw WriterError.invalidState }
                do {
                    try tag.verification?.verifySource()
                    if let count = tag.inputBytes {
                        if tag.entry != nil {
                            blockProgress = CommitProgressMeter(total: entry.inputBytes, progress: events.map { events in
                                { try additionEvent(.progress(index: entry.index, $0), events) }
                            })
                            try blockProgress!.start()
                        }
                        try zipWriter!.emitDeflate(tag, result)
                        // XZの16 MiB片でも既存の4 MiBごとの進捗通知を保つ。
                        var remaining = count
                        while remaining > 0 {
                            let step = min(CommitProgressMeter.notificationInterval, remaining)
                            try blockProgress!.advance(step)
                            remaining -= step
                        }
                        if tag.crc != nil {
                            try zipWriter!.flushOutput()
                            appendedPaths.append((entry.name, false))
                            pendingBatch.removeFirst()
                            do { try meter?.advance(entry.inputBytes) }
                            catch { throw AdditionEventFailure(underlying: error) }
                            try blockProgress!.finish()
                            blockProgress = nil
                            try additionEvent(.didFinish(index: entry.index), events)
                        }
                    } else { try receive(entry, result) }
                } catch { throw additionFailure(error, index: entry.index, addition: entry.addition) }
            } else {
                try zipWriter!.emitDeflate(tag, result)
            }
        }
        func drain() throws {
            try zipWriter?.drain(emit: emit)
            try prefetch?.drain(emit: receive)
        }
        do {
            try performAddition {
                do {
                    // early workerより先に、以前の項目別エントリを確定する。
                    try zipWriter?.waitForCapacity(emit: emit)
                    let early = try earlyBatchSource(additions, expected: expected, limiter: limiter)
                    if let early {
                        earlyFile = early.file
                        try zipWriter?.startEarlyEntry(early.file)
                        try sevenZipWriter?.startEarlyEntry(early.file)
                    }
                    for (index, addition) in additions.enumerated() {
                        try autoreleasepool {
                            // 後続の willStart を通知する前に窓の空きを作る。
                            try zipWriter?.waitForCapacity(emit: emit)
                            try prefetch?.waitForCapacity(emit: receive)
                            do {
                                try additionEvent(.willStart(index: index), events)
                                try Task.checkCancellation()
                                guard state == .writing, !additionsClosed else { throw WriterError.invalidState }
                                try validateOwnerIDs(addition.ownerIDs)
                                let earlySource = early.flatMap { $0.file.index == index ? $0 : nil }
                                switch try prepareBatchEntry(index: index, addition: addition,
                                    expected: earlySource?.file.expected ?? expected?[index], limiter: limiter, scanned: earlySource?.info) {
                                case let .fallBackToDisk(url, signature):
                                    try drain()
                                    var failedSource: URL?
                                    do {
                                        try attributing(to: .init(index: index, addition: addition)) {
                                            try addDisk(url, as: addition.path, ownerIDs: addition.ownerIDs, expected: signature,
                                                        progress: events.map { events in { try additionEvent(.progress(index: index, $0), events) } },
                                                        meter: meter, sourceFailure: { if failedSource == nil { failedSource = $0 } }) {
                                                try FileRead.readChunk($0.fileDescriptor, upTo: $1)
                                            }
                                        }
                                        // ZIP の遅延 block の失敗も、この fallback 項目へ帰属させる。
                                        try zipWriter?.drain(emit: emit)
                                        try writer.flushOutput()
                                    } catch {
                                        if !error.isAdditionPassthrough { try sevenZipWriter?.drainPending() }
                                        throw additionFailure(error, index: index, addition: addition, sourceURL: failedSource)
                                    }
                                    try additionEvent(.didFinish(index: index), events)
                                case let .entry(entry, job):
                                    pendingBatch.append(entry)
                                    try submitBatchEntry(entry, job: job, prefetch: prefetch, emit: emit, receiveStream: receiveStream, receive: receive)
                                }
                            } catch {
                                if !error.isAdditionPassthrough {
                                    // 準備の失敗より前の worker の失敗を優先する。
                                    try drain()
                                }
                                if !error.isCallerAbort {
                                    // prefetch を受け取った先行folderの失敗も確認してから帰属させる。
                                    try sevenZipWriter?.drainPending()
                                }
                                throw additionFailure(error, index: index, addition: addition)
                            }
                        }
                    }
                    try drain()
                    try Task.checkCancellation()
                } catch {
                    var failure = error
                    if !error.isCallerAbort {
                        do { try sevenZipWriter?.drainPending() }
                        catch { failure = error }
                    }
                    limiter.cancel()
                    zipWriter?.abandonAndWait()
                    prefetch?.abandonAndWait()
                    pendingBatch.removeAll()
                    // 検証済みの前方の項目の write 失敗も、後方の source 失敗より優先する。
                    if let failed = failure as? ArchiveAdditionError { try zipWriter?.flushOutput(ifBufferedBefore: failed.index) }
                    if let failed = failure as? ArchiveAdditionError { try tarWriter?.flushOutput(ifBufferedBefore: failed.index) }
                    throw failure
                }
            }
        } catch let error as AdditionEventFailure { throw error.underlying }
    }
}
