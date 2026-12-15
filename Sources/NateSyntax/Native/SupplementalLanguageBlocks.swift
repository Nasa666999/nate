import Foundation
import NateCore

struct PerlQuotedFragment {
    let body: Range<Int>
    let opening: [UInt8]
    let closing: [UInt8]
    let startsLiteral: Bool
    let endsLiteral: Bool

    /// 业务作用：区分反斜杠后的实际定界符和引用正文自己的转义。
    /// 参数说明:
    /// - suffix: 紧接反斜杠的原字节。
    /// 返回：被转义的完整定界符；其它字节交给相应字面的转义规则。
    func escapedDelimiter(in suffix: ArraySlice<UInt8>) -> [UInt8]? {
        if suffix.starts(with: opening) {
            return opening
        }
        if suffix.starts(with: closing) {
            return closing
        }
        return nil
    }

    /// 业务作用：还原单引号型引用中被转义的分隔符及反斜杠，保留其它反斜杠的字面身份。
    /// 参数说明:
    /// - word: 已去掉外层分隔符的原字节。
    /// 返回：可供静态声明识别的字节，保留未经解释器求值的原文。
    func unescape(_ word: ArraySlice<UInt8>) -> [UInt8] {
        guard word.contains(92) else {
            return Array(word)
        }
        var index = word.startIndex
        var decoded: [UInt8] = []
        while index < word.endIndex {
            if word[index] == 92, index + 1 < word.endIndex {
                let following = word[(index + 1)...]
                if following.first == 92 || escapedDelimiter(in: following) != nil {
                    index += 1
                }
            }
            decoded.append(word[index])
            index += 1
        }
        return decoded
    }
}

struct SupplementalLanguageBlock: Equatable, Sendable {
    private enum SubstitutionStage: Equatable {
        case patternDelimiter(inHashSubscript: Bool)
        case pattern
        case replacementDelimiter
        case replacement
    }

    let language: String
    private var opening: [UInt8]?
    private var closing: [UInt8]
    let kind: SyntaxKind
    let style: String
    let skipsEscapes: Bool
    let needsClosingQuote: Bool
    var depth: Int
    private var substitution: SubstitutionStage?
    private var pendingQuoteInHashSubscript: Bool?
    private var pendingQuoteAllowsWord = true
    private var usesExtendedPerlDelimiters = false

    /// 业务作用：区分可跨物理行的语言专有词元，避免其内的普通注释、引号和关键词覆盖原类别。
    /// 参数说明:
    /// - language: 保有此跨行词法资格的语言标识。
    /// - opening: 仅支持嵌套的语法保存开端标记。
    /// - closing: 实际复验的闭合原字节。
    /// - kind: 匹配的主题及结构类别。
    /// - style: 主题可独立识别的词法身份。
    /// - skipsEscapes: 反斜杠可转义后继字节时为真。
    /// - needsClosingQuote: D 字面在外层分隔符之后还须有一个双引号。
    /// 返回：允许后续物理行续接的固定词法状态。
    init(
        language: String,
        opening: String? = nil,
        closing: String,
        kind: SyntaxKind,
        style: String,
        skipsEscapes: Bool = false,
        needsClosingQuote: Bool = false
    ) {
        self.language = language
        self.opening = opening.map { Array($0.utf8) }
        self.closing = Array(closing.utf8)
        self.kind = kind
        self.style = style
        self.skipsEscapes = skipsEscapes
        self.needsClosingQuote = needsClosingQuote
        depth = 1
        substitution = style == "perl:18" ? .pattern : nil
    }

