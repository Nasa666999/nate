import NateCore

struct VerilogFolding {
    private static let base = 1024
    private static let openings = words([
        "case", "covergroup", "function", "generate", "interface", "package", "primitive", "program",
        "sequence", "specify", "table", "task", "begin",
    ])
    private static let closings = words([
        "endcase", "endclass", "endfunction", "endgenerate", "endgroup", "endinterface", "endpackage",
        "endprimitive", "endprogram", "endsequence", "endspecify", "endtable", "endtask", "join",
    ])
    private static let protected = Array("protected".utf8)
    private static let endProtected = Array("endprotected".utf8)
    private static let ifPrefix = Array("if".utf8)
    private static let endif = Array("endif".utf8)
    private static let classPrefix = Array("class".utf8)
    private static let fork = Array("fork".utf8)
    private static let end = Array("end".utf8)
    private static let extern = Array("extern".utf8)
    private static let pure = Array("pure".utf8)
    private static let disable = Array("disable".utf8)
    private static let wait = Array("wait".utf8)
    private static let typedef = Array("typedef".utf8)

    private var depth = base
    private var protectedRegion = false
    private var external = false
    private var waitOrDisable = false
    private var typeDeclaration = false

    /// 业务作用：利用 Verilog 原生结构关键字、保护段、预处理和注释范围构建可隐藏的实际物理行。
    /// 参数说明:
    /// - snapshot: 当前折叠请求绑定的固定正文及修订。
    /// - language: 当前 Verilog 模式的实际词表和样式。
    /// - deadline: 整份词法、层级与范围发布共用的截止。
    /// 返回：完整可折叠区间；预算、层级或来源失效时抛错。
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
            languageName: "Verilog",
            budget: &budget
        )
    }

    /// 业务作用：沿同一固定数据建立逐物理行原生层级，邻接注释从已分类的原字节取证。
    /// 参数说明:
    /// - tree: 本次分析共享的不可变正文。
    /// - language: Verilog 定义的固定原生规则。
    /// - deadline: 语言资源准备及折叠分析共用的截止。
    /// - budget: 原文、层级和范围转换的共同工作额度。
    /// 返回：每个物理行的完整原生层级；遇到容量、取消或词法来源失败时不返回部分结果。
    static func levels(
        tree: PieceTree,
        language: LanguageDefinition,
        deadline: ContinuousClock.Instant,
        budget: inout ANSILexingBudget
    ) throws -> [Int] {
        guard tree.byteCount <= 67_108_864, tree.lineCount <= 1_048_576,
            let rules = VerilogScanner.configured(language, deadline: deadline)
        else {
            throw NateError.message("Verilog 折叠要求完整规则且正文最多 64 MiB 或 1048576 个物理行。")
        }
        var styles = [VerilogStyle]()
        styles.reserveCapacity(tree.byteCount)
        var state = VerilogScanner.initial
        while styles.count < tree.byteCount {
            let group = try VerilogScanner.preparedRow(
                in: tree,
                at: styles.count,
                initial: state,
                rules: rules,
                budget: &budget
            )
            styles.append(contentsOf: group.styles)
            state = group.ending
        }
        let bytes = tree.bytes()
        var metadata = Array(repeating: base, count: tree.lineCount)
        var folding = Self()
        var previousComment = false
        var currentComment = try isCommentLine(
            tree.lineRange(0),
            bytes: bytes,
            styles: styles,
            budget: &budget
        )
        // 真实物理结束符才发布层级；没有终止符的尾行保留原生初始层级。
        for line in 0..<(tree.lineCount - 1) {
            let current = tree.lineRange(line)
            let followingComment = try isCommentLine(
                tree.lineRange(line + 1),
                bytes: bytes,
                styles: styles,
                budget: &budget
            )
            let insertsGroup = followingComment ? 1 : 0
            let removesGroup = previousComment ? 1 : 0
            let commentDelta = currentComment ? insertsGroup - removesGroup : 0
            metadata[line] = try folding.analyze(
                current,
                bytes: bytes,
                styles: styles,
                commentDelta: commentDelta,
                budget: &budget
            )
            previousComment = currentComment
            currentComment = followingComment
        }
        try budget.check()
        return metadata
    }

    /// 业务作用：从实际已分类的斜杠确定连续原生行注释，不让字符串或保护段内的斜杠参与折叠。
    /// 参数说明:
    /// - row: 固定正文的真实物理行范围。
    /// - bytes: 同一正文的所有原字节。
    /// - styles: 同一正文每字节的原生样式。
    /// - budget: 当前分析的共同额度。
    /// 返回：行首空白之后具有真实行注释时为真。
    private static func isCommentLine(
        _ row: ByteRange,
        bytes: [UInt8],
        styles: [VerilogStyle],
        budget: inout ANSILexingBudget
    ) throws -> Bool {
        guard row.count >= 2 else {
            return false
        }
        for index in row.lower..<(row.upper - 1) {
            try budget.consume()
            if bytes[index] == 47 && bytes[index + 1] == 47 {
                return styles[index] == .lineComment || styles[index] == .documentation
            }
            if bytes[index] != 32 && bytes[index] != 9 {
                return false
            }
        }
        return false
    }

    /// 业务作用：综合注释转换、实际标点、预处理及原生关键字，结算当前行层级。
    /// 参数说明:
    /// - row: 同一固定正文的完整物理行。
    /// - bytes: 已确认的全部原始字节。
    /// - styles: 全部原字节对应的精确词法样式。
    /// - commentDelta: 已查证的前后行注释组变化。
    /// - budget: 当前逐字节分析的共同额度。
    /// 返回：可表达的起止层级和标题标志，异常深度或工作额度失效时抛错。
    private mutating func analyze(
        _ row: ByteRange,
        bytes: [UInt8],
        styles: [VerilogStyle],
        commentDelta: Int,
        budget: inout ANSILexingBudget
    ) throws -> Int {
        let entry = depth
        for index in row.lower..<row.upper {
            try budget.consume()
            let previous = index > 0 ? styles[index - 1] : .plain
            let next = index + 1 < bytes.count ? styles[index + 1] : .plain
            let style = styles[index]
            let byte = bytes[index]
            if !protectedRegion {
                if style == .blockComment {
                    if previous != .blockComment {
                        depth += 1
                    }
                    else if next != .blockComment && index != row.upper - 1 {
                        depth -= 1
                    }
                }
                if index == row.upper - 1 {
                    depth += commentDelta
                }
                if style == .lineComment && byte == 47 && index + 2 < bytes.count && bytes[index + 1] == 47 {
                    if bytes[index + 2] == 123 {
                        depth += 1
                    }
                    else if bytes[index + 2] == 125 {
                        depth -= 1
                    }
                }
            }
            if byte == 96 {
                var first = index + 1
                while first < bytes.count && (bytes[first] == 32 || bytes[first] == 9) {
                    try budget.consume()
                    first += 1
                }
                acceptDirective(bytes[first...], style: style)
            }
            if style == .operation {
                acceptOperator(byte)
            }
            if style == .keyword && previous != .keyword {
                acceptWord(bytes[index...])
            }
        }
        // 超出位域时拒绝整份折叠，不能让截断层级隐藏普通文件内容。
        guard (0...NativeFoldLevels.numberMask).contains(entry),
            (0...NativeFoldLevels.numberMask).contains(depth)
        else {
            throw NateError.message("Verilog 折叠层级超出可表达范围。")
        }
        return entry | depth << 16 | (entry < depth ? NativeFoldLevels.headerFlag : 0)
    }

    /// 业务作用：按原生反引号指令划定保护段及条件预处理的折叠生命周期。
    /// 参数说明:
    /// - name: 反引号之后已经跳过水平空白的同源字节。
    /// - style: 确认实际指令上下文用的原生词法类别。
    /// 返回：更新保护段或条件组层级。
    private mutating func acceptDirective(_ name: ArraySlice<UInt8>, style: VerilogStyle) {
        if name.starts(with: Self.protected) {
            protectedRegion = true
            depth += 1
        }
        else if name.starts(with: Self.endProtected) {
            protectedRegion = false
            depth -= 1
        }
        else if !protectedRegion && style == .preprocessor {
            if name.starts(with: Self.ifPrefix) {
                depth += 1
            }
            else if name.starts(with: Self.endif) {
                depth -= 1
            }
        }
    }

    /// 业务作用：跟踪真实括号与分号，并终止仅在声明或相关语句期间存在的限定。
    /// 参数说明:
    /// - byte: 已分类为实际运算符的一个原始字节。
    /// 返回：更新深度、外部声明以及分叉和类型声明的候选上下文。
    private mutating func acceptOperator(_ byte: UInt8) {
        switch byte {
        case 40:
            depth += 1
            waitOrDisable = false
        case 123:
            depth += 1
        case 41, 125:
            depth -= 1
        case 59:
            if external {
                depth -= 1
                external = false
            }
            waitOrDisable = false
            typeDeclaration = false
        default:
            break
        }
    }

    /// 业务作用：识别真实结构关键字和声明例外，更新实际可折叠语法层级。
    /// 参数说明:
    /// - source: 从原生关键字起始字节取得的固定原文。
    /// 返回：保留当前代码块、类型或分叉语句的真实状态。
    private mutating func acceptWord(_ source: ArraySlice<UInt8>) {
        if Self.openings.contains(where: { source.starts(with: $0) }) {
            depth += 1
        }
        else if source.starts(with: Self.classPrefix) {
            if !typeDeclaration {
                depth += 1
            }
        }
        else if source.starts(with: Self.fork) {
            if waitOrDisable {
                waitOrDisable = false
            }
            else {
                depth += 1
            }
        }
        else if Self.closings.contains(where: { source.starts(with: $0) })
            || (source.starts(with: Self.end)
                && !VerilogCharacters.continuesName(UInt32(source.dropFirst(3).first ?? 0)))
        {
            depth -= 1
        }
        else if source.starts(with: Self.extern) || source.starts(with: Self.pure) {
            external = true
        }
        else if source.starts(with: Self.disable) || source.starts(with: Self.wait) {
            waitOrDisable = true
        }
        else if source.starts(with: Self.typedef) {
            typeDeclaration = true
        }
    }

    /// 业务作用：为语法固定的一组前缀保留统一的原字节证据。
    /// 参数说明:
    /// - source: Verilog 原生析构和块语法使用的 ASCII 名称。
    /// 返回：用于同源逐字节比较的全部名称。
    private static func words(_ source: [String]) -> [[UInt8]] {
        source.map { Array($0.utf8) }
    }
}
