import Foundation
import NateCore

struct CamlIndentationPlan {
    private enum Closer {
        case end, done
    }

    private struct Block {
        let closer: Closer
        let prefix: ByteRange
        let binding: Bool
    }

    private struct Boundary {
        let prefix: ByteRange
        let increases: Bool
    }

    private static let declarations: Set<String> = [
        "and", "class", "exception", "external", "fun", "functor", "let", "method", "module", "type", "val",
    ]
    private static let expressionBoundaries: Set<String> = ["else", "function", "in", "then", "with"]
    private static let symbolBytes = Set("~!?$&*+-/=>@^|%<:.#".utf8)
    private var blocks: [Block] = []
    private var delimiters = NativeIndentationDelimiters()
    private var alignment = NativeIndentationAlignment()
    private var quotedEnd: String?

    /// 业务作用：按同一份 Caml 正文及原生样式准备全部回车，保留闭合端所对应的真实开端。
    /// 参数说明:
    /// - snapshot: 当前编辑事务的固定原文和修订。
    /// - language: 此次实际选择的 Caml 定义及词表。
    /// - ranges: 全部目标的真实原字节范围。
    /// - deadline: 词法、结构和编辑共享的截止。
    /// - permit: 当前输入动作仍可准备和提交的资格。
    /// 返回：有界且同源的逐目标动作，规则、证据或额度失效时整份拒绝。
    static func actions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        ranges: [ByteRange],
        deadline: ContinuousClock.Instant,
        permit: @Sendable () -> Bool
    ) throws -> [ByteRange: NewlineIndentationAction] {
        let tree = snapshot.text
        var plan = Self()
        var actions: [ByteRange: NewlineIndentationAction] = [:]
        try NativeIndentationSource<CamlScanner>.scan(
            in: tree,
            ranges: ranges,
            rules: CamlScanner.configured(language, deadline: deadline),
            deadline: deadline,
            permit: permit
        ) { row, budget in
            try plan.prepare(row, in: tree, to: &actions, budget: &budget)
        }
        return actions
    }

    /// 业务作用：从真实代码位置读取块、括号与声明边界，字面内部和未获得证据的目标继承原空白。
    /// 参数说明:
    /// - row: 已完成原生着色的物理行和同一行的全部输入目标。
    /// - tree: 当前所有原始前缀共同所属的固定正文。
    /// - actions: 此次仍未提交的完整动作集合。
    /// - budget: 原始词元、括号、字面与全部目标共享的额度。
    /// 返回：保存当前行的结构和动作，不修改原始正文。
    private mutating func prepare(
        _ row: NativeIndentationRow<CamlScanner>,
        in tree: PieceTree,
        to actions: inout [ByteRange: NewlineIndentationAction],
        budget: inout ANSILexingBudget
    ) throws {
        let start = row.bytes.startIndex
        let end = row.bytes.endIndex
        let indent = row.bytes.prefix { $0 == 9 || $0 == 32 }.count
        let prefix = ByteRange(row.start, row.start + indent)
        let sml = row.ending?.isSML == true
        let emptyTargets = Set(row.targets.lazy.filter(\.isEmpty).map(\.lower))
        var closing: [Int: ByteRange] = [:]
        var opening = Set<Int>()
        var terminal: Boundary?
        var firstCode = true
        var declaration = false
        var lastCode = start + indent
        var cursor = quotedEnd == nil ? lastCode : start
        while cursor < end {
            try budget.consume()
            let location = cursor
            let byte = row.bytes[location]
            let style = row.styles[location]
            cursor += 1
            if let terminator = quotedEnd {
                // 引用字面的原始结束标记取得完整证据前，正文括号和关键字不能创建新的缩进作用域。
                if byte == 124,
                    let delimiter = try Self.quotedDelimiter(
                        in: row.bytes,
                        after: location,
                        ending: 125,
                        budget: &budget
                    ),
                    delimiter.name == terminator
                {
                    quotedEnd = nil
                    cursor = delimiter.position + 1
                }
                terminal = nil
                lastCode = cursor
                firstCode = false
                continue
            }
            if byte == 9 || byte == 32 || style.kind == .comment {
                continue
            }
            if style == .keyword, CamlScanner.startsWord(UInt32(byte)) {
                while cursor < end, row.styles[cursor] == .keyword,
                    CamlScanner.isWord(UInt32(row.bytes[cursor]))
                {
                    try budget.consume()
                    cursor += 1
                }
                let word =
                    cursor - location <= 9
                    ? String(decoding: row.bytes[location..<cursor], as: UTF8.self) : ""
                if firstCode {
                    declaration = Self.declarations.contains(word)
                }
                terminal = try accept(word, at: prefix, sml: sml)
            }
            else if style == .keyword, cursor < end, row.styles[cursor] == .keyword,
                (byte == 40 && row.bytes[cursor] == 41 || byte == 91 && row.bytes[cursor] == 93)
            {
                // 词法把紧邻的空圆括号与空方括号作为关键字；这两个完整字节仍具有成对回车资格。
                opening.insert(location)
                cursor += 1
                terminal = nil
            }
            else if style == .operation {
                if byte == 123, !sml,
                    let delimiter = try Self.quotedDelimiter(
                        in: row.bytes,
                        after: location,
                        ending: 124,
                        budget: &budget
                    )
                {
                    quotedEnd = delimiter.name
                    cursor = delimiter.position + 1
                    terminal = nil
                }
                else if byte == 40 || byte == 91 || byte == 123 {
                    try delimiters.open(byte, at: prefix, languageName: "Caml")
                    opening.insert(location)
                    terminal = Boundary(prefix: prefix, increases: true)
                }
                else if byte == 41 || byte == 93 || byte == 125 {
                    terminal = delimiters.close(byte).map { Boundary(prefix: $0, increases: false) }
                }
                else if (byte == 61 && declaration || byte == 62),
                    Self.endsDeclarationOrArrow(byte, at: location, in: row)
                {
                    terminal = Boundary(prefix: prefix, increases: true)
                }
                else if byte != 59 || terminal?.increases != false {
                    terminal = nil
                }
            }
            else {
                terminal = nil
            }
            firstCode = false
            lastCode = cursor
            let position = row.sourceOffset(location)
            if let terminal, !terminal.increases, terminal.prefix.lower < row.start,
                emptyTargets.contains(position)
            {
                closing[position] = terminal.prefix
            }
        }
        let pairs = try row.expandablePairs(operation: .operation, budget: &budget) { opening.contains($0) }
        let emptyPairs = try row.expandablePairs(operation: .keyword, budget: &budget) {
            opening.contains($0)
        }
        for target in row.targets {
            try budget.consume()
            let position = target.lower - row.start + start
            if pairs.contains(target) || emptyPairs.contains(target) {
                actions[target] = .expandPair
            }
            else if target.isEmpty, let origin = closing[target.lower] {
                actions[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: origin,
                    extraLevel: false,
                    in: tree
                )
            }
            else if let terminal, position >= lastCode, target.upper <= row.sourceOffset(end),
                quotedEnd == nil, !Self.insideOpaqueCode(at: position, in: row)
            {
                actions[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: terminal.prefix,
                    extraLevel: terminal.increases,
                    in: tree
                )
            }
            else {
                actions[target] = .inherit
            }
        }
    }

    /// 业务作用：根据 Caml 方言的真实关键字管理可确认的块开端、结束与正文边界。
    /// 参数说明:
    /// - word: 当前原生样式确认的完整关键字。
    /// - prefix: 此关键字所在物理行保留的原始空白。
    /// - sml: 当前原生词表是否启用 SML 规则。
    /// 返回：能确认的原始前缀与层级动作，超过 4096 层时整次准备失败。
    private mutating func accept(_ word: String, at prefix: ByteRange, sml: Bool) throws -> Boundary? {
        if word == "end" || word == "done" {
            let closer: Closer = word == "end" ? .end : .done
            guard blocks.last?.closer == closer else {
                return nil
            }
            return Boundary(prefix: blocks.removeLast().prefix, increases: false)
        }
        let binding = sml && (word == "let" || word == "local")
        let ends =
            word == "struct" || word == "sig" || !sml && (word == "object" || word == "begin") || binding
        if ends || !sml && word == "do" {
            guard blocks.count < 4096 else {
                throw NateError.message("Caml 语言缩进超过 4096 层关键字块。")
            }
            blocks.append(Block(closer: ends ? .end : .done, prefix: prefix, binding: binding))
            return Boundary(prefix: prefix, increases: true)
        }
        if word == "in", let block = blocks.last, block.binding {
            return Boundary(prefix: block.prefix, increases: true)
        }
        if Self.expressionBoundaries.contains(word) || sml && word == "do" {
            return Boundary(prefix: prefix, increases: true)
        }
        return nil
    }

    /// 业务作用：只把完全独立的等号或箭头用作正文开端，不拆开更长的用户运算符。
    /// 参数说明:
    /// - byte: 当前已确认的运算符尾端原字节。
    /// - index: 该字节在当前完整物理行中的位置。
    /// - row: 同一真实原字节及词法样式。
    /// 返回：完整单等号或实际箭头有明确边界时为真。
    private static func endsDeclarationOrArrow(
        _ byte: UInt8,
        at index: Int,
        in row: NativeIndentationRow<CamlScanner>
    ) -> Bool {
        let lower = byte == 62 ? index - 1 : index
        guard lower >= row.bytes.startIndex,
            byte != 62 || row.bytes[lower] == 45 && row.styles[lower] == .operation
        else {
            return false
        }
        let previousIsSymbol = lower > row.bytes.startIndex && symbolBytes.contains(row.bytes[lower - 1])
        let followingIsSymbol = index + 1 < row.bytes.endIndex && symbolBytes.contains(row.bytes[index + 1])
        return !previousIsSymbol && !followingIsSymbol
    }

    /// 业务作用：识别 OCaml 引用字面的完整标记，只在规范等价的结束名处解除字面保护。
    /// 参数说明:
    /// - bytes: 当前物理行真实原字节。
    /// - opening: 左花括号或竖线的原字节位置。
    /// - ending: 起始标记要求竖线，结束标记要求右花括号。
    /// - budget: 前瞻和其它源证据取得共同拥有的额度。
    /// 返回：标记终点和用于比较的规范名称；缺少明确标记时为空，正文原字节保持不变。
    private static func quotedDelimiter(
        in bytes: ArraySlice<UInt8>,
        after opening: Int,
        ending: UInt8,
        budget: inout ANSILexingBudget
    ) throws -> (position: Int, name: String)? {
        var index = opening + 1
        while index < bytes.endIndex {
            try budget.consume()
            let byte = bytes[index]
            if byte == ending {
                let name = String(decoding: bytes[(opening + 1)..<index], as: UTF8.self)
                    .precomposedStringWithCanonicalMapping
                let valid = name.unicodeScalars.allSatisfy { scalar in
                    let value = scalar.value
                    return value == 95 || (97...122).contains(value) || (223...246).contains(value)
                        || (248...255).contains(value) || value == 339 || value == 353 || value == 382
                }
                return valid ? (index, name) : nil
            }
            guard (97...122).contains(byte) || byte == 95 || byte >= 128 else {
                return nil
            }
            index += 1
        }
        return nil
    }

    /// 业务作用：判断光标是否仍处于原生注释、字符或字符串，确保这些内容沿用实际原缩进。
    /// 参数说明:
    /// - position: 当前物理行切片内的真实光标位置。
    /// - row: 该行原生样式与连续扫描的末态。
    /// 返回：位置仍在受保护内容内时为真。
    private static func insideOpaqueCode(at position: Int, in row: NativeIndentationRow<CamlScanner>) -> Bool
    {
        if position == row.bytes.endIndex {
            let kind = row.ending?.style.kind
            return kind == .string || kind == .comment
        }
        guard position > row.bytes.startIndex, position < row.bytes.endIndex else {
            return false
        }
        let kind = row.styles[position].kind
        return kind == row.styles[position - 1].kind && (kind == .comment || kind == .string)
    }
}
