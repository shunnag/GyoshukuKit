import Foundation

// 名前の正規化・衝突検査・ディスク探索は ArchiveWriter と共有する。
final class LHAWriter {
    private typealias Method = LHARecords.Method
    private let output: FileHandle
    private let url: URL
    private var finished = false
    private var aborted = false
    static let compressionChunkSize = 1 * 1024 * 1024
    private let threads: Int
    private let configuration: LH5Encoder.Configuration
    private let encoder: @Sendable (Data) throws -> Data
    private struct Pending {
        let entry: LHARecords.Entry
        let crc: UInt16
        let input: Data
        let directory: Bool
    }
    private let pipeline: OrderedChunkPipeline<Data, Data?, Pending>?
    private let entryPipeline: OrderedChunkPipeline<LHAEntryCompressionJob, LHAEncodedMember, LHARecords.Entry>?
    private let entryCancellation = CompressionCancellation()
    private var waitingMember: (entry: LHARecords.Entry, input: Data)?

    struct MemberRecord {
        let headerOffset: UInt64
        let headerLength: UInt64
        let dataLength: UInt64
        let method: String
        let rawName: Data
    }
    // 書いた member の位置と長さを memberRecords に残す。LHA の更新が自己検査に使う。
    private let recordsMembers: Bool
    private(set) var memberRecords: [MemberRecord] = []

    init(output: FileHandle, url: URL, threads: Int = 1,
         method: LHACompressionMethod = .lh5, level: Int = 6, recordsMembers: Bool = false,
         encoder: (@Sendable (Data) throws -> Data)? = nil) {
        precondition(WriterOptions.compressionThreadsRange.contains(threads))
        let configuration = LH5Encoder.Configuration(method: method, level: level)
        let encoder: @Sendable (Data) throws -> Data = encoder ?? { try LH5Encoder.encode($0, configuration: configuration) }
        self.output = output
        self.url = url
        self.threads = threads
        self.configuration = configuration
        self.recordsMembers = recordsMembers
        self.encoder = encoder
        pipeline = threads > 1 && method != .stored ? OrderedChunkPipeline(threads: threads) { input in
            let compressed = try encoder(input)
            return compressed.count < input.count ? compressed : nil
        } : nil
        let entryThreads = EntryCompressionConfiguration(lhaThreads: threads).threads
        let cancellation = entryCancellation
        entryPipeline = entryThreads > 1 && method != .stored ? OrderedChunkPipeline(threads: entryThreads) {
            try LHAEntryCompressor.encode($0, configuration: configuration, cancellation: cancellation)
        } : nil
    }

    deinit { abort() }

    var pendingInputBytes: UInt64 { (pipeline?.pendingInputBytes ?? 0) + (entryPipeline?.pendingInputBytes ?? 0) + UInt64(waitingMember?.input.count ?? 0) }

    func finishAdditions(didEmit: ((UInt64) throws -> Void)?) throws {
        try flushWaitingMember(didEmit: didEmit)
        try entryPipeline?.drain(didEmit: didEmit, emit: emitMember)
        try pipeline?.drain(didEmit: didEmit, emit: emit)
    }

