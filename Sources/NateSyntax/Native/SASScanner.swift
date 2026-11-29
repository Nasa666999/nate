import Foundation
import NateCore

enum SASStyle: UInt8, CaseIterable, NativeByteStyle {
    case plain = 0
    case statementComment = 1
    case lineComment = 2
    case blockComment = 3
    case number = 4
    case operation = 5
    case identifier = 6
    case string = 7
    case macro = 11
    case macroKeyword = 12
    case blockKeyword = 13
    case macroFunction = 14
    case statement = 15

    /// 业务作用：在保留 SAS 原生样式编号的同时，区分注释和字面的结构隔离身份。
    /// 参数说明: 无。
    /// 返回：颜色呈现和括号分析共用的样式类别。
    var kind: SyntaxKind {
        switch self {
        case .statementComment, .lineComment, .blockComment:
            return .comment
        case .string:
            return .string
        case .number:
            return .number
        case .operation:
            return .punctuation
        case .macroKeyword, .blockKeyword, .macroFunction, .statement:
            return .keyword
        default:
            return .text
        }
    }
}

struct SASScanner: NativeRowLexer {
    static let identifier = "sas"
    static let initial = SASStyle.plain
    private static let comparisonBytes = 999
    private static let operators = Set("%^&*()-+=|{}[]:;<>,/?!.~".utf8)

    let bytes: [UInt8]
    let rules: NativeOrderedWordRules
    var budget: ANSILexingBudget
    var mode: SASStyle
    var styles: [SASStyle]
    var cursor = 0
    var segment = 0
    var hasCode = false

    /// 业务作用：固定真实物理行和规则，跨行时仅传播仍有效的词法类别。
    /// 参数说明:
    /// - bytes: 当前完整物理行的实际原字节。
    /// - initial: 上一物理行已经确认的词法类别。
    /// - rules: 与当前来源绑定的原生词表和颜色。
    /// - budget: 分类及样式投影的共同工作量额度。
    /// 返回：在真实行首重新判定注释位置的扫描器。
    private init(bytes: [UInt8], initial: SASStyle, rules: NativeOrderedWordRules, budget: ANSILexingBudget) {
        self.bytes = bytes
        self.rules = rules
        self.budget = budget
        mode = initial
        styles = Array(repeating: .plain, count: bytes.count)
    }

    /// 业务作用：要求四组 SAS 词表与所有可达样式同时可用，切换规则后不续接旧词法。
    /// 参数说明:
    /// - language: 当前实际选择的语言资源。
    /// - deadline: 词表和正文解析的共同截止。
    /// 返回：有序词表及完整样式，语言或资源不符时为空。
    static func configured(_ language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        NativeOrderedWordRules(
            language: language,
            identifier: identifier,
            channels: ["instre1", "instre2", "type1", "type2"],
            styleIDs: SASStyle.allCases.map { Int($0.rawValue) },
            comparisonBytes: comparisonBytes,
            deadline: deadline
        )
    }

