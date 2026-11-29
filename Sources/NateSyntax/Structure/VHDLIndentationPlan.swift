import NateCore

struct VHDLIndentationPlan {
    private static let isHeaders: Set<String> = [
        "entity", "architecture", "package", "component", "configuration", "function", "procedure",
        "process", "block", "case", "type", "subtype",
    ]
    private static let continuingHeaders: Set<String> = ["if", "elsif", "for", "while", "when", "protected"]

    private enum Terminal {
        case other
        case word(String)
        case open
        case closed
        case arrow
    }

    private var origin: ByteRange?
    private var head = ""
    private var tokens = 0
    private var hasLabelName = false
    private var followsLabel = false
    private var expectedClosers = NativeIndentationDelimiters()
    private var alignment = NativeIndentationAlignment()

    /// 业务作用：为 VHDL 的声明体、条件、循环、生成和进程准备真正的代码块回车缩进。
    /// 参数说明:
    /// - snapshot: 所有换行目标引用的固定正文。
    /// - language: 当前实际使用的 VHDL 语言定义。
    /// - ranges: 已确认原字节边界的全部替换范围。
    /// - deadline: 词法、结构、缩进准备及发布共用的截止。
    /// - permit: 当前输入动作继续准备的资格。
    /// 返回：完整的逐范围动作；规则、工作配额或继续资格失效时整批抛错。
    static func actions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        ranges: [ByteRange],
        deadline: ContinuousClock.Instant,
        permit: @Sendable () -> Bool
    ) throws -> [ByteRange: NewlineIndentationAction] {
        let tree = snapshot.text
        var plan = Self()
        var output: [ByteRange: NewlineIndentationAction] = [:]
        try NativeIndentationSource<VHDLScanner>.scan(
            in: tree,
            ranges: ranges,
            rules: VHDLScanner.configured(language, deadline: deadline),
            deadline: deadline,
            permit: permit
        ) { row, budget in
            try plan.prepare(row, tree: tree, output: &output, budget: &budget)
        }
        return output
    }

    /// 业务作用：仅在实际物理行的结构头部完成时发布缩进，文档注释、长注释及字面不能开启代码块。
    /// 参数说明:
    /// - row: 已经分类的真实 VHDL 物理行及其换行目标。
    /// - tree: 当前行及更早开端共用的固定正文。
    /// - output: 尚未提交的逐目标结构动作。
    /// - budget: 字节判定、逻辑头部及全部光标的共同额度。
    /// 返回：保留可继续的逻辑头部以及本行全部目标的动作；无效深度或额度失效时抛错。
    private mutating func prepare(
        _ row: NativeIndentationRow<VHDLScanner>,
        tree: PieceTree,
        output: inout [ByteRange: NewlineIndentationAction],
        budget: inout ANSILexingBudget
    ) throws {
        let start = row.bytes.startIndex
        let end = row.bytes.endIndex
        let indent = row.bytes.prefix { $0 == 9 || $0 == 32 }.count
        let rowPrefix = ByteRange(row.start, row.start + indent)
        let closingTargets = Set(row.targets.lazy.filter(\.isEmpty).map(\.upper))
        var closingOrigins: [Int: ByteRange] = [:]
        var index = start + indent
        var lastCode = index
        var terminal = Terminal.other
        var hasCode = false
        while index < end {
            try budget.consume()
            let byte = row.bytes[index]
            let style = row.styles[index]
            if style.isComment || byte == 9 || byte == 32 {
                index += 1
                continue
            }
            hasCode = true
            terminal = .other
            if origin == nil {
                origin = rowPrefix
            }
            if style == .operation && byte == 59 && expectedClosers.isEmpty {
                // 签名和语句已经结束，后续首词不能继承刚才的声明资格。
                resetStatement()
                index += 1
                lastCode = index
                continue
            }
            if (style == .keyword || style == .identifier) && VHDLScanner.isNameStart(byte) {
                let wordStart = index
                index += 1
                while index < end && row.styles[index] == style && VHDLScanner.isNameStart(row.bytes[index]) {
                    try budget.consume()
                    index += 1
                }
                if style == .keyword && index - wordStart <= 14 && expectedClosers.isEmpty {
                    let word = String(decoding: row.bytes[wordStart..<index], as: UTF8.self).lowercased()
                    if tokens == 0 || followsLabel {
                        head = word
                    }
                    terminal = .word(word)
                }
                else if style == .identifier && tokens == 0 {
                    hasLabelName = true
                }
                followsLabel = false
            }
            else {
                if style == .operation {
                    var closedOrigin: ByteRange?
                    terminal = try accept(
                        byte,
                        in: row,
                        at: index,
                        prefix: rowPrefix,
                        closedOrigin: &closedOrigin
                    )
                    let position = row.sourceOffset(index)
                    if let closedOrigin, closedOrigin.lower < row.start, closingTargets.contains(position) {
                        closingOrigins[position] = closedOrigin
                    }
                }
                else {
                    followsLabel = false
                }
                index += 1
            }
            tokens = min(3, tokens + 1)
            lastCode = index
        }
        let beginsBody = opensBody(terminal)
        let change: NewlineIndentationAction
        if case .open = terminal {
            change = .increase
        }
        else if beginsBody && !row.targets.isEmpty {
            change = try alignment.action(from: rowPrefix, anchoredAt: origin, extraLevel: true, in: tree)
        }
        else {
            change = .inherit
        }
        let pairs = try row.expandablePairs(operation: .operation, budget: &budget)
        let bodyEnd = row.sourceOffset(end)
        for target in row.targets {
            try budget.consume()
            let point = target.lower - row.start + start
            let insideComment =
                point > start && point < end
                && row.styles[point].isComment && row.styles[point - 1].isComment
            if pairs.contains(target) {
                output[target] = .expandPair
            }
            else if target.isEmpty, let closing = closingOrigins[target.lower] {
                output[target] = try alignment.action(
                    from: rowPrefix,
                    anchoredAt: closing,
                    extraLevel: false,
                    in: tree
                )
            }
            else if hasCode && point >= lastCode && target.upper <= bodyEnd && !insideComment
                && row.ending?.inBlockComment != true
            {
                output[target] = change
            }
            else {
                output[target] = .inherit
            }
        }
        if hasCode && expectedClosers.isEmpty && !followsLabel
            && (beginsBody || (!Self.isHeaders.contains(head) && !Self.continuingHeaders.contains(head)))
        {
            resetStatement()
        }
    }

    /// 业务作用：跟踪真正的参数边界、可选标签、分号和分支箭头。
    /// 参数说明:
    /// - byte: 当前原生代码运算符字节。
    /// - row: 同一份已分类的物理原文。
    /// - index: 当前字节在本物理行切片中的位置。
    /// - prefix: 当前开端真实物理行的原始水平空白。
    /// - closedOrigin: 当前闭合端成功配对时记录实际开端行的空白。
    /// 返回：运算符的结构角色；累积超过 4096 层括号时抛错。
    private mutating func accept(
        _ byte: UInt8,
        in row: NativeIndentationRow<VHDLScanner>,
        at index: Int,
        prefix: ByteRange,
        closedOrigin: inout ByteRange?
    ) throws -> Terminal {
        followsLabel = false
        switch byte {
        case 40, 91, 123:
            try expectedClosers.open(byte, at: prefix, languageName: "VHDL")
            return .open
        case 41, 93, 125:
            closedOrigin = expectedClosers.close(byte)
            if closedOrigin != nil && expectedClosers.isEmpty {
                return .closed
            }
        case 58 where tokens == 1 && hasLabelName:
            followsLabel = index + 1 == row.bytes.endIndex || row.bytes[index + 1] != 61
        case 62 where index > row.bytes.startIndex && expectedClosers.isEmpty:
            if row.bytes[index - 1] == 61 && row.styles[index - 1] == .operation {
                return .arrow
            }
        default:
            break
        }
        return .other
    }

    /// 业务作用：确认只有适用头部和完成标记组成的真正声明体取得新增缩进。
    /// 参数说明:
    /// - terminal: 目标物理行最后一个有效代码词元。
    /// 返回：完成了独立语句块、分支或声明体时为真。
    private func opensBody(_ terminal: Terminal) -> Bool {
        guard expectedClosers.isEmpty else {
            return false
        }
        switch terminal {
        case .word("is"):
            return Self.isHeaders.contains(head)
        case .word("then"):
            return head == "if" || head == "elsif"
        case .word("generate"):
            return head == "if" || head == "elsif" || head == "else" || head == "for" || head == "case"
        case .word("loop"):
            return head == "loop" || head == "for" || head == "while"
        case .word("record"), .word("units"), .word("protected"):
            return head == "type"
        case .word("begin"), .word("else"):
            return head == "begin" || head == "else"
        case .word("process"), .word("block"), .closed:
            return head == "process" || head == "block"
        case .arrow:
            return head == "when"
        default:
            return false
        }
    }

    /// 业务作用：结束独立语句或已完成的结构头部，给后继语句取得自身来源的机会。
    /// 参数说明: 无。
    /// 返回：清除当期头部与标签证据。
    private mutating func resetStatement() {
        origin = nil
        head = ""
        tokens = 0
        hasLabelName = false
        followsLabel = false
    }
}