    func add(name: String, mode: UInt16, size: UInt64, date: Date, read: (Int) throws -> Data) throws {
        guard !finished, !aborted else { throw WriterError.invalidState }
        try Task.checkCancellation()
        let entry = try LHARecords.Entry(name: name, mode: mode, size: size, date: date)
        if configuration.method == .stored {
            try addStored(entry: entry, name: name, size: size, read: read)
            return
        }
        if let entryPipeline, size <= EntryCompressionConfiguration.inputLimit,
           size > Self.compressionChunkSize || waitingMember != nil || entryPipeline.pendingCount > 0 {
            try pipeline?.drain(emit: emit)
            if let waitingMember {
                self.waitingMember = nil
                try submitMember(waitingMember.entry, input: waitingMember.input)
            }
            try entryPipeline.waitForCapacity(emit: emitMember)
            var input = Data()
            input.reserveCapacity(Int(size))
            while input.count < Int(size) {
                try Task.checkCancellation()
                let count = min(IOChunk.size, Int(size) - input.count)
                let bytes = try read(count)
                guard !bytes.isEmpty, bytes.count <= count else { throw WriterError.sourceChanged(name) }
                input.append(bytes)
            }
            guard try read(1).isEmpty else { throw WriterError.sourceChanged(name) }
            // 次の member が分かるまで一つだけ保留し、単独なら全ての並列数を片に使う。
            if size > Self.compressionChunkSize, entryPipeline.pendingCount == 0 {
                waitingMember = (entry, input)
            } else { try submitMember(entry, input: input) }
            return
        }
        if size > Self.compressionChunkSize {
            try flushWaitingMember()
            try entryPipeline?.drain(emit: emitMember)
            try pipeline?.drain(emit: emit)
            try addStreamed(entry: entry, name: name, size: size, read: read)
            return
        }
        try pipeline?.waitForCapacity(emit: emit)
        // member 単位で保持し、圧縮で増える場合は原本を -lh0- として保存する。
        // ヘッダーには確定サイズと CRC が必要なので、失敗し得る読み取りも先に済ませる。
        var input = Data()
        var remaining = size
        var crc: UInt16 = 0
        while remaining > 0 {
            try Task.checkCancellation()
            let requested = Int(min(UInt64(IOChunk.size), remaining))
            let chunk = try read(requested)
            guard !chunk.isEmpty, chunk.count <= requested else { throw WriterError.sourceChanged(name) }
            input.append(chunk)
            crc = LHACRC16.update(crc, chunk)
            remaining -= UInt64(chunk.count)
        }
        guard try read(1).isEmpty else { throw WriterError.sourceChanged(name) }
        if let pipeline {
            let directory = mode.isDirectoryMode
            try pipeline.submit(directory ? nil : input,
                tag: Pending(entry: entry, crc: crc, input: input, directory: directory), weight: UInt64(input.count), emit: emit)
            return
        }
        let compressed = try encoder(input)
        let shrinks = compressed.count < input.count
        let payload = shrinks ? compressed : input
        let method = mode.isDirectoryMode ? Method.lhd : shrinks ? configuration.method.headerMethod : Method.lh0
        try writeMember(entry, method: method, payload: payload, crc: crc)
        try Task.checkCancellation()
    }

    private func submitMember(_ entry: LHARecords.Entry, input: Data) throws {
        let pipeline = entryPipeline!
        try pipeline.waitForCapacity(emit: emitMember)
        let pieces = max(1, (input.count + Self.compressionChunkSize - 1) / Self.compressionChunkSize)
        let innerThreads = min(pieces, max(1, threads / (pipeline.pendingCount + 1)))
        try pipeline.submit(compressionJob(entry, input: input, threads: innerThreads),
            tag: entry, weight: UInt64(input.count), emit: emitMember)
    }

    private func compressionJob(_ entry: LHARecords.Entry, input: Data, threads: Int) throws -> LHAEntryCompressionJob {
        let spool = input.count > Self.compressionChunkSize
            ? try OrderedEntrySpool(directory: url.deletingLastPathComponent(), tag: "lha-entry", diskBacked: true) : nil
        return LHAEntryCompressionJob(entry: entry, data: input, spool: spool, threads: threads, encoder: encoder)
    }

    private func flushWaitingMember(didEmit: ((UInt64) throws -> Void)? = nil) throws {
        guard let member = waitingMember else { return }
        waitingMember = nil
        let result = try LHAEntryCompressor.encode(compressionJob(member.entry, input: member.input, threads: threads),
                                                   configuration: configuration, cancellation: entryCancellation)
        try emitMember(member.entry, result)
        try didEmit?(UInt64(member.input.count))
    }

    private func emit(_ pending: Pending, _ result: Data??) throws {
        let compressed = result ?? nil
        let method = pending.directory ? Method.lhd : compressed == nil ? Method.lh0 : configuration.method.headerMethod
        try writeMember(pending.entry, method: method, payload: compressed ?? pending.input, crc: pending.crc)
    }

