// Independent implementation from RFC 8878; no zstd source consulted.
// Hash/row/tree search is an independently designed encoder policy, not part of the wire format.
import Foundation

/// 0 で満ちた領域を calloc で確保し、free で解放する。大きい表は OS の 0 page のまま使え、触れない範囲を書かずに済む。
func zstdAllocate<T: BitwiseCopyable>(_ type: T.Type, count: Int) -> UnsafeMutablePointer<T> {
    // UnsafeMutablePointer.allocate と同じく、確保の失敗は error にせず停止する。
    guard let p = calloc(max(1, count), MemoryLayout<T>.stride) else { fatalError("zstd allocation failed") }
    return p.bindMemory(to: T.self, capacity: count)
}

final class ZstdMatchFinder {
    private let shortPositions: UnsafeMutablePointer<UInt32>?
    private let shortTags: UnsafeMutablePointer<UInt8>?
    private let shortCursors: UnsafeMutablePointer<UInt32>?
    private let shortWidth: Int
    private let rowPositions: UnsafeMutablePointer<UInt32>?
    private let rowTags: UnsafeMutablePointer<UInt8>?
    private let rowCursors: UnsafeMutablePointer<UInt32>?
    private let rowCount: Int
    private let rowWidth: Int
    private let rowLog: Int
    private let p: ZstdEncoderProperties
    private let fastTags: UnsafeMutablePointer<UInt8>?
    private let heads: UnsafeMutablePointer<UInt32>
    private let shortHeads: UnsafeMutablePointer<UInt32>
    private let hashCount: Int
    private let shortCount: Int
    // 探索の呼出しごとに一度だけ読む。差し替えるのは frame の間だけなので、排他検査を付けない。
    @exclusivity(unchecked) private var links: UnsafeMutablePointer<UInt32>?
    @exclusivity(unchecked) private var linkCount = 0
    /// positions は挿入する位置の上限。frame の長さが分かる時は、それに足りる link だけを確保する。
    init(properties: ZstdEncoderProperties, positions: Int = .max) {
        p = properties; hashCount = 1 << p.hashLog
        let rows = p.strategy == .lazy || p.strategy == .lazy2
        rowWidth = p.depth <= 16 ? 16 : p.depth <= 32 ? 32 : p.depth <= 64 ? 64 : 128
        rowLog = p.hashLog - (rowWidth <= 32 ? 4 : rowWidth <= 64 ? 5 : 6)
        rowCount = rows ? 1 << rowLog : 0
        shortWidth = p.level <= 8 ? 16 : p.level <= 10 ? 32 : 64
        if rows {
            shortPositions = .allocate(capacity: rowCount * shortWidth); shortPositions!.initialize(repeating: 0, count: rowCount * shortWidth)
            shortTags = .allocate(capacity: rowCount * shortWidth); shortTags!.initialize(repeating: 0, count: rowCount * shortWidth)
            shortCursors = .allocate(capacity: rowCount); shortCursors!.initialize(repeating: 0, count: rowCount)

            rowPositions = .allocate(capacity: rowCount * rowWidth); rowPositions!.initialize(repeating: 0, count: rowCount * rowWidth)
            rowTags = .allocate(capacity: rowCount * rowWidth); rowTags!.initialize(repeating: 0, count: rowCount * rowWidth)
            rowCursors = .allocate(capacity: rowCount); rowCursors!.initialize(repeating: 0, count: rowCount)
        } else {
            rowPositions = nil; rowTags = nil; rowCursors = nil
            shortPositions = nil; shortTags = nil; shortCursors = nil
        }
        heads = .allocate(capacity: hashCount); heads.initialize(repeating: 0, count: hashCount)
        shortCount = p.strategy == .fast ? 0 : 1 << 16
        shortHeads = .allocate(capacity: shortCount); shortHeads.initialize(repeating: 0, count: shortCount)
        if p.strategy == .fast {
            fastTags = .allocate(capacity: hashCount); fastTags!.initialize(repeating: 0, count: hashCount)
        } else { fastTags = nil }
        reserveLinks(positions: positions)
    }
    deinit {
        heads.deallocate(); fastTags?.deallocate(); shortHeads.deallocate(); free(links)
        rowPositions?.deallocate(); rowTags?.deallocate(); rowCursors?.deallocate()
        shortPositions?.deallocate(); shortTags?.deallocate(); shortCursors?.deallocate()
    }

