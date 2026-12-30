import Foundation
@_spi(SevenZipEditLayout) internal import KaitoKit

struct SevenZipEditModel: Sendable, Equatable {
    struct Coder: Sendable, Equatable {
        /// LZMA SDK DOC/Methods.txt の method ID。
        static let aesMethodID: [UInt8] = [0x06, 0xF1, 0x07, 0x01]
        static let lzma2MethodID: [UInt8] = [0x21]
        static let lzmaMethodID: [UInt8] = [0x03, 0x01, 0x01]
        static let deflateMethodID: [UInt8] = [0x04, 0x01, 0x08]
        static let bzip2MethodID: [UInt8] = [0x04, 0x02, 0x02]
        static let ppmdMethodID: [UInt8] = [0x03, 0x04, 0x01]
        static let copy = Coder(methodID: [0])
        static let deflate = Coder(methodID: deflateMethodID)
        static let bzip2 = Coder(methodID: bzip2MethodID)
        var methodID: [UInt8]
        var inputCount = 1
        var outputCount = 1
        var isComplex = false
        var properties: [UInt8]?
        var isAES: Bool { methodID == Self.aesMethodID }
        /// 単入力・単出力の AES coder。properties は SevenZipAESEncryptor.properties の byte。
        static func aes(properties: [UInt8]) -> Coder { Coder(methodID: aesMethodID, properties: properties) }
        /// LZMA2 coder。properties は dictionary size を表す 1 byte。
        static func lzma2(properties: UInt8) -> Coder { Coder(methodID: lzma2MethodID, properties: [properties]) }
        /// 書き込み方式から単入力・単出力 coder を作る。LZMA / PPMd は5 byte、LZMA2 は1 byteの properties。
        static func compression(_ method: SevenZipCompressionMethod, properties: UInt8 = 0,
                                lzmaProperties: Data = LZMAEncoderProperties.preset(6).bytes,
                                ppmdProperties: Data = Data([6, 0, 0, 0, 1])) -> Coder {
            switch method {
            case .lzma2: return .lzma2(properties: properties)
            case .lzma: return Coder(methodID: lzmaMethodID, properties: Array(lzmaProperties))
            case .deflate: return .deflate
            case .bzip2: return .bzip2
            case .ppmd: return Coder(methodID: ppmdMethodID, properties: Array(ppmdProperties))
            case .copy: return .copy
            }
        }
    }
    struct Bind: Sendable, Equatable { var input: Int; var output: Int }
    struct Folder: Sendable, Equatable {
        var coders: [Coder]
        var bindPairs: [Bind]
        var packedInputs: [Int]
        var unpackSizes: [UInt64]
        var finalOutput: Int
        var crc32: UInt32?
        var packIndices: Range<Int>
        var substreamIndices: Range<Int>
        var isEncrypted: Bool { coders.contains(where: \.isAES) }
        var size: UInt64 { unpackSizes[finalOutput] }
        var canReencrypt: Bool { SevenZipLayoutCheck.canReencrypt(self) }
    }
    struct Pack: Sendable, Equatable {
        var range: Range<UInt64>
        var crc32: UInt32?
        var length: UInt64 { range.byteLength }
    }
    struct Substream: Sendable, Equatable {
        var folderIndex: Int
        var offset: UInt64
        var size: UInt64
        var crc32: UInt32?
    }
    struct File: Sendable, Equatable {
        var rawName: [UInt8]
        var substreamIndex: Int?
        var isEmptyFile: Bool
        var isAnti = false
        var creationTime: UInt64?
        var accessTime: UInt64?
        var modificationTime: UInt64?
        var attributes: UInt32?
        var startPosition: UInt64?
        var hasStream: Bool { substreamIndex != nil }
    }
    struct Header: Sendable, Equatable {
        var encoded = false
        var encrypted = false
        var compressed = false
    }
    var baseOffset: UInt64 = 0
    var versionMajor: UInt8 = 0
    var versionMinor: UInt8 = 4
    var nextHeaderRange: Range<UInt64> = 32..<32
    var header = Header()
    var plainHeaderLength: UInt64 = 0
    var packPosition: UInt64 = 0
    var packs: [Pack] = []
    var folders: [Folder] = []
    var substreams: [Substream] = []
    var files: [File] = []
    var mainPackEnd: UInt64 = 32
    var filePropertyOrder: [UInt8] = []
    var unrepresentedReason: String?

    // 7-Zip の更新は、属性 vector の無い元には新規・置換 item にも属性を置かない。
    // 空の書庫は writer の既定に従い、一部だけ定義された元はその形のまま保つ。
    var storesAttributesForAdditions: Bool { files.isEmpty || files.contains { $0.attributes != nil } }

