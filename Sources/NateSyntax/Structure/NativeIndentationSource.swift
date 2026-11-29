import NateCore

struct NativeIndentationRow<Lexer: NativeRowLexer> {
    let bytes: ArraySlice<UInt8>
    let styles: ArraySlice<Lexer.Style>
    let start: Int
    let targets: [ByteRange]
    let ending: Lexer.Mode?

    /// 业务作用：定位本行相对位置对应的不可变正文原字节。
    /// 参数说明:
    /// - index: 当前字节在本行切片中的位置。
    /// 返回：所在正文中的绝对字节位置。
    func sourceOffset(_ index: Int) -> Int {
        start + index - bytes.startIndex
    }

    /// 业务作用：识别同一物理行中间只有空白、且两端均为原生代码的实际成对括号。
    /// 参数说明:
    /// - operation: 当前语言为真实运算符分配的样式。
    /// - budget: 与当前全部目标共享的分析额度。
    /// - acceptsOpeningAt: 语言可能进一步限制已分类的开端字节位置。
    /// 返回：可分成内外两行的完整选区。注释、字面及跨行选区不会取得成对资格。
    func expandablePairs(
        operation: Lexer.Style,
        budget: inout ANSILexingBudget,
        acceptsOpeningAt: (Int) -> Bool = { _ in true }
    ) throws -> Set<ByteRange> {
        guard !targets.isEmpty else {
            return []
        }
        var result = Set<ByteRange>()
        var targetIndex = 0
        var previous: Int?
        for index in bytes.indices {
            try budget.consume()
            let byte = bytes[index]
            if byte == 9 || byte == 32 {
                continue
            }
            if let left = previous, styles[left] == operation, styles[index] == operation,
                (bytes[left] == 40 && byte == 41 || bytes[left] == 91 && byte == 93
                    || bytes[left] == 123 && byte == 125), acceptsOpeningAt(left)
            {
                let openingEnd = sourceOffset(left + 1)
                let closingStart = sourceOffset(index)
                while targetIndex < targets.count && targets[targetIndex].lower <= closingStart {
                    try budget.consume()
                    let target = targets[targetIndex]
                    if target.lower >= openingEnd && target.upper <= closingStart {
                        result.insert(target)
                    }
                    targetIndex += 1
                }
                if targetIndex == targets.count {
                    break
                }
            }
            previous = index
        }
        return result
    }
}

struct NativeIndentationAlignment {
    private var prefixes: [ByteRange: String] = [:]
    private var capacity = 1_048_576

    /// 业务作用：把跨行头部和已确认的闭合端锚定在真实开端，多个输入目标共用原始空白。
    /// 参数说明:
    /// - row: 当前物理行的原始前导范围。
    /// - origin: 先前已经确认的逻辑开端原始前导范围。
    /// - extraLevel: 开始正文时增加一级，闭合对齐时直接使用实际开端的前缀。
    /// - tree: 与两个范围同源的固定正文。
    /// 返回：在真实开端的空白上完成指定对齐。共同容量不足时抛错。
    mutating func action(
        from row: ByteRange,
        anchoredAt origin: ByteRange?,
        extraLevel: Bool,
        in tree: PieceTree
    ) throws -> NewlineIndentationAction {
        guard let origin, origin != row else {
            return extraLevel ? .increase : .inherit
        }
        let levels = extraLevel ? 1 : 0
        if let prefix = prefixes[origin] {
            return .align(prefix: prefix, levels: levels)
        }
        // 先核对共同容量，多个目标共享一个已确认的原始空白字符串。
        guard origin.count <= capacity else {
            throw NateError.message("原生结构缩进的共同原始前缀超过 1 MiB。")
        }
        capacity -= origin.count
        let prefix = tree.text(in: origin)
        prefixes[origin] = prefix
        return .align(prefix: prefix, levels: levels)
    }
}

struct NativeIndentationDelimiters {
    private var stack: [(closer: UInt8, origin: ByteRange)] = []

    /// 业务作用：把等待关键字闭合的头部绑定到当前真实表达式作用域。
    /// 参数说明: 无。
    /// 返回：已经确认且仍开放的代码分隔符数量。
    var depth: Int {
        stack.count
    }

    /// 业务作用：判断当前固定前缀是否仍包含开放的代码分隔符。
    /// 参数说明: 无。
    /// 返回：当前没有开放分隔符时为真。
    var isEmpty: Bool {
        stack.isEmpty
    }

    /// 业务作用：识别闭合内层后仍存活的实际外层前缀。
    /// 参数说明: 无。
    /// 返回：当前最内层未闭合开端的原空白，没有开端时为空。
    var lastOrigin: ByteRange? {
        stack.last?.origin
    }

    /// 业务作用：从真实开端保存相匹配的闭合字节及原始行前缀。
    /// 参数说明:
    /// - opening: 已由语言词法确认的圆、方、花括号开端或 PostScript 字典双标记的首字节。
    /// - origin: 此开端实际物理行的水平空白。
    /// - languageName: 超过深度时报告的当前语言。
    /// 返回：加入有界结构层级；深度超过 4096 时抛错。
    mutating func open(_ opening: UInt8, at origin: ByteRange, languageName: String) throws {
        guard stack.count < 4096 else {
            throw NateError.message("\(languageName) 语言缩进超过 4096 层表达式括号。")
        }
        stack.append((opening == 40 ? 41 : opening + 2, origin))
    }

