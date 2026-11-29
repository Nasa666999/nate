import NateCore

struct VisualPrologIndentationPlan {
    private enum Block: String {
        case declaration = "class"
        case implementation = "implement"
        case interface
        case conditional = "if"
        case iteration = "foreach"
        case exception = "try"

        /// 业务作用：区分闭合时可以再次写出声明名称的作用域。
        /// 参数说明: 无。
        /// 返回：类、实现或接口声明时为真。
        var named: Bool {
            self == .declaration || self == .implementation || self == .interface
        }
    }

    private struct Frame {
        let block: Block
        let prefix: ByteRange
        let depth: Int
        let name: ByteRange?
        var awaitsBody: Bool
    }

    private struct Item {
        let range: ByteRange
        let word: String?
        let operation: UInt8?
        let isName: Bool
    }

    private struct Boundary {
        let prefix: ByteRange
        let more: Bool
    }

    private var frames: [Frame] = []
    private var delimiters = NativeIndentationDelimiters()
    private var alignment = NativeIndentationAlignment()
    private var clauseOrigin: ByteRange?
    private var placeholderDepth = 0
    private static let sections: Set<String> = [
        "clauses", "constants", "constructors", "domains", "facts", "goal", "predicates", "properties",
    ]
    private static let classSections: Set<String> = ["facts", "constructors", "predicates", "properties"]

