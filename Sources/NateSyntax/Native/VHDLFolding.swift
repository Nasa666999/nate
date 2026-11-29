import NateCore

struct VHDLFolding {
    private static let base = 1024

    private enum Word: String {
        case architecture, begin, block, `case`, component, `else`, elsif, end, entity, `for`, generate, loop
        case package, process, record, then, procedure, protected, function, when, units
    }

    private var depth = base
    private var previous: Word?
    private var nameStart = 0
    private var beforeName: UInt8 = 0
    private var significant: UInt8 = 0

    /// 业务作用：根据 VHDL 原生类型、分支、声明和注释层级取得完整的可隐藏范围。
    /// 参数说明:
    /// - snapshot: 本次词法和折叠引用的固定正文及修订。
    /// - language: 当前文档的 VHDL 语言资源。
    /// - deadline: 词法、声明查证和层级发布共享的截止。
    /// 返回：全部可以折叠的多行区域，来源、层级或额度失效时抛错。
    static func regions(
        snapshot: DocumentSnapshot,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        let tree = snapshot.text
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 134_217_728)
        let metadata = try levels(tree: tree, language: language, deadline: deadline, budget: &budget)
        return try NativeFoldLevels.regions(
            metadata: metadata,
            tree: tree,
            languageName: "VHDL",
            budget: &budget
        )
    }

    /// 业务作用：在同一修订中先取得完整字节类别，再沿原始物理行分析跨行声明和注释。
    /// 参数说明:
    /// - tree: 不可变的 VHDL 原文。
    /// - language: 词法分析实际使用的完整资源。
    /// - deadline: 规则准备和分析共享的截止。
    /// - budget: 字节、前向声明和层级处理的工作额度。
    /// 返回：每个物理行的原生层级及标志，失败时不返回部分层级。
    static func levels(
        tree: PieceTree,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant,
        budget: inout ANSILexingBudget
    ) throws -> [Int] {
        guard tree.byteCount <= 67_108_864, tree.lineCount <= 1_048_576,
            let rules = VHDLScanner.configured(language, deadline: deadline)
        else {
            throw NateError.message("VHDL 折叠要求完整规则且正文最多 64 MiB 或 1048576 个物理行。")
        }
        var styles = [VHDLStyle]()
        styles.reserveCapacity(tree.byteCount)
        var state = VHDLScanner.initial
        while styles.count < tree.byteCount {
            let row = try VHDLScanner.preparedRow(
                in: tree,
                at: styles.count,
                initial: state,
                rules: rules,
                budget: &budget
            )
            styles.append(contentsOf: row.styles)
            state = row.ending
        }
        let bytes = tree.bytes()
        var result = Array(repeating: base, count: tree.lineCount)
        var folding = Self()
        var precedingCommentLine = false
        var commentLine = try isCommentLine(tree.lineRange(0), bytes: bytes, budget: &budget)
        // 原生层级在真实 CR、LF 或 CRLF 完成时发布，末行没有结束符则仍保留初始元数据。
        for line in 0..<(tree.lineCount - 1) {
            let row = tree.lineRange(line)
            let followingCommentLine = try isCommentLine(
                tree.lineRange(line + 1),
                bytes: bytes,
                budget: &budget
            )
            let commentDelta =
                commentLine ? (followingCommentLine ? 1 : 0) - (precedingCommentLine ? 1 : 0) : nil
            result[line] = try folding.levels(
                for: row,
                bytes: bytes,
                styles: styles,
                commentDelta: commentDelta,
                budget: &budget
            )
            precedingCommentLine = commentLine
            commentLine = followingCommentLine
        }
        try budget.check()
        return result
    }

    /// 业务作用：提取连续行注释折叠使用的行首注释证据。
    /// 参数说明:
    /// - row: 同一正文的完整物理字节范围。
    /// - bytes: 整份固定原文字节。
    /// - budget: 字节判定共用的额度与截止。
    /// 返回：行首仅有空格或 Tab，随后出现两个连字符时为真。
    private static func isCommentLine(_ row: ByteRange, bytes: [UInt8], budget: inout ANSILexingBudget) throws
        -> Bool
    {
        guard row.count >= 2 else {
            return false
        }
        for offset in row.lower..<(row.upper - 1) {
            try budget.consume()
            if bytes[offset] == 45 && bytes[offset + 1] == 45 {
                return true
            }
            if bytes[offset] != 32 && bytes[offset] != 9 {
                return false
            }
        }
        return false
    }

    /// 业务作用：依照真实代码和注释更新当前行层级，只在行尾生成完整折叠元数据。
    /// 参数说明:
    /// - row: 本次处理的原始物理行范围，包括行尾。
    /// - bytes: 同一修订的完整 UTF-8 字节。
    /// - styles: 每个原字节对应的已确认词法类别。
    /// - commentDelta: 行注释分组的层级调整值。空值时按照块注释规则判定。
    /// - budget: 字节、声明前瞻和发布共用的工作额度。
    /// 返回：本行起止层级及原生标志，超出可表达范围时抛错。
    private mutating func levels(
        for row: ByteRange,
        bytes: [UInt8],
        styles: [VHDLStyle],
        commentDelta: Int?,
        budget: inout ANSILexingBudget
    ) throws -> Int {
        let entry = depth
        var elseMinimum = entry
        var beginMinimum = entry
        var visible = false
        var commentOpen = false
        var commentClose = false
        for index in row.lower..<row.upper {
            try budget.consume()
            let byte = bytes[index]
            let after = index + 1 < bytes.count ? bytes[index + 1] : 0
            let before = index > 0 ? bytes[index - 1] : 0
            let style = styles[index]
            if index < row.upper - 1 && style == .blockComment {
                commentOpen = commentOpen || (byte == 47 && after == 42)
                commentClose = commentClose || (byte == 42 && after == 47)
            }
            if style == .operation {
                if byte == 40 {
                    depth += 1
                }
                else if byte == 41 {
                    depth -= 1
                }
            }
            if !style.isComment && style != .string {
                if byte == 59 && previous == .end {
                    previous = nil
                }
                if !VHDLScanner.isWordByte(before) && VHDLScanner.isNameStart(byte) {
                    nameStart = index
                    beforeName = significant
                }
                if VHDLScanner.isWordByte(byte) && !VHDLScanner.isWordByte(after),
                    let word = Self.structuralWord(in: bytes, start: nameStart, end: index + 1)
                {
                    try accept(
                        word,
                        following: index + 1,
                        bytes: bytes,
                        styles: styles,
                        elseMinimum: &elseMinimum,
                        beginMinimum: &beginMinimum,
                        budget: &budget
                    )
                }
            }
            visible = visible || (byte != 32 && !(9...13).contains(byte))
            if !style.isComment && byte != 32 && byte != 9 && byte != 10 && byte != 13 {
                significant = byte
            }
        }
        depth += commentDelta ?? ((commentOpen ? 1 : 0) - (commentClose ? 1 : 0))
        let effective = min(entry, elseMinimum, beginMinimum)
        // 原生位域只能容纳有界的起止层级，异常正文不能产生虚假的可隐藏区段。
        guard (0...NativeFoldLevels.numberMask).contains(depth),
            (0...NativeFoldLevels.numberMask).contains(effective)
        else {
            throw NateError.message("VHDL 折叠层级超出可表达范围。")
        }
        let head = effective < depth ? NativeFoldLevels.headerFlag : 0
        let blank = visible ? 0 : NativeFoldLevels.whiteFlag
        return effective | depth << 16 | head | blank
    }

    /// 业务作用：只让定长且完整的结构词参加折叠，保持点号和长名称的原生边界。
    /// 参数说明:
    /// - bytes: 固定正文的 UTF-8 字节。
    /// - start: 当前候选开始的绝对字节位置。
    /// - end: 当前候选结束的绝对字节位置。
    /// 返回：匹配的结构词，无法匹配时为空。
    private static func structuralWord(in bytes: [UInt8], start: Int, end: Int) -> Word? {
        guard (1...31).contains(end - start) else {
            return nil
        }
        let word = bytes[start..<end].prefix { $0 != 0 }.map { byte in
            (65...90).contains(byte) ? byte + 32 : byte
        }
        return Word(rawValue: String(decoding: word, as: UTF8.self))
    }

    /// 业务作用：把当前结构词应用到深度、分支最小层级及下一结构词的上下文。
    /// 参数说明:
    /// - word: 当前确认的原生结构词。
    /// - following: 词元之后的真实原文字节位置。
    /// - bytes: 同一正文的全部 UTF-8 字节。
    /// - styles: 与全部原字节一一对应的词法证据。
    /// - elseMinimum: 记录本行分支入口的最小层级。
    /// - beginMinimum: 记录本行正文入口的最小层级。
    /// - budget: 开启跨行声明时共用的前瞻额度。
    /// 返回：更新层级及前一结构词，超时或取消时抛错。
    private mutating func accept(
        _ word: Word,
        following: Int,
        bytes: [UInt8],
        styles: [VHDLStyle],
        elseMinimum: inout Int,
        beginMinimum: inout Int,
        budget: inout ANSILexingBudget
    ) throws {
        let opens: Bool
        switch word {
        case .architecture, .case, .block, .loop, .package, .process, .protected, .record, .then, .units:
            opens = previous != .end
        case .generate:
            opens = previous != .end && previous != .else && previous != .case
        case .component, .entity:
            opens = previous != .end && beforeName != 58
        case .procedure, .function:
            opens =
                try previous != .end
                && Self.hasBody(after: following, bytes: bytes, styles: styles, budget: &budget)
        case .end, .elsif:
            depth -= 1
            opens = false
        case .else:
            if previous != .when {
                elseMinimum = depth - 1
            }
            opens = false
        case .begin:
            if previous == .architecture || previous == .function || previous == .procedure
                || previous == .generate
            {
                beginMinimum = depth - 1
            }
            opens = false
        case .for, .when:
            opens = false
        }
        if opens {
            elseMinimum = min(elseMinimum, depth)
            depth += 1
        }
        previous = word
    }

    /// 业务作用：在实际后继正文中区分只有签名的声明和带正文的函数或过程。
    /// 参数说明:
    /// - start: 关键字之后首个真实原字节的位置。
    /// - bytes: 与当前声明同源的完整固定正文。
    /// - styles: 固定字节对应的原生注释及字面类别。
    /// - budget: 文档范围内前向查找与折叠共享的额度。
    /// 返回：在参数括号外先找到可用的 is 时为真。先遇分号、末尾或无正文时为假。
    private static func hasBody(
        after start: Int,
        bytes: [UInt8],
        styles: [VHDLStyle],
        budget: inout ANSILexingBudget
    ) throws -> Bool {
        var parentheses = 0
        for index in start..<bytes.count {
            try budget.consume()
            let byte = bytes[index]
            if byte == 40 {
                parentheses += 1
            }
            else if byte == 41 {
                parentheses -= 1
            }
            if parentheses == 0 {
                if byte == 59 {
                    return false
                }
                if (byte | 32) == 105, index + 1 < bytes.count, (bytes[index + 1] | 32) == 115,
                    !VHDLScanner.isWordByte(bytes[index - 1]),
                    index + 2 == bytes.count || !VHDLScanner.isWordByte(bytes[index + 2]),
                    !styles[index].isComment, styles[index] != .string
                {
                    return true
                }
            }
        }
        return false
    }
}
