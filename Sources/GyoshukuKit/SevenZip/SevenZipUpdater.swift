import Foundation
@_spi(SevenZipEditLayout) public import KaitoKit

/// 7z の更新。原本を変更せず、運ぶ folder の圧縮 byte と file の生値を保つ。
/// thread-safe ではない。失敗後は再利用できず、自分の作業ファイルだけを削除する。
/// 公開前の KaitoKit による再解析・計画照合と、出力属性の復元は呼出側の責務。
public final class SevenZipUpdater: ArchiveReencrypting {
    @_spi(Testing) public enum CommitStrategy: Sendable, Equatable {
        case unchanged, headerOnly, appendOnly, compacted, reencoded, reencrypted, sequential, relocatedAppend
    }
    @_spi(Testing) public private(set) var lastCommitStrategy: CommitStrategy?
    @_spi(Testing) public private(set) var lastCommitStatistics: SevenZipCommitStatistics?
    @_spi(Testing) @TaskLocal public static var testingDisablesClone = false
    enum Fault: Sendable {
        case flipMovedPackByte, flipAppendedPackByte, flipReencodedPackByte, flipConvertedPackByte
        case corruptSerializedName, dropLastPackFromModel
    }
    @TaskLocal static var testingFault: Fault?
    @TaskLocal static var testingLayoutMismatch = false

    let snapshot: ArchiveSourceSnapshot
    let output: URL
    let options: WriterOptions
    let reader: ArchiveReader
    let model: SevenZipEditModel
    private let session: UpdaterSession
    private var ledger: EntryEditLedger { session.ledger }
    let filesByFolder: [[Int]]
    let destination: SegmentedArchiveOutput
    private let workset: SevenZipFolderWorkset
    var writer: ArchiveWriter? { get { session.writer } set { session.writer = newValue } }
    private(set) var appendStart: UInt64?
    var state: UpdaterSession.State { session.state }

    public var entryNames: [String] { reader.entries.map(\.name) }

    private init(snapshot: ArchiveSourceSnapshot, output: URL, options: WriterOptions, reader: ArchiveReader,
                 model: SevenZipEditModel, names: [String], password: String?) {
        self.snapshot = snapshot; self.output = output; self.options = options; self.reader = reader
        self.model = model; session = UpdaterSession(ledger: EntryEditLedger(names: names, entries: reader.entries))
        filesByFolder = model.filesByFolder
        destination = SegmentedArchiveOutput(snapshot: snapshot, output: output, pathExtension: "7z", sequential: Self.testingDisablesClone)
        workset = SevenZipFolderWorkset(snapshot: snapshot, reader: reader, model: model, filesByFolder: filesByFolder,
                                        options: options, destination: destination, password: password)
    }
    deinit { if state != .committed { cleanup() } }

    public static func assess(reader: ArchiveReader) -> SevenZipAssessment? {
        // 判定には snapshot で足りる。更新に使う SevenZipEditModel は作らない。
        guard let layout = reader.sevenZipEditingSnapshot() else { return nil }
        let reason = SevenZipLayoutCheck.rewriteReason(layout, entries: reader.entries) ?? (testingLayoutMismatch ? "layout mismatch" : nil)
        return SevenZipAssessment(updatable: reason == nil, reason: reason,
            hasSolidFolders: layout.folders.contains { $0.substreamIndices.count > 1 },
            canReencrypt: reason == nil && layout.folders.allSatisfy { SevenZipLayoutCheck.canReencrypt($0) })
    }

    public static func open(url: URL, password: String? = nil, output: URL,
                            options: WriterOptions = WriterOptions()) throws -> SevenZipUpdater {
        let options = options.resolvingCompressionThreads()
        try options.validate(for: .sevenZip)
        guard options.additionPlacement == .end else { throw UpdaterRouteError.requiresRewrite(reason: "additionPlacement") }
        guard ArchiveVolumeSet.parse(fileName: url.lastPathComponent) == nil else {
            throw UpdaterRouteError.requiresRewrite(reason: "split volume name")
        }
        try ArchiveSourceSnapshot.validateOutput(output)
        try Task.checkCancellation()
        let snapshot = try ArchiveSourceSnapshot(url: url, directory: output.deletingLastPathComponent(),
                                                 pathExtension: "7z", disablesClone: testingDisablesClone)
        let reader = try ArchiveReader.open(source: snapshot.source, sourceURL: url,
                                           options: SevenZipEditModel.readerOptions(
                                            password: password, readLimits: options.editingReadLimits, expansion: options.editingExpansionLimit
                                           ))
        guard reader.format == .sevenZip else { throw UpdaterError.invalidArchive("7z ではありません") }
        let representable = try ArchiveRepresentability.validateRepresentability(entries: reader.entries, format: .sevenZip, reader: reader)
        guard let model = SevenZipEditModel.read(reader) else { throw UpdaterRouteError.requiresRewrite(reason: "no 7z editing snapshot") }
        if let reason = model.rewriteReason(entries: reader.entries) { throw UpdaterRouteError.requiresRewrite(reason: reason) }
        if testingLayoutMismatch { throw UpdaterRouteError.requiresRewrite(reason: "layout mismatch") }
        try snapshot.checkUnchanged()
        return SevenZipUpdater(snapshot: snapshot, output: output, options: options, reader: reader,
                               model: model, names: representable.names, password: password)
    }