    /// 木の link は位置で引く。残せる大きさで足りる frame はそれを使い回し、越える frame は window 全体を確保する。
    func reserveLinks(positions: Int) {
        guard p.strategy == .optimal else { return }
        let retained = min(p.windowSize, ZstdWorkspace.retainedTableBytes / (2 * MemoryLayout<UInt32>.stride))
        let needed = min(p.windowSize, positions)
        guard links == nil || 2 * needed > linkCount else { return }
        free(links)
        linkCount = 2 * (needed <= retained ? retained : p.windowSize)
        links = zstdAllocate(UInt32.self, count: linkCount + 2)
    }
    func releaseLargeLinks() {
        guard linkCount * MemoryLayout<UInt32>.stride > ZstdWorkspace.retainedTableBytes else { return }
        free(links); links = nil; linkCount = 0
    }
    /// hash と row の表の大きさ。link は含めない。
    var tableBytes: Int {
        4 * (hashCount + shortCount) + (fastTags == nil ? 0 : hashCount) + rowCount * (5 * (rowWidth + shortWidth) + 8)
    }
    var allocatedBytes: Int { tableBytes + (links == nil ? 0 : 4 * (linkCount + 2)) }

    /// 全ての表を確保した直後と同じ 0 に戻す。
    func clear() {
        heads.update(repeating: 0, count: hashCount); shortHeads.update(repeating: 0, count: shortCount)
        fastTags?.update(repeating: 0, count: hashCount)
        links?.update(repeating: 0, count: linkCount + 2)
        rowPositions?.update(repeating: 0, count: rowCount * rowWidth); rowTags?.update(repeating: 0, count: rowCount * rowWidth)
        rowCursors?.update(repeating: 0, count: rowCount)
        shortPositions?.update(repeating: 0, count: rowCount * shortWidth); shortTags?.update(repeating: 0, count: rowCount * shortWidth)
        shortCursors?.update(repeating: 0, count: rowCount)
    }
    /// 位置 0 から始まる一つの block だけの frame が書いた所を、全ての位置の hash を引き直して 0 に戻す。
    /// 挿入の hash は末尾までの長さにも依るので、count は block の全長を渡す。間引かれて挿入の無い位置も消してよい。
    func clear(inserted bytes: UnsafePointer<UInt8>, count: Int) {
        assert(count <= p.windowSize)
        var index = 0
        while index + 4 <= count {
            let current = bytes + index, available = count - index
            let (h, s) = hash(current, available: available)
            heads[h] = 0
            if let fastTags { fastTags[h] = 0 } else { shortHeads[s] = 0 }
            if let rowPositions, let rowTags, let rowCursors {
                Self.clearRow(Int(Self.rowHash(current, available: available) >> (64 - rowLog)), width: rowWidth,
                              positions: rowPositions, tags: rowTags, cursors: rowCursors)
                Self.clearRow(Int(Self.shortRowHash(current) >> (32 - rowLog)), width: shortWidth,
                              positions: shortPositions!, tags: shortTags!, cursors: shortCursors!)
            }
            index += 1
        }
        if let links {
            links.update(repeating: 0, count: 2 * count)
            (links + linkCount).update(repeating: 0, count: 2)
        }
    }
    // row は 0 から順に埋まる。末尾が空なら cursor の手前まで、埋まっていれば一周しているので全体を消す。
    @inline(__always) private static func clearRow(_ row: Int, width: Int, positions: UnsafeMutablePointer<UInt32>,
                                                   tags: UnsafeMutablePointer<UInt8>, cursors: UnsafeMutablePointer<UInt32>) {
        let base = row * width, used = positions[base + width - 1] != 0 ? width : Int(cursors[row])
        guard used > 0 else { return }
        (positions + base).update(repeating: 0, count: used); (tags + base).update(repeating: 0, count: used)
        cursors[row] = 0
    }
    /// 試験用。表に前の frame の値が一つも残っていないかを全て読んで調べる。
    var tablesAreZero: Bool {
        func zero<T: FixedWidthInteger>(_ table: UnsafeMutablePointer<T>?, _ count: Int) -> Bool {
            guard let table, count > 0 else { return true }
            let bytes = UnsafeRawPointer(table), size = count * MemoryLayout<T>.stride
            return bytes.load(as: UInt8.self) == 0 && memcmp(bytes, bytes + 1, size - 1) == 0
        }
        return zero(heads, hashCount) && zero(shortHeads, shortCount) && zero(fastTags, hashCount) && zero(links, linkCount + 2)
            && zero(rowPositions, rowCount * rowWidth) && zero(rowTags, rowCount * rowWidth) && zero(rowCursors, rowCount)
            && zero(shortPositions, rowCount * shortWidth) && zero(shortTags, rowCount * shortWidth) && zero(shortCursors, rowCount)
    }