    /// 业务作用：按物理行传播 SAS 的跨行注释与字符串，同时保持局部视口使用同一原文证据。
    /// 参数说明:
    /// - bytes: 当前物理行及真实换行符的原字节。
    /// - bodyEnd: 正文在物理行结束符之前的端点。
    /// - initial: 同一原文上一物理行留下的状态。
    /// - rules: 已验证的有序词表及完整样式。
    /// - budget: 读取、分类及输出的共同工作量额度。
    /// 返回：完整字节分类与下一行状态；来源或预算失效时整份拒绝。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: SASStyle,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [SASStyle], ending: SASStyle) {
        guard (0...bytes.count).contains(bodyEnd), bytes.count <= 1_048_576 else {
            throw NateError.invalidRange
        }
        var scanner = Self(bytes: bytes, initial: initial, rules: rules, budget: budget)
        let limit = bytes.count + (bodyEnd == bytes.count ? 1 : 0)
        while scanner.cursor < limit {
            try scanner.budget.consume()
            try scanner.step()
        }
        scanner.setMode(scanner.mode)
        try scanner.budget.check()
        budget = scanner.budget
        return (scanner.styles, scanner.mode)
    }

    /// 业务作用：检测旧类别的真正结束后，再判断同一读头位置能否启动另一词法类别。
    /// 参数说明: 无。
    /// 返回：发布已确认的词元，推进读头；词表额度失效时中止。
    private mutating func step() throws {
        let current = byte(at: cursor)
        switch mode {
        case .operation:
            setMode(.plain)
        case .number:
            if !Self.isWord(current) {
                setMode(.plain)
            }
        case .identifier, .macro:
            if !Self.isWord(current) || current == 46 {
                try finishName()
            }
        case .blockComment:
            if current == 42, byte(at: cursor + 1) == 47 {
                cursor += 2
                setMode(.plain)
            }
        case .statementComment, .lineComment:
            if current == 59 {
                cursor += 1
                setMode(.plain)
            }
        case .string:
            if current == 34 {
                cursor += 1
                setMode(.plain)
            }
        default:
            break
        }
        if mode == .plain {
            startToken()
        }
        cursor += 1
    }

    /// 业务作用：只在当前未受保护的原字节上启动 SAS 词元，区分行首星号注释和正文运算符。
    /// 参数说明: 无。
    /// 返回：开始已确认的类别，并保留行内首个非注释字符的证据。
    private mutating func startToken() {
        let current = byte(at: cursor)
        let following = byte(at: cursor + 1)
        if Self.isDigit(current) || current == 46 && Self.isDigit(following) {
            setMode(.number)
        }
        else if Self.startsWord(current) {
            setMode(.identifier)
        }
        else if current == 42, !hasCode {
            setMode(.statementComment)
            return
        }
        else if current == 47, following == 42 {
            setMode(.blockComment)
            cursor += 1
            return
        }
        else if current == 47, following == 47 {
            setMode(.lineComment)
            return
        }
        else if current == 34 {
            setMode(.string)
        }
        else if current == 37 {
            setMode(.macro)
        }
        else if Self.operators.contains(current) {
            setMode(.operation)
        }
        else {
            return
        }
        hasCode = true
    }

    /// 业务作用：按名称所在的 SAS 语法位置匹配各自词表，一次发布完整原字节类别。
    /// 参数说明: 无。
    /// 返回：已发布已确认的名称，并在分隔位置恢复默认类别。
    private mutating func finishName() throws {
        let word = bytes[segment..<cursor].prefix(Self.comparisonBytes).map { byte in
            (65...90).contains(byte) ? byte + 32 : byte
        }
        if mode == .macro {
            if try rules.contains(word[...], in: 0, budget: &budget) {
                mode = .macroKeyword
            }
            else if try rules.contains(word[...], in: 1, budget: &budget) {
                mode = .blockKeyword
            }
            else if try rules.contains(word[...], in: 2, budget: &budget) {
                mode = .macroFunction
            }
        }
        else if try rules.contains(word[...], in: 3, budget: &budget) {
            mode = .statement
        }
        else if try rules.contains(word[...], in: 1, budget: &budget) {
            mode = .blockKeyword
        }
        setMode(.plain)
    }

    /// 业务作用：以真实行字节端点收束当前样式，排除文件末尾探查哨兵。
    /// 参数说明:
    /// - next: 下一个确认的词法类别。
    /// 返回：更新实际字节样式和下一段的扫描起点。
    private mutating func setMode(_ next: SASStyle) {
        let end = min(cursor, bytes.count)
        for offset in segment..<end {
            styles[offset] = mode
        }
        segment = end
        mode = next
    }

    /// 业务作用：提供 SAS 字面符号探查所需的原字节及文件末尾哨兵。
    /// 参数说明:
    /// - offset: 在当前真实行内的原字节偏移。
    /// 返回：有效字节，超出行边界时为零。
    private func byte(at offset: Int) -> UInt8 {
        offset < bytes.count ? bytes[offset] : 0
    }

    /// 业务作用：识别数字开端所需的实际 ASCII 十进制字符。
    /// 参数说明:
    /// - byte: 当前原字节。
    /// 返回：该字节可作为原生数字起点时为真。
    private static func isDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte)
    }

    /// 业务作用：识别原生名称开端，连贯保留非 ASCII 标量的组成字节。
    /// 参数说明:
    /// - byte: 当前原字节。
    /// 返回：该字节处于 SAS 名称的允许范围时为真。
    private static func startsWord(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || byte == 95 || byte >= 128
    }

    /// 业务作用：用原生单词字符确认当前数字和名称是否仍可延伸。
    /// 参数说明:
    /// - byte: 当前原字节。
    /// 返回：属于允许的延伸字节时为真，名称的点号边界由上层决定。
    private static func isWord(_ byte: UInt8) -> Bool {
        startsWord(byte) || isDigit(byte) || byte == 46
    }
}