    /// 业务作用：从同一 Visual Prolog 正文为全部回车确认声明、规则正文和真正的表达式块。
    /// 参数说明:
    /// - snapshot: 本次编辑共享的固定原文及修订。
    /// - language: 当前完整 Visual Prolog 定义和词表。
    /// - ranges: 全部已核对原字节边界的换行目标。
    /// - deadline: 词法、结构和提交前校验共用的截止。
    /// - permit: 本次编辑继续准备的资格。
    /// 返回：完整的逐目标缩进动作；来源、容量或共同截止失效时整批抛错。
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
        try NativeIndentationSource<VisualPrologScanner>.scan(
            in: tree,
            ranges: ranges,
            rules: VisualPrologScanner.configured(language, deadline: deadline),
            deadline: deadline,
            permit: permit
        ) { row, budget in
            try plan.prepare(row, tree: tree, result: &result, budget: &budget)
        }
        return result
    }

    /// 业务作用：结合原生词元推进块和分隔符，并使用当前固定原文为每个回车取得同源前缀。
    /// 参数说明:
    /// - row: 当前完整物理行的原字节、样式和目标。
    /// - tree: 头部、闭合位置及全部前缀共同所属的固定原文。
    /// - result: 尚未提交的全部换行结果。
    /// - budget: 行读取、状态和动作共用的额度。
    /// 返回：准备当前行的真实动作和后继源状态，错误检查发生在发布之前。
    private mutating func prepare(
        _ row: NativeIndentationRow<VisualPrologScanner>,
        tree: PieceTree,
        result: inout [ByteRange: NewlineIndentationAction],
        budget: inout ANSILexingBudget
    ) throws {
        let first = row.bytes.startIndex
        let count = row.bytes.prefix { $0 == 9 || $0 == 32 }.count
        let prefix = ByteRange(row.start, row.start + count)
        let items = try items(in: row, startingAt: first + count, budget: &budget)
        var index = 0
        var boundary: Boundary?
        var allowedOpenings: Set<Int> = []
        var closers: [Int: ByteRange] = [:]
        while index < items.count {
            try budget.consume()
            let position = index
            let item = items[index]
            index += 1
            let prior = boundary
            boundary = nil
            if let word = item.word {
                if word == "end", index < items.count,
                    let kind = items[index].word.flatMap(Block.init(rawValue:))
                {
                    index += 1
                    let name =
                        kind.named && index < items.count && items[index].isName ? items[index].range : nil
                    if name != nil {
                        index += 1
                    }
                    if let closing = try close(kind, name: name, tree: tree, budget: &budget) {
                        if kind.named {
                            clauseOrigin = nil
                        }
                        boundary = Boundary(prefix: closing, more: false)
                        closers[item.range.lower] = closing
                    }
                }
                else if let kind = Block(rawValue: word) {
                    if kind.named {
                        if position == 0, delimiters.isEmpty, index < items.count, items[index].isName {
                            try open(kind, on: prefix, name: items[index].range, waiting: false)
                            clauseOrigin = nil
                            index += 1
                            if items.count == index {
                                boundary = Boundary(prefix: prefix, more: true)
                            }
                        }
                        else if position == 0, kind == .declaration, delimiters.isEmpty, index < items.count,
                            let section = items[index].word, Self.classSections.contains(section),
                            items.count == index + 1
                                || section == "facts" && validNamedSection(items, after: index)
                        {
                            boundary = Boundary(prefix: prefix, more: true)
                            clauseOrigin = nil
                            index = items.count
                        }
                    }
                    else {
                        try open(kind, on: prefix, name: nil, waiting: kind != .exception)
                        if kind == .exception {
                            boundary = Boundary(prefix: prefix, more: true)
                        }
                    }
                }
                else if position == 0, delimiters.isEmpty, Self.sections.contains(word),
                    items.count == 1 || word == "facts" && validNamedSection(items, after: position)
                {
                    boundary = Boundary(prefix: prefix, more: true)
                    clauseOrigin = nil
                    index = items.count
                }
                else if let start = prepareBranch(word, firstOnRow: position == 0) {
                    boundary = start.boundary
                    if start.alignBefore {
                        closers[item.range.lower] = start.boundary.prefix
                    }
                }
            }
            else if let byte = item.operation {
                if byte == 40 || byte == 91 || byte == 123 {
                    try delimiters.open(byte, at: prefix, languageName: "Visual Prolog")
                    if !row.targets.isEmpty {
                        allowedOpenings.insert(first + item.range.lower - row.start)
                    }
                    boundary = Boundary(prefix: prefix, more: true)
                }
                else if byte == 41 || byte == 93 || byte == 125 {
                    if let origin = delimiters.close(byte) {
                        // 退出真实表达式后不能使用其中尚未闭合的控制块解释后继源文本。
                        while let frame = frames.last, frame.depth > delimiters.depth {
                            try budget.consume()
                            frames.removeLast()
                        }
                        if origin != prefix {
                            closers[item.range.lower] = origin
                        }
                        boundary = Boundary(prefix: origin, more: false)
                    }
                }
                else if byte == 58, delimiters.isEmpty, index < items.count,
                    items[index].operation == 45, item.range.upper == items[index].range.lower
                {
                    clauseOrigin = prefix
                    boundary = Boundary(prefix: prefix, more: true)
                    index += 1
                }
                else if byte == 46, delimiters.isEmpty, let origin = clauseOrigin,
                    !Self.adjacentDot(items, to: position)
                {
                    clauseOrigin = nil
                    boundary = Boundary(prefix: origin, more: false)
                }
                else if byte == 44, prior?.more == false {
                    boundary = prior
                }
            }
        }

        guard !row.targets.isEmpty else {
            return
        }
        let pairs = try row.expandablePairs(operation: .operation, budget: &budget) {
            allowedOpenings.contains($0)
        }
        for target in row.targets {
            try budget.consume()
            let offset = first + target.lower - row.start
            if pairs.contains(target) {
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
            else if let boundary, let last = items.last, target.lower >= last.range.upper,
                target.upper <= row.sourceOffset(row.bytes.endIndex), !Self.protected(offset, in: row)
            {
                result[target] = try alignment.action(
                    from: prefix,
                    anchoredAt: boundary.prefix,
                    extraLevel: boundary.more,
                    in: tree
                )
            }
            else {
                result[target] = .inherit
            }
        }
    }

    /// 业务作用：保留真实代码词与标点的原范围，并让占位或字面内部的标点留在各自上下文。
    /// 参数说明:
    /// - row: 当前原文的物理行及原生样式。
    /// - initial: 跳过原水平前导空白后的第一个索引。
    /// - budget: 本次回车的共同工作额度。
    /// 返回：有界且有序的实际代码证据，含可作为声明名称的原始范围。
    private mutating func items(
        in row: NativeIndentationRow<VisualPrologScanner>,
        startingAt initial: Int,
        budget: inout ANSILexingBudget
    ) throws -> [Item] {
        let end = row.bytes.endIndex
        var cursor = initial
        var result: [Item] = []
        while cursor < end {
            try budget.consume()
            let start = cursor
            let byte = row.bytes[cursor]
            let style = row.styles[cursor]
            cursor += 1
            if style == .placeholder, cursor < end, row.styles[cursor] == .placeholder {
                let next = row.bytes[cursor]
                if byte == 123, next == 124 {
                    guard placeholderDepth < 4096 else {
                        throw NateError.message("Visual Prolog 语言缩进超过 4096 层占位。")
                    }
                    placeholderDepth += 1
                    cursor += 1
                }
                else if byte == 124, next == 125, placeholderDepth > 0 {
                    placeholderDepth -= 1
                    cursor += 1
                }
            }
            if placeholderDepth > 0 || style.kind == .comment || byte == 9 || byte == 32 {
                continue
            }
            let wordStyle = style == .major || style == .minor || style == .identifier
            if wordStyle || style.kind == .string || style.kind == .number || style == .directive {
                while cursor < end, row.styles[cursor] == style,
                    !wordStyle || row.bytes[cursor] != 9 && row.bytes[cursor] != 32
                {
                    try budget.consume()
                    cursor += 1
                }
            }
            let word =
                wordStyle && cursor - start <= 12
                ? String(decoding: row.bytes[start..<cursor], as: UTF8.self) : nil
            let name =
                style == .identifier && firstLetter(in: row.bytes[start..<cursor])
            guard result.count < 65_536 else {
                throw NateError.message("Visual Prolog 语言缩进的单行代码证据超过 65536 段。")
            }
            result.append(
                Item(
                    range: ByteRange(row.sourceOffset(start), row.sourceOffset(cursor)),
                    word: word,
                    operation: style == .operation ? byte : nil,
                    isName: name
                )
            )
        }
        return result
    }

    /// 业务作用：声明名称由固定 Unicode 小写字母启始，未知预处理名称不取得声明资格。
    /// 参数说明:
    /// - bytes: 已由原生词法确认的一个完整标识符。
    /// 返回：首标量为 Visual Prolog 小写字母时为真。
    private func firstLetter(in bytes: ArraySlice<UInt8>) -> Bool {
        let text = String(decoding: bytes.prefix(4), as: UTF8.self)
        guard let value = text.unicodeScalars.first?.value else {
            return false
        }
        return VisualPrologCharacterClass.classify(value) == .lowercase
    }

    /// 业务作用：声明与控制块在当前已确认的表达式层级内拥有各自原始开端。
    /// 参数说明:
    /// - block: 由真实 Visual Prolog 关键字确认的块类别。
    /// - prefix: 开端物理行的完整原始前导空白。
    /// - name: 声明可能用于配对的原始名称范围。
    /// - waiting: 当前头部是否仍等待 then 或 do。
    /// 返回：保存本层开端，超过最大同时深度时抛错。
    private mutating func open(_ block: Block, on prefix: ByteRange, name: ByteRange?, waiting: Bool) throws {
        guard frames.count < 4096 else {
            throw NateError.message("Visual Prolog 语言缩进超过 4096 层代码块。")
        }
        frames.append(
            Frame(block: block, prefix: prefix, depth: delimiters.depth, name: name, awaitsBody: waiting)
        )
    }

    /// 业务作用：闭合词只解除真实同层块，显式给出的名称必须与原声明完全相同。
    /// 参数说明:
    /// - block: 当前位置真实闭合的类别。
    /// - name: 关闭声明时可能写出的实际原名称。
    /// - tree: 所有范围所属的同一固定原文。
    /// - budget: 本次词法和名称复验共享的额度。
    /// 返回：成功闭合的真实开端前缀；缺失或不一致时保留状态。
    private mutating func close(
        _ block: Block,
        name: ByteRange?,
        tree: PieceTree,
        budget: inout ANSILexingBudget
    ) throws -> ByteRange? {
        // 不匹配的闭合标记不能借用其他代码块的原始前缀。
        guard let frame = frames.last, frame.block == block, frame.depth == delimiters.depth,
            !frame.awaitsBody
        else {
            return nil
        }
        if let name {
            guard let original = frame.name, original.count == name.count else {
                return nil
            }
            for step in 0..<name.count {
                try budget.consume()
                if tree.byte(at: original.lower + step) != tree.byte(at: name.lower + step) {
                    return nil
                }
            }
        }
        frames.removeLast()
        return frame.prefix
    }

    /// 业务作用：按条件、循环和异常处理的真实上下文分派开始或续接正文的关键字。
    /// 参数说明:
    /// - word: 当前实际代码关键字。
    /// - firstOnRow: 该关键字是否为自己的物理行首个代码词。
    /// 返回：存在正确同层开端时交回对齐和正文标记，否则不采用语言动作。
    private mutating func prepareBranch(_ word: String, firstOnRow: Bool)
        -> (boundary: Boundary, alignBefore: Bool)?
    {
        guard let position = frames.indices.last, frames[position].depth == delimiters.depth else {
            return nil
        }
        let frame = frames[position]
        let follows =
            word == "then" && frame.block == .conditional
            || word == "do" && (frame.block == .iteration || frame.block == .exception)
        if follows, frame.awaitsBody {
            frames[position].awaitsBody = false
            return (Boundary(prefix: frame.prefix, more: true), false)
        }
        let isBranch =
            (word == "else" || word == "elseif") && frame.block == .conditional
            || (word == "catch" || word == "finally") && frame.block == .exception
        guard isBranch, !frame.awaitsBody else {
            return nil
        }
        let waits = word == "elseif" || word == "catch"
        frames[position].awaitsBody = waits
        return (Boundary(prefix: frame.prefix, more: !waits), firstOnRow)
    }

    /// 业务作用：只让明确结束于可选名称的事实组标题授权增加缩进。
    /// 参数说明:
    /// - items: 此物理行已确认的有序代码词。
    /// - section: facts 关键字的实际索引。
    /// 返回：后续恰为一个完整名称时为真。
    private func validNamedSection(_ items: [Item], after section: Int) -> Bool {
        items.count == section + 2 && items[section + 1].isName
    }

    /// 业务作用：避免省略号或相邻点号被错误解释为独立规则终止。
    /// 参数说明:
    /// - items: 当前行已确认的有序代码词和真实标点。
    /// - position: 待核对的实际点号索引。
    /// 返回：存在紧邻点号时为真。
    private static func adjacentDot(_ items: [Item], to position: Int) -> Bool {
        let range = items[position].range
        return position > 0 && items[position - 1].operation == 46
            && items[position - 1].range.upper == range.lower
            || position + 1 < items.count && items[position + 1].operation == 46
                && items[position + 1].range.lower == range.upper
    }

    /// 业务作用：当输入仍位于原生注释、字面或嵌入片段时保持原行缩进。
    /// 参数说明:
    /// - offset: 插入点在物理字节切片内的位置。
    /// - row: 已有完整原生样式及后继状态的行。
    /// 返回：当前插入位置仍在受保护上下文内时为真。
    private static func protected(_ offset: Int, in row: NativeIndentationRow<VisualPrologScanner>) -> Bool {
        if offset < row.bytes.endIndex {
            let kind = row.styles[offset].kind
            return kind == .comment || kind == .string
        }
        return row.ending?.style.kind == .string
    }
}