    private func emitMember(_ entry: LHARecords.Entry, _ result: LHAEncodedMember?) throws {
        guard let result else { throw WriterError.invalidState }
        try Task.checkCancellation()
        let offset = recordsMembers ? try output.offset() : 0
        switch result.body {
        case let .memory(data) where data.count <= IOChunk.size:
            // 小さい member は header と本文を一度の write にまとめる。
            var bytes = result.header
            bytes.append(data)
            try write(bytes)
        case let .memory(data):
            try write(result.header)
            try write(data)
        case let .spool(spool):
            defer { spool.close() }
            try write(result.header)
            try spool.forEachChunk(write)
        }
        record(entry, offset: offset, headerLength: result.header.count, dataLength: result.dataLength, method: result.method)
    }

    /// forced store は圧縮用 spool・辞書・member 全体の入力を作らず、CRC だけを確定して header を戻す。
    private func addStored(entry: LHARecords.Entry, name: String, size: UInt64,
                           read: (Int) throws -> Data) throws {
        let offset = try output.offset()
        let method = entry.mode.isDirectoryMode ? Method.lhd : Method.lh0
        let placeholder = try entry.header(method: method, packedSize: entry.size, crc: 0)
        try write(placeholder)
        var remaining = size
        var crc: UInt16 = 0
        while remaining > 0 {
            try Task.checkCancellation()
            let requested = Int(min(UInt64(IOChunk.size), remaining))
            let chunk = try read(requested)
            guard !chunk.isEmpty, chunk.count <= requested else { throw WriterError.sourceChanged(name) }
            try write(chunk)
            crc = LHACRC16.update(crc, chunk)
            remaining -= UInt64(chunk.count)
        }
        guard try read(1).isEmpty else { throw WriterError.sourceChanged(name) }
        let end = try output.offset()
        try output.seek(toOffset: offset)
        try write(entry.header(method: method, packedSize: entry.size, crc: crc))
        try output.seek(toOffset: end)
        record(entry, offset: offset, headerLength: placeholder.count, dataLength: size, method: method)
        try Task.checkCancellation()
    }

    private func writeMember(_ entry: LHARecords.Entry, method: String, payload: Data, crc: UInt16) throws {
        let offset = recordsMembers ? try output.offset() : 0
        let header = try entry.header(method: method, packedSize: UInt32(payload.count), crc: crc)
        try write(header)
        try write(payload)
        record(entry, offset: offset, headerLength: header.count, dataLength: UInt64(payload.count), method: method)
    }

    private func record(_ entry: LHARecords.Entry, offset: UInt64, headerLength: Int, dataLength: UInt64, method: String) {
        guard recordsMembers else { return }
        let name = Data(entry.directory.map { $0 == 0xFF ? 0x2F : $0 }) + entry.filename
        memberRecords.append(MemberRecord(headerOffset: offset, headerLength: UInt64(headerLength),
            dataLength: dataLength, method: method, rawName: name))
    }

    /// 1 MiB を超え、項目 worker に渡さない member。並列数が 1 の時、項目の入力上限を超える時、項目窓を作れない時に使う。
    /// 仮 header を書いてから raw byte を出力へ、圧縮 byte を spool へ書き進め、最後に縮んだ側を残して header を確定する。
    /// 圧縮 byte は名前を残さない ScratchFile に保存し、member を書き終えると閉じる。
    private struct StreamedMember {
        let writer: LHAWriter
        let entry: LHARecords.Entry
        let name: String
        let size: UInt64
        let headerOffset: UInt64
        let placeholder: Data
        let spool: ScratchFile
        let payloadOffset: UInt64
        private var remaining: UInt64
        private var crc: UInt16 = 0
        private var history = Data()
        private var reachedEnd = false

        init(writer: LHAWriter, entry: LHARecords.Entry, name: String, size: UInt64) throws {
            self.writer = writer; self.entry = entry; self.name = name; self.size = size
            headerOffset = try writer.output.offset()
            placeholder = try entry.header(method: Method.lh0, packedSize: entry.size, crc: 0)
            spool = try ScratchFile(directory: writer.url.deletingLastPathComponent(), tag: "lha", pathExtension: writer.url.pathExtension)
            try writer.write(placeholder)
            payloadOffset = try writer.output.offset()
            remaining = size
        }