    /// Extremely long streams periodically renumber table positions, preserving the live window.
    func rebase(by amount: UInt32) {
        for i in 0..<hashCount { heads[i] = heads[i] > amount ? heads[i] - amount : 0 }
        if fastTags == nil { for i in 0..<(1 << 16) { shortHeads[i] = shortHeads[i] > amount ? shortHeads[i] - amount : 0 } }
        if let links { for i in 0..<linkCount { links[i] = links[i] > amount ? links[i] - amount : 0 } }
        if let rowPositions { for i in 0..<(rowCount * rowWidth) { rowPositions[i] = rowPositions[i] > amount ? rowPositions[i] - amount : 0 } }
        if let shortPositions { for i in 0..<(rowCount * shortWidth) { shortPositions[i] = shortPositions[i] > amount ? shortPositions[i] - amount : 0 } }
    }
    @inline(__always) private func hash(_ cur: UnsafePointer<UInt8>, available: Int) -> (Int, Int) {
        let raw = UnsafeRawPointer(cur)
        let v = UInt32(littleEndian: raw.loadUnaligned(as: UInt32.self))
        if p.strategy == .doubleHash || p.strategy == .fast {
            let word = available >= 8 ? raw.loadUnaligned(as: UInt64.self) : 0
            let key = p.strategy == .fast ? word << 24 : word
            let long = available >= 8
                ? Int((key &* 0xCF1BBCDCB7A56463) >> (64 - p.hashLog))
                : Int((v &* 0x9E3779B1) >> (32 - p.hashLog))
            return (long, Int((v &* 0x9E3779B1) >> 16))
        }
        let short = v & 0xFFFFFF
        return (Int((v &* 0x9E3779B1) >> (32 - p.hashLog)), Int((short &* 0x85EBCA77) >> 16))
    }
    @inline(__always) static func length(_ cur: UnsafePointer<UInt8>, distance: Int, limit: Int, start: Int = 0) -> Int {
        var n = start
        let a = UnsafeRawPointer(cur), b = UnsafeRawPointer(cur.advanced(by: -distance))
        // Both ranges contain initialized input. Unaligned reads never cross the current block end.
        while n + 8 <= limit {
            let diff = UInt64(littleEndian: a.loadUnaligned(fromByteOffset: n, as: UInt64.self))
                ^ UInt64(littleEndian: b.loadUnaligned(fromByteOffset: n, as: UInt64.self))
            if diff != 0 { return n + diff.trailingZeroBitCount / 8 }
            n += 8
        }
        while n < limit && cur[n] == cur[n - distance] { n += 1 }
        return n
    }
    @inline(__always) private static func comparePrefix(
        _ current: UnsafePointer<UInt8>, _ prior: UnsafePointer<UInt8>, start: Int, limit: Int
    ) -> (length: Int, priorIsLower: Bool) {
        var offset = start
        while offset + 8 <= limit {
            let left = UInt64(bigEndian: UnsafeRawPointer(prior + offset).loadUnaligned(as: UInt64.self))
            let right = UInt64(bigEndian: UnsafeRawPointer(current + offset).loadUnaligned(as: UInt64.self))
            if left != right { return (offset + (left ^ right).leadingZeroBitCount / 8, left < right) }
            offset += 8
        }
        while offset < limit {
            if prior[offset] != current[offset] { return (offset, prior[offset] < current[offset]) }
            offset += 1
        }
        return (limit, false)
    }
    /// 一致内と RLE block の辞書更新。tree は間引いた位置を新しい root にする。
    @inline(__always) func insert(_ cur: UnsafePointer<UInt8>, position: Int, available: Int) {
        guard available >= 4 else { return }
        let (h, s) = hash(cur, available: available), value = UInt32(position + 1)
        if let fastTags {
            heads[h] = value
            fastTags[h] = Self.fastTag(UnsafeRawPointer(cur).loadUnaligned(as: UInt32.self))
            return
        }
        heads[h] = value; shortHeads[s] = value
        if rowPositions != nil { insertRow(cur, value: value, available: available) }
        if let links {
            let slot = position & (p.windowSize - 1)
            links[slot * 2] = 0; links[slot * 2 + 1] = 0
        }
    }
    @inline(__always) private static func tagBits(_ lanes: UInt64) -> UInt64 {
        ((lanes & 0x0101010101010101) &* 0x8040201008040201) >> 56
    }
    @inline(__always) private static func tagMask(
        _ start: UnsafePointer<UInt8>, width: Int, tag: UInt8
    ) -> UInt64 {
        if width == 16 {
            let tags = UnsafeRawPointer(start).loadUnaligned(as: SIMD16<UInt8>.self)
            let equal = unsafeBitCast(tags .== SIMD16<UInt8>(repeating: tag), to: SIMD2<UInt64>.self)
            return tagBits(equal[1]) | (tagBits(equal[0]) << 8)
        }
        @inline(__always) func mask32(_ pointer: UnsafePointer<UInt8>) -> UInt64 {
            let tags = UnsafeRawPointer(pointer).loadUnaligned(as: SIMD32<UInt8>.self)
            let equal = unsafeBitCast(tags .== SIMD32<UInt8>(repeating: tag), to: SIMD4<UInt64>.self)
            return tagBits(equal[3]) | (tagBits(equal[2]) << 8) | (tagBits(equal[1]) << 16) | (tagBits(equal[0]) << 24)
        }
        let first = mask32(start)
        return width == 32 ? first : (first << 32) | mask32(start + 32)
    }
    // 挿入・探索・消去が同じ row を選ぶよう、hash は一か所に置く。
    @inline(__always) private static func rowHash(_ cur: UnsafePointer<UInt8>, available: Int) -> UInt64 {
        available >= 8 ? UnsafeRawPointer(cur).loadUnaligned(as: UInt64.self) &* 0xCF1BBCDCB7A56463
            : UInt64(UnsafeRawPointer(cur).loadUnaligned(as: UInt32.self)) &* 0xCF1BBCDCB7A56463
    }
    @inline(__always) private static func shortRowHash(_ cur: UnsafePointer<UInt8>) -> UInt32 {
        UnsafeRawPointer(cur).loadUnaligned(as: UInt32.self) &* 0x9E3779B1
    }
    @inline(__always) private func insertRow(_ cur: UnsafePointer<UInt8>, value: UInt32, available: Int) {
        let v = Self.rowHash(cur, available: available)
        let row = Int(v >> (64 - rowLog)), tag = UInt8(truncatingIfNeeded: v >> (56 - rowLog))
        let cursor = Int(rowCursors![row]), slot = row * rowWidth + cursor
        rowPositions![slot] = value; rowTags![slot] = tag
        rowCursors![row] = UInt32((cursor + 1) & (rowWidth - 1))
        insertShortRow(cur, value: value)
    }
    @inline(__always) private func insertShortRow(_ cur: UnsafePointer<UInt8>, value: UInt32) {
        let v = Self.shortRowHash(cur)
        let row = Int(v >> (32 - rowLog)), cursor = Int(shortCursors![row])
        let slot = row * shortWidth + cursor
        shortPositions![slot] = value; shortTags![slot] = UInt8(truncatingIfNeeded: v >> (24 - rowLog))
        shortCursors![row] = UInt32((cursor + 1) & (shortWidth - 1))
    }
    @inline(__always) private func shortRowMatch(_ cur: UnsafePointer<UInt8>, value: UInt32, available: Int, best: Int) -> ZstdMatch {
        let v = Self.shortRowHash(cur)
        let row = Int(v >> (32 - rowLog)), tag = UInt8(truncatingIfNeeded: v >> (24 - rowLog))
        let base = row * shortWidth, cursor = Int(shortCursors![row])
        var mask = Self.tagMask(shortTags! + base, width: shortWidth, tag: tag)
        if mask == 0 { return ZstdMatch(length: best, distance: 0) }
        let widthMask: UInt64 = shortWidth == 64 ? .max : (1 << shortWidth) - 1
        mask = ((mask << cursor) | (mask >> (shortWidth - cursor))) & widthMask
        var match = ZstdMatch(length: best, distance: 0)
        let limit = min(8, available)
        while mask != 0 && match.length < limit {
            let slot = (cursor - 1 - mask.trailingZeroBitCount) & (shortWidth - 1)
            mask &= mask &- 1
            let old = shortPositions![base + slot]
            if old == 0 || old >= value { continue }
            let delta = Int(value - old)
            if delta > p.windowSize || cur[match.length] != cur[match.length - delta] { continue }
            let length = Self.length(cur, distance: delta, limit: limit)
            if length > match.length { match = ZstdMatch(length: length, distance: delta) }
        }
        if match.distance > 0 && match.length == limit {
            match.length = Self.length(cur, distance: match.distance, limit: available, start: limit)
        }
        return match
    }
    // double hash の走査中は二つの辞書表を一度だけ借りる。
    func withFastTables<R>(_ body: (UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<UInt32>) -> R) -> R {
        // .fast は shortHeads を確保しない。
        assert(p.strategy != .fast)
        return body(heads, shortHeads)
    }
    // fast の tag は衝突時の入力 load を省く。実一致と履歴範囲は別途検証する。
    func withFastHeads<R>(_ body: (UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<UInt8>) -> R) -> R { body(heads, fastTags!) }
    @inline(__always) static func fastTag(_ word: UInt32) -> UInt8 {
        UInt8(truncatingIfNeeded: (word &* 0x9E3779B1) >> 24)
    }
    /// greedy 専用。探索深さ1/2の候補を直接返し、strategy 分岐と scratch 書込を省く。
    @inline(__always) func fastMatch(_ cur: UnsafePointer<UInt8>, position: Int, available: Int,
                                    hashLog: Int, window: Int, niceLength: Int) -> ZstdMatch {
        // .fast は shortHeads を確保しない。
        assert(p.strategy != .fast)
        let raw = UnsafeRawPointer(cur), word = raw.loadUnaligned(as: UInt32.self)
        let h: Int
        if available >= 8 {
            h = Int((raw.loadUnaligned(as: UInt64.self) &* 0xCF1BBCDCB7A56463) >> (64 - hashLog))
        } else { h = Int((word &* 0x9E3779B1) >> (32 - hashLog)) }
        let value = UInt32(position + 1), previous = heads[h]
        heads[h] = value
        var best = ZstdMatch(length: 0, distance: 0)
        let limit = min(available, niceLength)
        do {
            let short = Int((word &* 0x9E3779B1) >> 16)
            let old = shortHeads[short]; shortHeads[short] = value
            if old > 0 && old < value {
                let distance = Int(value - old)
                if distance <= window && UnsafeRawPointer(cur - distance).loadUnaligned(as: UInt32.self) == word {
                    best = ZstdMatch(length: Self.length(cur, distance: distance, limit: limit, start: 4), distance: distance)
                }
            }
        }
        if previous > 0 && previous < value {
            let distance = Int(value - previous)
            if distance <= window && best.length < limit
                && UnsafeRawPointer(cur - distance).loadUnaligned(as: UInt32.self) == word {
                let length = Self.length(cur, distance: distance, limit: limit, start: 4)
                if length > best.length { best = ZstdMatch(length: length, distance: distance) }
            }
        }
        if best.length == limit && best.length > 0 {
            best.length = Self.length(cur, distance: best.distance, limit: available, start: limit)
        }
        return best
    }
    @inline(__always) func insertFast(_ cur: UnsafePointer<UInt8>, position: Int, available: Int,
                                     hashLog: Int) {
        // .fast は shortHeads を確保しない。
        assert(p.strategy != .fast)
        guard available >= 4 else { return }
        let raw = UnsafeRawPointer(cur), word = raw.loadUnaligned(as: UInt32.self)
        let h: Int
        if available >= 8 {
            h = Int((raw.loadUnaligned(as: UInt64.self) &* 0xCF1BBCDCB7A56463) >> (64 - hashLog))
        } else { h = Int((word &* 0x9E3779B1) >> (32 - hashLog)) }
        let value = UInt32(position + 1)
        heads[h] = value
        shortHeads[Int((word &* 0x9E3779B1) >> 16)] = value
    }
    private struct TreeCursor {
        var candidate: UInt32
        var lower: UnsafeMutablePointer<UInt32>
        var upper: UnsafeMutablePointer<UInt32>
        var lowerLength = 0
        var upperLength = 0
        var depth: Int
        var best = 2
        var count = 0

