import CoreFoundation
import Foundation
import NateCore

public struct TextEncoding: Sendable, Codable, Equatable, Hashable {
    public var codePage: UInt32
    public var bom: Bool
    public var name: String
    public static let utf8 = TextEncoding(codePage: 65001, bom: false, name: "UTF-8")
    public static let windows1252 = TextEncoding(
        codePage: FileOpeningSettings.defaultANSICodePage,
        name: "Windows-1252"
    )
    static let ascii = TextEncoding(codePage: 20127, name: "US-ASCII")
    static let utf16LittleEndian = TextEncoding(codePage: 1200, name: "UTF-16 LE")
    static let utf16BigEndian = TextEncoding(codePage: 1201, name: "UTF-16 BE")
    private static let marks: [(encoding: TextEncoding, bytes: [UInt8])] = [
        (.init(codePage: 65001, bom: true, name: "UTF-8 BOM"), [0xEF, 0xBB, 0xBF]),
        (.init(codePage: 1200, bom: true, name: "UTF-16 LE BOM"), [0xFF, 0xFE]),
        (.init(codePage: 1201, bom: true, name: "UTF-16 BE BOM"), [0xFE, 0xFF]),
    ]

    /// 业务作用：为已固定的文件编码生成单次传输前缀。
    /// 参数说明: 无。
    /// 返回：选定的 Unicode BOM；未启用或无对应标记时为空。
    var byteOrderMark: [UInt8] {
        guard bom else {
            return []
        }
        return Self.marks.first(where: { $0.encoding.codePage == codePage })?.bytes ?? []
    }

    /// 业务作用：编码身份由字节规则决定，显示别名不制造虚假的保存差异。
    /// 参数说明:
    /// - lhs: 第一组编码参数。
    /// - rhs: 第二组编码参数。
    /// 返回：代码页和 BOM 均相同时为真。
    public static func == (lhs: TextEncoding, rhs: TextEncoding) -> Bool {
        lhs.codePage == rhs.codePage && lhs.bom == rhs.bom
    }

    /// 业务作用：让代码页别名在编码集合中保持同一身份。
    /// 参数说明: 无。
    /// 返回：散列仅包含影响文件字节的参数。
    public func hash(into hasher: inout Hasher) {
        hasher.combine(codePage)
        hasher.combine(bom)
    }

    /// 业务作用：明确文件代码页和 BOM，避免含糊的系统默认 ANSI。
    /// 参数说明:
    /// - codePage: Windows 代码页编号。
    /// - bom: 是否输出该 Unicode 编码的前导标记。
    /// - name: 用户可见名称。
    /// 返回：可随保存请求固定的编码参数。
    public init(codePage: UInt32, bom: Bool = false, name: String) {
        self.codePage = codePage
        self.bom = bom
        self.name = name
    }

    public static let available: [TextEncoding] = {
        var values: [TextEncoding] = [
            .utf8, .init(codePage: 65001, bom: true, name: "UTF-8 BOM"),
            .init(codePage: 1200, bom: true, name: "UTF-16 LE BOM"),
            .init(codePage: 1201, bom: true, name: "UTF-16 BE BOM"),
            .windows1252,
            .init(codePage: 936, name: "GB2312 · CP936 / GBK"),
            .init(codePage: 950, name: "Big5 · CP950"),
            .init(codePage: 932, name: "Shift-JIS · CP932"),
            .init(codePage: 949, name: "Windows 949"),
            .init(codePage: 51949, name: "EUC-KR · CP51949"),
            .init(codePage: 54936, name: "GB18030"),
            .init(codePage: 874, name: "TIS-620 · CP874"),
            .init(codePage: 10007, name: "Mac Cyrillic · CP10007"),
        ]
        for code in [720, 775, 855, 866, 852, 737, 869, 862, 861, 865, 857, 850, 858, 860, 863, 437] {
            values.append(TextEncoding(codePage: UInt32(code), name: "OEM \(code)"))
        }
        for code in 1250...1258 where code != 1252 {
            values.append(TextEncoding(codePage: UInt32(code), name: "Windows-\(code)"))
        }
        for code in [1, 2, 3, 4, 5, 6, 7, 8, 9, 13, 14, 15] {
            values.append(TextEncoding(codePage: UInt32(28590 + code), name: "ISO 8859-\(code)"))
        }
        values.append(TextEncoding(codePage: 20866, name: "KOI8-R"))
        values.append(TextEncoding(codePage: 21866, name: "KOI8-U"))
        // 现有宏及快捷键使用菜单索引，新选项追加以保留既有编码动作。
        values.append(contentsOf: [.ascii, .utf16LittleEndian, .utf16BigEndian])
        return values
    }()

