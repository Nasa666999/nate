import Foundation
import NateCore

enum HTMLFileEncoding {
    private static let extensions: Set<String> = ["htm", "html", "shtml"]
    private static let maximumHeaderBytes = 1024
    private static let rawTextTags: Set<String> = [
        "script", "style", "title", "textarea", "xmp", "iframe", "noembed", "noframes",
    ]
    private static let trailingCharset = try? NSRegularExpression(
        pattern: #"(?:\A|;)[\t\n\u000C\r ]*charset[\t\n\u000C\r ]*=[\t\n\u000C\r ]*(?:"([^"]*)"|'([^']*)'|([^;\t\n\u000C\r ]+))"#,
        options: .caseInsensitive
    )

    /// 业务作用：从 HTML 文件开头确定有效的字符集提示，不把注释、原始文字或其它文件误当声明。
    /// 参数说明:
    /// - data: 无显式编码及传输 BOM 的原文件字节。
    /// - pathExtension: 实际文件名扩展名，作为是否检查 HTML 首部的资格。
    /// 返回：第一个受支持的请求；只有未知声明时给出手动选择入口，无声明时为空。
    static func declared(in data: Data, pathExtension: String) throws -> TextEncoding? {
        guard extensions.contains(pathExtension.lowercased()) else {
            return nil
        }
        var scanner = Scanner(bytes: Array(data.prefix(maximumHeaderBytes)))
        var unknown: String?
        var templates = 0
        while let tag = scanner.next() {
            if tag.name == "template" {
                templates = tag.closing ? max(0, templates - 1) : templates + 1
                continue
            }
            guard !tag.closing else {
                continue
            }
            if tag.name == "plaintext" {
                break
            }
            if rawTextTags.contains(tag.name) {
                scanner.skipRawText(named: tag.name)
            }
            guard templates == 0, tag.name == "meta" else {
                continue
            }
            let attrs = tag.attributes
            let label = attrs["charset"]
                ?? (attrs["http-equiv"]?.lowercased() == "content-type" ? charset(from: attrs["content"]) : nil)
            guard let label else {
                continue
            }
            let trimmed = label.trimmingCharacters(in: CharacterSet(charactersIn: "\t\n\u{000C}\r "))
            guard !trimmed.isEmpty else {
                continue
            }
            if let page = codePage(for: trimmed),
                let encoding = TextEncoding.available.first(where: { $0.codePage == page && !$0.bom })
            {
                return encoding
            }
            unknown = unknown ?? trimmed
        }
        if let unknown {
            throw NateError.message("HTML 声明的编码 \(unknown) 不受支持，请手动选择重新解释编码。")
        }
        return nil
    }

    /// 业务作用：从旧式 Content-Type 元数据只读取完整的 charset 参数。
    /// 参数说明:
    /// - content: 媒体类型声明的原始属性值。
    /// 返回：合法参数写法中的原编码名，不匹配普通属性文字。
    private static func charset(from content: String?) -> String? {
        guard let content,
            let match = trailingCharset?.firstMatch(in: content, range: NSRange(content.startIndex..., in: content))
        else {
            return nil
        }
        for group in 1...3 {
            if let range = Range(match.range(at: group), in: content) {
                return String(content[range])
            }
        }
        return nil
    }