    /// 业务作用：识别需要保留跨行状态的多行词元、原样字面及带定界符的引用。
    /// 参数说明:
    /// - language: 当前固定内置语言。
    /// - bytes: 当前扫描片段的原始 UTF-8。
    /// - start: 尚未被其他字面或注释占用的候选位置。
    /// - perlContext: Perl 的操作数、下标及声明语境，决定匹配入口和可用的定界符。
    /// 返回：匹配的语法及应消耗的开端字节长度，无法证明时继续普通词法。
    static func beginning(
        in bytes: [UInt8],
        at start: Int,
        language: String,
        perlContext: PerlCodeContext? = nil
    ) -> (SupplementalLanguageBlock, Int)? {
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
            if bytes[start] == 113, start + 2 < bytes.count, bytes[start + 1] == 34,
                let end = closingDelimiter(for: bytes[start + 2]),
                start == 0 || !NativeBasicCharacters.isIdentifier(bytes[start - 1])
            {
                return (
                    Self(
                        language: language,
                        opening: String(UnicodeScalar(bytes[start + 2])),
                        closing: String(UnicodeScalar(end)),
                        kind: .string,
                        style: "d:19",
                        needsClosingQuote: true
                    ),
                    3
                )
            }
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
        case "perl", "raku":
            if language == "perl", bytes[start] == 47,
                perlContext?.allowsFeatureMatch(
                    followedBySlash: start + 1 < bytes.count && bytes[start + 1] == 47
                ) == true
            {
                // 省略 m 时沿用相同的转义、续行和修饰符规则，正文中的逻辑词和逗号不能改变实参分组。
                return (
                    Self(
                        language: language,
                        closing: "/",
                        kind: .string,
                        style: "perl:17",
                        skipsEscapes: true
                    ), 1
                )
            }
            return quotedOperator(
                in: bytes,
                at: start,
                language: language,
                inHashSubscript: perlContext?.expectsHashSubscriptKey == true,
                expectsStaticQuote: perlContext?.expectsStaticQuote == true,
                usesExtendedPerlDelimiters: perlContext?.usesExtendedPerlDelimiters == true
            )
        default:
            break
        }
        return nil
    }

    /// 业务作用：把 Perl 定界符前的行注释交给普通注释着色，并保留等待状态。
    /// 参数说明:
    /// - bytes: 当前物理片段。
    /// - offset: 尚未消费的候选位置。
    /// 返回：井号处在引用或替换定界符之前的分隔空白中时为真。
    func hasPerlDelimiterGapComment(in bytes: [UInt8], at offset: Int) -> Bool {
        bytes[offset] == 35 && (offset == 0 || PerlCodeContext.isWhitespace(bytes[offset - 1]))
            && (awaitsSubstitutionDelimiter || awaitsPerlQuoteDelimiter)
    }

    /// 业务作用：区分跨行引用操作符的等待状态和正在扫描的字面正文。
    /// 参数说明: 无。
    /// 返回：q、qq、qw、m 或 qr 仍未读到开启定界符时为真。
    var awaitsPerlQuoteDelimiter: Bool {
        pendingQuoteInHashSubscript != nil
    }

    /// 业务作用：在后续行确认首个定界符前保留可能成为裸键的名称。
    /// 参数说明: 无。
    /// 返回：仍在等待引用或替换模式的首个定界符时为真。
    var awaitsFirstPerlDelimiter: Bool {
        if case .patternDelimiter = substitution {
            return true
        }
        return awaitsPerlQuoteDelimiter
    }

    /// 业务作用：向静态声明提供扫描器已经确认的正文范围及原始分隔符。
    /// 参数说明:
    /// - range: 当前词元的局部范围；同一行的操作符开端由调用方跳过。
    /// - startsLiteral: 本片段首次读取实际定界符及正文时为真。
    /// - includesOpeningDelimiter: 跨行等待结束后，范围还包含开启定界符时为真。
    /// 返回：排除实际定界符的 q、qq、qw 或声明内跨行引号片段，其它跨行词元为空。
    func perlQuotedFragment(
        in range: Range<Int>,
        startsLiteral: Bool,
        includesOpeningDelimiter: Bool = false
    ) -> PerlQuotedFragment? {
        guard language == "perl", !closing.isEmpty,
            style == "perl:26" || style == "perl:27" || style == "perl:30"
                || style == SyntaxKind.string.rawValue
        else {
            return nil
        }
        let opener = opening ?? closing
        let start = range.lowerBound + (includesOpeningDelimiter ? opener.count : 0)
        let end = range.upperBound - (depth == 0 ? closing.count : 0)
        return PerlQuotedFragment(
            body: start..<end,
            opening: opener,
            closing: closing,
            startsLiteral: startsLiteral,
            endsLiteral: depth == 0
        )
    }

    /// 业务作用：区分分隔空白和已经开始的替换字面正文。
    /// 参数说明: 无。
    /// 返回：模式或替换段仍需要读取自己的开启定界符时为真。
    private var awaitsSubstitutionDelimiter: Bool {
        switch substitution {
        case .patternDelimiter, .replacementDelimiter: return true
        default: return false
        }
    }

    /// 业务作用：消费已经开启的跨行词元，嵌套或转义的标记按当前语言的实际边界处理。
    /// 参数说明:
    /// - bytes: 当前原物理片段。
    /// - cursor: 已消费开端后的原字节位置，续行时为片段起点。
    /// 返回：词元正文的排他终点。深度为零后可从同一行恢复普通扫描。
    mutating func consume(in bytes: [UInt8], from cursor: Int) -> Int {
        var end = cursor
        while end < bytes.count {
            if awaitsSubstitutionDelimiter || awaitsPerlQuoteDelimiter {
                let marker = bytes[end]
                if PerlCodeContext.isWhitespace(marker) {
                    end += 1
                    continue
                }
                if hasPerlDelimiterGapComment(in: bytes, at: end) {
                    break
                }
                let firstDelimiterInHashSubscript: Bool?
                if case .patternDelimiter(let inHashSubscript) = substitution {
                    firstDelimiterInHashSubscript = inHashSubscript
                }
                else {
                    firstDelimiterInHashSubscript = pendingQuoteInHashSubscript
                }
                // 即使换行，胖逗号或哈希下标的闭合仍可确认前面的词元是裸键。
                if let inHashSubscript = firstDelimiterInHashSubscript,
                    Self.endsBarePerlQuoteKey(in: bytes, at: end, inHashSubscript: inHashSubscript)
                {
                    depth = 0
                    break
                }
                guard
                    let delimiter = Self.perlQuoteDelimiter(
                        in: bytes,
                        at: end,
                        allowsWord: pendingQuoteAllowsWord
                    )
                else {
                    depth = 0
                    break
                }
                let paired = Self.closingPerlDelimiter(for: delimiter, extended: usesExtendedPerlDelimiters)
                opening = paired.map { _ in Array(delimiter.utf8) }
                closing = Array((paired ?? delimiter).utf8)
                if substitution != nil {
                    substitution = firstDelimiterInHashSubscript == nil ? .replacement : .pattern
                }
                pendingQuoteInHashSubscript = nil
                end += delimiter.utf8.count
            }
            else if let opening, Self.matches(opening, in: bytes, at: end) {
                depth += 1
                end += opening.count
            }
            else if Self.matches(closing, in: bytes, at: end) {
                if needsClosingQuote, depth == 1 {
                    guard end + closing.count < bytes.count, bytes[end + closing.count] == 34 else {
                        end += closing.count
                        continue
                    }
                    end += 1
                }
                end += closing.count
                depth -= 1
                if depth == 0 {
                    if substitution == .pattern {
                        // 同一分隔符可同时关闭模式并打开替换，成对模式则等待替换区自己的分隔符。
                        substitution = opening == nil ? .replacement : .replacementDelimiter
                        depth = 1
                        continue
                    }
                    // D 的原样字面后缀仍属于闭合的字符串，不能进入后续标识符着色。
                    if (style == "d:18" || style == "d:19"), end < bytes.count,
                        bytes[end] == 99 || bytes[end] == 119 || bytes[end] == 100
                    {
                        end += 1
                    }
                    // 正则修饰符与模式共同构成左操作数。qr 不接受匹配的 g、c 或替换的 e、r。
                    if style == "perl:17" || style == "perl:29" || substitution == .replacement {
                        let modifiers: String
                        if substitution == .replacement {
                            modifiers = "msixpodualngcer"
                        }
                        else {
                            modifiers = style == "perl:29" ? "msixpodualn" : "msixpodualngc"
                        }
                        while end < bytes.count, modifiers.utf8.contains(bytes[end]) {
                            end += 1
                        }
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

    /// 业务作用：引用、匹配和替换操作符占用完整定界范围，内部标点不参与普通代码解析。
    /// 参数说明:
    /// - bytes: 当前实际代码片段。
    /// - start: 可用操作符的首字节。
    /// - language: 决定词法编号和引用形态的语言标识。
    /// - inHashSubscript: 当前候选位置是哈希下标的第一个有效词元时为真。
    /// - expectsStaticQuote: 当前候选位置在功能或常量的静态实参中时为真。
    /// - usesExtendedPerlDelimiters: 当前 Perl 词法作用域已启用额外成对定界符时为真。
    /// 返回：已确认的引用状态与开端长度，普通标识符仍由通用词法处理。
    private static func quotedOperator(
        in bytes: [UInt8],
        at start: Int,
        language: String,
        inHashSubscript: Bool,
        expectsStaticQuote: Bool,
        usesExtendedPerlDelimiters: Bool
    ) -> (Self, Int)? {
        let perlMatch = language == "perl" && bytes[start] == 109
        let perlSubstitution = language == "perl" && bytes[start] == 115
        guard bytes[start] == 113 || perlMatch || perlSubstitution,
            start == 0
                || !NativeBasicCharacters.isIdentifier(bytes[start - 1])
                    && ![36, 37, 38, 64].contains(bytes[start - 1])
        else {
            return nil
        }
        var delimiter = start + 1
        let suffix = delimiter < bytes.count ? bytes[delimiter] : 0
        if bytes[start] == 113, suffix == 113 || language == "perl" && [114, 119, 120].contains(suffix) {
            delimiter += 1
        }
        let perlQuote = language == "perl" && bytes[start] == 113 && suffix != 114 && suffix != 120
        let perlRegex = perlMatch || language == "perl" && bytes[start] == 113 && suffix == 114
        let usesPerlDelimiter = perlSubstitution || perlQuote || perlRegex
        let number: Int
        if perlSubstitution {
            number = 18
        }
        else if perlMatch {
            number = 17
        }
        else if language == "raku" {
            number = suffix == 113 ? 10 : 9
        }
        else {
            number = [113: 27, 120: 28, 114: 29, 119: 30][suffix] ?? 26
        }
        let operatorEnd = delimiter
        let isSpace = language == "perl" ? PerlCodeContext.isWhitespace : NativeBasicCharacters.isSpace
        while delimiter < bytes.count, isSpace(bytes[delimiter]) {
            delimiter += 1
        }
        if usesPerlDelimiter,
            delimiter == bytes.count || (delimiter > operatorEnd && bytes[delimiter] == 35)
        {
            // 注释和空行可以分隔操作符与首个定界符，需等待后继片段确认其字面范围。
            var block = Self(
                language: language,
                closing: "",
                kind: .string,
                style: "perl:\(number)",
                skipsEscapes: true
            )
            if perlSubstitution {
                block.substitution = .patternDelimiter(inHashSubscript: inHashSubscript)
            }
            else {
                block.pendingQuoteInHashSubscript = inHashSubscript
                // 已确认的声明可以使用名称字符定界。普通未完成的 q 或 qq 遇到后继名称时恢复代码着色。
                block.pendingQuoteAllowsWord = perlRegex || number == 30 || expectsStaticQuote
            }
            block.usesExtendedPerlDelimiters = usesExtendedPerlDelimiters
            return (block, operatorEnd - start)
        }
        guard delimiter < bytes.count else {
            return nil
        }
        let marker = bytes[delimiter]
        if usesPerlDelimiter,
            endsBarePerlQuoteKey(in: bytes, at: delimiter, inHashSubscript: inHashSubscript)
        {
            return nil
        }
        let paired = closingDelimiter(for: marker)
        // Perl 的井号紧接引用操作符时才是分隔符。中间有空白时由行注释规则接手。
        let perlHash = language == "perl" && marker == 35 && delimiter == operatorEnd
        let perlComma = language == "perl" && marker == 44
        let markerText: String
        if usesPerlDelimiter {
            guard marker != 35 || perlHash,
                let detected = perlQuoteDelimiter(
                    in: bytes,
                    at: delimiter,
                    allowsWord: delimiter > operatorEnd
                )
            else {
                return nil
            }
            markerText = detected
        }
        else {
            guard
                paired != nil || perlHash || perlComma
                    || [33, 34, 39, 47, 58, 64, 96, 124, 126].contains(marker)
            else {
                return nil
            }
            markerText = String(UnicodeScalar(marker))
        }
        let pairedText =
            usesPerlDelimiter
            ? closingPerlDelimiter(for: markerText, extended: usesExtendedPerlDelimiters)
            : paired.map { String(UnicodeScalar($0)) }
        var block = Self(
            language: language,
            opening: pairedText.map { _ in markerText },
            closing: pairedText ?? markerText,
            kind: .string,
            style: "\(language):\(number)",
            skipsEscapes: true
        )
        block.usesExtendedPerlDelimiters = usesExtendedPerlDelimiters
        return (block, delimiter - start + markerText.utf8.count)
    }

    /// 业务作用：保留与引用或替换操作符同名的裸哈希键。
    /// 参数说明:
    /// - bytes: 当前扫描片段。
    /// - offset: 操作符后的非空白候选定界位置。
    /// - inHashSubscript: 当前名称是哈希下标的第一个有效词元时为真。
    /// 返回：后续胖逗号或下标闭合使该名称成为裸键时为真。
    private static func endsBarePerlQuoteKey(in bytes: [UInt8], at offset: Int, inHashSubscript: Bool)
        -> Bool
    {
        // 胖逗号自动引用裸键，直接闭合的哈希下标也保留裸键身份。
        (bytes[offset] == 61 && offset + 1 < bytes.count && bytes[offset + 1] == 62)
            || (inHashSubscript && bytes[offset] == 125)
    }

    /// 业务作用：读取一个完整的 Perl 引用或替换分隔符，紧接运算符的标识符成分仍属于名称。
    /// 参数说明:
    /// - bytes: 当前物理片段。
    /// - offset: 分隔符首字节。
    /// - allowsWord: 有空白区分运算符与分隔符，或已经进入替换段时为真。
    /// 返回：完整的 Unicode 标量；空白、控制符或不完整序列为空。
    private static func perlQuoteDelimiter(
        in bytes: [UInt8],
        at offset: Int,
        allowsWord: Bool
    ) -> String? {
        let first = bytes[offset]
        if first < 128 {
            guard (33...126).contains(first), allowsWord || !NativeBasicCharacters.isIdentifier(first) else {
                return nil
            }
            return String(UnicodeScalar(first))
        }
        guard (194...244).contains(first) else {
            return nil
        }
        let width = first < 224 ? 2 : (first < 240 ? 3 : 4)
        guard offset + width <= bytes.count,
            let delimiter = String(bytes: bytes[offset..<(offset + width)], encoding: .utf8),
            let scalar = delimiter.unicodeScalars.first,
            !scalar.properties.isWhitespace, scalar.properties.generalCategory != .control,
            allowsWord || !scalar.properties.isXIDContinue
        else {
            return nil
        }
        return delimiter
    }

    /// 业务作用：成对分隔符允许同类嵌套，必须采用对应的实际右符号。
    /// 参数说明:
    /// - marker: 当前确认的左分隔符。
    /// 返回：成对定界符的右半部分，非成对标记为空。
    static func closingDelimiter(for marker: UInt8) -> UInt8? {
        switch marker {
        case 40: return 41
        case 60: return 62
        case 91: return 93
        case 123: return 125
        default: return nil
        }
    }

    /// 业务作用：读取 Perl 引用或替换段实际采用的成对定界符，额外字符受词法功能约束。
    /// 参数说明:
    /// - marker: 已验证的单个分隔标量。
    /// - extended: 当前引用或替换操作采用额外成对定界符时为真。
    /// 返回：对应的关闭标量，非成对标记为空。
    private static func closingPerlDelimiter(for marker: String, extended: Bool) -> String? {
        guard let scalar = marker.unicodeScalars.first else {
            return nil
        }
        if scalar.isASCII {
            return closingDelimiter(for: UInt8(scalar.value)).map { String(UnicodeScalar($0)) }
        }
        return extended ? extraPerlDelimiterPairs[scalar] : nil
    }

    // 采用 Perl feature 文档的有向分隔符对；只有表中明确列出的反向配对才能反向开启。
    private static let extraPerlDelimiterPairs: [Unicode.Scalar: String] = {
        let pairs = """
            «» »« ܆܇ ༺༻ ༼༽ ᚛᚜ ‘’ ’‘ “” ”“ ‵′ ‶″
            ‷‴ ‹› ›‹ ⁅⁆ ⁍⁌ ⁽⁾ ₍₎ →← ↛↚ ↝↜ ↠↞ ↣↢
            ↦↤ ↪↩ ↬↫ ↱↰ ↳↲ ⇀↼ ⇁↽ ⇉⇇ ⇏⇍ ⇒⇐ ⇛⇚ ⇝⇜
            ⇢⇠ ⇥⇤ ⇨⇦ ⇴⬰ ⇶⬱ ⇸⇷ ⇻⇺ ⇾⇽ ∈∋ ∉∌ ∊∍ ≤≥
            ≦≧ ≨≩ ≪≫ ≮≯ ≰≱ ≲≳ ≴≵ ≺≻ ≼≽ ≾≿ ⊀⊁ ⊂⊃
            ⊄⊅ ⊆⊇ ⊈⊉ ⊊⊋ ⊣⊢ ⊦⫞ ⊨⫤ ⊩⫣ ⊰⊱ ⋐⋑ ⋖⋗ ⋘⋙
            ⋜⋝ ⋞⋟ ⋠⋡ ⋦⋧ ⋨⋩ ⋲⋺ ⋳⋻ ⋴⋼ ⋶⋽ ⋷⋾ ⌈⌉ ⌊⌋
            ⌦⌫ 〈〉 ⍈⍇ ⏩⏪ ⏭⏮ ☛☚ ☞☜ ⚞⚟ ❨❩ ❪❫ ❬❭ ❮❯
            ❰❱ ❲❳ ❴❵ ⟃⟄ ⟅⟆ ⟈⟉ ⟞⟝ ⟦⟧ ⟨⟩ ⟪⟫ ⟬⟭ ⟮⟯
            ⟴⬲ ⟶⟵ ⟹⟸ ⟼⟻ ⟾⟽ ⟿⬳ ⤀⬴ ⤁⬵ ⤃⤂ ⤅⬶ ⤇⤆ ⤍⤌
            ⤏⤎ ⤐⬷ ⤑⬸ ⤔⬹ ⤕⬺ ⤖⬻ ⤗⬼ ⤘⬽ ⤚⤙ ⤜⤛ ⤞⤝ ⤠⤟
            ⤳⬿ ⤷⤶ ⥅⥆ ⥇⬾ ⥓⥒ ⥗⥖ ⥛⥚ ⥟⥞ ⥤⥢ ⥬⥪ ⥭⥫ ⥱⭀
            ⥲⭁ ⥴⭋ ⥵⭂ ⥹⥻ ⦃⦄ ⦅⦆ ⦇⦈ ⦉⦊ ⦋⦌ ⦍⦐ ⦏⦎ ⦑⦒
            ⦓⦔ ⦕⦖ ⦗⦘ ⦨⦩ ⦪⦫ ⦳⦴ ⧀⧁ ⧘⧙ ⧚⧛ ⧼⧽ ⩹⩺ ⩻⩼
            ⩽⩾ ⩿⪀ ⪁⪂ ⪃⪄ ⪅⪆ ⪇⪈ ⪉⪊ ⪍⪎ ⪕⪖ ⪗⪘ ⪙⪚ ⪛⪜
            ⪝⪞ ⪟⪠ ⪡⪢ ⪦⪧ ⪨⪩ ⪪⪫ ⪬⪭ ⪯⪰ ⪱⪲ ⪳⪴ ⪵⪶ ⪷⪸
            ⪹⪺ ⪻⪼ ⪽⪾ ⪿⫀ ⫁⫂ ⫃⫄ ⫅⫆ ⫇⫈ ⫉⫊ ⫋⫌ ⫏⫐ ⫑⫒
            ⫕⫖ ⫥⊫ ⫷⫸ ⫹⫺ ⭆⭅ ⭇⭉ ⭈⭊ ⭌⥳ ⭢⭠ ⭬⭪ ⭲⭰ ⭼⭺
            ⮆⮄ ⮊⮈ ⮕⬅ ⮚⮘ ⮞⮜ ⮡⮠ ⮣⮢ ⮩⮨ ⮫⮪ ⮱⮰ ⮳⮲ ⯮⯬
            ⸂⸃ ⸃⸂ ⸄⸅ ⸅⸄ ⸉⸊ ⸊⸉ ⸌⸍ ⸍⸌ ⸑⸐ ⸜⸝ ⸝⸜ ⸠⸡
            ⸡⸠ ⸢⸣ ⸤⸥ ⸦⸧ ⸨⸩ ⸶⸷ ⹂„ ⹕⹖ ⹗⹘ ⹙⹚ ⹛⹜ 〈〉
            《》 「」 『』 【】 〔〕 〖〗 〘〙 〚〛 〝〞 ꧁꧂ ﴾﴿ ﹙﹚
            ﹛﹜ ﹝﹞ ﹤﹥ （） ＜＞ ［］ ｛｝ ｟｠ ｢｣ ￫￩ 𝄃𝄂 𝄆𝄇
            👉👈 🔈🕨 🔉🕩 🔊🕪 🕻🕽 🖙🖘 🖛🖚 🖝🖜 🗦🗧 🠂🠀 🠆🠄 🠊🠈
            🠒🠐 🠖🠔 🠚🠘 🠞🠜 🠢🠠 🠦🠤 🠪🠨 🠮🠬 🠲🠰 🠶🠴 🠺🠸 🠾🠼
            🡂🡀 🡆🡄 🡒🡐 🡢🡠 🡪🡨 🡲🡰 🡺🡸 🢂🢀 🢒🢐 🢖🢔 🢚🢘 🢡🢠
            🢣🢢 🢥🢦 🢧🢤 🢩🢨 🢫🢪
            """
        var result: [Unicode.Scalar: String] = [:]
        for pair in pairs.split(whereSeparator: \.isWhitespace) {
            let scalars = pair.unicodeScalars
            if let start = scalars.first, let end = scalars.last {
                result[start] = String(end)
            }
        }
        return result
    }()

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
    var requiresExactClose = false

    /// 业务作用：确定 Perl 带引号的 here-document 开端，将当前行之后的原文交给对应的定界状态。
    /// 参数说明:
    /// - bytes: 尚在扫描的代码行原字节。
    /// - start: 当前可识别代码词元的位置。
    /// - context: 扫描至当前位置的 Perl 续行语境。
    /// 返回：确认的正文状态及开端的排他终点；普通移位运算交回常规词法。
    static func perlHeredoc(in bytes: [UInt8], at start: Int, context: PerlCodeContext) -> (Self, Int)? {
        guard bytes[start] == 60, start + 2 < bytes.count, bytes[start + 1] == 60 else {
            return nil
        }
        var cursor = start + 2
        while cursor < bytes.count, bytes[cursor] == 32 || bytes[cursor] == 9 {
            cursor += 1
        }
        guard cursor < bytes.count else {
            return nil
        }
        let quote = bytes[cursor]
        let number: Int
        switch quote {
        case 39: number = 23
        case 34: number = 24
        case 96: number = 25
        default: return nil
        }
        // 只有值起始位置能够开启引用正文；把左操作数当成定界符上下文会改变之后每行的词法。
        guard !perlFollowsShiftOperand(in: bytes, at: start, quoteAt: cursor, context: context) else {
            return nil
        }
        let opener = cursor + 1
        cursor = opener
        while cursor < bytes.count, cursor - opener <= 4096,
            bytes[cursor] != quote, bytes[cursor] != 10, bytes[cursor] != 13, bytes[cursor] != 92
        {
            cursor += 1
        }
        guard cursor < bytes.count, bytes[cursor] == quote else {
            return nil
        }
        let label = String(decoding: bytes[opener..<cursor], as: UTF8.self)
        return (
            Self(
                language: "perl",
                closer: [label],
                kind: .string,
                style: "perl:\(number)",
                requiresExactClose: true
            ),
            cursor + 1
        )
    }

    /// 业务作用：区分 Perl 的左移操作数和打印语句可选的文件句柄，按代码上下文决定能否开启引用正文。
    /// 参数说明:
    /// - bytes: 当前已识别到候选指令的原始代码行。
    /// - start: 两个左尖括号的首字节。
    /// - quote: 候选定界符起始引号的位置。
    /// - context: 当前原字节边界之前已扫描的代码语境。
    /// 返回：已有左移操作数时为真；可在当前位置开始引用表达式时为假。
    private static func perlFollowsShiftOperand(
        in bytes: [UInt8],
        at start: Int,
        quoteAt quote: Int,
        context: PerlCodeContext
    ) -> Bool {
        if context.allowsHeredocAfterPrefix {
            return false
        }
        if context.followsIndirectHandle {
            // 标量与 << 有间隔、引号紧随 << 时才能采用间接文件句柄形态。
            let separated = start == 0 || NativeBasicCharacters.isSpace(bytes[start - 1])
            return !separated || quote != start + 2
        }
        if context.continuesShift(quoteSeparated: false) {
            return true
        }
        var end = start
        while end > 0, bytes[end - 1] == 32 || bytes[end - 1] == 9 {
            end -= 1
        }
        guard end > 0 else {
            return context.continuesShift(quoteSeparated: quote != start + 2)
        }
        if end > 1, bytes[end - 2] == 36, [33, 36, 63].contains(bytes[end - 1]) {
            return true
        }
        if end >= 2, [43, 45].contains(bytes[end - 1]), bytes[end - 2] == bytes[end - 1],
            end == 2 || bytes[end - 3] != bytes[end - 1]
        {
            return true
        }
        let name = perlNameStart(in: bytes, before: end)
        if name < end, name >= 2, bytes[name - 2] == 36, bytes[name - 1] == 35 {
            return true
        }
        guard name < end, name > 0, [36, 64, 37].contains(bytes[name - 1]) else {
            let previous = bytes[end - 1]
            if previous == 62, end >= 2, bytes[end - 2] == 61 {
                return false
            }
            return (48...57).contains(previous) || [34, 39, 41, 62, 93, 96, 125].contains(previous)
        }
        return true
    }

    /// 业务作用：沿 Perl 名称的原字节识别变量或关键字边界，包限定和 UTF-8 名称作为同一词元处理。
    /// 参数说明:
    /// - bytes: 当前代码行。
    /// - end: 候选名称的排他终点。
    /// 返回：名称的下界；末尾没有名称成分时返回原终点。
    private static func perlNameStart(in bytes: [UInt8], before end: Int) -> Int {
        var start = end
        while start > 0 {
            let byte = bytes[start - 1]
            if SyntaxEngine.isWord(byte) || (48...57).contains(byte) {
                start -= 1
            }
            else if byte == 58, start > 1, bytes[start - 2] == 58 {
                start -= 2
            }
            else {
                break
            }
        }
        return start
    }

    /// 业务作用：区分 Perl 正文与 POD、Raku 文档块及 txt2tags 整行文字，块内标记不冒充代码关键词。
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
            let closes =
                active.requiresExactClose
                ? active.closer.first?.utf8.elementsEqual(physicalBytes) == true
                : physical.first == active.closer.first?.first
                    && words.starts(with: active.closer, by: { $0 == $1 })
            if closes {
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
            case "raku" where physical.first == "=" && words.first == "=begin" && words.count == 2:
                kind = .comment
                style = "raku:4"
                state = Self(
                    language: language,
                    closer: ["=end"] + words.dropFirst().map(String.init),
                    kind: kind,
                    style: style
                )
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
