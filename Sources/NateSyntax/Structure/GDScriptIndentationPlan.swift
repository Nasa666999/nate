import NateCore

struct GDScriptIndentationPlan {
    private enum Body: Equatable {
        case statement
        case branch
        case match
        case property
        case accessor
    }

    private struct Header {
        let body: Body
        let prefix: ByteRange
        let columns: Int
        let depth: Int
        let bodyAfter: Int
    }

    private struct Layout {
        let body: Body
        let columns: Int
        var childColumns: Int?
    }

    private struct Boundary {
        let prefix: ByteRange
        let increase: Bool
    }

    private var headers: [Header] = []
    private var layouts: [Layout] = []
    private var delimiters = NativeIndentationDelimiters()
    private var alignment = NativeIndentationAlignment()
    private var continuesLine = false
    private static let statements: Set<String> = ["if", "elif", "else", "for", "while", "class"]

    /// 业务作用：从同一份 GDScript 正文为全部回车确认块头、直接子分支和表达式边界。
    /// 参数说明:
    /// - snapshot: 当前编辑事务固定的正文与修订。
    /// - language: 同一语言的完整原生词法规则。
    /// - ranges: 已核对原字节边界的全部换行目标。
    /// - deadline: 词法、结构和交回动作共用的截止。
    /// - permit: 本次输入继续计算和交回动作的资格。
    /// 返回：有界的全部逐目标动作，证据、容量或输入资格丢失时整体失败。
    static func actions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        ranges: [ByteRange],
        deadline: ContinuousClock.Instant,
        permit: @Sendable () -> Bool
    ) throws -> [ByteRange: NewlineIndentationAction] {
        let tree = snapshot.text
        var plan = Self()
        var result: [ByteRange: NewlineIndentationAction] = [:]
        try NativeIndentationSource<GDScriptScanner>.scan(
            in: tree,
            ranges: ranges,
            rules: GDScriptScanner.configured(language, deadline: deadline),
            deadline: deadline,
            permit: permit
        ) { row, budget in
            try plan.prepare(row, in: tree, to: &result, budget: &budget)
        }
        return result
    }

    /// 业务作用：保留实际物理行的原前缀与词法，在同一结构上处理光标和选区。
    /// 参数说明:
    /// - row: 同一正文的本行、原生样式及输入目标。
    /// - tree: 各原始前缀共同所属的固定正文。
    /// - result: 尚未提交的整批缩进动作。
    /// - budget: 词法、层级及目标共用的工作额度。
    /// 返回：发布本行准备动作，保留后继行所需的确证头部和分隔符。
    private mutating func prepare(
        _ row: NativeIndentationRow<GDScriptScanner>,
        in tree: PieceTree,
        to result: inout [ByteRange: NewlineIndentationAction],
        budget: inout ANSILexingBudget
    ) throws {
        let first = row.bytes.startIndex
        let end = row.bytes.endIndex
        var cursor = first
        var columns = 0
        while cursor < end, row.bytes[cursor] == 9 || row.bytes[cursor] == 32 {
            try budget.consume()
            // 源结构沿用原生的八列制表规则，生成前缀时再使用编辑设置。
            columns += row.bytes[cursor] == 9 ? 8 - columns % 8 : 1
            cursor += 1
        }
        let prefix = ByteRange(row.start, row.sourceOffset(cursor))
        let directBody: Body?
        if cursor < end, delimiters.isEmpty, !continuesLine, row.styles[cursor].kind != .comment {
            directBody = try layout(at: columns, budget: &budget)
        }
        else {
            directBody = nil
        }

        var lastCode: Int?
        var allowsLeadingBlock = delimiters.isEmpty && !continuesLine
        var allowsLambda = allowsLeadingBlock
        var followsAnnotation = false
        var annotationDepth: Int?
        var lastContinuation = false
        var boundary: Boundary?
        var completedLayout: Header?
        var closingOrigins: [Int: ByteRange] = [:]
        while cursor < end {
            try budget.consume()
            let position = cursor
            let byte = row.bytes[position]
            let style = row.styles[position]
            cursor += 1
            if byte == 9 || byte == 32 || style.kind == .comment {
                continue
            }
            boundary = nil
            completedLayout = nil
            lastContinuation = style == .plain && byte == 92
            let insideAnnotation = annotationDepth != nil
            let startsBlock = allowsLeadingBlock && !insideAnnotation

            if lastCode == nil, directBody == .match {
                try remember(.branch, at: prefix, columns: columns, bodyAfter: row.sourceOffset(position))
            }
            let word = try Self.readWord(in: row, beginning: position, cursor: &cursor, budget: &budget)
            if let word {
                if word == "func", !insideAnnotation, allowsLambda || startsBlock {
                    try remember(
                        .statement,
                        at: prefix,
                        columns: columns,
                        bodyAfter: row.sourceOffset(cursor)
                    )
                }
                else if startsBlock, word == "match" {
                    try remember(.match, at: prefix, columns: columns, bodyAfter: row.sourceOffset(cursor))
                }
                else if startsBlock, Self.statements.contains(word) {
                    let after = word == "else" ? position : cursor
                    try remember(.statement, at: prefix, columns: columns, bodyAfter: row.sourceOffset(after))
                }
                else if startsBlock, directBody != .match, word == "var" {
                    try remember(.property, at: prefix, columns: columns, bodyAfter: row.sourceOffset(cursor))
                }
                else if startsBlock, directBody == .property, word == "get" || word == "set" {
                    try remember(
                        .accessor,
                        at: prefix,
                        columns: columns,
                        bodyAfter: row.sourceOffset(position)
                    )
                }
            }
            if style == .operation {
                switch byte {
                case 40, 91, 123:
                    try delimiters.open(byte, at: prefix, languageName: "GDScript")
                    if byte == 40, followsAnnotation {
                        annotationDepth = delimiters.depth
                    }
                    boundary = Boundary(prefix: prefix, increase: true)
                case 41, 93, 125:
                    if let origin = delimiters.close(byte) {
                        if let depth = annotationDepth, depth > delimiters.depth {
                            annotationDepth = nil
                        }
                        // 已退出的表达式内的块头不能替外层的冒号取得缩进权限。
                        while let header = headers.last, header.depth > delimiters.depth {
                            try budget.consume()
                            headers.removeLast()
                        }
                        if origin != prefix {
                            closingOrigins[row.sourceOffset(position)] = origin
                        }
                        boundary = Boundary(prefix: origin, increase: false)
                    }
                case 58:
                    if let header = headers.last, header.depth == delimiters.depth,
                        row.sourceOffset(position) > header.bodyAfter,
                        cursor == end || row.bytes[cursor] != 61
                    {
                        boundary = Boundary(prefix: header.prefix, increase: true)
                        if header.body == .match || header.body == .property {
                            completedLayout = header
                        }
                        if header.body != .property {
                            headers.removeLast()
                        }
                    }
                case 59, 61:
                    if headers.last?.depth == delimiters.depth,
                        byte == 59 || headers.last?.body == .property || headers.last?.body == .accessor
                    {
                        headers.removeLast()
                    }
                default:
                    break
                }
            }
            followsAnnotation = allowsLeadingBlock && style == .annotation
            allowsLeadingBlock =
                allowsLeadingBlock
                && (followsAnnotation || word == "static" || insideAnnotation || annotationDepth != nil)
            allowsLambda =
                word == "return"
                || style == .operation
                    && (byte == 61 || byte == 40 || byte == 91 || byte == 123 || byte == 44)
            lastCode = cursor
        }
        if lastContinuation, let header = headers.last {
            boundary = Boundary(prefix: header.prefix, increase: true)
        }
        if let header = completedLayout, header.depth == 0 {
            // 只有逻辑行尾已经完成的头部才能授权后继实际物理行解释 match 分支或属性访问器。
            guard layouts.count < 4096 else {
                throw NateError.message("GDScript 语言缩进超过 4096 层布局。")
            }
            layouts.append(Layout(body: header.body, columns: header.columns, childColumns: nil))
        }
        if delimiters.isEmpty, !lastContinuation {
            headers.removeAll(keepingCapacity: true)
        }
        continuesLine = lastContinuation || row.ending?.style.isTriple == true
        guard !row.targets.isEmpty else {
            return
        }
        let pairs = try row.expandablePairs(operation: .operation, budget: &budget)
        for target in row.targets {
            try budget.consume()
            let position = first + target.lower - row.start
            if pairs.contains(target) {
                result[target] = .expandPair
            }
            else if target.isEmpty, let origin = closingOrigins[target.lower] {
                result[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: origin,
                    extraLevel: false,
                    in: tree
                )
            }
            else if let boundary, let lastCode, position >= lastCode, target.upper <= row.sourceOffset(end),
                !Self.isProtected(position, in: row)
            {
                result[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: boundary.prefix,
                    extraLevel: boundary.increase,
                    in: tree
                )
            }
            else {
                result[target] = .inherit
            }
        }
    }

    /// 业务作用：只把第一个真实子级的列作为 match 分支或属性访问器的直接结构证据。
    /// 参数说明:
    /// - columns: 本行源文本按原生规则解释的水平列。
    /// - budget: 本次输入的共同扫描与布局额度。
    /// 返回：确证的直接父级类别；更深正文、回退列和普通语句没有该资格。
    private mutating func layout(at columns: Int, budget: inout ANSILexingBudget) throws -> Body? {
        while let last = layouts.last, columns <= last.columns {
            try budget.consume()
            layouts.removeLast()
        }
        guard let index = layouts.indices.last else {
            return nil
        }
        if layouts[index].childColumns == nil {
            layouts[index].childColumns = columns
        }
        return layouts[index].childColumns == columns ? layouts[index].body : nil
    }

    /// 业务作用：把块头绑定到当前真实分隔符深度和原始空白，限制错层冒号的作用范围。
    /// 参数说明:
    /// - body: 由真实首词或已确认直接父级解释的候选正文。
    /// - prefix: 头部第一物理行的实际原字节前缀。
    /// - columns: 头部用于子级识别的源文本列。
    /// - bodyAfter: 冒号前用作最低开端证据的原字节位置。
    /// 返回：记住该深度的最近块头。无法继续保存完整层级时抛错。
    private mutating func remember(_ body: Body, at prefix: ByteRange, columns: Int, bodyAfter: Int) throws {
        if headers.last?.depth == delimiters.depth {
            headers.removeLast()
        }
        guard headers.count < 4096 else {
            throw NateError.message("GDScript 语言缩进超过 4096 层候选块头。")
        }
        headers.append(
            Header(
                body: body,
                prefix: prefix,
                columns: columns,
                depth: delimiters.depth,
                bodyAfter: bodyAfter
            )
        )
    }

    /// 业务作用：只从原生代码词样式识别有限的结构词，避免字面和伪前缀成为头部。
    /// 参数说明:
    /// - row: 当前固定物理行的原文和词法。
    /// - start: 该原生词的开始位置。
    /// - cursor: 聚合后交给外部扫描的下一个位置。
    /// - budget: 同一编辑的共享推进额度。
    /// 返回：可能属于结构的短 ASCII 词；无关原字节保持原样。
    private static func readWord(
        in row: NativeIndentationRow<GDScriptScanner>,
        beginning start: Int,
        cursor: inout Int,
        budget: inout ANSILexingBudget
    ) throws -> String? {
        let style = row.styles[start]
        guard style == .keyword || style == .identifier,
            (65...90).contains(row.bytes[start]) || (97...122).contains(row.bytes[start])
        else {
            return nil
        }
        while cursor < row.bytes.endIndex, row.styles[cursor] == style,
            row.bytes[cursor] != 32, row.bytes[cursor] != 9
        {
            try budget.consume()
            cursor += 1
        }
        guard cursor - start <= 6 else {
            return nil
        }
        return String(decoding: row.bytes[start..<cursor], as: UTF8.self)
    }

    /// 业务作用：阻止光标仍处于受保护段时借用同行代码的缩进动作。
    /// 参数说明:
    /// - position: 目标在本行原始字节切片中的开始位置。
    /// - row: 含实际原生样式和末端状态的物理行。
    /// 返回：字符串、节点路径、注释或可继续的未闭合字面内为真。
    private static func isProtected(_ position: Int, in row: NativeIndentationRow<GDScriptScanner>) -> Bool {
        if position < row.bytes.endIndex {
            let kind = row.styles[position].kind
            return kind == .comment || kind == .string
        }
        return row.ending?.style.kind == .string
    }
}
