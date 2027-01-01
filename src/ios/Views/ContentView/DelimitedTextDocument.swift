import Foundation
import CoreFoundation

/// Read-only preview. The original bytes are never rewritten or evaluated.
struct DelimitedTextDocument: Sendable {
    enum Codec: String, CaseIterable, Sendable {
        case automatic = "Automatic", utf8 = "UTF-8", gbk = "GBK / GB18030", big5 = "Big5"
    }
    static let rowLimit = 200
    static let columnLimit = 64
    static let byteLimit = 2 * 1024 * 1024
    let text: String
    let rows: [[String]]
    let rowCount: Int
    let columnCount: Int
    let truncatedSize: Int64?

    /// Keep the original file indices (including row 1 as header). Never reorder the document.
    func previewIndices(search: String, sort: Int?, ascending: Bool) -> [Int] {
        guard !rows.isEmpty else { return [] }
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var indices = rows.indices.dropFirst().filter { index in
            needle.isEmpty || rows[index].contains { $0.localizedCaseInsensitiveContains(needle) }
        }
        if let column = sort, (0..<min(columnCount, Self.columnLimit)).contains(column) {
            func value(_ index: Int) -> String { column < rows[index].count ? rows[index][column] : "" }
            let numbers = indices.map { Double(value($0)) }
            let numeric = !numbers.isEmpty && numbers.allSatisfy { $0?.isFinite == true }
            indices.sort { left, right in
                let lhs = value(left), rhs = value(right)
                if numeric, let x = Double(lhs), let y = Double(rhs) {
                    return x == y ? left < right : (ascending ? x < y : x > y)
                }
                let result = lhs.localizedStandardCompare(rhs)
                if result == .orderedSame { return left < right }
                return ascending ? result == .orderedAscending : result == .orderedDescending
            }
        }
        return [0] + indices
    }

    static func supports(_ url: URL) -> Bool {
        ["csv", "tsv"].contains(url.pathExtension.lowercased())
    }

    static func load(_ url: URL, codec: Codec) throws -> Self {
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var bytes = Data()
        while bytes.count <= byteLimit {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: min(65536, byteLimit + 1 - bytes.count)), !chunk.isEmpty else { break }
            bytes.append(chunk)
        }
        let clipped = bytes.count > byteLimit
        let size = clipped ? Int64(clamping: try handle.seekToEnd()) : nil
        if clipped { bytes.removeLast() }
        return try Self(data: bytes, tab: url.pathExtension.lowercased() == "tsv", codec: codec, truncatedSize: size)
    }

    init(data: Data, tab: Bool, codec: Codec = .automatic, truncatedSize: Int64? = nil) throws {
        guard let decoded = Self.decode(data, codec: codec, clipped: truncatedSize != nil) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        text = decoded
        self.truncatedSize = truncatedSize
        let separator: UInt8 = tab ? 9 : 44
        let bytes = Array(decoded.utf8)
        var records = [[String]](), row = [String](), field = [UInt8]()
        var count = 0, columns = 0, maxColumns = 0
        var i = 0, quoted = false, atStart = true, pending = false
        func finishField() {
            if count < Self.rowLimit && columns < Self.columnLimit {
                row.append(String(decoding: field, as: UTF8.self))
                field.removeAll(keepingCapacity: true)
            }
            columns += 1
            atStart = true
        }
        func finishRow() {
            finishField()
            if count < Self.rowLimit {
                maxColumns = max(maxColumns, columns)
                records.append(row)
                row = []
            }
            columns = 0
            count += 1
            pending = false
        }
        // Structural characters are ASCII, so quoted CRLF and multi-byte text
        // stay intact. Count omitted rows without allocating their fields.
        while i < bytes.count {
            if i & 0x3fff == 0 { try Task.checkCancellation() }
            let b = bytes[i]
            i += 1
            pending = true
            if b == 34 {
                if quoted {
                    if i < bytes.count && bytes[i] == 34 { i += 1 }
                    else { quoted = false; continue }
                } else if atStart { quoted = true; atStart = false; continue }
            } else if !quoted {
                if b == separator { finishField(); continue }
                if b == 10 || b == 13 {
                    if b == 13 && i < bytes.count && bytes[i] == 10 { i += 1 }
                    finishRow()
                    continue
                }
            }
            if count < Self.rowLimit && columns < Self.columnLimit { field.append(b) }
            atStart = false
        }
        // Do not expose a partial final cell as a complete copyable value.
        if pending && truncatedSize == nil { finishRow() }
        rows = records
        rowCount = count
        columnCount = maxColumns
    }

    private static func decode(_ data: Data, codec: Codec, clipped: Bool) -> String? {
        // A bounded read can end halfway through a multi-byte scalar. Only trim
        // at a known cut, never silently drop malformed bytes from a complete file.
        func read(_ encoding: String.Encoding, skip: Int = 0) -> String? {
            for trim in 0...(clipped ? 3 : 0) where data.count >= skip + trim {
                if let result = String(data: data.dropFirst(skip).dropLast(trim), encoding: encoding) { return result }
            }
            return nil
        }
        if codec == .automatic {
            if data.starts(with: [0xff, 0xfe, 0, 0]) || data.starts(with: [0, 0, 0xfe, 0xff]) { return read(.utf32) }
            if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) { return read(.utf16) }
        }
        if codec == .automatic || codec == .utf8 {
            let utf = read(.utf8, skip: data.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0)
            if utf != nil || codec == .utf8 { return utf }
        }
        // CFStringEncodingExt: kCFStringEncodingGB_18030_2000 and kCFStringEncodingBig5.
        let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(0x0632))
        let big = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(0x0a03))
        if codec == .gbk { return read(gb) }
        if codec == .big5 { return read(big) }
        let simplified = read(gb), traditional = read(big)
        guard let a = simplified, let b = traditional else { return simplified ?? traditional ?? read(.isoLatin1) }
        // The byte ranges overlap; use the language of the decoded sample as
        // a tie-breaker and always offer a manual override in the preview.
        let common = Set("中文繁體简体簡名姓称稱号號地地址电话電話备注備註数量數量日期时间時間金額金额价格價格台灣台湾测试測試商品类别類別年月日省市区區县縣总计總計收入支出单位單位客户客戶编号編號用户用戶你好世界资料資料表格文件大小公司项目項目说明說明可以的了是在有和人我这這不为為个個上下男女单价单值值数据據".unicodeScalars)
        func score(_ value: String) -> Int {
            value.unicodeScalars.prefix(8192).reduce(0) { result, scalar in
                if common.contains(scalar) { return result + 4 }
                if (0x4e00...0x9fff).contains(scalar.value) { return result + 1 }
                return result - (scalar.value >= 128 ? 1 : 0)
            }
        }
        return score(b) > score(a) ? b : a
    }
}
