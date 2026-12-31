import Foundation
import KaitoKit
import XCTest

// 第三者実装の source を使わない、project-owned のクリーンルーム入力と byte 検査。
enum ZipTestSupport {
    typealias Expected = ExpectedEntry

    /// 全書庫を実ツールで検査し、展開結果と KaitoKit の全 entry を照合する。
    static func verify(_ archive: URL, expected: [Expected], legacyCP932: Bool = false,
                       legacyOriginalIndices: [Int] = [0]) throws {
        // total は下の各工程と decode.kaito-archive+compare を含む。残りが一覧の解析と名前の照合になる。
        let phaseStart = EncoderTestTiming.start()
        defer { EncoderTestTiming.end("test.zip-verify.total", phaseStart) }
        let directory = archive.deletingLastPathComponent()
        let empty = expected.isEmpty
        @discardableResult
        func run(_ tool: String, _ arguments: [String], log: String, allowed: Set<Int32> = [0]) throws -> String {
            try EncoderTestTiming.measure("test.zip-verify.\(log)") {
                try TestSupport.run(tool, arguments, in: directory, log: log, allowed: allowed)
            }
        }
        let test = try run(ReferenceTool.unzip, ["-t", archive.path], log: "unzip-t", allowed: empty ? [1] : [0])
        if empty { XCTAssertTrue(test.contains("zipfile is empty")) }
        else { XCTAssertTrue(test.contains("No errors detected")) }
        let listing = try run(ReferenceTool.unzip, ["-l", archive.path], log: "unzip-l", allowed: empty ? [1] : [0])
        func names(in listing: String) -> [String] { listing.split(separator: "\n").compactMap { line -> String? in
            let fields = line.split(maxSplits: 3, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count == 4, UInt64(fields[0]) != nil, fields[1].contains("-") else { return nil }
            return String(fields[3]).trimmingCharacters(in: .whitespaces)
        } }
        if legacyCP932 {
            // Apple unzip の非 Unicode 表示は byte 保存の検査と分ける。
            XCTAssertEqual(names(in: listing).count, expected.count)
        } else if expected.contains(where: { !$0.name.utf8.allSatisfy({ $0 < 128 }) }) {
            // Apple 版 unzip は Unicode 非対応 build。独立した標準 ZIP と表示を比較する。
            let oracle = directory.appendingPathComponent("python-oracle.zip")
            try run(ReferenceTool.python3, ["-c", "import sys,zipfile,unicodedata; z=zipfile.ZipFile(sys.argv[1],'w'); [z.writestr(unicodedata.normalize('NFC',n),b'') for n in sys.argv[2:]]; z.close()", oracle.path] + expected.map(\.name), log: "python-create")
            let oracleListing = try run(ReferenceTool.unzip, ["-l", oracle.path], log: "python-unzip-l")
            XCTAssertEqual(names(in: listing), names(in: oracleListing))
        } else {
            XCTAssertEqual(names(in: listing), expected.map(\.name))
        }
        let seven = try run(ReferenceTool.sevenZip, ["t"] + (legacyCP932 ? ["-mcp=932"] : []) + [archive.path], log: "7zz-t")
        XCTAssertTrue(seven.contains("Everything is Ok"))
        let sevenListing = try run(ReferenceTool.sevenZip, ["l", "-slt"] + (legacyCP932 ? ["-mcp=932"] : []) + [archive.path], log: "7zz-l")
        let sevenNames = sevenListing.components(separatedBy: "----------\n").last!
            .split(separator: "\n").filter { $0.hasPrefix("Path = ") }.map { String($0.dropFirst(7)) }
        if legacyCP932 {
            // macOS 版 7zz の CP932 表示は独立 fixture の更新前と比較する。
            // 正しい日本語名そのものは下の KaitoKit と ditto で必ず照合する。
            let baseline = try String(contentsOf: directory.appendingPathComponent("original-7zz-l.log"), encoding: .utf8)
            let originalNames = baseline.components(separatedBy: "----------\n").last!
                .split(separator: "\n").filter { $0.hasPrefix("Path = ") }.map { String($0.dropFirst(7)) }
            XCTAssertTrue(legacyOriginalIndices.allSatisfy { originalNames.indices.contains($0) })
            XCTAssertEqual(sevenNames, legacyOriginalIndices.map { originalNames[$0] }
                           + expected.dropFirst(legacyOriginalIndices.count).map(\.name))
        } else {
            XCTAssertEqual(sevenNames, expected.map { $0.name.hasSuffix("/") ? String($0.name.dropLast()) : $0.name })
        }
        let extracted = directory.appendingPathComponent("ditto")
        let ditto = try run(ReferenceTool.ditto, ["-x", "-k", archive.path, extracted.path], log: "ditto-x", allowed: empty ? [1] : [0])
        if empty {
            // EOCD だけの正当な空 ZIP も ditto は拒否する。結果を成功と偽らない。
            XCTAssertEqual(ditto, "ditto: Incorrect pkzip signature\n")
        }
        _ = try run(ReferenceTool.tar, ["-tf", archive.path], log: "bsdtar-t")
        try TestSupport.assertKaitoKitRoundTrip(archive, expected: expected) { entry, item in
            XCTAssertEqual(entry.crc32, CRC32.checksum(item.data), item.name)
        }
        try EncoderTestTiming.measure("test.zip-verify.extracted-files") {
            if !empty, expected.allSatisfy({ $0.kind == .file && $0.data.isEmpty }) {
                try assertOnlyEmptyFiles(in: extracted, names: expected.map(\.name))
                return
            }
            for item in expected {
                let file = extracted.appendingPathComponent(item.name)
                switch item.kind {
                case .file:
                    XCTAssertEqual(try Data(contentsOf: file), item.data, item.name)
                case .symlink:
                    XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: file.path), String(decoding: item.data, as: UTF8.self))
                case .directory:
                    var isDirectory: ObjCBool = false
                    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory))
                    XCTAssertTrue(isDirectory.boolValue)
                default: XCTFail("unexpected fixture kind")
                }
            }
        }
    }

    /// 期待する entry がすべて空ファイルのときの照合。65,536 個を開いて読む代わりに展開先を一度たどり、
    /// directory 以外の名前の集合と、各項目が読取り可能で大きさ 0 の通常ファイルであることを確かめる。
    static func assertOnlyEmptyFiles(in directory: URL, names: [String]) throws {
        let root = directory.path + "/"
        var found: Set<String> = [], rejected: [String] = []
        for case let name as String in try XCTUnwrap(FileManager.default.enumerator(atPath: directory.path)) {
            var info = stat()
            guard lstat(root + name, &info) == 0 else { rejected.append(name); continue }
            if info.st_mode & S_IFMT == S_IFDIR { continue }
            found.insert(name)
            if info.st_mode & S_IFMT != S_IFREG || info.st_mode & S_IRUSR == 0 || info.st_size != 0 { rejected.append(name) }
        }
        // 食い違いの名前だけを出し、65,536 件の集合を失敗の文面に載せない。
        let expected = Set(names)
        XCTAssertEqual(expected.subtracting(found).sorted().prefix(20), [], "missing from \(directory.path)")
        XCTAssertEqual(found.subtracting(expected).sorted().prefix(20), [], "unexpected in \(directory.path)")
        XCTAssertEqual(rejected.sorted().prefix(20), [], "not an empty regular file in \(directory.path)")
    }
}