        @inline(__always) mutating func step(
            _ current: UnsafePointer<UInt8>, value: UInt32, window: Int,
            limit: Int, nice: Int, links: UnsafeMutablePointer<UInt32>, result: UnsafeMutablePointer<ZstdMatch>
        ) -> Bool {
            let distance = Int(value &- candidate)
            guard candidate != 0, depth > 0, distance > 0, distance < window else {
                lower.pointee = 0
                upper.pointee = 0
                return false
            }
            let pair = links + ((Int(candidate) &- 1) & (window &- 1)) &* 2
            let (length, priorIsLower) = ZstdMatchFinder.comparePrefix(
                current, current - distance, start: min(lowerLength, upperLength), limit: limit
            )
            if length > best {
                best = length
                result[count] = ZstdMatch(length: length, distance: distance)
                count &+= 1
            }
            if length == limit {
                // At a short block tail, the next block can change the key's suffix.
                // Inheriting children ordered by an unknown suffix invalidates prefix bounds.
                lower.pointee = limit == nice ? pair[0] : 0
                upper.pointee = limit == nice ? pair[1] : 0
                return false
            }
            if priorIsLower {
                lower.pointee = candidate; lower = pair + 1; candidate = pair[1]; lowerLength = length
            } else {
                upper.pointee = candidate; upper = pair; candidate = pair[0]; upperLength = length
            }
            depth &-= 1
            return true
        }

