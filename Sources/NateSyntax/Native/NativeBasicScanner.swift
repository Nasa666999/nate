import NateCore

enum NativeBasicLanguage: String {
    case blitzbasic
    case purebasic
    case freebasic

    /// 业务作用：使用对应方言的词法注释起点，保留 FreeBASIC 的兼容指令和文档注释。
    /// 参数说明: 无。
    /// 返回：行注释的 ASCII 字节。
    var comment: UInt8 {
        self == .freebasic ? 39 : 59
    }

    /// 业务作用：按已选方言绑定全部数字样式及四组可配置词表。
    /// 参数说明:
    /// - language: 编辑器当前实际使用的内置语言。
    /// - deadline: 词表与正文分析共用的截止。
    /// 返回：方言、词表及全部样式一致时提供规则，否则为空。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        guard Self(rawValue: language.id) != nil else {
            return nil
        }
        return NativeOrderedWordRules(
            language: language,
            identifier: language.id,
            channels: ["instre1", "instre2", "type1", "type2"],
            styleIDs: 0...22,
            deadline: deadline
        )
    }
}

protocol NativeBasicDialect {
    static var language: NativeBasicLanguage { get }
}

enum BlitzBasicDialect: NativeBasicDialect {
    static let language = NativeBasicLanguage.blitzbasic
}

enum PureBasicDialect: NativeBasicDialect {
    static let language = NativeBasicLanguage.purebasic
}

enum FreeBasicDialect: NativeBasicDialect {
    static let language = NativeBasicLanguage.freebasic
}

enum NativeBasicStyle: UInt8, NativeByteStyle {
    case plain = 0
    case lineComment = 1
    case decimal = 2
    case keyword = 3
    case string = 4
    case legacyDirective = 5
    case operation = 6
    case identifier = 7
    case date = 8
    case stringEnd = 9
    case keyword2 = 10
    case keyword3 = 11
    case keyword4 = 12
    case constant = 13
    case assembly = 14
    case label = 15
    case error = 16
    case hexadecimal = 17
    case binary = 18
    case blockComment = 19
    case lineDocumentation = 20
    case blockDocumentation = 21
    case documentationTag = 22
    case unterminatedString

    /// 业务作用：保持未闭合字符串的结构资格和原生错误颜色各自独立。
    /// 参数说明: 无。
    /// 返回：文字尚未闭合时使用错误样式编号，其余保留原编号。
    var paletteID: UInt8 {
        self == .unterminatedString ? Self.error.rawValue : rawValue
    }

    /// 业务作用：让注释正文、文档标记和字面内容使用各自类别，供编辑器判断结构字符的资格。
    /// 参数说明: 无。
    /// 返回：与数字样式对应的界面和结构类别。
    var kind: SyntaxKind {
        switch self {
        case .lineComment, .legacyDirective, .blockComment, .lineDocumentation, .blockDocumentation,
            .documentationTag:
            return .comment
        case .string, .stringEnd, .date, .unterminatedString:
            return .string
        case .decimal, .hexadecimal, .binary:
            return .number
        case .operation:
            return .punctuation
        case .keyword, .keyword2, .keyword3, .keyword4, .constant, .assembly:
            return .keyword
        case .plain, .identifier, .label, .error:
            return .text
        }
    }
}

struct NativeBasicState: Equatable, Sendable {
    var style = NativeBasicStyle.plain
    var documentation = NativeBasicStyle.lineDocumentation
    var firstTokenAvailable = true
}

struct NativeBasicScanner<Dialect: NativeBasicDialect>: NativeRowLexer {
    /// 业务作用：将原生样式和连续状态限定到实际选中的方言。
    /// 参数说明: 无。
    /// 返回：当前方言在语言注册表中的标识。
    static var identifier: String {
        Dialect.language.rawValue
    }

    /// 业务作用：从普通正文开始，避免另一个文档的多行注释状态进入当前内容。
    /// 参数说明: 无。
    /// 返回：独立初始状态。
    static var initial: NativeBasicState {
        NativeBasicState()
    }

    private let bytes: [UInt8]
    private let bodyEnd: Int
    private let rules: NativeOrderedWordRules
    private var budget: ANSILexingBudget
    private var styles: [NativeBasicStyle]
    private var state: NativeBasicState
    private var cursor = 0
    private var segmentStart = 0
    private var wasFirst = true

