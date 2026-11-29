import NateCore

struct TclIndentationPlan {
    private var delimiters = NativeIndentationDelimiters()
    private var alignment = NativeIndentationAlignment()
    private var braceDepth = 0
    private var inVariableName = false

    /// 业务作用：用 Tcl 原生词法为成组单词和可确认的命令替换准备回车缩进。
    /// 参数说明:
    /// - snapshot: 所有实际换行目标引用的同一正文。
    /// - language: 当前 Tcl 或 iTcl 资源提供的原生字节样式。
    /// - ranges: 已通过事务原字节边界验证的全部选择。
    /// - deadline: 词法、缩进准备和发布共用的截止。
    /// - permit: 当前回车动作继续查询和准备的资格。
    /// 返回：完整逐目标动作；规则、来源、深度、额度或继续资格失效时整体拒绝。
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
        try NativeIndentationSource<TclScanner>.scan(
            in: tree,
            ranges: ranges,
            rules: TclScanner.configured(language, deadline: deadline),
            deadline: deadline,
            permit: permit
        ) { row, budget in
            try plan.prepare(row, tree: tree, output: &output, budget: &budget)
        }
        return output
    }

    /// 业务作用：把合法开始、闭合和成对空白对齐到真实开端，变量与字面不能改变结构层级。
    /// 参数说明:
    /// - row: 已分类的实际物理行和本行回车目标。
    /// - tree: 当前行与其更早开端同源的固定正文。
    /// - output: 尚未提交的逐目标动作。
    /// - budget: 传播状态及所有原字节目标的共同额度。
    /// 返回：更新跨行分隔符并生成确定的回车动作，不可确认的目标继承原行。
    private mutating func prepare(
        _ row: NativeIndentationRow<TclScanner>,
        tree: PieceTree,
        output: inout [ByteRange: NewlineIndentationAction],
        budget: inout ANSILexingBudget
    ) throws {
        let first = row.bytes.startIndex
        let indent = row.bytes.prefix { $0 == 9 || $0 == 32 }.count
        let prefix = ByteRange(row.start, row.start + indent)
        let targetStarts = Set(row.targets.lazy.filter(\.isEmpty).map(\.lower))
        var openingIndexes: Set<Int> = []
        var closingOrigins: [Int: ByteRange] = [:]
        var endingOpen = false
        var endingClose: ByteRange?
        var lastCode = first
        var escapesNext = false
        var precedingWasEscaped = false
        var nextStartsWord = true
        for index in row.bytes.indices {
            try budget.consume()
            let byte = row.bytes[index]
            let style = row.styles[index]
            let escaped = escapesNext
            let afterEscape = precedingWasEscaped
            let startsWord = nextStartsWord
            escapesNext = !escaped && byte == 92
            precedingWasEscaped = escaped
            nextStartsWord = !escaped && (byte == 9 || byte == 32 || byte == 59 || byte == 91)
            if style.isComment || ((byte == 9 || byte == 32) && !escaped) {
                continue
            }
            lastCode = index + 1
            endingOpen = false
            endingClose = nil
            guard style == .operation, !escaped else {
                continue
            }
            if inVariableName {
                if byte == 125 {
                    inVariableName = false
                }
                continue
            }
            // ${name} 的两端可呈现为运算符，但原名称直到真实闭合前都没有结构发布资格。
            if byte == 123, index > first, row.bytes[index - 1] == 36,
                row.styles[index - 1] == .operation, !afterEscape
            {
                inVariableName = true
                continue
            }
            switch byte {
            case 123 where startsWord || braceDepth > 0, 91 where braceDepth == 0:
                try delimiters.open(byte, at: prefix, languageName: "Tcl")
                if byte == 123 {
                    braceDepth += 1
                }
                endingOpen = true
                if !row.targets.isEmpty {
                    openingIndexes.insert(index)
                }
            case 125 where braceDepth > 0, 93 where braceDepth == 0:
                guard let origin = delimiters.close(byte) else {
                    continue
                }
                if byte == 125 {
                    braceDepth -= 1
                }
                if origin.lower < row.start {
                    endingClose = origin
                    let position = row.sourceOffset(index)
                    if targetStarts.contains(position) {
                        closingOrigins[position] = origin
                    }
                }
            default:
                break
            }
        }
        let pairs = try row.expandablePairs(operation: .operation, budget: &budget) {
            openingIndexes.contains($0)
        }
        for target in row.targets {
            try budget.consume()
            let point = target.lower - row.start + first
            let insideComment =
                point > first && point < row.bytes.endIndex
                && row.styles[point].isComment && row.styles[point - 1].isComment
            if pairs.contains(target) {
                output[target] = .expandPair
            }
            else if target.isEmpty, let origin = closingOrigins[target.lower] {
                output[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: origin,
                    extraLevel: false,
                    in: tree
                )
            }
            else if point >= lastCode, !insideComment, target.upper <= row.sourceOffset(row.bytes.endIndex) {
                if let endingClose {
                    output[target] = try alignment.action(
                        from: prefix,
                        anchoredAt: endingClose,
                        extraLevel: false,
                        in: tree
                    )
                }
                else {
                    output[target] = endingOpen ? .increase : .inherit
                }
            }
            else {
                output[target] = .inherit
            }
        }
    }
}