    public func add(_ additions: [ArchiveAddition], events: ((ArchiveAdditionEvent) throws -> Void)?) throws {
        guard !additions.isEmpty else { return }
        try performAddition { try preparedWriter().add(additions, events: events) }
    }

    public func add(contentsOf url: URL, as path: String, ownerIDs: ArchiveOwnerIDs?,
                    progress: ((ArchiveUpdater.CommitProgress) throws -> Void)?) throws {
        try performAddition {
            try preparedWriter().add(contentsOf: url, as: path, ownerIDs: ownerIDs, progress: progress)
        }
    }

    public func finishAdditions(progress: ((ArchiveUpdater.CommitProgress) throws -> Void)?) throws {
        try perform { try session.closeAdditions(drainsWriter: true, progress: progress) }
    }

    private func performAddition(_ body: () throws -> Void) throws {
        try session.performAddition(cleanup: cleanup, body)
    }

    public func add(contentsOf url: URL, as path: String) throws { try add(contentsOf: url, as: path, ownerIDs: nil) }
    public func add(contentsOf url: URL, as path: String, ownerIDs: ArchiveOwnerIDs?) throws {
        try session.checkAdditionsOpen()
        guard ownerIDs == nil else { throw WriterError.unsupportedOption("ownerIDs") }
        try performAddition { try preparedWriter().add(contentsOf: url, as: path) }
    }
    public func add(data: Data, as path: String, modificationDate: Date? = nil, permissions: UInt16? = nil) throws {
        try performAddition { try preparedWriter().add(data: data, as: path, modificationDate: modificationDate, permissions: permissions) }
    }
    public func addDirectory(_ path: String) throws { try addDirectory(path, modificationDate: nil, ownerIDs: nil) }
    public func addDirectory(_ path: String, modificationDate: Date?, ownerIDs: ArchiveOwnerIDs?) throws {
        try session.checkAdditionsOpen()
        guard ownerIDs == nil else { throw WriterError.unsupportedOption("ownerIDs") }
        try performAddition { try preparedWriter().addDirectory(path, modificationDate: modificationDate, ownerIDs: nil) }
    }
    public func remove(entriesAt indices: [Int]) throws {
        try perform { try session.remove(indices) }
    }
    public func rename(entryAt index: Int, to path: String) throws {
        try perform { try session.rename(index, to: path, format: .sevenZip) }
    }
    public func reencryptExistingEntries(currentPassword: String?) throws {
        try perform {
            try workset.reencryptExistingEntries(currentPassword: currentPassword)
        }
    }
    public func commit() throws { try commit(progress: nil) }
    public func commit(progress: ((ArchiveUpdater.CommitProgress) throws -> Void)?) throws {
        try session.commit(cleanup: cleanup) {
            let result = try executeCommit(workset: workset, progress: progress)
            lastCommitStrategy = result.strategy
            lastCommitStatistics = result
        }
    }

    func makePlan(additions: Int = 0) -> SevenZipEditPlan {
        workset.makePlan(ledger: ledger, additions: additions)
    }
    private func preparedWriter() throws -> ArchiveWriter {
        try session.preparedWriter {
            let plan = makePlan()
            let prefix: [OutputSegment]
            if destination.isCloneMode { prefix = try workset.preliminaryPrefix(plan) }
            else {
                try workset.prepareConversions(plan, toScratch: true)
                try workset.prepareReencodings(plan, advance: { _ in })
                prefix = try workset.makePrefix(plan)
            }
            let offset = prefix.reduce(UInt64(0)) { $0 + $1.length }
            let handle = try destination.beginAppend(at: offset, prefix: prefix)
            let writer = try ArchiveWriter.sevenZipAppend(output: handle, url: output, at: offset,
                                                         options: options, existingPaths: ledger.existingPaths)
            appendStart = offset
            return writer
        }
    }
    private func perform(_ body: () throws -> Void) throws { try session.perform(cleanup: cleanup, body) }
    private func cleanup() { writer = nil; destination.discard(); snapshot.cleanup() }
}
