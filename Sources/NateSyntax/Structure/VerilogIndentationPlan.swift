import NateCore

struct VerilogIndentationPlan {
    private enum Block {
        case sequential
        case parallel
        case selection
        case generate
    }

    private enum Label {
        case allowed
        case expected
        case complete
    }

    private struct Boundary {
        let block: Block?
        let prefix: ByteRange
        let opens: Bool
    }

    private var blocks: [(kind: Block, prefix: ByteRange)] = []
    private var delimiters = NativeIndentationDelimiters()
    private var alignment = NativeIndentationAlignment()
    private var selectionHeader: ByteRange?
    private var suppressesForkBlock = false
    private var continuesMacroDefinition = false

    /// 业务作用：根据 Verilog 和 SystemVerilog 的实际块关键字与分隔符生成回车缩进。
    /// 参数说明:
    /// - snapshot: 全部目标固定引用的同一正文。
    /// - language: 当前原生规则和词表。
    /// - ranges: 实际回车作用的完整原字节范围。
    /// - deadline: 词法、结构和最终发布共用的截止。
    /// - permit: 当前编辑事务开始后仍持有的准备资格。
    /// 返回：逐目标不变动作，失去来源、规则、配额或事务资格时整批拒绝。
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
        try NativeIndentationSource<VerilogScanner>.scan(
            in: tree,
            ranges: ranges,
            rules: VerilogScanner.configured(language, deadline: deadline),
            deadline: deadline,
            permit: permit
        ) { row, budget in
            try plan.prepare(row, tree: tree, output: &output, budget: &budget)
        }
        return output
    }

    /// 业务作用：只把真实代码行的块边界提供给回车，标签、字面和预处理原文保持各自语义。
    /// 参数说明:
    /// - row: 已经分类的物理行和本行按原字节排列的回车目标。
    /// - tree: 此行与实际开端共用的正文。
    /// - output: 已准备的逐目标动作。
    /// - budget: 词法、分析和全部光标共用的工作额度。
    /// 返回：推进原生上下文并生成本行回车动作，尚不改变正文。
    private mutating func prepare(
        _ row: NativeIndentationRow<VerilogScanner>,
        tree: PieceTree,
        output: inout [ByteRange: NewlineIndentationAction],
        budget: inout ANSILexingBudget
    ) throws {
        if continuesMacroDefinition {
            // 宏续行属于文本替换定义，不能提前改变源码中尚未展开的块关系。
            continuesMacroDefinition = row.bytes.last == 92
            for target in row.targets {
                try budget.consume()
                output[target] = .inherit
            }
            return
        }
        let first = row.bytes.startIndex
        let end = row.bytes.endIndex
        let indent = row.bytes.prefix { $0 == 32 || $0 == 9 }.count
        let prefix = ByteRange(row.start, row.start + indent)
        let positions = Set(row.targets.lazy.filter(\.isEmpty).map(\.lower))
        var closing: [Int: ByteRange] = [:]
        var terminal: Boundary?
        var label = Label.complete
        var directiveIndex: Int?
        var index = first + indent
        var lastCode = index
        while index < end {
            try budget.consume()
            let start = index
            let byte = row.bytes[start]
            let style = row.styles[start]
            index += 1
            if byte == 9 || byte == 32 || style.kind == .comment {
                continue
            }
            if byte == 96, style == .preprocessor,
                try beginsDefinition(in: row.bytes, after: index, budget: &budget)
            {
                // 高亮仍能为宏内容着色，缩进只允许它的调用结果以后形成实际代码块。
                directiveIndex = start
                continuesMacroDefinition = row.bytes.last == 92
                break
            }
            if VerilogCharacters.startsName(UInt32(byte)) {
                while index < end && row.styles[index] == style
                    && VerilogCharacters.continuesName(UInt32(row.bytes[index]))
                {
                    try budget.consume()
                    index += 1
                }
            }
            lastCode = index
            if label == .allowed, style == .operation, byte == 58 {
                label = .expected
                continue
            }
            if label == .expected, style == .identifier {
                label = .complete
                continue
            }
            let word =
                (style == .keyword || style == .secondaryKeyword) && index - start <= 16
                ? String(decoding: row.bytes[start..<index], as: UTF8.self) : ""
            if terminal?.block == .selection, terminal?.opens == true, word == "inside" || word == "matches" {
                continue
            }
            let mayOpenFork = !suppressesForkBlock
            suppressesForkBlock = word == "wait" || word == "disable"
            // CASE 的表达式只能从紧邻的原生圆括号开始，断开的头部不得授权后继无关表达式。
            if delimiters.isEmpty && !(style == .operation && byte == 40) {
                selectionHeader = nil
            }
            if style == .operation {
                terminal = try operate(byte, at: prefix)
            }
            else if delimiters.isEmpty {
                terminal = try accept(word, at: prefix, mayOpenFork: mayOpenFork)
            }
            else {
                terminal = nil
            }
            label = terminal?.block == .sequential || terminal?.block == .parallel ? .allowed : .complete
            if let terminal, !terminal.opens, terminal.prefix.lower < row.start {
                let position = row.sourceOffset(start)
                if positions.contains(position) {
                    closing[position] = terminal.prefix
                }
            }
        }
        let pairs = try row.expandablePairs(operation: .operation, budget: &budget) {
            $0 < (directiveIndex ?? end)
        }
        for target in row.targets {
            try budget.consume()
            let point = target.lower - row.start + first
            let insideComment =
                point > first && point < end
                && row.styles[point].kind == .comment && row.styles[point - 1].kind == .comment
            if let directiveIndex, point >= directiveIndex {
                output[target] = .inherit
            }
            else if pairs.contains(target) {
                output[target] = .expandPair
            }
            else if target.isEmpty, let origin = closing[target.lower] {
                output[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: origin,
                    extraLevel: false,
                    in: tree
                )
            }
            else if let terminal, label != .expected, point >= lastCode, !insideComment,
                target.upper <= row.sourceOffset(end), row.ending?.style != .blockComment
            {
                output[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: terminal.prefix,
                    extraLevel: terminal.opens,
                    in: tree
                )
            }
            else {
                output[target] = .inherit
            }
        }
    }

    /// 业务作用：只从原生反引号后的完整命令词确认宏定义，以免误把正常宏调用当作定义正文。
    /// 参数说明:
    /// - bytes: 当前已分类的真实物理行。
    /// - index: 反引号之后的第一个原字节位置。
    /// - budget: 本行和预处理名称证据共用的工作额度。
    /// 返回：此处是明确的 DEFINE 指令时为真，无法确认时保留普通表达式。
    private func beginsDefinition(
        in bytes: ArraySlice<UInt8>,
        after index: Int,
        budget: inout ANSILexingBudget
    ) throws -> Bool {
        var start = index
        while start < bytes.endIndex && (bytes[start] == 9 || bytes[start] == 32) {
            try budget.consume()
            start += 1
        }
        let end = start + 6
        return end <= bytes.endIndex && bytes[start..<end].elementsEqual("define".utf8)
            && (end == bytes.endIndex || !VerilogCharacters.continuesName(UInt32(bytes[end])))
    }

    /// 业务作用：接受完整的顺序、并行、生成和选择块关键词，保留每个块的原始前缀。
    /// 参数说明:
    /// - word: 当前实际代码词或非结构的空值。
    /// - prefix: 当前原始行的水平空白。
    /// - mayOpenFork: 此处的 FORK 是否具备块资格。
    /// 返回：完整块边界。等待或禁止并行子任务的语句不建立层级。
    private mutating func accept(
        _ word: String,
        at prefix: ByteRange,
        mayOpenFork: Bool
    ) throws -> Boundary? {
        switch word {
        case "begin": return try open(.sequential, at: prefix)
        case "fork" where mayOpenFork: return try open(.parallel, at: prefix)
        case "generate": return try open(.generate, at: prefix)
        case "case", "casex", "casez": selectionHeader = prefix
        case "end": return close(.sequential)
        case "join", "join_any", "join_none": return close(.parallel)
        case "endgenerate": return close(.generate)
        case "endcase": return close(.selection)
        default:
            break
        }
        return nil
    }

    /// 业务作用：在表达式外发布已闭合 CASE 头，普通表达式括号仍保有独立匹配。
    /// 参数说明:
    /// - byte: 当前原生运算符。
    /// - prefix: 此符号所在行的原始水平空白。
    /// 返回：适用的表达式或 CASE 边界，深度超限时抛错。
    private mutating func operate(_ byte: UInt8, at prefix: ByteRange) throws -> Boundary? {
        switch byte {
        case 40, 91, 123:
            try delimiters.open(byte, at: prefix, languageName: "Verilog")
            return Boundary(
                block: nil,
                prefix: prefix,
                opens: true
            )
        case 41, 93, 125:
            guard let origin = delimiters.close(byte) else {
                return nil
            }
            if byte == 41, delimiters.isEmpty, let selectionHeader {
                self.selectionHeader = nil
                return try open(.selection, at: selectionHeader)
            }
            return Boundary(
                block: nil,
                prefix: origin,
                opens: false
            )
        default:
            return nil
        }
    }

    /// 业务作用：记录明确开端，较晚的闭合端沿此真实物理行的空白对齐。
    /// 参数说明:
    /// - kind: 已确认的块类型。
    /// - prefix: 开端实际原字节横向空白。
    /// 返回：栈中完整开端及它的缩进动作，超过有界层级时抛错。
    private mutating func open(_ kind: Block, at prefix: ByteRange) throws -> Boundary {
        guard blocks.count < 4096 else {
            throw NateError.message("Verilog 语言缩进超过 4096 层代码块。")
        }
        blocks.append((kind, prefix))
        return Boundary(
            block: kind,
            prefix: prefix,
            opens: true
        )
    }

    /// 业务作用：只允许最内层同类型块被关闭，保持不完整源文件中仍可证明的块关系。
    /// 参数说明:
    /// - kind: 当前闭合词要求的原块类型。
    /// 返回：匹配块的真实开端或空，未知闭合词不消耗其它块。
    private mutating func close(_ kind: Block) -> Boundary? {
        // 无法匹配时保留其它开端，避免将下一次换行对齐到无关语句。
        guard blocks.last?.kind == kind else {
            return nil
        }
        return Boundary(
            block: kind,
            prefix: blocks.removeLast().prefix,
            opens: false
        )
    }
}
