import NateCore

struct PostScriptIndentationPlan {
    private struct Boundary {
        let prefix: ByteRange
        let increases: Bool
    }

    private var delimiters = NativeIndentationDelimiters()
    private var alignment = NativeIndentationAlignment()
    private static let declarationSuffixes = ["bind", "def"].map { Array($0.utf8) }

    /// 业务作用：用同一份 PostScript 原文和词法证据，确认过程、数组及字典的回车缩进。
    /// 参数说明:
    /// - snapshot: 当前输入事务固定的正文及修订。
    /// - language: 当前实际选用的 PostScript 语言规则。
    /// - ranges: 全部输入目标的真实原字节边界。
    /// - deadline: 词法、结构和最终交付共用的截止。
    /// - permit: 本次输入仍可继续的资格。
    /// 返回：完整的逐目标回车动作，边界、容量或资格不符时整体抛错。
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
        try NativeIndentationSource<PostScriptScanner>.scan(
            in: tree,
            ranges: ranges,
            rules: PostScriptScanner.configured(language, deadline: deadline),
            deadline: deadline,
            permit: permit
        ) { row, budget in
            try plan.prepare(row, in: tree, to: &result, budget: &budget)
        }
        return result
    }

    /// 业务作用：从实际分隔符跟踪结构，只允许相匹配的闭合端继承开端的原始空白。
    /// 参数说明:
    /// - row: 同一份原文的已着色物理行及其全部输入目标。
    /// - tree: 所有前缀和选区共同所属的固定正文。
    /// - result: 此次编辑尚未提交的动作集合。
    /// - budget: 原字节分类、分隔符以及各输入目标的共享额度。
    /// 返回：推进结构并确认本行全部动作，注释和字符串中的标点不进入结构。
    private mutating func prepare(
        _ row: NativeIndentationRow<PostScriptScanner>,
        in tree: PieceTree,
        to result: inout [ByteRange: NewlineIndentationAction],
        budget: inout ANSILexingBudget
    ) throws {
        let first = row.bytes.startIndex
        let end = row.bytes.endIndex
        let indent = row.bytes.prefix { $0 == 9 || $0 == 32 }.count
        let prefix = ByteRange(row.start, row.start + indent)
        let emptyTargets = Set(row.targets.lazy.filter(\.isEmpty).map(\.lower))
        let procedures = try row.expandablePairs(operation: .procedureDelimiter, budget: &budget)
        let arrays = try row.expandablePairs(operation: .arrayDelimiter, budget: &budget)
        var dictionaries: [ByteRange] = []
        var closers: [Int: ByteRange] = [:]
        var boundary: Boundary?
        var adjacentDictionaryOpening: Int?
        var lastCode = first + indent
        var cursor = lastCode
        while cursor < end {
            try budget.consume()
            let start = cursor
            let byte = row.bytes[start]
            let style = row.styles[start]
            var isCloser = false
            cursor += 1
            if byte == 9 || byte == 32 || style.kind == .comment {
                // 注释是源正文；不能把带注释的字典误当成中间只有水平空白的空字典。
                if style.kind == .comment {
                    adjacentDictionaryOpening = nil
                }
                continue
            }
            if style == .dictionaryDelimiter, cursor < end, row.styles[cursor] == style,
                row.bytes[cursor] == byte, byte == 60 || byte == 62
            {
                cursor += 1
                if byte == 60 {
                    try delimiters.open(byte, at: prefix, languageName: "PostScript")
                    adjacentDictionaryOpening = row.sourceOffset(cursor)
                    boundary = Boundary(prefix: prefix, increases: true)
                }
                else {
                    if let opening = adjacentDictionaryOpening {
                        dictionaries.append(ByteRange(opening, row.sourceOffset(start)))
                    }
                    adjacentDictionaryOpening = nil
                    boundary = closing(byte, on: prefix)
                    isCloser = true
                }
            }
            else {
                adjacentDictionaryOpening = nil
                if style == .procedureDelimiter && (byte == 123 || byte == 125)
                    || style == .arrayDelimiter && (byte == 91 || byte == 93)
                {
                    if byte == 123 || byte == 91 {
                        try delimiters.open(byte, at: prefix, languageName: "PostScript")
                        boundary = Boundary(prefix: prefix, increases: true)
                    }
                    else {
                        boundary = closing(byte, on: prefix)
                        isCloser = true
                    }
                }
                else if boundary?.increases == false {
                    if let suffix = Self.suffixLength(in: row, at: start) {
                        cursor = start + suffix
                    }
                    else {
                        boundary = nil
                    }
                }
            }
            lastCode = cursor
            let position = row.sourceOffset(start)
            if isCloser, let boundary, !boundary.increases, boundary.prefix.lower < row.start,
                emptyTargets.contains(position)
            {
                closers[position] = boundary.prefix
            }
        }
        var dictionaryIndex = 0
        for target in row.targets {
            try budget.consume()
            let position = first + target.lower - row.start
            while dictionaryIndex < dictionaries.count, dictionaries[dictionaryIndex].upper < target.lower {
                try budget.consume()
                dictionaryIndex += 1
            }
            let inEmptyDictionary =
                dictionaryIndex < dictionaries.count
                && target.lower >= dictionaries[dictionaryIndex].lower
                && target.upper <= dictionaries[dictionaryIndex].upper
            if procedures.contains(target) || arrays.contains(target) || inEmptyDictionary {
                result[target] = .expandPair
            }
            else if target.isEmpty, let origin = closers[target.lower] {
                result[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: origin,
                    extraLevel: false,
                    in: tree
                )
            }
            else if let boundary, position >= lastCode, target.upper <= row.sourceOffset(end),
                !Self.opaquePosition(position, in: row)
            {
                result[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: boundary.prefix,
                    extraLevel: boundary.increases,
                    in: tree
                )
            }
            else {
                result[target] = .inherit
            }
        }
    }

    /// 业务作用：仅在闭合端归属明确时取得原开端缩进，并保留同一行仍未结束的外层结构。
    /// 参数说明:
    /// - marker: 已验证的闭合标记首字节，字典双字节已由调用方确认。
    /// - prefix: 当前物理行的原始空白。
    /// 返回：真实闭合或仍存活的同行外层作用域，闭合不匹配时为空。
    private mutating func closing(_ marker: UInt8, on prefix: ByteRange) -> Boundary? {
        guard let origin = delimiters.close(marker) else {
            return nil
        }
        return Boundary(prefix: origin, increases: origin == prefix && delimiters.lastOrigin == prefix)
    }

    /// 业务作用：确认 PostScript 定义后缀的完整原生单词，让常用的闭合定义保持开端缩进。
    /// 参数说明:
    /// - row: 已经确认词法样式的源行。
    /// - start: 当前候选指令的真实字节位置。
    /// 返回：已确认的 bind 或 def 长度，连续名称只部分匹配时为空。
    private static func suffixLength(in row: NativeIndentationRow<PostScriptScanner>, at start: Int) -> Int? {
        guard row.styles[start] == .instruction else {
            return nil
        }
        for suffix in declarationSuffixes where row.bytes[start...].starts(with: suffix) {
            let end = start + suffix.count
            if end == row.bytes.endIndex || row.styles[end] != .instruction {
                return suffix.count
            }
        }
        return nil
    }

    /// 业务作用：处于连续文本、十六进制、ASCII85 或注释内部时保留用户原来的空白。
    /// 参数说明:
    /// - position: 目标在当前完整物理行的原字节位置。
    /// - row: 该行原生样式与可信末态。
    /// 返回：位于受保护的实际文本内部时为真。
    private static func opaquePosition(_ position: Int, in row: NativeIndentationRow<PostScriptScanner>)
        -> Bool
    {
        if position == row.bytes.endIndex {
            let kind = row.ending?.style.kind
            return kind == .comment || kind == .string
        }
        guard position > row.bytes.startIndex, position < row.bytes.endIndex else {
            return false
        }
        let kind = row.styles[position].kind
        return kind == row.styles[position - 1].kind && (kind == .comment || kind == .string)
    }
}
