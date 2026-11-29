import NateCore

enum BaanFolding {
    private enum KeywordEffect: Equatable {
        case conditionalStart
        case suppressStart
        case blockStart
        case blockEnd
        case select
        case selectedBranch
        case endSelect
        case neutral
    }

    private struct Row {
        var endsPhysically = false
        var visible = false
        var comment = false
        var preprocessor = false
        var declaration = false
        var inner = false
        var section = BaanStyle.plain
        var endsSections = false
        var startsSections = false
        var delta = 0
        var keywords: [KeywordEffect] = []
    }

    private static let base = 1024
    private static let conditionalDirectives = ["#elif", "#else", "#endif", "#if", "#ifdef", "#ifndef"]
    private static let declarationKeywords = [
        "table", "extern", "long", "double", "boolean", "string", "domain",
    ]
    private static let innerKeywords = [
        "else", "case", "default", "selectdo", "selecteos", "selectempty", "selecterror",
    ]
    private static let selectedBranches: Set<String> = [
        "selectdo", "selecteos", "selectempty", "selecterror",
    ]

    /// 业务作用：从 BaanC 的真实文档、预处理、程序段和正文关键字建立可展开的原始行范围。
    /// 参数说明:
    /// - snapshot: 来源正文的不可变快照及修订。
    /// - language: 当前使用的完整 BaanC 定义。
    /// - deadline: 词法、源行层级及折叠投影共用的截止。
    /// 返回：已确认的完整多行折叠区域；来源或共同额度失效时整体失败。
    static func regions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        let tree = snapshot.text
        let values = try levels(tree: tree, language: language, deadline: deadline, budget: &budget)
        return try NativeFoldLevels.regions(
            metadata: values,
            tree: tree,
            languageName: "BaanC",
            budget: &budget
        )
    }

    /// 业务作用：先完整确认各行真实折叠角色和邻接关系，再发布原生当前层与后继层。
    /// 参数说明:
    /// - tree: 词法、物理行及折叠共享的固定正文。
    /// - language: 当前选择的原生 BaanC 词表和样式。
    /// - deadline: 本次范围准备的共同截止。
    /// - budget: 字节词法、行元数据和最终交付的统一额度。
    /// 返回：每个物理行对应的准确层级。中断、额度或来源证据不足时整体抛错。
    static func levels(
        tree: PieceTree,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant,
        budget: inout ANSILexingBudget
    ) throws -> [Int] {
        // 不能只扫描局部可见内容就决定程序段边界；先验证整个有界正文及实际词表。
        guard tree.byteCount <= 67_108_864, tree.lineCount <= 1_048_576,
            let rules = BaanScanner.configured(language, deadline: deadline)
        else {
            throw NateError.message("BaanC 折叠要求完整规则及最多 64 MiB 或 1048576 个物理行。")
        }
        var rows: [Row] = []
        rows.reserveCapacity(tree.lineCount)
        var offset = 0
        var state = BaanScanner.initial
        var previousDocumentation = false
        while offset < tree.byteCount {
            let words = try BaanScanner.preparedRow(
                in: tree,
                at: offset,
                initial: state,
                rules: rules,
                budget: &budget
            )
            state = words.ending
            while offset < words.range.upper {
                let range = tree.lineRange(tree.lineNumber(at: offset))
                let selection = (range.lower - words.range.lower)..<(range.upper - words.range.lower)
                let styles = words.styles[selection]
                if previousDocumentation, styles.first != .documentation {
                    rows[rows.count - 1].delta -= 1
                }
                let row = try inspect(
                    words.bytes[selection],
                    styles: styles,
                    continuesDocumentation: previousDocumentation,
                    budget: &budget
                )
                rows.append(row)
                previousDocumentation = styles.last == .documentation
                offset = range.upper
            }
        }
        if previousDocumentation {
            rows[rows.count - 1].delta -= 1
        }
        if rows.count < tree.lineCount {
            rows.append(Row())
        }
        guard rows.count == tree.lineCount else {
            throw NateError.invalidRange
        }
        var result: [Int] = []
        result.reserveCapacity(rows.count)
        var level = base
        var acceptsSelect = true
        var acceptsStart = true
        var previousSection = BaanStyle.plain
        for index in rows.indices {
            try budget.consume()
            let row = rows[index]
            guard row.endsPhysically else {
                result.append(level)
                continue
            }
            let previous = index == 0 ? Row() : rows[index - 1]
            let next = index + 1 < rows.count ? rows[index + 1] : Row()
            var after = level + row.delta
            if row.comment {
                after += extensionDelta(previous: previous.comment, next: next.comment)
            }
            if row.preprocessor {
                after += extensionDelta(previous: previous.preprocessor, next: next.preprocessor)
            }
            if row.declaration {
                after += extensionDelta(previous: previous.declaration, next: next.declaration)
            }
            for effect in row.keywords {
                try budget.consume()
                switch effect {
                case .conditionalStart:
                    // 条件起始语句继承前一关键字留下的门禁。缺少重新开放的语法证据时不能隐藏正文。
                    if acceptsStart {
                        after += 1
                    }
                case .suppressStart:
                    acceptsStart = false
                case .blockStart:
                    acceptsStart = true
                    after += 1
                case .blockEnd:
                    acceptsStart = true
                    after -= 1
                case .select:
                    acceptsStart = acceptsSelect
                    if acceptsSelect {
                        after += 1
                    }
                    acceptsSelect = false
                case .selectedBranch:
                    acceptsSelect = true
                    acceptsStart = true
                case .endSelect:
                    acceptsSelect = true
                    acceptsStart = true
                    after -= 1
                case .neutral:
                    acceptsStart = true
                }
            }
            if row.inner != next.inner {
                after += row.inner ? 1 : -1
            }
            if row.section != .plain, row.section != next.section {
                if after < level {
                    level -= 1
                }
                if !row.endsSections {
                    after += 1
                }
            }
            else if next.section != .plain, row.section != next.section,
                previousSection == .subsection || next.section != .subsection,
                !next.startsSections
            {
                after -= 1
                if next.section == .section, previousSection == .subsection {
                    after -= 1
                }
            }
            let header = after > level && row.visible ? NativeFoldLevels.headerFlag : 0
            result.append(Int(Int32(truncatingIfNeeded: level | (after << 16) | header)))
            level = after
            // 原生向前查询程序段从第二个实际物理行起算，并只使用当前行之前的段落。
            if index > 0, row.section != .plain {
                previousSection = row.section
            }
        }
        try budget.check()
        return result
    }

    /// 业务作用：将一个真实物理行的全部可折叠结构压缩为有界邻接信息。
    /// 参数说明:
    /// - bytes: 本行完整原字节，保留实际行尾。
    /// - styles: 与这些字节同源的原生样式。
    /// - continuesDocumentation: 上一个真实字节已经处于同一文档块时为真。
    /// - budget: 原文分类、源层级及交付共同工作量。
    /// 返回：当前物理行的真实邻接角色、关键字动作和不依赖其它行的层级变化。
    private static func inspect(
        _ bytes: ArraySlice<UInt8>,
        styles: ArraySlice<BaanStyle>,
        continuesDocumentation: Bool,
        budget: inout ANSILexingBudget
    ) throws -> Row {
        var result = Row()
        let start = bytes.startIndex
        let end = bytes.endIndex
        result.endsPhysically = bytes.last == 10 || bytes.last == 13
        var previous = continuesDocumentation ? BaanStyle.documentation : .plain
        var wordStart: Int?
        for index in bytes.indices {
            try budget.consume()
            let byte = bytes[index]
            let style = styles[index]
            result.visible = result.visible || !BaanScanner.space(UInt32(byte))
            if style == .documentation, previous != .documentation {
                result.delta += 1
            }
            else if style == .documentation, index + 1 < end, styles[index + 1] != .documentation {
                result.delta -= 1
            }
            if style == .operation {
                if byte == 123 || byte == 40 {
                    result.delta += 1
                }
                else if byte == 125 || byte == 41 {
                    result.delta -= 1
                }
            }
            if style == .preprocessor, byte == 35 {
                if starts("#if", at: index, in: bytes) || starts("#context_on", at: index, in: bytes) {
                    result.delta += 1
                }
                else if starts("#endif", at: index, in: bytes) || starts("#context_off", at: index, in: bytes)
                {
                    result.delta -= 1
                }
            }
            if style == .keyword {
                let first = wordStart ?? index
                wordStart = first
                if index + 1 == end || styles[index + 1] != .keyword {
                    let candidate = index - first < 99 ? bytes[first...index].prefix { $0 != 0 } : []
                    let word = String(decoding: candidate.map(BaanScanner.lower), as: UTF8.self)
                    try noteKeyword(word, after: index + 1, bytes: bytes, row: &result, budget: &budget)
                    wordStart = nil
                }
            }
            previous = style
        }
        let first = bytes.dropLast().firstIndex { $0 != 32 && $0 != 9 }
        if let first {
            let style = styles[first]
            let byte = bytes[first]
            result.comment = style == .comment && byte == 124
            result.preprocessor =
                byte == 94
                || style == .preprocessor && byte == 35
                    && !conditionalDirectives.contains { starts($0, at: first, in: bytes) }
            if style == .section || style == .subsection {
                result.section = style
                result.endsSections = style == .section && starts("functions:", at: first, in: bytes)
                result.startsSections = style == .section && starts("declaration:", at: first, in: bytes)
            }
            if style == .keyword {
                result.inner = innerKeywords.contains { starts($0, at: first, in: bytes) }
                if declarationKeywords.contains(where: { starts($0, at: first, in: bytes) }) {
                    var last = end - 1
                    while last > start {
                        try budget.consume()
                        let value = bytes[last]
                        if styles[last] != .comment, !BaanScanner.space(UInt32(value)) {
                            result.declaration = value != 44
                            break
                        }
                        last -= 1
                    }
                }
            }
        }
        return result
    }

    /// 业务作用：识别实际循环、分支和查询关键字，保留各类起始门禁的原始次序。
    /// 参数说明:
    /// - word: 当前已确认的有界保留词。
    /// - after: 同一实际原文中词元后的第一个原字节。
    /// - bytes: 当前物理行及真实结束符。
    /// - row: 当前尚未公开的折叠事实。
    /// - budget: 查找后继词与发布折叠的共同额度。
    /// 返回：把局部层级变化和需跨行解释的查询动作记录到当前行。
    private static func noteKeyword(
        _ word: String,
        after: Int,
        bytes: ArraySlice<UInt8>,
        row: inout Row,
        budget: inout ANSILexingBudget
    ) throws {
        switch word {
        case "for", "on":
            var next = after
            while next < bytes.endIndex, bytes[next] == 9 || bytes[next] == 32 {
                try budget.consume()
                next += 1
            }
            let allowed =
                word == "for" ? !starts("update", at: next, in: bytes) : starts("case", at: next, in: bytes)
            row.keywords.append(allowed ? .conditionalStart : .suppressStart)
        case "if", "repeat", "while":
            row.keywords.append(.blockStart)
        case "endcase", "endfor", "endif", "endwhile", "until":
            row.keywords.append(.blockEnd)
        case "select":
            row.keywords.append(.select)
        case "endselect":
            row.keywords.append(.endSelect)
        case let branch where selectedBranches.contains(branch):
            row.keywords.append(.selectedBranch)
        default:
            if row.keywords.last != .neutral {
                row.keywords.append(.neutral)
            }
        }
    }

    /// 业务作用：连续注释、预处理或声明在其真实首尾行分别取得活动层级。
    /// 参数说明:
    /// - previous: 上一实际行也属于同一组时为真。
    /// - next: 后继实际行也属于同一组时为真。
    /// 返回：首行增加一级、末行减少一级、中间或单独行沿用原层级。
    private static func extensionDelta(previous: Bool, next: Bool) -> Int {
        previous == next ? 0 : (next ? 1 : -1)
    }

    /// 业务作用：只有真实原字节具有指定的大小写和完整固定前缀时才能影响折叠。
    /// 参数说明:
    /// - word: 已确认的固定原生前缀。
    /// - index: 当前要比较的真实行内原字节位置。
    /// - bytes: 当前同源完整物理行。
    /// 返回：实际原字节以指定原生前缀开始时为真。
    private static func starts(_ word: String, at index: Int, in bytes: ArraySlice<UInt8>) -> Bool {
        let end = index + word.utf8.count
        return end <= bytes.endIndex && bytes[index..<end].elementsEqual(word.utf8)
    }
}