    /// 业务作用：在完整物理行上解析 Basic 词元，同时保留真实换行、未闭合字面和跨行注释状态。
    /// 参数说明:
    /// - bytes: 含真实结束符的物理行原始字节。
    /// - bodyEnd: 物理结束符之前的原字节位置。
    /// - initial: 同一正文之前的已确认状态。
    /// - rules: 绑定当前方言的四组词表和样式。
    /// - budget: 词元扫描、字节分配及发布使用的共同额度。
    /// 返回：完整行的样式与可继续传播的状态；超出边界或额度时抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: NativeBasicState,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [NativeBasicStyle], ending: NativeBasicState) {
        guard (0...bytes.count).contains(bodyEnd) else {
            throw NateError.invalidRange
        }
        var scanner = Self(
            bytes: bytes,
            bodyEnd: bodyEnd,
            rules: rules,
            budget: budget,
            styles: Array(repeating: .plain, count: bytes.count),
            state: initial
        )
        while scanner.cursor < bytes.count {
            try scanner.step()
        }
        // 真正的文件末尾仍需确认名称和未闭合引号，视口片段不会触发这一步。
        if bodyEnd == bytes.count {
            if scanner.state.style == .identifier {
                try scanner.finishIdentifier()
            }
            else if scanner.state.style == .string {
                try scanner.recolorSegment(as: .unterminatedString)
            }
        }
        budget = scanner.budget
        return (scanner.styles, scanner.state)
    }

    /// 业务作用：在当前字节先结束旧词元，再识别共享边界上的新词元。
    /// 参数说明: 无。
    /// 返回：提交当前词元的全部源字节，原字节额度耗尽时抛错。
    private mutating func step() throws {
        let byte = bytes[cursor]
        let atEnding = bodyEnd < bytes.count && cursor == bytes.count - 1
        switch state.style {
        case .identifier where !NativeBasicCharacters.isIdentifier(byte):
            if wasFirst, byte == 58 {
                try recolorSegment(as: .label)
                try take(.label)
                state.style = .plain
            }
            else {
                try finishIdentifier()
                state.style = [46, 36, 37, 35].contains(byte) ? .operation : .plain
            }
        case .operation where !NativeBasicCharacters.isOperator(byte) || byte == 35,
            .label where !NativeBasicCharacters.isIdentifier(byte),
            .constant where !NativeBasicCharacters.isIdentifier(byte),
            .decimal where !NativeBasicCharacters.isDecimal(byte),
            .hexadecimal where !NativeBasicCharacters.isHexadecimal(byte),
            .binary where byte != 48 && byte != 49:
            state.style = .plain
        case .string:
            if byte == 34 {
                try take(.string)
                state.style = .plain
            }
            else if atEnding {
                // 真实末尾才宣告字面不闭合；CRLF 中前一个字节仍属于该字面。
                try recolorSegment(as: .unterminatedString)
                state.style = .plain
            }
        case .lineComment where atEnding, .legacyDirective where atEnding,
            .lineDocumentation where atEnding:
            state.style = .plain
        case .documentationTag where NativeBasicCharacters.isSpace(byte):
            state.style = state.documentation
        case .blockComment where byte == 39 && following == 47,
            .blockDocumentation where byte == 39 && following == 47:
            try take(state.style)
            try take(state.style)
            state.style = .plain
        case .lineDocumentation, .blockDocumentation:
            if (byte == 92 || byte == 64), NativeBasicCharacters.isLetter(following),
                cursor == 0 || bytes[cursor - 1] != 92
            {
                // 文档标签从注释取得所属类别，后续空白恢复相同的注释。
                state.documentation = state.style
                state.style = .documentationTag
            }
        default:
            break
        }
        guard cursor < bytes.count else {
            return
        }
        // 行首的跨行注释闭合可直接推进到结束标记之后，只有仍在物理起点时才重新取得首词元资格。
        if cursor == 0 {
            state.firstTokenAvailable = true
        }
        if state.style == .plain || state.style == .error {
            try beginToken()
        }
        if !NativeBasicCharacters.isSpace(bytes[cursor]) {
            state.firstTokenAvailable = false
        }
        try take(state.style)
    }

    /// 业务作用：按实际方言在空闲词法位置识别标签、注释、数值和四组名称候选。
    /// 参数说明: 无。
    /// 返回：建立当前词元样式并处理多字节注释起点，额度不足时抛错。
    private mutating func beginToken() throws {
        let byte = bytes[cursor]
        let dialect = Dialect.language
        if state.firstTokenAvailable, byte == 46, dialect != .freebasic {
            state.style = .label
        }
        else if state.firstTokenAvailable, byte == 35 {
            beginIdentifier()
        }
        else if byte == dialect.comment {
            if dialect == .freebasic, following == 36 {
                state.style = .legacyDirective
            }
            else if dialect == .freebasic, following == 42 || following == 33 {
                state.style = .lineDocumentation
            }
            else {
                state.style = .lineComment
            }
        }
        else if byte == 47, following == 39 {
            let marker = cursor + 2 < bytes.count ? bytes[cursor + 2] : 0
            state.style = marker == 42 || marker == 33 ? .blockDocumentation : .blockComment
            // 开始标记的撇号不能同时充当结束标记。
            try take(state.style)
        }
        else if byte == 34 {
            segmentStart = cursor
            state.style = .string
        }
        else if NativeBasicCharacters.isDecimal(byte) {
            state.style = .decimal
        }
        else if byte == 36 || (byte == 38 && [72, 104, 79, 111].contains(following)) {
            state.style = .hexadecimal
        }
        else if byte == 37 || (byte == 38 && [66, 98].contains(following)) {
            state.style = .binary
        }
        else if byte == 35 {
            state.style = .constant
        }
        else if NativeBasicCharacters.isOperator(byte) {
            state.style = .operation
        }
        else if NativeBasicCharacters.isIdentifier(byte) {
            beginIdentifier()
        }
        else if !NativeBasicCharacters.isSpace(byte) {
            state.style = .error
        }
    }

    /// 业务作用：记录名称的完整原字节及首个词元资格，供标签和词表识别使用。
    /// 参数说明: 无。
    /// 返回：打开一个尚未提交的名称。
    private mutating func beginIdentifier() {
        segmentStart = cursor
        wasFirst = state.firstTokenAvailable
        state.style = .identifier
    }

    /// 业务作用：按原生名称容量查询四组词表，重叠词以最后匹配组为准但着色覆盖完整原文。
    /// 参数说明: 无。
    /// 返回：提交已确定的名称样式，词表或字节额度不足时抛错。
    private mutating func finishIdentifier() throws {
        let end = min(cursor, segmentStart + 99)
        let spelling = bytes[segmentStart..<end].map(NativeBasicCharacters.lowercase)
        let wordStyles: [NativeBasicStyle] = [.keyword, .keyword2, .keyword3, .keyword4]
        for group in wordStyles.indices.reversed() {
            if try rules.contains(spelling[...], in: group, budget: &budget) {
                try recolorSegment(as: wordStyles[group])
                return
            }
        }
    }

    /// 业务作用：使用确认的标签、关键字或错误类别替换此前暂记的词元样式。
    /// 参数说明:
    /// - style: 按完整词元确认的原生样式。
    /// 返回：替换词元起点到当前字节前的样式，超出额度时保留行发布资格为失败。
    private mutating func recolorSegment(as style: NativeBasicStyle) throws {
        for position in segmentStart..<cursor {
            try budget.consume()
            styles[position] = style
        }
    }

    /// 业务作用：以完整 UTF-8 字符为单位分配原字节样式，保证发布的范围可用于编辑器选区。
    /// 参数说明:
    /// - style: 当前字符已经确定的原生样式。
    /// 返回：消费一个实际字符，预算失效时抛错。
    private mutating func take(_ style: NativeBasicStyle) throws {
        let byte = bytes[cursor]
        let width = byte < 128 ? 1 : byte < 224 ? 2 : byte < 240 ? 3 : 4
        let end = min(bytes.count, cursor + width)
        while cursor < end {
            try budget.consume()
            styles[cursor] = style
            cursor += 1
        }
    }

    /// 业务作用：只在同一物理行内寻找紧邻原字节，识别注释和数值前缀。
    /// 参数说明: 无。
    /// 返回：紧邻字节，物理行末尾返回零。
    private var following: UInt8 {
        cursor + 1 < bytes.count ? bytes[cursor + 1] : 0
    }
}