    /// 业务作用：只有当前闭合端确定属于同一原生括号，才允许用开端前缀对齐。
    /// 参数说明:
    /// - closer: 当前真实结构位置中的一个原闭合字节。
    /// 返回：匹配的最内层开端原始前缀，不匹配时保留原结构状态。
    mutating func close(_ closer: UInt8) -> ByteRange? {
        guard stack.last?.closer == closer else {
            return nil
        }
        return stack.removeLast().origin
    }
}

enum NativeIndentationSource<Lexer: NativeRowLexer> {
    /// 业务作用：在同一正文中传播原生词法，供全部换行目标共享物理行和语言证据。
    /// 参数说明:
    /// - tree: 当前输入事务所固定的正文。
    /// - ranges: 已复验原字节边界的完整换行目标。
    /// - rules: 只适用于当前原生扫描器的完整资源。
    /// - deadline: 词法、结构和发布共用的截止。
    /// - permit: 当前输入事务继续准备的资格。
    /// - visit: 在同一额度内处理每个已确认物理行的结构动作。
    /// 返回：只遍历至最后一个有目标的行。容量、取消或前置来源不完整时抛错。
    static func scan(
        in tree: PieceTree,
        ranges: [ByteRange],
        rules: NativeOrderedWordRules?,
        deadline: ContinuousClock.Instant,
        permit: @Sendable () -> Bool,
        visit: (NativeIndentationRow<Lexer>, inout ANSILexingBudget) throws -> Void
    ) throws {
        guard let rules else {
            throw NateError.message("原生结构缩进需要完整规则及前置 64 MiB 或 1048576 行范围内的原文。")
        }
        var state = Lexer.initial
        var group: (range: ByteRange, bytes: [UInt8], styles: [Lexer.Style], ending: Lexer.Mode)?
        try IndentationPhysicalRows.scan(
            in: tree,
            ranges: ranges,
            deadline: deadline,
            permit: permit
        ) { physical, body, targets, budget in
            if !physical.isEmpty && physical.lower >= (group?.range.upper ?? -1) {
                let prepared = try Lexer.preparedRow(
                    in: tree,
                    at: physical.lower,
                    initial: state,
                    rules: rules,
                    budget: &budget
                )
                // 连续字面可查证到后继物理行，全部证据仍计入这次编辑的源容量。
                guard prepared.range.upper <= 67_108_864 else {
                    throw NateError.message("原生结构缩进的连续行证据超过前置 64 MiB。")
                }
                group = prepared
                state = prepared.ending
            }
            let ending = group?.range.upper == physical.upper ? group?.ending : nil
            if body.isEmpty {
                try visit(
                    NativeIndentationRow(
                        bytes: ArraySlice(),
                        styles: ArraySlice(),
                        start: body.lower,
                        targets: targets,
                        ending: ending
                    ),
                    &budget
                )
            }
            else if let group {
                let slice = (body.lower - group.range.lower)..<(body.upper - group.range.lower)
                try visit(
                    NativeIndentationRow(
                        bytes: group.bytes[slice],
                        styles: group.styles[slice],
                        start: body.lower,
                        targets: targets,
                        ending: ending
                    ),
                    &budget
                )
            }
        }
    }
}

enum IndentationPhysicalRows {
    /// 业务作用：在同一次编辑中按真实物理行提供原始正文、行尾和输入目标，共享回车分析额度。
    /// 参数说明:
    /// - tree: 本次全部目标所属的固定正文。
    /// - ranges: 已复验字节边界的真实换行目标。
    /// - deadline: 扫描和动作交回共用的截止。
    /// - permit: 此次编辑仍可继续准备的资格。
    /// - visit: 接收完整物理行、去除行尾的范围、排序后的目标及共同额度。
    /// 返回：所有相关物理行处理完成；来源、容量或资格不完整时整体抛错。
    static func scan(
        in tree: PieceTree,
        ranges: [ByteRange],
        deadline: ContinuousClock.Instant,
        permit: @Sendable () -> Bool,
        visit: (ByteRange, ByteRange, [ByteRange], inout ANSILexingBudget) throws -> Void
    ) throws {
        var byLine: [Int: [ByteRange]] = [:]
        for range in ranges {
            try check(deadline: deadline, permit: permit)
            byLine[tree.lineNumber(at: range.lower), default: []].append(range)
        }
        guard let last = byLine.keys.max(), last < 1_048_576, tree.lineRange(last).upper <= 67_108_864 else {
            throw NateError.message("结构缩进需要前置 64 MiB 或 1048576 行范围内的完整原文。")
        }
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        for line in 0...last {
            try check(deadline: deadline, permit: permit)
            let targets = (byLine[line] ?? []).sorted { $0.lower < $1.lower }
            try visit(tree.lineRange(line), tree.lineRange(line, includeEnding: false), targets, &budget)
        }
        // 前置词法、全部目标和结构输出必须在仍拥有输入资格时同时完成。
        try check(deadline: deadline, permit: permit)
    }

    /// 业务作用：保持原生结构缩进与当前真实输入生命周期绑定。
    /// 参数说明:
    /// - deadline: 当前输入全部目标共用的截止。
    /// - permit: 能否继续计算并交还本次输入准备结果。
    /// 返回：仍有资格时通过；取消或失效时立即抛错。
    private static func check(deadline: ContinuousClock.Instant, permit: @Sendable () -> Bool) throws {
        try Task.checkCancellation()
        guard permit(), ContinuousClock.now < deadline else {
            throw NateError.message("原生结构缩进已取消或超过共同截止。")
        }
    }
}