    /// 业务作用：在 HTML 文件范围应用网页标签的实际代码页约定，保留 XML 和手动选择的独立含义。
    /// 参数说明:
    /// - label: HTML 元数据中完整的原始编码名。
    /// 返回：对应的 Nate 严格转换代码页，无法辨认时为空。
    private static func codePage(for label: String) -> UInt32? {
        guard label.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
            return nil
        }
        let normalized = label.lowercased().replacingOccurrences(of: "_", with: "-")
        switch normalized {
        case "ascii", "us-ascii", "latin1", "iso-8859-1", "iso8859-1", "cp819", "x-user-defined":
            return 1252
        case "latin5", "iso-8859-9", "iso8859-9":
            return 1254
        case "iso-8859-11", "tis620", "windows-874":
            return 874
        case "utf-16", "utf-16be", "utf-16le", "unicode", "unicodefffe":
            return 65001
        case "euc-kr", "ks-c-5601-1987", "ksc5601", "windows-949":
            return 949
        case "gb-2312", "gb-2312-80", "x-gbk":
            return 936
        case "x-sjis", "ms932", "ms-kanji":
            return 932
        default:
            return XMLFileEncoding.codePage(named: normalized)
        }
    }

    private struct Tag {
        let name: String
        let closing: Bool
        let attributes: [String: String]
    }

    private struct Scanner {
        let bytes: [UInt8]
        var offset = 0

        /// 业务作用：在原始 ASCII 标点上识别首部标签，只交付完整闭合的元素和属性。
        /// 参数说明: 无。
        /// 返回：下一个普通起始标签；部分标签与注释不取得编码解释资格。
        mutating func next() -> Tag? {
            while offset < bytes.count {
                guard bytes[offset] == 60 else {
                    offset += 1
                    continue
                }
                if bytes[offset...].starts(with: [60, 33, 45, 45]) {
                    offset += 4
                    skip(until: [45, 45, 62])
                    continue
                }
                if bytes[offset...].starts(with: [60, 33, 91, 67, 68, 65, 84, 65, 91]) {
                    offset += 9
                    skip(until: [93, 93, 62])
                    continue
                }
                offset += 1
                guard offset < bytes.count else {
                    break
                }
                if bytes[offset] == 33 || bytes[offset] == 63 {
                    _ = attributes()
                    continue
                }
                let closing = bytes[offset] == 47
                if closing {
                    offset += 1
                }
                guard offset < bytes.count else {
                    break
                }
                let first = Self.lower(bytes[offset])
                guard (97...122).contains(first) else {
                    continue
                }
                let start = offset
                while offset < bytes.count, !Self.delimitsName(bytes[offset]) {
                    offset += 1
                }
                let name = lowerName(bytes[start..<offset])
                if let attributes = attributes() {
                    return Tag(name: name, closing: closing, attributes: attributes)
                }
            }
            return nil
        }

        /// 业务作用：在下一个实际结束标签前排除脚本、样式和其它原始文字中的伪元数据。
        /// 参数说明:
        /// - name: 之前已完整读取的原始文字标签。
        /// 返回：推进到对应结束标签或探查边界。
        mutating func skipRawText(named name: String) {
            let closing = Array(("</" + name).utf8)
            while offset < bytes.count {
                let end = offset + closing.count
                if end < bytes.count, Self.delimitsName(bytes[end]),
                    zip(bytes[offset..<end], closing).allSatisfy({ Self.lower($0) == $1 })
                {
                    return
                }
                offset += 1
            }
        }

        /// 业务作用：注释和 CDATA 的内容不能产生文件编码声明。
        /// 参数说明:
        /// - delimiter: 当前原始区域的完整结束字节。
        /// 返回：跨过已见结束符，或在探测上限停止。
        private mutating func skip(until delimiter: [UInt8]) {
            while offset < bytes.count {
                if bytes[offset...].starts(with: delimiter) {
                    offset += delimiter.count
                    return
                }
                offset += 1
            }
        }

        /// 业务作用：按实际引号与结束符读取同一个 HTML 标签，属性同名时保留最先出现的一项。
        /// 参数说明: 无。
        /// 返回：结束符完整时交付属性；探查边界内未结束时丢弃整个标签。
        private mutating func attributes() -> [String: String]? {
            var attributes: [String: String] = [:]
            while offset < bytes.count {
                skipSpace()
                guard offset < bytes.count else {
                    return nil
                }
                if bytes[offset] == 62 {
                    offset += 1
                    return attributes
                }
                let start = offset
                while offset < bytes.count, !Self.delimitsName(bytes[offset]), bytes[offset] != 61 {
                    offset += 1
                }
                if offset == start {
                    offset += 1
                    continue
                }
                let key = lowerName(bytes[start..<offset])
                skipSpace()
                var value = ""
                if offset < bytes.count, bytes[offset] == 61 {
                    offset += 1
                    skipSpace()
                    guard offset < bytes.count else {
                        return nil
                    }
                    if bytes[offset] == 34 || bytes[offset] == 39 {
                        let quote = bytes[offset]
                        offset += 1
                        let start = offset
                        while offset < bytes.count, bytes[offset] != quote {
                            offset += 1
                        }
                        guard offset < bytes.count else {
                            return nil
                        }
                        value = String(decoding: bytes[start..<offset], as: UTF8.self)
                        offset += 1
                    }
                    else {
                        let start = offset
                        while offset < bytes.count, !Self.space(bytes[offset]), bytes[offset] != 62 {
                            offset += 1
                        }
                        value = String(decoding: bytes[start..<offset], as: UTF8.self)
                    }
                }
                if attributes[key] == nil {
                    attributes[key] = value
                }
            }
            return nil
        }

        /// 业务作用：在 HTML 元数据字节中跨过标准语法空白。
        /// 参数说明: 无。
        /// 返回：游标来到下一字节或有限探查末端。
        private mutating func skipSpace() {
            while offset < bytes.count, Self.space(bytes[offset]) {
                offset += 1
            }
        }

        /// 业务作用：标签名和属性名采用 ASCII 折叠，不能从相似 Unicode 字形授权编码解释。
        /// 参数说明:
        /// - units: 在当前首部范围读取的名称原字节。
        /// 返回：原 ASCII 大写折叠后的名称。
        private func lowerName(_ units: ArraySlice<UInt8>) -> String {
            String(decoding: units.map(Self.lower), as: UTF8.self)
        }

        /// 业务作用：使用 HTML 名称解析的有限 ASCII 小写规则。
        /// 参数说明:
        /// - unit: 原始首部字节。
        /// 返回：仅 ASCII 大写会转换成对应小写。
        private static func lower(_ unit: UInt8) -> UInt8 {
            (65...90).contains(unit) ? unit + 32 : unit
        }

        /// 业务作用：对原始字节判定 HTML 名称边界，较长名称不会冒充短标签。
        /// 参数说明:
        /// - unit: 跟在候选名称之后的原字节。
        /// 返回：可终止名称的 HTML 空白或标签标点时为真。
        private static func delimitsName(_ unit: UInt8) -> Bool {
            unit == 47 || unit == 62 || space(unit)
        }

        /// 业务作用：精确区分 HTML 字节语法中的五类空白。
        /// 参数说明:
        /// - unit: 原始头部字节。
        /// 返回：标准 HTML 空白时为真。
        private static func space(_ unit: UInt8) -> Bool {
            unit == 0x20 || (0x09...0x0D).contains(unit) && unit != 0x0B
        }
    }
}