// 公開 ZIP byte 表に基づく検査器。製品の serializer を oracle にしない。
struct ZipBytes {
    let data: Data
    func u16(_ offset: Int) -> UInt16 { data.uint16LE(at: offset) }
    func u32(_ offset: Int) -> UInt32 { data.uint32LE(at: offset) }
    func u64(_ offset: Int) -> UInt64 { data.uint64LE(at: offset) }
    var end: Int { data.count - 22 }
    var central: Int {
        if u32(end + 16) == UInt32.max {
            return Int(u64(Int(u64(end - 12)) + 48))
        }
        return Int(u32(end + 16))
    }
    /// `offset` にある local header の後の本文の範囲。大きさは local header の値なので、
    /// descriptor や ZIP64 を使う項目では `lowerBound` だけを使い、大きさは central directory から取る。
    func payloadRange(at offset: Int) -> Range<Int> {
        let start = offset + 30 + Int(u16(offset + 26)) + Int(u16(offset + 28))
        return start..<(start + Int(u32(offset + 18)))
    }
    /// 先頭の項目の本文。
    var firstPayload: Data { data.subdata(in: payloadRange(at: 0)) }
    func extras(_ offset: Int, local: Bool) -> [UInt16: Data] {
        let fixed = local ? 30 : 46
        let nameLength = Int(u16(offset + (local ? 26 : 28)))
        let extraLength = Int(u16(offset + (local ? 28 : 30)))
        var cursor = offset + fixed + nameLength
        let end = cursor + extraLength
        var fields: [UInt16: Data] = [:]
        while cursor < end {
            let length = Int(u16(cursor + 2))
            fields[u16(cursor)] = data.subdata(in: (cursor + 4)..<(cursor + 4 + length))
            cursor += 4 + length
        }
        return fields
    }
}
