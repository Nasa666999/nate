import NateCore

struct NSISFolding {
    private static let base = 1024
    private static let openings: Set<String> = [
        "Section", "SectionGroup", "SubSection", "Function", "PageEx", "!macro", "!if", "!ifdef", "!ifndef",
        "!ifmacrodef", "!ifmacrondef",
    ]
    private static let closings: Set<String> = [
        "SectionEnd", "SectionGroupEnd", "SubSectionEnd", "FunctionEnd", "PageExEnd", "!macroend", "!endif",
    ]

    private var current = base
    private var next = base
    private var inCommentBox = false
    private var priorStyle = NSISStyle.plain
    private var firstWord: Int?
    private var searching = true
    private var line = 0

    /// 业务作用：根据实际原生安装脚本的命令与注释类别构建多行折叠。
    /// 参数说明:
    /// - snapshot: 固定本次词法和折叠的来源正文及修订。
    /// - language: 来源窗口的明确安装脚本定义。
    /// - deadline: 原文扫描和发布折叠范围的共同截止。
    /// 返回：完整可隐藏区域；规则、物理行容量或层级失效时抛错。
    static func regions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        let tree = snapshot.text
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        let metadata = try levels(tree: tree, language: language, budget: &budget, deadline: deadline)
        return try NativeFoldLevels.regions(
            metadata: metadata,
            tree: tree,
            languageName: "NSIS",
            budget: &budget
        )
    }

    /// 业务作用：沿 NSIS 原生 LF 层级推进顺序建立完整正文的折叠元数据。
    /// 参数说明:
    /// - tree: 同一不可变 UTF-8 正文。
    /// - language: 当前使用的全部原生样式和词表。
    /// - budget: 字节、层级和原生折叠输出共享的工作额度。
    /// - deadline: 本次分析固定的截止。
    /// 返回：原始行层级及折叠标志；容量、取消或分类失败时不返回部分结果。
    static func levels(
        tree: PieceTree,
        language: LanguageDefinition,
        budget: inout ANSILexingBudget,
        deadline: ContinuousClock.Instant
    ) throws -> [Int] {
        guard tree.byteCount <= 67_108_864, tree.lineCount <= 1_048_576,
            let rules = NSISScanner.configured(language, deadline: deadline)
        else {
            throw NateError.message("NSIS 折叠要求完整规则且正文最多 64 MiB 或 1048576 个物理行。")
        }
        var result = Array(repeating: base, count: tree.lineCount)
        var folding = Self()
        var state = NSISScanner.initial
        var start = 0
        while start < tree.byteCount {
            let row = try NSISScanner.preparedRow(
                in: tree,
                at: start,
                initial: state,
                rules: rules,
                budget: &budget
            )
            state = row.ending
            if start == 0, row.styles.first == .blockComment {
                folding.inCommentBox = true
                if row.bytes.starts(with: [47, 42]) {
                    folding.next += 1
                }
            }
            for (position, byte) in row.bytes.enumerated() {
                try budget.consume()
                try folding.accept(byte, style: row.styles[position], position: start + position, tree: tree)
                if byte == 10 {
                    // 安装脚本原生层级只在 LF 推进；原始 CR 仍参与词边界和字面语义。
                    result[folding.line] = folding.level
                    folding.line += 1
                    folding.current = folding.next
                    folding.searching = true
                    folding.firstWord = nil
                }
            }
            start = row.range.upper
        }
        result[folding.line] = folding.level
        try budget.check()
        return result
    }

    /// 业务作用：在实际首词及块注释边界更新待完成的层级。
    /// 参数说明:
    /// - byte: 当前真实原字节。
    /// - style: 同一字节已经确定的原生样式。
    /// - position: 从固定文档起点计数的字节位置。
    /// - tree: 只读的同源正文，供查找已确认候选使用。
    /// 返回：保留当前未发布层级与首词资格；不能以合法层级表达时抛错。
    private mutating func accept(_ byte: UInt8, style: NSISStyle, position: Int, tree: PieceTree) throws {
        let block = style == .blockComment
        if block != inCommentBox {
            next += block ? 1 : -1
            inCommentBox = block
        }
        if searching && !block {
            let letter = (65...90).contains(byte) || (97...122).contains(byte)
            if let firstWord, !letter {
                next += change(for: ByteRange(firstWord, position), tree: tree)
                searching = false
            }
            else if firstWord == nil && (letter || byte == 33) {
                firstWord = position
            }
        }
        // 原生层级字段不能表达更深或负值，避免错误的头部标志隐藏无关物理行。
        guard (0...NativeFoldLevels.numberMask).contains(next) else {
            throw NateError.message("NSIS 折叠层级超出可表达范围。")
        }
        priorStyle = style
    }

    /// 业务作用：短首词具有原生命令样式时才参与作用域折叠，字符串和注释不得开启代码范围。
    /// 参数说明:
    /// - range: 同一正文内已经确认的首词范围。
    /// - tree: 当前固定正文，用于取证候选的真实拼写。
    /// 返回：开始词增加一级，结束词减少一级，其余保持。
    private func change(for range: ByteRange, tree: PieceTree) -> Int {
        guard (1...20).contains(range.count) else {
            return 0
        }
        switch priorStyle {
        case .section, .subsection, .sectionGroup, .page, .function, .conditional, .macro:
            let name = tree.text(in: range)
            if Self.openings.contains(name) {
                return 1
            }
            return Self.closings.contains(name) ? -1 : 0
        default:
            return 0
        }
    }

    /// 业务作用：保留本行起止层级，只有前向层级提高时当前行具备可以展开的标题资格。
    /// 参数说明: 无。
    /// 返回：同一原始行的合成层级及可选折叠标题标志。
    private var level: Int {
        current | (next << 16) | (next > current ? NativeFoldLevels.headerFlag : 0)
    }
}
