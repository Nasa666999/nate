import Foundation
import NateCore

enum XMLFileEncoding {
    private static let maximumHeaderBytes = 4096
    private static let declaration = try? NSRegularExpression(
        pattern: #"\A<\?xml(?:[ \t\r\n]+version[ \t\r\n]*=[ \t\r\n]*(?:"1\.[0-9]+"|'1\.[0-9]+'))?[ \t\r\n]+encoding[ \t\r\n]*=[ \t\r\n]*(?<quote>['"])(?<encoding>[A-Za-z][A-Za-z0-9._-]{0,63})\k<quote>(?:[ \t\r\n]+standalone[ \t\r\n]*=[ \t\r\n]*(?:"(?:yes|no)"|'(?:yes|no)'))?[ \t\r\n]*\?>"#
    )
    private static let codes: [String: UInt32] = [
        "utf-8": 65001, "utf8": 65001, "utf-16le": 1200, "utf-16be": 1201,
        "ascii": 20127, "us-ascii": 20127,
        "gb2312": 936, "gbk": 936, "gb18030": 54936, "big5": 950,
        "shift-jis": 932, "shiftjis": 932, "sjis": 932, "windows-31j": 932,
        "euc-kr": 51949, "koi8-r": 20866, "koi8-u": 21866, "tis-620": 874,
        "mac-cyrillic": 10007, "x-mac-cyrillic": 10007,
    ]

    /// 业务作用：依据文件首部的真实 XML 声明确定原代码页，再用严格解码确认整个正文。
    /// 参数说明:
    /// - data: 尚无 BOM 或显式解释权威的完整原文件字节。
    /// 返回：当前声明及物理字宽共同确认的具体编码；缺少有效声明时为空，已知冲突明确拒绝。
    static func declared(in data: Data) throws -> TextEncoding? {
        guard data.first == 0x3C || data.first == 0 else {
            return nil
        }
        let prefix = Array(data.prefix(maximumHeaderBytes))
        let endian: UInt32?
        let header: [UInt8]
        if prefix.starts(with: [0x3C, 0, 0x3F, 0, 0x78, 0, 0x6D, 0, 0x6C, 0]) {
            endian = 1200
            header = asciiUnits(in: prefix, offset: 0)
        }
        else if prefix.starts(with: [0, 0x3C, 0, 0x3F, 0, 0x78, 0, 0x6D, 0, 0x6C]) {
            endian = 1201
            header = asciiUnits(in: prefix, offset: 1)
        }
        else if prefix.starts(with: [0x3C, 0x3F, 0x78, 0x6D, 0x6C]) {
            endian = nil
            header = Array(prefix.prefix { $0 < 128 })
        }
        else {
            return nil
        }
        let text = String(decoding: header, as: UTF8.self)
        guard let match = declaration?.firstMatch(in: text, range: NSRange(location: 0, length: header.count)),
            let name = Range(match.range(withName: "encoding"), in: text)
        else {
            switch endian {
            case 1200: return .utf16LittleEndian
            case 1201: return .utf16BigEndian
            default: return nil
            }
        }
        let label = String(text[name])
        let normalized = label.lowercased().replacingOccurrences(of: "_", with: "-")
        let page = normalized == "utf-16" ? endian : codePage(named: normalized)
        // 声明不能将单字节首部解释成 UTF-16，也不能否认从真实首部取得的字节序。
        guard let page else {
            throw NateError.message("XML 声明的编码 \(label) 无法确认，请手动选择重新解释编码。")
        }
        guard endian == nil ? (page != 1200 && page != 1201) : page == endian else {
            throw NateError.message("XML 声明的编码 \(label) 与文件首部的字节序冲突。")
        }
        guard let encoding = TextEncoding.available.first(where: { $0.codePage == page && !$0.bom }) else {
            throw NateError.message("缺少 XML 声明的编码 \(label) 所需的严格转换器。")
        }
        return encoding
    }

    /// 业务作用：让文件声明复用已知代码页名称，调用方可以先应用其自身格式的编码约定。
    /// 参数说明:
    /// - label: 经过 ASCII 名称折叠的声明编码名。
    /// 返回：已知名称或明确代码页编号，其它名称为空。
    static func codePage(named label: String) -> UInt32? {
        codes[label] ?? numericPage(label)
    }

    /// 业务作用：只从已确认字节序的有限 UTF-16 首部提取 ASCII 声明。
    /// 参数说明:
    /// - prefix: 最多 4096 字节的原文开头。
    /// - offset: 当前字节序下 ASCII 实际所在的字节位置。
    /// 返回：连续的真实 ASCII 单元，首个其它原单元终止声明读取。
    private static func asciiUnits(in prefix: [UInt8], offset: Int) -> [UInt8] {
        var result: [UInt8] = []
        for index in stride(from: 0, to: prefix.count - 1, by: 2) {
            let value = prefix[index + offset]
            guard value < 128, prefix[index + 1 - offset] == 0 else {
                break
            }
            result.append(value)
        }
        return result
    }

    /// 业务作用：将明确的代码页及 ISO 编号映射到 Nate 的独立转换资源。
    /// 参数说明:
    /// - label: 已小写化的原声明编码名。
    /// 返回：合法数字标签对应的编号，不识别任意编码别名。
    private static func numericPage(_ label: String) -> UInt32? {
        for prefix in ["windows-", "cp"] where label.hasPrefix(prefix) {
            return UInt32(label.dropFirst(prefix.count))
        }
        if label.hasPrefix("iso-8859-"), let part = UInt32(label.dropFirst(9)), (1...16).contains(part) {
            return 28590 + part
        }
        return nil
    }
}
