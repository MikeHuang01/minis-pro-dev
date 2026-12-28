// Compile together with Views/ContentView/DelimitedTextDocument.swift as main.swift.
import Foundation

typealias Preview = DelimitedTextDocument
func check(_ message: String, _ pass: Bool) {
    precondition(pass, message)
    print("PASS \(message)")
}
func preview(_ text: String, tab: Bool = false) throws -> Preview {
    try Preview(data: Data(text.utf8), tab: tab)
}
let quoted = try preview("\u{feff}姓名,\"双\"\"引号\",\"多行\r\n和,号\",\r\n,空,尾,\n")
check("BOM, quoted CRLF, escaped quotes, trailing and leading empty fields",
      quoted.rows == [["姓名", "双\"引号", "多行\r\n和,号", ""], ["", "空", "尾", ""]])
check("text view receives original decoded content", quoted.text.hasPrefix("姓名,\"双\"\"引号\""))
check("TSV preserves commas and embedded tabs", try preview("1\t\"a\tb\"\tc,d", tab: true).rows == [["1", "a\tb", "c,d"]])
check("empty input", try preview("").rows.isEmpty)
check("lone CR and empty records", try preview("a\r\rb").rows == [["a"], [""], ["b"]])
check("cells are literal, not evaluated", try preview("=1+2,@a,🧪").rows == [["=1+2", "@a", "🧪"]])
let large = try preview(String(repeating: "1,2\n", count: 333))
check("count all complete lines while retaining 200", large.rows.count == 200 && large.rowCount == 333)
let wide = try preview(String(repeating: "x,", count: 400) + "y\n")
check("wide input stays bounded", wide.rows.first?.count == Preview.columnLimit && wide.columnCount == 401)
let gb = Data([208, 213, 195, 251, 44, 214, 208, 206, 196, 178, 226, 202, 212])
let big = Data([169, 109, 166, 87, 44, 164, 164, 164, 229, 180, 250, 184, 213])
check("GBK", try Preview(data: gb, tab: false).rows == [["姓名", "中文测试"]])
check("Big5", try Preview(data: big, tab: false).rows == [["姓名", "中文測試"]])
check("ambiguous encoding can be overridden", try Preview(data: big, tab: false, codec: .big5).text == "姓名,中文測試")
check("UTF-16 BOM", try Preview(data: Data([255, 254, 65, 0, 44, 0, 66, 0]), tab: false).rows == [["A", "B"]])
let partial = try Preview(data: Data("中文,好\n2,未完成".utf8.dropLast()), tab: false, truncatedSize: 100)
check("cut UTF-8 scalar does not corrupt earlier rows or offer partial cells", partial.rows == [["中文", "好"]])
let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".TSV")
let sample = Data(("1\t2\n" + String(repeating: "a", count: Preview.byteLimit)).utf8)
try sample.write(to: temporary, options: .withoutOverwriting)
defer { try? FileManager.default.removeItem(at: temporary) }
let disk = try Preview.load(temporary, codec: .automatic)
check("actual file read respects byte limit and TSV case", disk.text.utf8.count == Preview.byteLimit && disk.truncatedSize == Int64(sample.count) && disk.rows == [["1", "2"]])
check("source file stays unchanged", try Data(contentsOf: temporary) == sample)
print("ALL PASSED")