        /// 前の片の末尾に続けて最大 compressionChunkSize を IOChunk.size ずつ読み、raw を出力へ書きつつ CRC を進める。
        /// 読み終えたら、入力に続きが無いことを一度だけ確かめて nil を返す。
        mutating func nextPiece(read: (Int) throws -> Data) throws -> LHAPieceEncoder.Piece? {
            guard remaining > 0 else {
                if !reachedEnd {
                    guard try read(1).isEmpty else { throw WriterError.sourceChanged(name) }
                    reachedEnd = true
                }
                return nil
            }
            let prefix = history.count
            var input = history
            let target = prefix + Int(min(UInt64(LHAWriter.compressionChunkSize), remaining))
            input.reserveCapacity(target)
            while input.count < target {
                try Task.checkCancellation()
                let requested = min(IOChunk.size, target - input.count)
                let chunk = try read(requested)
                guard !chunk.isEmpty, chunk.count <= requested else { throw WriterError.sourceChanged(name) }
                try writer.write(chunk)
                crc = LHACRC16.update(crc, chunk)
                input.append(chunk)
                remaining -= UInt64(chunk.count)
            }
            history = Data(input.suffix(writer.configuration.windowSize))
            return .init(input: input, prefix: prefix)
        }

        /// 縮んだなら spool を payload の位置へ戻して切り詰める。確定した header を仮 header の位置に書き、record する。
        func finish(shrinks: Bool) throws {
            let packedSize = shrinks ? spool.length : size
            let end = try checkedAdd(payloadOffset, packedSize)
            if shrinks {
                try writer.output.seek(toOffset: payloadOffset)
                try spool.forEachChunk(writer.write)
                try writer.output.truncate(atOffset: end)
            }
            let method = shrinks ? writer.configuration.method.headerMethod : Method.lh0
            let header = try entry.header(method: method, packedSize: UInt32(packedSize), crc: crc)
            guard header.count == placeholder.count else { throw WriterError.invalidState }
            try writer.output.seek(toOffset: headerOffset)
            try writer.write(header)
            try writer.output.seek(toOffset: end)
            writer.record(entry, offset: headerOffset, headerLength: header.count, dataLength: packedSize, method: method)
            try Task.checkCancellation()
        }
    }

    private func addStreamed(entry: LHARecords.Entry, name: String, size: UInt64,
                             read: (Int) throws -> Data) throws {
        var member = try StreamedMember(writer: self, entry: entry, name: name, size: size)
        let spool = member.spool
        let shrinks = try LHAPieceEncoder.encode(size: size, threads: threads, configuration: configuration,
                                                 to: { try spool.append($0) }, next: { try member.nextPiece(read: read) })
        // 圧縮をやめた後も、残りの raw byte を最後まで書く。
        while try member.nextPiece(read: read) != nil {}
        try member.finish(shrinks: shrinks)
    }

    func endMembers() throws -> UInt64 {
        guard !finished, !aborted else { throw WriterError.invalidState }
        try flushWaitingMember()
        try entryPipeline?.drain(emit: emitMember)
        try pipeline?.drain(emit: emit)
        let end = try output.offset()
        finished = true
        return end
    }

    func finish() throws {
        guard !finished, !aborted else { throw WriterError.invalidState }
        try flushWaitingMember()
        try entryPipeline?.drain(emit: emitMember)
        try pipeline?.drain(emit: emit)
        try write(Data([0]))
        try output.synchronize()
        try Task.checkCancellation()
        try output.close()
        finished = true
    }

    func abort() {
        guard !finished, !aborted else { return }
        aborted = true
        entryCancellation.cancel()
        waitingMember = nil
        entryPipeline?.abandonAndWait()
        pipeline?.abandonAndWait()
        // LHA は完了済み member だけでも読める。終端を省くのではなく旧 inode 全体を無効にする。
        ArchiveOwnedFile.remove(url: url, descriptor: output.fileDescriptor)
        try? output.truncate(atOffset: 0)
    }

    private func write(_ data: Data) throws {
        for offset in stride(from: 0, to: data.count, by: IOChunk.size) {
            try Task.checkCancellation()
            let start = data.startIndex + offset
            try output.write(contentsOf: data[start..<min(start + IOChunk.size, data.endIndex)])
        }
    }
}
