import Foundation
import CoreFoundation
import zlib

/// 抬头库的 Excel 导入导出：手写最小 xlsx（ZIP + XML），不依赖第三方库。
final class TitlesIO {

    // MARK: - 归一化（与网页版 titles.py 一致）

    /// 全角转半角 + 去不可见字符
    private static func clean(_ s: String) -> String {
        // precomposedStringWithCompatibilityMapping 等价于 Python 的 NFKC
        var out = s.precomposedStringWithCompatibilityMapping
        out = out.unicodeScalars.filter { sc in
            let v = sc.value
            // 去掉零宽与控制字符
            if v == 0x200B || v == 0x200C || v == 0x200D || v == 0xFEFF { return false }
            if v < 0x20 && v != 0x09 { return false }
            return true
        }.map(String.init).joined()
        return out
    }

    /// 抬头名称：去所有空白、英文大写
    static func normName(_ s: String) -> String {
        clean(s).components(separatedBy: .whitespacesAndNewlines).joined().uppercased()
    }

    /// 税号：去空格/连字符、英文大写
    static func normTax(_ s: String) -> String {
        clean(s).replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\u{3000}", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "—", with: "")
            .replacingOccurrences(of: "－", with: "")
            .uppercased()
    }

    static func key(_ name: String, _ tax: String) -> String {
        normName(name) + "|" + normTax(tax)
    }

    // MARK: - 生成 xlsx

    static func makeXlsx(rows: [(name: String, tax: String)]) -> Data {
        let header = ["抬头名称", "税号"]
        var sheet = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
        sheet += "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData>"
        func cell(_ col: String, _ row: Int, _ text: String) -> String {
            "<c r=\"\(col)\(row)\" t=\"inlineStr\"><is><t xml:space=\"preserve\">\(esc(text))</t></is></c>"
        }
        sheet += "<row r=\"1\">" + cell("A", 1, header[0]) + cell("B", 1, header[1]) + "</row>"
        for (i, r) in rows.enumerated() {
            let n = i + 2
            sheet += "<row r=\"\(n)\">" + cell("A", n, r.name) + cell("B", n, r.tax) + "</row>"
        }
        sheet += "</sheetData></worksheet>"

        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
        <Default Extension="xml" ContentType="application/xml"/>\
        <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>\
        <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>\
        </Types>
        """
        let rels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>\
        </Relationships>
        """
        let workbook = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" \
        xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">\
        <sheets><sheet name="抬头库" sheetId="1" r:id="rId1"/></sheets></workbook>
        """
        let wbRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>\
        </Relationships>
        """
        let entries: [(String, Data)] = [
            ("[Content_Types].xml", Data(contentTypes.utf8)),
            ("_rels/.rels", Data(rels.utf8)),
            ("xl/workbook.xml", Data(workbook.utf8)),
            ("xl/_rels/workbook.xml.rels", Data(wbRels.utf8)),
            ("xl/worksheets/sheet1.xml", Data(sheet.utf8))
        ]
        return zip(entries)
    }

    private static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: - 解析导入文件