        @inline(__always) func extend(_ current: UnsafePointer<UInt8>, limit: Int, available: Int,
                                     result: UnsafeMutablePointer<ZstdMatch>) {
            if count > 0 && best == limit && limit < available {
                let distance = result[count - 1].distance
                result[count - 1].length = ZstdMatchFinder.length(current, distance: distance, limit: available, start: limit)
            }
        }
    }

    @inline(__always) private func startTree(
        _ current: UnsafePointer<UInt8>, hash: (Int, Int), value: UInt32, limit: Int,
        root: UnsafeMutablePointer<UInt32>, result: UnsafeMutablePointer<ZstdMatch>
    ) -> TreeCursor {
        var tree = TreeCursor(candidate: heads[hash.0], lower: root, upper: root + 1, depth: p.depth)
        let short = shortHeads[hash.1]
        heads[hash.0] = value; shortHeads[hash.1] = value
        let distance = Int(value &- short)
        if short != 0 && distance > 0 && distance <= p.windowSize {
            let length = Self.length(current, distance: distance, limit: limit)
            if length > tree.best {
                tree.best = length; tree.count = 1
                result[0] = ZstdMatch(length: length, distance: distance)
            }
        }
        return tree
    }

    func matchPair(_ current: UnsafePointer<UInt8>, position: Int, available: Int,
                   first: UnsafeMutablePointer<ZstdMatch>, second: UnsafeMutablePointer<ZstdMatch>) -> (Int, Int)? {
        guard available >= 5, let links else { return nil }
        let firstHash = hash(current, available: available), secondHash = hash(current + 1, available: available - 1)
        guard firstHash.0 != secondHash.0 else { return nil }
        let window = p.windowSize, nice = p.niceLength, value = UInt32(position + 1)
        let firstLimit = min(available, nice), secondLimit = min(available - 1, nice)
        let firstRoot = links + (position & (window - 1)) * 2
        let secondRoot = links + ((position + 1) & (window - 1)) * 2
        let deferred = links + linkCount
        var left = startTree(current, hash: firstHash, value: value, limit: firstLimit, root: firstRoot, result: first)
        var right = startTree(current + 1, hash: secondHash, value: value + 1, limit: secondLimit, root: deferred, result: second)
        var firstActive = true, secondActive = true
        while firstActive || secondActive {
            if firstActive {
                firstActive = left.step(current, value: value, window: window, limit: firstLimit,
                                        nice: nice, links: links, result: first)
            }
            if secondActive {
                secondActive = right.step(current + 1, value: value &+ 1, window: window, limit: secondLimit,
                                          nice: nice, links: links, result: second)
            }
        }
        secondRoot[0] = deferred[0]; secondRoot[1] = deferred[1]
        left.extend(current, limit: firstLimit, available: available, result: first)
        right.extend(current + 1, limit: secondLimit, available: available - 1, result: second)
        return (left.count, right.count)
    }

