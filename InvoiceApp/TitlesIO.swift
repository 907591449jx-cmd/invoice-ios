import Foundation
import CoreFoundation
import Compression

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

    /// 生成 xlsx。传入模板时以模板为骨架（只换 sheet1.xml），
    /// 保证产出的文件与网页版导出的结构完全一致 —— iOS 的 Office 预览对结构较严，
    /// 缺 styles/theme 时会报 912 错误。模板缺失则退回纯生成。
    static func makeXlsx(rows: [(name: String, tax: String)], template: Data? = nil) -> Data {
        var sheet = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"
        sheet += "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">"
        sheet += "<sheetPr><outlinePr summaryBelow=\"1\" summaryRight=\"1\"/><pageSetUpPr/></sheetPr>"
        sheet += "<dimension ref=\"A1:B\(rows.count + 1)\"/>"
        sheet += "<sheetViews><sheetView workbookViewId=\"0\"><selection activeCell=\"A1\" sqref=\"A1\"/></sheetView></sheetViews>"
        sheet += "<sheetFormatPr baseColWidth=\"8\" defaultRowHeight=\"15\"/>"
        sheet += "<cols><col width=\"46\" customWidth=\"1\" min=\"1\" max=\"1\"/><col width=\"26\" customWidth=\"1\" min=\"2\" max=\"2\"/></cols>"
        sheet += "<sheetData>"
        func cell(_ col: String, _ row: Int, _ text: String) -> String {
            "<c r=\"\(col)\(row)\" t=\"inlineStr\" s=\"0\"><is><t xml:space=\"preserve\">\(esc(text))</t></is></c>"
        }
        sheet += "<row r=\"1\">" + cell("A", 1, "抬头名称") + cell("B", 1, "税号") + "</row>"
        for (i, r) in rows.enumerated() {
            let n = i + 2
            sheet += "<row r=\"\(n)\">" + cell("A", n, r.name) + cell("B", n, r.tax) + "</row>"
        }
        sheet += "</sheetData>"
        sheet += "<pageMargins left=\"0.75\" right=\"0.75\" top=\"1\" bottom=\"1\" header=\"0.5\" footer=\"0.5\"/>"
        sheet += "</worksheet>"

        let head = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"
        let contentTypes = head + """
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
        <Default Extension="xml" ContentType="application/xml"/>\
        <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>\
        <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>\
        <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>\
        <Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>\
        <Override PartName="/docProps/app.xml" ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/>\
        </Types>
        """
        let rels = head + """
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
        <Relationship Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml" Id="rId1"/>\
        <Relationship Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml" Id="rId2"/>\
        <Relationship Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties" Target="docProps/app.xml" Id="rId3"/>\
        </Relationships>
        """
        let workbook = head + """
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" \
        xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">\
        <workbookPr/><bookViews><workbookView visibility="visible" minimized="0" \
        showHorizontalScroll="1" showVerticalScroll="1" showSheetTabs="1" tabRatio="600" \
        firstSheet="0" activeTab="0"/></bookViews>\
        <sheets><sheet name="抬头库" sheetId="1" state="visible" r:id="rId1"/></sheets>\
        <calcPr calcId="124519" fullCalcOnLoad="1"/></workbook>
        """
        let wbRels = head + """
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
        <Relationship Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="/xl/worksheets/sheet1.xml" Id="rId1"/>\
        <Relationship Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml" Id="rId2"/>\
        </Relationships>
        """
        // 最小但完整的样式表：缺 styles.xml 时 iOS 的 Office 预览会报 912
        let styles = head + """
        <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">\
        <numFmts count="0"/>\
        <fonts count="1"><font><name val="Calibri"/><family val="2"/><color rgb="FF000000"/><sz val="11"/></font></fonts>\
        <fills count="2"><fill><patternFill/></fill><fill><patternFill patternType="gray125"/></fill></fills>\
        <borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>\
        <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>\
        <cellXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/></cellXfs>\
        <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>\
        </styleSheet>
        """
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        f.timeZone = TimeZone(secondsFromGMT: 0)
        let now = f.string(from: Date())
        let app = head + """
        <Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties">\
        <Application>电子发票工具</Application><AppVersion>1.0</AppVersion></Properties>
        """
        let core = head + """
        <cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" \
        xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/" \
        xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">\
        <dc:creator>电票通</dc:creator>\
        <dcterms:created xsi:type="dcterms:W3CDTF">\(now)</dcterms:created>\
        <dcterms:modified xsi:type="dcterms:W3CDTF">\(now)</dcterms:modified>\
        </cp:coreProperties>
        """
        // 优先用模板：保留它的 styles/theme/docProps 与全部关系声明
        if let template, var tpl = unzip(template), tpl["xl/worksheets/sheet1.xml"] != nil {
            tpl["xl/worksheets/sheet1.xml"] = Data(sheet.utf8)
            var order: [String] = ["[Content_Types].xml", "_rels/.rels", "xl/workbook.xml",
                                   "xl/_rels/workbook.xml.rels", "xl/styles.xml",
                                   "xl/theme/theme1.xml", "docProps/core.xml", "docProps/app.xml",
                                   "xl/worksheets/sheet1.xml"]
            order.append(contentsOf: tpl.keys.filter { !order.contains($0) })
            let entries = order.compactMap { k -> (String, Data)? in
                guard let v = tpl[k] else { return nil }
                return (k, v)
            }
            return zip(entries, compress: true)
        }
        let entries: [(String, Data)] = [
            ("[Content_Types].xml", Data(contentTypes.utf8)),
            ("_rels/.rels", Data(rels.utf8)),
            ("docProps/app.xml", Data(app.utf8)),
            ("docProps/core.xml", Data(core.utf8)),
            ("xl/workbook.xml", Data(workbook.utf8)),
            ("xl/_rels/workbook.xml.rels", Data(wbRels.utf8)),
            ("xl/styles.xml", Data(styles.utf8)),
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
        var out = s.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
        // 中文常被写成数字实体（&#25260; 或 &#x62AC;），不还原就是乱码
        out = decodeNumericEntities(out)
        return out.replacingOccurrences(of: "&amp;", with: "&")
    }

    /// 还原 XML 数字字符实体：&#25260;（十进制）/ &#x62AC;（十六进制）
    private static func decodeNumericEntities(_ s: String) -> String {
        guard s.contains("&#") else { return s }
        guard let re = try? NSRegularExpression(pattern: "&#(x?)([0-9A-Fa-f]+);", options: []) else { return s }
        let ns = s as NSString
        var result = ""
        var last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            if m.range.location > last {
                result += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            }
            let isHex = m.range(at: 1).length > 0
            let digits = ns.substring(with: m.range(at: 2))
            if let code = UInt32(digits, radix: isHex ? 16 : 10), let scalar = Unicode.Scalar(code) {
                result.append(Character(scalar))
            } else {
                result += ns.substring(with: m.range)
            }
            last = m.range.location + m.range.length
        }
        if last < ns.length { result += ns.substring(from: last) }
        return result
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

    /// 导入失败时给出具体原因，避免只报「没有可识别的抬头」
    static func diagnose(data: Data, filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        guard ["xlsx", "xlsm"].contains(ext) else {
            if ["csv", "txt"].contains(ext) { return "文本文件里没有抬头行" }
            if ext == "json" { return "JSON 里没有 items 数组" }
            return "不支持的文件类型 .\(ext)"
        }
        guard let entries = unzip(data) else {
            return "ZIP 打不开（\(data.count) 字节，文件可能损坏）"
        }
        guard let key = entries.keys.first(where: { $0.hasPrefix("xl/worksheets/sheet") }) else {
            let names = entries.keys.sorted().prefix(3).joined(separator: ", ")
            return "ZIP 里没有工作表（部件：\(names)）"
        }
        guard let sheet = String(data: entries[key]!, encoding: .utf8) else {
            return "工作表无法按文本读取（\(entries[key]!.count) 字节）"
        }
        let rowCount = regexAll(sheet, pattern: "<row[^>]*>([\\s\\S]*?)</row>").count
        return "工作表 \(sheet.count) 字符、\(rowCount) 行，但没解析出名称+税号"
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
    /// 打包 ZIP。compress=true 时用 raw DEFLATE（与网页版 openpyxl 产出一致）。
    /// 字段按 ZIP 规范逐字节对齐：central header 必须正好 46 字节，
    /// 少写 diskStart/internalAttrs 会让中央目录整体错位，文件即损坏（iOS 报 912）。
    private static func zip(_ entries: [(String, Data)], compress: Bool = false) -> Data {
        let cal = Calendar(identifier: .gregorian)
        let now = Date()
        let dv = UInt16(((cal.component(.year, from: now) - 1980) << 9)
                        | (cal.component(.month, from: now) << 5)
                        | cal.component(.day, from: now))
        let tv = UInt16((cal.component(.hour, from: now) << 11)
                        | (cal.component(.minute, from: now) << 5)
                        | (cal.component(.second, from: now) / 2))
        var tvl = tv.littleEndian, dvl = dv.littleEndian
        let zipTime: [UInt8] = withUnsafeBytes(of: tvl) { Array($0) } + withUnsafeBytes(of: dvl) { Array($0) }
        let flag: [UInt8] = [0x00, 0x08]          // bit 11 = 文件名 UTF-8

        let out = NSMutableData()
        var central: [(name: String, crc: UInt32, csize: UInt32, usize: UInt32, offset: UInt32, method: UInt16)] = []
        for (name, raw) in entries {
            let nameData = Data(name.utf8)
            // 压缩失败或压不小就退回 STORE，否则 method 与实际数据不符会损坏 ZIP
            var payload = raw
            var method: UInt16 = 0
            if compress {
                let packed = deflate(raw)
                if !packed.isEmpty && packed.count < raw.count {
                    payload = packed
                    method = 8
                }
            }
            let crc = crc32(raw)
            let offset = UInt32(out.length)

            var local = Data([0x50, 0x4B, 0x03, 0x04])
            local.append(contentsOf: [20, 0])                                     // version needed
            local.append(contentsOf: flag)                                         // flags
            local.append(contentsOf: withUnsafeBytes(of: method.littleEndian) { Array($0) })
            local.append(contentsOf: zipTime)                                       // time + date
            local.append(contentsOf: withUnsafeBytes(of: crc.littleEndian) { Array($0) })
            local.append(contentsOf: withUnsafeBytes(of: UInt32(payload.count).littleEndian) { Array($0) })
            local.append(contentsOf: withUnsafeBytes(of: UInt32(raw.count).littleEndian) { Array($0) })
            local.append(contentsOf: withUnsafeBytes(of: UInt16(nameData.count).littleEndian) { Array($0) })
            local.append(contentsOf: [0, 0])                                       // extra length
            local.append(nameData)
            local.append(payload)
            out.append(local)
            central.append((name, crc, UInt32(payload.count), UInt32(raw.count), offset, method))
        }

        let centralStart = UInt32(out.length)
        for c in central {
            let nameData = Data(c.name.utf8)
            var cd = Data([0x50, 0x4B, 0x01, 0x02])
            cd.append(contentsOf: [20, 0])                                          // version made by
            cd.append(contentsOf: [20, 0])                                          // version needed
            cd.append(contentsOf: flag)                                             // flags
            cd.append(contentsOf: withUnsafeBytes(of: c.method.littleEndian) { Array($0) })
            cd.append(contentsOf: zipTime)                                           // time + date
            cd.append(contentsOf: withUnsafeBytes(of: c.crc.littleEndian) { Array($0) })
            cd.append(contentsOf: withUnsafeBytes(of: c.csize.littleEndian) { Array($0) })
            cd.append(contentsOf: withUnsafeBytes(of: c.usize.littleEndian) { Array($0) })
            cd.append(contentsOf: withUnsafeBytes(of: UInt16(nameData.count).littleEndian) { Array($0) })
            cd.append(contentsOf: [0, 0])                                           // extra length
            cd.append(contentsOf: [0, 0])                                           // comment length
            cd.append(contentsOf: [0, 0])                                           // disk number start
            cd.append(contentsOf: [0, 0])                                           // internal attributes
            cd.append(contentsOf: withUnsafeBytes(of: UInt32(0).littleEndian) { Array($0) })  // external attributes
            cd.append(contentsOf: withUnsafeBytes(of: c.offset.littleEndian) { Array($0) })
            cd.append(nameData)
            out.append(cd)
        }

        let centralSize = UInt32(out.length) - centralStart
        var end = Data([0x50, 0x4B, 0x05, 0x06, 0, 0, 0, 0])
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

    /// raw DEFLATE 压缩（ZIP 用；COMPRESSION_ZLIB 输出的正是无头的 raw deflate）
    private static func deflate(_ data: Data) -> Data {
        let src = [UInt8](data)
        if src.isEmpty { return data }
        let cap = src.count + 128
        var dst = [UInt8](repeating: 0, count: cap)
        let n = src.withUnsafeBufferPointer { inBuf in
            dst.withUnsafeMutableBufferPointer { outBuf in
                compression_encode_buffer(outBuf.baseAddress!, cap, inBuf.baseAddress!, inBuf.count, nil, COMPRESSION_ZLIB)
            }
        }
        return n > 0 ? Data(dst.prefix(n)) : data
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
            if method == 8 {
                guard let inflated = inflateData(content) else {
                    pos = dataStart + compSize        // 解压失败：跳过该部件，不把压缩数据当内容
                    continue
                }
                content = inflated
            }
            if !name.isEmpty { out[name] = content }
            pos = dataStart + compSize
        }
        return out.isEmpty ? nil : out
    }

    /// 解 ZIP 里的 deflate 数据。
    /// 注意：ZIP 用的是 raw DEFLATE（RFC 1951，无 zlib header），
    /// 必须用 COMPRESSION_ZLIB（Apple 的这个常量就是 raw DEFLATE），
    /// 不能用 inflateInit_（那是 RFC 1950 带 header 的格式，会直接报 data error）。
    private static func inflateData(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        let src = [UInt8](data)
        var cap = max(src.count * 6, 65536)
        for _ in 0..<5 {
            var dst = [UInt8](repeating: 0, count: cap)
            let n = compression_decode_buffer(&dst, cap, src, src.count, nil, COMPRESSION_ZLIB)
            if n > 0 { return Data(dst.prefix(n)) }
            cap *= 4
        }
        return nil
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