    static func parse(data: Data, filename: String) -> [(name: String, tax: String)] {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "xlsx", "xlsm":
            return parseXlsx(data)
        case "json":
            return parseJSON(data)
        case "csv", "txt":
            return parseText(data)
        default:
            // 未知扩展名：先当文本试
            return parseText(data)
        }
    }

    /// 解析 xlsx：支持 sharedStrings / inlineStr / 数字单元格
    private static func parseXlsx(_ data: Data) -> [(name: String, tax: String)] {
        guard let entries = unzip(data) else { return [] }
        var shared: [String] = []
        if let ss = entries["xl/sharedStrings.xml"], let t = String(data: ss, encoding: .utf8) {
            shared = regexAll(t, pattern: "<si>([\\s\\S]*?)</si>").map { block in
                // 一个 si 里可能有多个 <t>（富文本分段），拼接
                regexAll(block, pattern: "<t[^>]*>([\\s\\S]*?)</t>").joined()
            }
        }
        guard let sheetKey = entries.keys.first(where: { $0.hasPrefix("xl/worksheets/sheet") }),
              let sheetData = entries[sheetKey], let sheet = String(data: sheetData, encoding: .utf8) else {
            return []
        }
        var rows: [[String]] = []
        for rowBlock in regexAll(sheet, pattern: "<row[^>]*>([\\s\\S]*?)</row>") {
            var cells: [String] = []
            for m in cellsIn(rowBlock) {
                if m.type == "s" {
                    let idx = Int(m.value.trimmingCharacters(in: .whitespaces)) ?? -1
                    cells.append(idx >= 0 && idx < shared.count ? decodeEntities(shared[idx]) : "")
                } else if m.type == "inlineStr" {
                    cells.append(decodeEntities(m.value))
                } else {
                    cells.append(decodeEntities(normalizeNumber(m.value)))
                }
            }
            rows.append(cells)
        }
        return rowsToPairs(rows)
    }

    /// 从一个 row 的 XML 里取出各单元格的 (类型, 值)
    private static func cellsIn(_ row: String) -> [(type: String, value: String)] {
        guard let re = try? NSRegularExpression(pattern: "<c([^>]*?)(?:/>|>([\\s\\S]*?)</c>)", options: []) else { return [] }
        let ns = row as NSString
        var out: [(String, String)] = []
        for m in re.matches(in: row, range: NSRange(location: 0, length: ns.length)) {
            let attrs = m.range(at: 1).location != NSNotFound ? ns.substring(with: m.range(at: 1)) : ""
            let inner = (m.numberOfRanges > 2 && m.range(at: 2).location != NSNotFound) ? ns.substring(with: m.range(at: 2)) : ""
            var type = ""
            if let t = regexAll(attrs, pattern: "t=\"([^\"]*)\"").first { type = t }
            if type == "inlineStr" {
                let txt = regexAll(inner, pattern: "<t[^>]*>([\\s\\S]*?)</t>").joined()
                out.append(("inlineStr", txt))
                continue
            }
            let v = regexAll(inner, pattern: "<v>([\\s\\S]*?)</v>").first ?? ""
            out.append((type, v))
        }
        return out
    }

    /// Excel 把长数字存成 1.23457E+19 时还原成整数串
    private static func normalizeNumber(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return "" }
        let low = t.lowercased()
        guard low.contains("e") else { return t }
        if let d = Double(t) {
            let f = NumberFormatter()
            f.numberStyle = .decimal
            f.maximumFractionDigits = 0
            f.usesGroupingSeparator = false
            if let str = f.string(from: NSNumber(value: d)) { return str }
        }
        return t
    }

    private static func decodeEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    /// JSON：{"items":[{"name":..,"tax_id":..}]} 或直接数组
    private static func parseJSON(_ data: Data) -> [(name: String, tax: String)] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return [] }
        var arr: [[String: Any]] = []
        if let dict = obj as? [String: Any] {
            arr = dict["items"] as? [[String: Any]] ?? []
        } else if let a = obj as? [[String: Any]] {
            arr = a
        }
        return arr.map { item in
            let name = (item["name"] as? String) ?? (item["抬头名称"] as? String) ?? ""
            let tax = (item["tax_id"] as? String) ?? (item["税号"] as? String) ?? ""
            return (name, tax)
        }
    }

    /// CSV/TXT：UTF-8 优先，失败回退 GBK（Windows Excel 导出）
    private static func parseText(_ data: Data) -> [(name: String, tax: String)] {
        var text: String?
        if let t = String(data: data, encoding: .utf8), !t.isEmpty {
            text = t
        } else {
            let gbk = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
            text = String(data: data, encoding: String.Encoding(rawValue: gbk))
        }
        guard let content = text else { return [] }
        var rows: [[String]] = []
        for line in content.components(separatedBy: .newlines) {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.isEmpty { continue }
            // 逗号 / 制表符 / 全角逗号分隔
            var parts: [String]
            if l.contains("\t") { parts = l.components(separatedBy: "\t") }
            else if l.contains(",") { parts = l.components(separatedBy: ",") }
            else if l.contains("，") { parts = l.components(separatedBy: "，") }
            else { parts = [l] }
            rows.append(parts.map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) })
        }
        return rowsToPairs(rows)
    }

    /// 行转 (名称, 税号)：识别表头并按关键词定位列，没有表头就默认第 1/2 列
    private static func rowsToPairs(_ rows: [[String]]) -> [(name: String, tax: String)] {
        guard !rows.isEmpty else { return [] }
        var nameCol = 0, taxCol = 1
        var start = 0
        let first = rows[0].map { $0.trimmingCharacters(in: .whitespaces) }
        let nameWords = ["抬头", "名称", "购买方", "公司"]
        let taxWords = ["税号", "识别", "信用"]
        func hit(_ cell: String, _ words: [String]) -> Bool { words.contains { cell.contains($0) } }
        if first.contains(where: { hit($0, nameWords) }) || first.contains(where: { hit($0, taxWords) }) {
            start = 1
            for (i, c) in first.enumerated() {
                if hit(c, nameWords) && !hit(c, taxWords) { nameCol = i }
                if hit(c, taxWords) { taxCol = i }
            }
        }
        var out: [(String, String)] = []
        for r in rows[start...] {
            let name = nameCol < r.count ? r[nameCol] : ""
            let tax = taxCol < r.count ? r[taxCol] : ""
            if name.isEmpty && tax.isEmpty { continue }
            out.append((name, tax))
        }
        return out
    }

    // MARK: - XML 正则工具

    private static func regexAll(_ text: String, pattern: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard m.numberOfRanges > 1, m.range(at: 1).location != NSNotFound else { return nil }
            return ns.substring(with: m.range(at: 1))
        }
    }

    // MARK: - ZIP 读写

    /// 生成内存 ZIP（store 方式，无压缩，Excel 可正常打开）
    private static func zip(_ entries: [(String, Data)]) -> Data {
        let out = NSMutableData()
        var central: [(name: String, crc: UInt32, size: UInt32, offset: UInt32)] = []
        for (name, content) in entries {
            let nameData = Data(name.utf8)
            let crc = crc32(content)
            let offset = UInt32(out.length)
            var local = Data()
            local.append(contentsOf: [0x50, 0x4B, 0x03, 0x04])
            local.append(contentsOf: [20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
            var cr = crc.littleEndian
            var sz = UInt32(content.count).littleEndian
            var nl = UInt16(nameData.count).littleEndian
            local.append(contentsOf: withUnsafeBytes(of: cr) { Array($0) })
            local.append(contentsOf: withUnsafeBytes(of: sz) { Array($0) })
            local.append(contentsOf: withUnsafeBytes(of: sz) { Array($0) })
            local.append(contentsOf: withUnsafeBytes(of: nl) { Array($0) })
            local.append(contentsOf: withUnsafeBytes(of: UInt16(0).littleEndian) { Array($0) })
            local.append(nameData)
            local.append(content)
            out.append(local)
            central.append((name, crc, UInt32(content.count), offset))
        }
        let centralStart = UInt32(out.length)
        for c in central {
            let nameData = Data(c.name.utf8)
            var cd = Data()
            cd.append(contentsOf: [0x50, 0x4B, 0x01, 0x02])
            cd.append(contentsOf: [20, 0, 20, 0, 0, 0, 0, 0, 0, 0, 0, 0])
            var cr = c.crc.littleEndian, sz = c.size.littleEndian, off = c.offset.littleEndian
            var nl = UInt16(nameData.count).littleEndian
            cd.append(contentsOf: withUnsafeBytes(of: cr) { Array($0) })
            cd.append(contentsOf: withUnsafeBytes(of: sz) { Array($0) })
            cd.append(contentsOf: withUnsafeBytes(of: sz) { Array($0) })
            cd.append(contentsOf: withUnsafeBytes(of: nl) { Array($0) })
            for _ in 0..<2 { cd.append(contentsOf: withUnsafeBytes(of: UInt16(0).littleEndian) { Array($0) }) }
            cd.append(contentsOf: withUnsafeBytes(of: UInt16(0).littleEndian) { Array($0) })
            cd.append(contentsOf: withUnsafeBytes(of: UInt16(0).littleEndian) { Array($0) })
            cd.append(contentsOf: withUnsafeBytes(of: UInt32(0).littleEndian) { Array($0) })
            cd.append(contentsOf: withUnsafeBytes(of: off) { Array($0) })
            cd.append(nameData)
            out.append(cd)
        }
        let centralSize = UInt32(out.length) - centralStart
        var end = Data()
        end.append(contentsOf: [0x50, 0x4B, 0x05, 0x06, 0, 0, 0, 0])
        var cn = UInt16(central.count).littleEndian
        var cs = centralSize.littleEndian, co = centralStart.littleEndian
        end.append(contentsOf: withUnsafeBytes(of: cn) { Array($0) })
        end.append(contentsOf: withUnsafeBytes(of: cn) { Array($0) })
        end.append(contentsOf: withUnsafeBytes(of: cs) { Array($0) })
        end.append(contentsOf: withUnsafeBytes(of: co) { Array($0) })
        end.append(contentsOf: [0, 0])
        out.append(end)
        return out as Data
    }

    /// 解 ZIP（仅支持 store/deflate）
    private static func unzip(_ data: Data) -> [String: Data]? {
        var out: [String: Data] = [:]
        let bytes = [UInt8](data)
        var pos = 0
        while pos + 30 <= bytes.count {
            guard bytes[pos] == 0x50, bytes[pos+1] == 0x4B, bytes[pos+2] == 0x03, bytes[pos+3] == 0x04 else { break }
            let method = UInt16(bytes[pos+8]) | (UInt16(bytes[pos+9]) << 8)
            let compSize = Int(UInt32(bytes[pos+18]) | (UInt32(bytes[pos+19]) << 8) | (UInt32(bytes[pos+20]) << 16) | (UInt32(bytes[pos+21]) << 24))
            let nameLen = Int(UInt16(bytes[pos+26]) | (UInt16(bytes[pos+27]) << 8))
            let extraLen = Int(UInt16(bytes[pos+28]) | (UInt16(bytes[pos+29]) << 8))
            let nameStart = pos + 30
            let dataStart = nameStart + nameLen + extraLen
            guard dataStart + compSize <= bytes.count else { break }
            let name = String(bytes: bytes[nameStart..<(nameStart + nameLen)], encoding: .utf8) ?? ""
            var content = Data(bytes[dataStart..<(dataStart + compSize)])
            if method == 8, let inflated = inflateData(content) { content = inflated }
            if !name.isEmpty { out[name] = content }
            pos = dataStart + compSize
        }
        return out.isEmpty ? nil : out
    }

    private static func inflateData(_ data: Data) -> Data? {
        var input = [UInt8](data)
        var out = [UInt8](repeating: 0, count: max(data.count * 12, 8192))
        var stream = z_stream()
        let ok = input.withUnsafeMutableBufferPointer { inBuf in
            out.withUnsafeMutableBufferPointer { outBuf -> Bool in
                stream.next_in = inBuf.baseAddress!
                stream.avail_in = uInt(inBuf.count)
                stream.next_out = outBuf.baseAddress!
                stream.avail_out = uInt(outBuf.count)
                let st = inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
                guard st == Z_OK else { return false }
                _ = inflate(&stream, Z_FINISH)
                inflateEnd(&stream)
                return true
            }
        }
        guard ok else { return nil }
        return Data(out.prefix(Int(stream.total_out)))
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for b in data {
            crc ^= UInt32(b)
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 != 0 ? 0xEDB88320 : 0) }
        }
        return ~crc
    }
}
