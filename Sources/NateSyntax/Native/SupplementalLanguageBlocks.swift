import Foundation
import NateCore

struct SupplementalLanguageBlock: Equatable, Sendable {
    let language: String
    let opening: [UInt8]?
    let closing: [UInt8]
    let kind: SyntaxKind
    let style: String
    let skipsEscapes: Bool
    var depth: Int

    /// 业务作用：区分可跨物理行的语言专有词元，避免其内的普通注释、引号和关键词覆盖原类别。
    /// 参数说明:
    /// - language: 保有此跨行词法资格的语言标识。
    /// - opening: 仅支持嵌套的语法保存开端标记。
    /// - closing: 实际复验的闭合原字节。
    /// - kind: 匹配的主题及结构类别。
    /// - style: 主题可独立识别的词法身份。
    /// - skipsEscapes: 反斜杠可转义后继字节时为真。
    /// 返回：允许后续物理行续接的固定词法状态。
    init(
        language: String,
        opening: String? = nil,
        closing: String,
        kind: SyntaxKind,
        style: String,
        skipsEscapes: Bool = false
    ) {
        self.language = language
        self.opening = opening.map { Array($0.utf8) }
        self.closing = Array(closing.utf8)
        self.kind = kind
        self.style = style
        self.skipsEscapes = skipsEscapes
        depth = 1
    }

    /// 业务作用：以当前位置的实际原文识别 CoffeeScript 多行词元和 D 的嵌套注释与原样字面。
    /// 参数说明:
    /// - language: 当前固定内置语言。
    /// - bytes: 当前扫描片段的原始 UTF-8。
    /// - start: 尚未被其他字面或注释占用的候选位置。
    /// 返回：匹配的语法及应消耗的开端字节长度，无法证明时继续普通词法。
    static func beginning(in bytes: [UInt8], at start: Int, language: String)
        -> (SupplementalLanguageBlock, Int)?
    {
        switch language {
        case "coffeescript":
            let first = bytes[start]
            guard start + 2 < bytes.count, bytes[start + 1] == first, bytes[start + 2] == first else {
                return nil
            }
            let kind: SyntaxKind
            let style: String
            switch first {
            case 35:
                kind = .comment
                style = "coffeescript:22"
            case 47:
                kind = .string
                style = "coffeescript:23"
            case 34:
                kind = .string
                style = "coffeescript:6"
            case 39:
                kind = .string
                style = "coffeescript:7"
            default:
                return nil
            }
            let marker = String(decoding: bytes[start..<(start + 3)], as: UTF8.self)
            return (
                Self(language: language, closing: marker, kind: kind, style: style, skipsEscapes: true), 3
            )
        case "d":
            if bytes[start] == 47, start + 1 < bytes.count, bytes[start + 1] == 43 {
                return (
                    Self(
                        language: language,
                        opening: "/+",
                        closing: "+/",
                        kind: .comment,
                        style: "d:4"
                    ), 2
                )
            }
            if bytes[start] == 96 {
                return (Self(language: language, closing: "`", kind: .string, style: "d:18"), 1)
            }
            if (bytes[start] == 114 || bytes[start] == 120), start + 1 < bytes.count,
                bytes[start + 1] == 34, start == 0 || !NativeBasicCharacters.isIdentifier(bytes[start - 1])
            {
                return (Self(language: language, closing: "\"", kind: .string, style: "d:19"), 2)
            }
        default:
            break
        }
        return nil
    }

    /// 业务作用：消费已经开启的跨行词元，嵌套或转义的标记按当前语言的实际边界处理。
    /// 参数说明:
    /// - bytes: 当前原物理片段。
    /// - cursor: 已消费开端后的原字节位置，续行时为片段起点。
    /// 返回：词元正文的排他终点。深度为零后可从同一行恢复普通扫描。
    mutating func consume(in bytes: [UInt8], from cursor: Int) -> Int {
        var end = cursor
        while end < bytes.count {
            if let opening, Self.matches(opening, in: bytes, at: end) {
                depth += 1
                end += opening.count
            }
            else if Self.matches(closing, in: bytes, at: end) {
                end += closing.count
                depth -= 1
                if depth == 0 {
                    // D 的原样字面后缀仍属于闭合的字符串，不能进入后续标识符着色。
                    if (style == "d:18" || style == "d:19"), end < bytes.count,
                        bytes[end] == 99 || bytes[end] == 119 || bytes[end] == 100
                    {
                        end += 1
                    }
                    break
                }
            }
            else if style == "coffeescript:23", bytes[end] == 35 {
                // 扩展正则的行内注释可以包含闭合记号，跳过后仍保留跨行正则状态。
                while end < bytes.count, bytes[end] != 10, bytes[end] != 13 {
                    end += 1
                }
            }
            else {
                end += skipsEscapes && bytes[end] == 92 ? min(2, bytes.count - end) : 1
            }
        }
        return end
    }