    static func readerOptions(password: String?, readLimits: ReadLimits? = nil, expansion: ArchiveExpansionLimit? = nil) -> ReaderOptions {
        var options = EditingReaderOptions.make(limits: readLimits, expansion: expansion, password: password)
        options.recordsSevenZipEditLayout = true
        return options
    }

    static func read(_ reader: ArchiveReader) -> Self? {
        guard let snapshot = reader.sevenZipEditingSnapshot() else { return nil }
        var model = Self()
        model.baseOffset = snapshot.baseOffset
        model.versionMajor = snapshot.versionMajor; model.versionMinor = snapshot.versionMinor
        model.nextHeaderRange = snapshot.nextHeaderRange
        if case .encoded = snapshot.header { model.header.encoded = true }
        model.header.encrypted = snapshot.header.isEncrypted
        model.header.compressed = snapshot.header.isCompressed
        model.plainHeaderLength = snapshot.plainHeaderLength
        model.packPosition = snapshot.packPosition
        model.packs = snapshot.packs.map { Pack(range: $0.range, crc32: $0.crc32) }
        model.folders = snapshot.folders.map { folder in
            Folder(coders: folder.coders.map { Coder(methodID: $0.methodID, inputCount: $0.inputCount,
                outputCount: $0.outputCount, isComplex: $0.isComplex, properties: $0.properties) },
                bindPairs: folder.bindPairs.map { Bind(input: $0.input, output: $0.output) },
                packedInputs: folder.packedInputs, unpackSizes: folder.unpackSizes, finalOutput: folder.finalOutput,
                crc32: folder.crc32, packIndices: folder.packIndices, substreamIndices: folder.substreamIndices)
        }
        model.substreams = snapshot.substreams.map { Substream(folderIndex: $0.folderIndex, offset: $0.offset,
                                                               size: $0.size, crc32: $0.crc32) }
        model.files = snapshot.files.map { File(rawName: $0.rawName, substreamIndex: $0.substreamIndex,
            isEmptyFile: $0.isEmptyFile, isAnti: $0.isAnti, creationTime: $0.creationTime, accessTime: $0.accessTime,
            modificationTime: $0.modificationTime, attributes: $0.attributes, startPosition: $0.startPosition) }
        model.mainPackEnd = snapshot.mainPackEnd
        model.filePropertyOrder = snapshot.filePropertyOrder
        model.unrepresentedReason = snapshot.unrepresentedHeader
        return model
    }

    func rewriteReason(entries: [ArchiveEntry]) -> String? { SevenZipLayoutCheck.rewriteReason(self, entries: entries) }

    func validLayout() -> Bool { SevenZipLayoutCheck.validLayout(self) }

    var filesByFolder: [[Int]] {
        var result = Array(repeating: [Int](), count: folders.count)
        for (index, file) in files.enumerated() {
            if let stream = file.substreamIndex { result[substreams[stream].folderIndex].append(index) }
        }
        return result
    }

    static func nameBytes(_ name: String) -> [UInt8] {
        name.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] }
    }
}

// MARK: - 更新できるかの検査

/// 更新できるかの検査が読む値。更新に使う model と KaitoKit の snapshot が同じ検査を使い、
/// 判定だけの `SevenZipUpdater.assess` は snapshot を model に写さずに調べる。
protocol SevenZipLayout {
    associatedtype Pack: SevenZipLayoutPack
    associatedtype Folder: SevenZipLayoutFolder
    associatedtype Substream: SevenZipLayoutSubstream
    associatedtype File: SevenZipLayoutFile
    var baseOffset: UInt64 { get }
    var packPosition: UInt64 { get }
    var packs: [Pack] { get }
    var folders: [Folder] { get }
    var substreams: [Substream] { get }
    var files: [File] { get }
    var mainPackEnd: UInt64 { get }
    /// 値だけでは再構成できない header 要素。無ければ nil。
    var unrepresentedHeader: String? { get }
}
protocol SevenZipLayoutPack { var range: Range<UInt64> { get } }
protocol SevenZipLayoutCoder {
    var inputCount: Int { get }
    var outputCount: Int { get }
    var isAES: Bool { get }
}
protocol SevenZipLayoutFolder {
    associatedtype Coder: SevenZipLayoutCoder
    var coders: [Coder] { get }
    var packedInputs: [Int] { get }
    var unpackSizes: [UInt64] { get }
    var finalOutput: Int { get }
    var packIndices: Range<Int> { get }
    var substreamIndices: Range<Int> { get }
}
protocol SevenZipLayoutSubstream {
    var folderIndex: Int { get }
    var offset: UInt64 { get }
    var size: UInt64 { get }
}
protocol SevenZipLayoutFile {
    var rawName: [UInt8] { get }
    var substreamIndex: Int? { get }
}