    /// Improving matches in increasing length order. Caller supplies depth+4 cells.
    @inline(__always) func matches(_ cur: UnsafePointer<UInt8>, position: Int, available: Int,
                                  into result: UnsafeMutablePointer<ZstdMatch>) -> Int {
        guard available >= 4 else { return 0 }
        let (h, s) = hash(cur, available: available), value = UInt32(position + 1)
        if let fastTags {
            let word = UnsafeRawPointer(cur).loadUnaligned(as: UInt32.self), tag = Self.fastTag(word)
            let old = heads[h], oldTag = fastTags[h]
            heads[h] = value; fastTags[h] = tag
            let distance = Int(value &- old)
            guard oldTag == tag && distance > 0 && distance <= min(p.windowSize, position)
                && UnsafeRawPointer(cur - distance).loadUnaligned(as: UInt32.self) == word else { return 0 }
            let length = Self.length(cur, distance: distance, limit: available, start: 4)
            result[0] = ZstdMatch(length: length, distance: distance)
            return 1
        }
        let limit = min(available, p.niceLength)
        if let links {
            let root = links + (position & (p.windowSize - 1)) * 2
            var tree = startTree(cur, hash: (h, s), value: value, limit: limit, root: root, result: result)
            while tree.step(cur, value: value, window: p.windowSize, limit: limit,
                            nice: p.niceLength, links: links, result: result) {}
            tree.extend(cur, limit: limit, available: available, result: result)
            return tree.count
        }
        let candidate = heads[h]; heads[h] = value
        var best = 3, count = 0
        do {
            let old = shortHeads[s]; shortHeads[s] = value
            if old != 0 && old < value {
                let delta = Int(value - old)
                if delta <= p.windowSize {
                    let length = Self.length(cur, distance: delta, limit: limit)
                    if length > best { best = length; result[count] = ZstdMatch(length: length, distance: delta); count += 1 }
                }
            }
        }
        if candidate != 0 && candidate < value && best < limit {
            let delta = Int(value - candidate)
            if delta <= p.windowSize && cur[best] == cur[best - delta] {
                let length = Self.length(cur, distance: delta, limit: limit)
                if length > best { best = length; result[count] = ZstdMatch(length: length, distance: delta); count += 1 }
            }
        }
        if let rowPositions, let rowTags, let rowCursors {
            let v = Self.rowHash(cur, available: available)
            let row = Int(v >> (64 - rowLog)), tag = UInt8(truncatingIfNeeded: v >> (56 - rowLog))
            let base = row * rowWidth, cursor = Int(rowCursors[row])
            // tag の16/32 lane をまとめて比較し、新しい一致候補から辿る。
            let mask0 = Self.tagMask(rowTags + base, width: min(64, rowWidth), tag: tag)
            let mask1 = rowWidth == 128 ? Self.tagMask(rowTags + base + 64, width: 64, tag: tag) : 0
            if (mask0 | mask1) != 0 && best < limit {
                @inline(__always) func scan(_ mask: UInt64, offset: Int) {
                    var bits = mask & (UInt64.max >> max(0, offset + 64 - p.depth))
                    while bits != 0 && best < limit {
                        let lane = (cursor - 1 - offset - bits.trailingZeroBitCount) & (rowWidth - 1)
                        bits &= bits &- 1
                        let old = rowPositions[base + lane]
                        if old == 0 || old >= value { continue }
                        let delta = Int(value - old)
                        if delta > p.windowSize || cur[best] != cur[best - delta] { continue }
                        let length = Self.length(cur, distance: delta, limit: limit)
                        if length > best { best = length; result[count] = ZstdMatch(length: length, distance: delta); count += 1 }
                    }
                }
                if rowWidth <= 64 {
                    scan((mask0 << cursor) | (mask0 >> (rowWidth - cursor)), offset: 0)
                } else {
                    let low = cursor < 64 ? mask1 : mask0, high = cursor < 64 ? mask0 : mask1
                    let shift = cursor & 63
                    scan((low << shift) | (high >> (64 - shift)), offset: 0)
                    scan((high << shift) | (low >> (64 - shift)), offset: 64)
                }
            }
            if best < min(8, limit) {
                let match = shortRowMatch(cur, value: value, available: available, best: best)
                if match.length > best { best = match.length; result[count] = match; count += 1 }
            }
            insertShortRow(cur, value: value)
            rowPositions[base + cursor] = value; rowTags[base + cursor] = tag
            rowCursors[row] = UInt32((cursor + 1) & (rowWidth - 1))
        }
        if count > 0 && best == limit {
            let distance = result[count - 1].distance
            result[count - 1].length = Self.length(cur, distance: distance, limit: available, start: limit)
        }
        return count
    }
}