    /// 业务作用：按固定原字节判断词元分隔符，片段边界之外不猜测后继输入。
    /// 参数说明:
    /// - marker: 已验证的语法分隔符。
    /// - bytes: 本次可读取的原文。
    /// - offset: 原文候选位置。
    /// 返回：完整分隔符位于片段内且相等时为真。
    private static func matches(_ marker: [UInt8], in bytes: [UInt8], at offset: Int) -> Bool {
        marker.count <= bytes.count - offset && bytes[offset..<(offset + marker.count)].elementsEqual(marker)
    }
}

struct SupplementalDocumentBlock: Equatable, Sendable {
    let language: String
    let closer: [String]
    let kind: SyntaxKind
    let style: String

    /// 业务作用：区分 Perl POD、Raku 文档块及 txt2tags 的整行文字，块内标记不冒充代码关键词。
    /// 参数说明:
    /// - line: 保留原字节的实际物理片段。
    /// - base: 此片段的原文起点。
    /// - language: 当前内置语言标识。
    /// - state: 上一行仍然适用的同文件块状态。
    /// 返回：命中时完整呈现当前物理行，并在真实结束指令或围栏之后解除块状态。
    static func scan(
        _ line: String,
        base: Int,
        language: String,
        state: inout SupplementalDocumentBlock?
    ) -> [SyntaxToken]? {
        guard language == "perl" || language == "raku" || language == "txt2tags" else {
            state = nil
            return nil
        }
        guard state?.language == language || language == "txt2tags" || line.utf8.first == 61 else {
            state = nil
            return nil
        }
        // 只摘除实际 CR、LF 结束符，行首空白和 Unicode 分隔符仍参与原文字面判断。
        var physicalBytes = line.utf8[...]
        while let last = physicalBytes.last, last == 10 || last == 13 {
            physicalBytes = physicalBytes.dropLast()
        }
        let physical = String(decoding: physicalBytes, as: UTF8.self)
        let words = physical.split(maxSplits: 2, whereSeparator: { $0 == " " || $0 == "\t" }).prefix(2)
        let kind: SyntaxKind
        let style: String
        if let active = state, active.language == language {
            kind = active.kind
            style = active.style
            if physical.first == active.closer.first?.first,
                words.starts(with: active.closer, by: { $0 == $1 })
            {
                state = nil
            }
        }
        else {
            state = nil
            switch language {
            case "perl"
            where physical.first == "="
                && (words.first?.utf8.dropFirst().first).map(NativeBasicCharacters.isLetter) == true
                && words.first != "=cut":
                kind = .comment
                style = "perl:3"
                state = Self(language: language, closer: ["=cut"], kind: kind, style: style)
            case "raku"
            where physical.first == "=" && words.elementsEqual(["=begin", "pod"], by: { $0 == $1 }):
                kind = .comment
                style = "raku:4"
                state = Self(language: language, closer: ["=end", "pod"], kind: kind, style: style)
            case "txt2tags" where physical == "```":
                kind = .string
                style = "txt2tags:21"
                state = Self(language: language, closer: ["```"], kind: kind, style: style)
            case "txt2tags" where physical.hasPrefix("%"):
                kind = .comment
                if physical.hasPrefix("%!preproc") {
                    style = "txt2tags:24"
                }
                else if physical.hasPrefix("%!postproc") {
                    style = "txt2tags:25"
                }
                else {
                    style = physical.hasPrefix("%!") ? "txt2tags:23" : "txt2tags:22"
                }
            default:
                guard language == "txt2tags" else {
                    return nil
                }
                guard let level = headingLevel(physical) else {
                    return Txt2tagsInline.scan(Array(physicalBytes), base: base)
                }
                kind = .heading
                style = "txt2tags:\(level + 5)"
            }
        }
        guard !line.isEmpty else {
            return []
        }
        return [SyntaxToken(range: ByteRange(base, base + line.utf8.count), kind: kind, lexicalStyle: style)]
    }

    /// 业务作用：识别成对的 txt2tags 标题标记，分隔线及空文字不生成章节着色。
    /// 参数说明:
    /// - line: 不含原结束符的物理正文。
    /// 返回：开端和末端标记数量一致且含实际文字时提供标题级别，否则为空。
    private static func headingLevel(_ line: String) -> Int? {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard let mark = text.first, mark == "=" || mark == "+" else {
            return nil
        }
        let count = text.prefix { $0 == mark }.count
        guard (1...6).contains(count), text.count > count * 2,
            text.reversed().prefix(while: { $0 == mark }).count == count,
            !text.dropFirst(count).dropLast(count).trimmingCharacters(in: .whitespaces).isEmpty
        else {
            return nil
        }
        return count
    }
}
