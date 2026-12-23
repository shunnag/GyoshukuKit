import Foundation
internal import KaitoKit

struct TarEditPlan {
    /// 一つの計画が保持する header 群の合計 byte の上限。
    @TaskLocal static var testingHeaderCacheLimit = 8 * 1024 * 1024
    struct ChangedUnit {
        let index: Int
        let outputOffset: UInt64
        let headerLength: UInt64
        let name: Data?
        let link: Data?
        let materializedTarget: Int?
        /// 計画で生成した header 群。commit の書込と、追加開始時の prefix との比較が使い回す。
        /// 合計が上限に収まらない member は nil で、要るたびに原本から生成する。
        /// TarSelfCheck の V1 はこれを使わず、独立に再生成して照合する。
        let header: Data?
    }
    struct Boundary { let source: UInt64; let output: UInt64 }
    let prefix: [OutputSegment]
    let membersEnd: UInt64
    let unitOffsets: [UInt64?]
    let changed: [ChangedUnit]
    private(set) var boundaries: [Boundary]
    private(set) var terminal: Data
    private(set) var isChanged: Bool
    /// 末尾追加を除いた変更（削除か header の変更）があるか。
    private let hasEdits: Bool

    static func make(layout: TarLayout, source: any ByteSource, names: [String], rawNames: [Data],
                     hardLinkTargets: [Int: Int], dataTargets: [Int: Int], removed: Set<Int>,
                     renamed: [Int: String], additionLength: UInt64 = 0) throws -> TarEditPlan {
        var segments: [OutputSegment] = []
        var offsets: [UInt64?] = []
        var changed: [ChangedUnit] = []
        var position: UInt64 = 0
        var holders: [Int: Int] = [:]
        let cacheLimit = testingHeaderCacheLimit
        var cachedBytes = 0
        for target in dataTargets.values where !removed.contains(target) { holders[target] = target }
        func finalBytes(_ index: Int) -> Data {
            if let name = renamed[index], name != names[index] { return Data(name.utf8) }
            return rawNames[index]
        }
        func append(_ segment: OutputSegment) throws {
            guard segment.length > 0 else { return }
            position = try checkedAdd(position, segment.length)
            if case .source(let next) = segment, let last = segments.last, case .source(let previous) = last,
               previous.upperBound == next.lowerBound {
                segments[segments.count - 1] = .source(previous.lowerBound..<next.upperBound)
            } else { segments.append(segment) }
        }
        var index = 0
        for unit in layout.units {
            if offsets.count & 1023 == 0 { try Task.checkCancellation() }
            if unit.isGlobal { offsets.append(position); try append(.source(unit.range)); continue }
            defer { index += 1 }
            if removed.contains(index) { offsets.append(nil); continue }
            offsets.append(position)
            let newName = renamed[index].flatMap { $0 != names[index] ? Data($0.utf8) : nil }
            var newLink: Data?
            var materialized: Int?
            if let direct = hardLinkTargets[index], let target = dataTargets[index] {
                if !removed.contains(direct) {
                    if let name = renamed[direct], name != names[direct] { newLink = Data(name.utf8) }
                } else if let holder = holders[target] { newLink = finalBytes(holder) }
                else { materialized = target; holders[target] = index }
            }
            guard newName != nil || newLink != nil || materialized != nil else {
                try append(.source(unit.range)); continue
            }
            let materializedSize = materialized.map { layout.member($0).storedSize }
            let generate = {
                try TarHeaderRewrite.rewrite(source: source, unit: unit, name: newName, link: newLink,
                                             materializedSize: materializedSize)
            }
            let generated = try generate()
            let length = UInt64(generated.count)
            let header = generated.count <= cacheLimit - cachedBytes ? generated : nil
            cachedBytes += header?.count ?? 0
            changed.append(ChangedUnit(index: index, outputOffset: position, headerLength: length,
                                       name: newName, link: newLink, materializedTarget: materialized, header: header))
            try append(.literal(length: length, bytes: { try header ?? generate() }))
            if let target = materialized {
                let data = layout.member(target)
                try append(.source(data.dataStart..<(data.dataStart + data.storedSize)))
                let padding = TarRecords.padding(data.storedSize)
                try append(.literal(length: UInt64(padding), bytes: { Data(count: padding) }))
            } else { try append(.source(unit.dataStart..<unit.paddedEnd)) }
        }
        // 追加の長さで変わるのは、変更の有無・境界・終端だけ。
        return try TarEditPlan(prefix: segments, membersEnd: position, unitOffsets: offsets, changed: changed, boundaries: [],
                               terminal: Data(), isChanged: false, hasEdits: !removed.isEmpty || !changed.isEmpty)
            .adding(additionLength, layout: layout)
    }

    /// 削除と改名が同じで、末尾に追加する長さだけが違う計画。header 群は作り直さない。
    func adding(_ additionLength: UInt64, layout: TarLayout) throws -> TarEditPlan {
        var plan = self
        plan.isChanged = hasEdits || additionLength != 0
        if !plan.isChanged { plan.boundaries = [] }
        else if !isChanged {
            let unitStarts = Set(layout.units.map(\.groupStart))
            var cursor: UInt64 = 0
            for segment in prefix {
                if case .source(let range) = segment, unitStarts.contains(range.lowerBound) {
                    plan.boundaries.append(.init(source: range.lowerBound, output: cursor))
                }
                cursor += segment.length
            }
        }
        let end = try checkedAdd(membersEnd, additionLength)
        let afterEOF = try checkedAdd(end, UInt64(TarRecords.endOfArchiveSize))
        let record = UInt64(TarRecords.recordSize)
        let fill = (record - afterEOF % record) % record
        plan.terminal = plan.isChanged ? Data(count: TarRecords.endOfArchiveSize + Int(fill)) : Data()
        return plan
    }
}
