import Foundation

struct LHAEntryCompressionJob: Sendable {
    let entry: LHARecords.Entry
    let data: Data
    /// 1 MiB を超える member の圧縮 byte の置き場。それ以下は結果もメモリで返すので使わない。
    let spool: OrderedEntrySpool?
    let threads: Int
    let encoder: @Sendable (Data) throws -> Data
    // GCDはTaskLocalを継承しない。workerからspoolへ書く時も既存の故障注入を保つ。
    let scratchReserve = ScratchFile.testingFreeSpaceReserve
}

struct LHAEncodedMember: Sendable {
    enum Body: Sendable {
        case memory(Data)
        case spool(OrderedEntrySpool)
    }
    let header: Data
    let method: String
    let body: Body
    let dataLength: UInt64

    init(entry: LHARecords.Entry, method: String, crc: UInt16, body: Body) throws {
        dataLength = switch body {
        case let .memory(data): UInt64(data.count)
        case let .spool(spool): spool.length
        }
        header = try entry.header(method: method, packedSize: UInt32(dataLength), crc: crc)
        self.method = method
        self.body = body
    }
}

/// メモリにある member を圧縮し、確定した header と本文を呼出側へ渡す。縮まなければ入力そのものを本文にする。
enum LHAEntryCompressor {
    static func encode(_ job: LHAEntryCompressionJob, configuration: LH5Encoder.Configuration,
                       cancellation: CompressionCancellation) throws -> LHAEncodedMember {
        try ScratchFile.$testingFreeSpaceReserve.withValue(job.scratchReserve) {
            try cancellation.check()
            let member = if let spool = job.spool {
                try encodePieces(job, to: spool, configuration: configuration, cancellation: cancellation)
            } else {
                try encodeWhole(job, configuration: configuration)
            }
            try cancellation.check()
            return member
        }
    }

    private static func encodeWhole(_ job: LHAEntryCompressionJob,
                                    configuration: LH5Encoder.Configuration) throws -> LHAEncodedMember {
        let crc = LHACRC16.update(0, job.data)
        let directory = job.entry.mode.isDirectoryMode
        let compressed = directory ? Data() : try job.encoder(job.data)
        let shrinks = compressed.count < job.data.count
        let method = directory ? LHARecords.Method.lhd : shrinks ? configuration.method.headerMethod : LHARecords.Method.lh0
        return try LHAEncodedMember(entry: job.entry, method: method, crc: crc, body: .memory(shrinks ? compressed : job.data))
    }

    /// 片は履歴も含めて入力の slice で渡し、写さない。CRC は片を渡すたびに進め、圧縮をやめた後の残りを足す。
    private static func encodePieces(_ job: LHAEntryCompressionJob, to spool: OrderedEntrySpool,
                                     configuration: LH5Encoder.Configuration,
                                     cancellation: CompressionCancellation) throws -> LHAEncodedMember {
        let data = job.data
        var offset = 0
        var crc: UInt16 = 0
        let shrinks = try LHAPieceEncoder.encode(size: UInt64(data.count), threads: job.threads,
                                                 configuration: configuration, to: spool.append) {
            guard offset < data.count else { return nil }
            try cancellation.check()
            let start = offset, prefix = min(start, configuration.windowSize)
            offset = min(data.count, start + LHAWriter.compressionChunkSize)
            crc = LHACRC16.update(crc, data[start..<offset])
            return LHAPieceEncoder.Piece(input: data[(start - prefix)..<offset], prefix: prefix)
        }
        guard !shrinks else {
            return try LHAEncodedMember(entry: job.entry, method: configuration.method.headerMethod, crc: crc, body: .spool(spool))
        }
        // 出力の順番を待つ間、使わない圧縮 byte に容量を占めさせない。
        spool.close()
        crc = LHACRC16.update(crc, data[offset...])
        return try LHAEncodedMember(entry: job.entry, method: LHARecords.Method.lh0, crc: crc, body: .memory(data))
    }
}

/// -lh5- / -lh6- / -lh7- の本文を 1 MiB の片ごとに圧縮し、bit 列を継いで完了した byte から順に sink へ渡す。
/// メモリにある member と、出力へ流しながら圧縮する member が共有する。
enum LHAPieceEncoder {
    /// 先頭の prefix byte は前の片の末尾。辞書の履歴にだけ使い、再出力しない。
    struct Piece: Sendable {
        let input: Data
        let prefix: Int
    }
    private struct PieceOutput: Sendable {
        let bytes: Data
        let remainder: LH5Encoder.Bits.Remainder
    }
    private enum CompressionStopped: Error { case stored }

    /// next は size byte の本文を順に片へ分け、終われば nil を返す。出力が size より短く終わったかを返し、
    /// size に達したら残りの入力を読まずにやめる。片の区切りと履歴は threads に依らないので、出力も変わらない。
    static func encode(size: UInt64, threads: Int, configuration: LH5Encoder.Configuration,
                       to sink: (Data) throws -> Void, next: () throws -> Piece?) throws -> Bool {
        var bits = LH5Encoder.Bits()
        var length: UInt64 = 0
        func emit(_ bytes: Data) throws {
            try sink(bytes)
            length += UInt64(bytes.count)
            // 圧縮出力は増えるだけ。勝てないと分かった時点で codec の仕事を止める。
            // emit 中に直接 abandon すると、pipeline の取出し途中の tag を消してしまう。
            // 内部の停止だけを捕捉し、pipeline 自身の失敗時の abandon を通す。
            if length >= size { throw CompressionStopped.stored }
        }
        do {
            if threads == 1 {
                while let piece = try next() {
                    try LH5Encoder.write(piece.input, startingAt: piece.prefix, configuration: configuration, to: &bits)
                    try emit(bits.takeCompleteBytes())
                }
            } else {
                try encodeParallel(size: size, threads: threads, configuration: configuration, next: next) { output in
                    bits.append(output.bytes, remainder: output.remainder)
                    try emit(bits.takeCompleteBytes())
                }
            }
            try emit(bits.finish())
            return true
        } catch CompressionStopped.stored { return false }
    }

    private static func encodeParallel(size: UInt64, threads: Int, configuration: LH5Encoder.Configuration,
                                       next: () throws -> Piece?, emit: (PieceOutput) throws -> Void) throws {
        let pieces = OrderedChunkPipeline<Piece, PieceOutput, Void>(threads: threads) { piece in
            var bits = LH5Encoder.Bits()
            try LH5Encoder.write(piece.input, startingAt: piece.prefix, configuration: configuration, to: &bits)
            let remainder = bits.remainder
            return PieceOutput(bytes: bits.takeCompleteBytes(), remainder: remainder)
        }
        defer { pieces.abandonAndWait() }
        func emitPiece(_: Void, _ output: PieceOutput?) throws {
            guard let output else { throw WriterError.invalidState }
            try emit(output)
        }
        var remaining = size
        while true {
            // 片の入力を読む前に枠を待つ。入力の終わりは、残りの片を待たずに確かめる。
            if remaining > 0 { try pieces.waitForCapacity(emit: emitPiece) }
            guard let piece = try next() else { break }
            remaining -= UInt64(piece.input.count - piece.prefix)
            try pieces.submit(piece, tag: (), emit: emitPiece)
        }
        try pieces.finish(emit: emitPiece)
    }
}