    public static let legacyFileFallbacks = available.filter {
        ![1200, 1201, 20127, 65001].contains($0.codePage)
    }

    public static let ansiChoices = available.filter {
        !$0.bom && FileOpeningSettings.ansiCodePages.contains($0.codePage)
    }

    var cfEncoding: CFStringEncoding {
        if codePage == 65001 {
            return CFStringBuiltInEncodings.UTF8.rawValue
        }
        if codePage == 20127 {
            return CFStringBuiltInEncodings.ASCII.rawValue
        }
        if codePage == 1200 {
            return CFStringBuiltInEncodings.UTF16LE.rawValue
        }
        if codePage == 1201 {
            return CFStringBuiltInEncodings.UTF16BE.rawValue
        }
        if codePage == 54936 {
            return CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        }
        if codePage == 51949 {
            return CFStringEncoding(CFStringEncodings.EUC_KR.rawValue)
        }
        return CFStringConvertWindowsCodepageToEncoding(codePage)
    }

    /// 业务作用：严格解码原字节，不以替代字符掩盖非法序列。
    /// 参数说明:
    /// - data: 文件入口已处理传输标记的原始正文字节，正文中的前导 U+FEFF 仍须保留。
    /// - catalog: 随包的严格代码页映射。
    /// 返回：逐字节一致的合法 UTF-8 正文或所选传统编码正文；无法无损解释时明确失败。
    public func decode(_ data: Data, catalog: LegacyCodecCatalog? = nil) throws -> String {
        if let mapped = try catalog?.decode(data, page: codePage) {
            return mapped
        }
        if codePage == 65001 || codePage == 20127 {
            guard codePage != 20127 || data.allSatisfy({ $0 < 128 }) else {
                throw NateError.message("源字节包含 US-ASCII 之外的字符。")
            }
            guard let text = UTF8Text.decode(data) else {
                throw NateError.invalidText
            }
            return text
        }
        guard cfEncoding != kCFStringEncodingInvalidId else {
            throw NateError.message("系统没有 \(name) 的严格转换器。")
        }
        if codePage == 1200 || codePage == 1201 {
            guard data.count.isMultiple(of: 2) else {
                throw NateError.message("UTF-16 含有截断的字符单元。")
            }
            let bytes = [UInt8](data)
            var pending = false
            for i in stride(from: 0, to: bytes.count, by: 2) {
                let unit =
                    codePage == 1200
                    ? UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8
                    : UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1])
                if pending {
                    guard (0xDC00...0xDFFF).contains(unit) else {
                        throw NateError.message("UTF-16 高代理项没有配对。")
                    }
                    pending = false
                }
                else if (0xD800...0xDBFF).contains(unit) {
                    pending = true
                }
                else if (0xDC00...0xDFFF).contains(unit) {
                    throw NateError.message("UTF-16 含孤立低代理项。")
                }
            }
            guard !pending else {
                throw NateError.message("UTF-16 末尾高代理项没有配对。")
            }
        }
        let decoded: CFString? = data.withUnsafeBytes {
            bytes in
            CFStringCreateWithBytes(
                nil,
                bytes.bindMemory(to: UInt8.self).baseAddress,
                bytes.count,
                cfEncoding,
                false
            )
        }
        guard let decoded else {
            throw NateError.message("源字节不是合法的 \(name)，原文件保持不变。")
        }
        return decoded as String
    }

    /// 业务作用：在触碰目标文件之前完成严格编码，不能输出问号或近似字符。
    /// 参数说明:
    /// - text: 已提交的正文快照。
    /// - catalog: 随包的严格代码页映射。
    /// 返回：包含所选 BOM 的完整文件字节；不可表示时失败。
    public func encode(_ text: String, catalog: LegacyCodecCatalog? = nil) throws -> Data {
        if let mapped = try catalog?.encode(text, page: codePage) {
            return mapped
        }
        if codePage == 20127 {
            guard text.utf8.allSatisfy({ $0 < 128 }) else {
                throw NateError.message("正文包含 US-ASCII 无法表示的字符，请转换为 UTF-8。")
            }
            return Data(text.utf8)
        }
        guard cfEncoding != kCFStringEncodingInvalidId else {
            throw NateError.message("缺少 \(name) 的严格编码资源。")
        }
        let value = text as CFString
        let length = CFStringGetLength(value)
        var used = 0
        let converted = CFStringGetBytes(
            value,
            CFRange(location: 0, length: length),
            cfEncoding,
            0,
            false,
            nil,
            0,
            &used
        )
        guard converted == length else {
            throw NateError.message("正文包含 \(name) 无法表示的字符，请转换为 UTF-8。")
        }
        var output = [UInt8](repeating: 0, count: used)
        let written = CFStringGetBytes(
            value,
            CFRange(location: 0, length: length),
            cfEncoding,
            0,
            false,
            &output,
            used,
            &used
        )
        guard written == length else {
            throw NateError.message("编码过程未能完整输出正文。")
        }
        var result = Data(byteOrderMark)
        result.append(contentsOf: output)
        return result
    }

    /// 业务作用：优先识别 BOM，其次严格 UTF-8；传统编码必须保持推断标识。
    /// 参数说明:
    /// - data: 完整原文件字节。
    /// - explicit: 用户指定的代码页，优先于推断。
    /// - catalog: 代码页映射资源。
    /// 返回：正文、实际编码和是否为推断的标记。
    public static func detect(_ data: Data, explicit: TextEncoding? = nil, catalog: LegacyCodecCatalog? = nil)
        throws -> (
            String, TextEncoding, Bool
        )
    {
        var encoding = explicit ?? .utf8
        var skip = 0
        if let mark = marks.first(where: { data.starts(with: $0.bytes) }),
            explicit == nil || explicit?.codePage == mark.encoding.codePage
        {
            encoding = mark.encoding
            skip = mark.bytes.count
        }
        let content = Data(data.dropFirst(skip))
        return (try encoding.decode(content, catalog: catalog), encoding, explicit == nil && skip == 0)
    }

    /// 业务作用：在读取正文前固定明确选择、BOM 或声明；缺少证据时保留严格 UTF-8 试读资格。
    /// 参数说明:
    /// - prefix: 同一磁盘读取的文件首部，包含任何可能的 BOM。
    /// - pathExtension: 当前路径显示的文件扩展名，决定是否检查 HTML 首部。
    /// - explicit: 用户重新解释或恢复已知文件时固定的编码。
    /// - readsEncodingDeclarations: 允许文件声明决定编码时为真。
    /// 返回：实际待用编码、需跳过的 BOM 和来源；声明证据冲突时明确失败。
    static func fileDecodingFormat(
        _ prefix: Data,
        pathExtension: String,
        explicit: TextEncoding?,
        readsEncodingDeclarations: Bool
    ) throws -> FileDecodingFormat {
        // 手动解释与真实 BOM 优先，不允许正文中的声明覆盖这个来源证据。
        if let mark = marks.first(where: { prefix.starts(with: $0.bytes) }),
            explicit == nil || explicit?.codePage == mark.encoding.codePage
        {
            return FileDecodingFormat(
                encoding: mark.encoding,
                skip: mark.bytes.count,
                inferred: false,
                allowsFallback: false
            )
        }
        if let explicit {
            return FileDecodingFormat(encoding: explicit, skip: 0, inferred: false, allowsFallback: false)
        }
        if readsEncodingDeclarations,
            let declared = try XMLFileEncoding.declared(in: prefix)
                ?? HTMLFileEncoding.declared(in: prefix, pathExtension: pathExtension)
        {
            return FileDecodingFormat(encoding: declared, skip: 0, inferred: true, allowsFallback: false)
        }
        return FileDecodingFormat(
            encoding: .utf8,
            skip: 0,
            inferred: readsEncodingDeclarations,
            allowsFallback: true
        )
    }
}