extension SevenZipEditModel: SevenZipLayout { var unrepresentedHeader: String? { unrepresentedReason } }
extension SevenZipEditModel.Pack: SevenZipLayoutPack {}
extension SevenZipEditModel.Coder: SevenZipLayoutCoder {}
extension SevenZipEditModel.Folder: SevenZipLayoutFolder {}
extension SevenZipEditModel.Substream: SevenZipLayoutSubstream {}
extension SevenZipEditModel.File: SevenZipLayoutFile {}

extension SevenZipEditingSnapshot: SevenZipLayout {
    var unrepresentedHeader: String? {
        switch unrepresentedReason {
        case .archiveProperties: "header: archiveProperties"
        case .additionalStreams: "header: additionalStreams"
        case .externalData: "header: externalData"
        case .unknownFileProperty(let id): String(format: "header: unknownFileProperty(0x%02X)", id)
        case nil: nil
        }
    }
}
extension SevenZipEditPack: SevenZipLayoutPack {}
extension SevenZipEditCoder: SevenZipLayoutCoder {}
extension SevenZipEditFolder: SevenZipLayoutFolder {}
extension SevenZipEditSubstream: SevenZipLayoutSubstream {}
extension SevenZipEditFile: SevenZipLayoutFile {}

/// 更新に使う model と、判定だけに使う snapshot の、同じ検査。
enum SevenZipLayoutCheck {
    static func canReencrypt<Folder: SevenZipLayoutFolder>(_ folder: Folder) -> Bool {
        let coders = folder.coders
        guard folder.packedInputs.count == 1 else { return false }
        let aes = coders.indices.filter { coders[$0].isAES }
        guard !aes.isEmpty else { return true }
        guard aes.count == 1, let index = aes.first,
              coders[index].inputCount == 1, coders[index].outputCount == 1 else { return false }
        return coders[..<index].reduce(0) { $0 + $1.inputCount } == folder.packedInputs[0]
    }

    /// 書き直せない理由。無ければ nil。entries は同じ reader の一覧。
    static func rewriteReason<Layout: SevenZipLayout>(_ layout: Layout, entries: [ArchiveEntry]) -> String? {
        if layout.baseOffset != 0 { return "sfx prefix" }
        if let reason = layout.unrepresentedHeader { return reason }
        if layout.packPosition != 0 { return "pack position gap" }
        let files = layout.files, substreams = layout.substreams
        guard validLayout(layout), files.count == entries.count else { return "layout mismatch" }
        // 要素を取り出さずに比べる。entry を写すと、比べない欄の参照も数える。
        for index in files.indices {
            guard files[index].rawName == entries[index].rawName.bytes else { return "layout mismatch" }
            if let stream = files[index].substreamIndex, substreams[stream].size != entries[index].uncompressedSize { return "layout mismatch" }
        }
        return nil
    }

    /// pack・folder・substream・file の番号と範囲が、書いた順に隙間なく並ぶか。
    static func validLayout<Layout: SevenZipLayout>(_ layout: Layout) -> Bool {
        let packs = layout.packs, folders = layout.folders, substreams = layout.substreams
        let start = UInt64(32).addingReportingOverflow(layout.packPosition)
        guard !start.overflow else { return false }
        var position = start.partialValue
        for pack in packs {
            guard pack.range.lowerBound == position else { return false }
            position = pack.range.upperBound
        }
        guard position == layout.mainPackEnd else { return false }
        var packIndex = 0, substreamIndex = 0
        for (index, folder) in folders.enumerated() {
            guard folder.packIndices.lowerBound == packIndex, folder.packIndices.upperBound <= packs.count,
                  folder.packIndices.count == folder.packedInputs.count,
                  folder.substreamIndices.lowerBound == substreamIndex, folder.substreamIndices.upperBound <= substreams.count,
                  folder.finalOutput >= 0, folder.finalOutput < folder.unpackSizes.count,
                  folder.unpackSizes.count == folder.coders.reduce(0, { $0 + $1.outputCount }) else { return false }
            var offset: UInt64 = 0
            for stream in substreams[folder.substreamIndices] {
                guard stream.folderIndex == index, stream.offset == offset else { return false }
                let sum = offset.addingReportingOverflow(stream.size)
                guard !sum.overflow else { return false }
                offset = sum.partialValue
            }
            guard folder.substreamIndices.isEmpty || offset == folder.unpackSizes[folder.finalOutput] else { return false }
            packIndex = folder.packIndices.upperBound; substreamIndex = folder.substreamIndices.upperBound
        }
        guard packIndex == packs.count, substreamIndex == substreams.count else { return false }
        var next = 0
        for file in layout.files {
            if let index = file.substreamIndex {
                guard index == next, index < substreams.count else { return false }
                next += 1
            }
        }
        return next == substreams.count
    }
}
