import Foundation
import NateCore

protocol NativeRowLexer {
    associatedtype Style: NativeByteStyle
    associatedtype Mode: Equatable & Sendable

    static var identifier: String { get }
    static var initial: Mode { get }
    static var readsBackslashContinuations: Bool { get }

    /// 业务作用：适配按完整物理行推进的原生词法器，显示片段不承担跨行语法判断。
    /// 参数说明:
    /// - bytes: 含实际换行符的完整物理行或连续行组原字节。
    /// - bodyEnd: 最后一物理行正文末端相对于行组起点的字节位置。
    /// - initial: 同一来源上一行确认的传播状态。
    /// - rules: 与请求绑定的完整词表及样式。
    /// - budget: 原文分类与样式发布的共同额度。
    /// 返回：完整分类和可继续传播的状态；超出预算时抛错。
    static func scan(
        _ bytes: [UInt8],
        bodyEnd: Int,
        initial: Mode,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (styles: [Style], ending: Mode)

    /// 业务作用：在向显示片段分配样式之前确认完整的物理行或词法继续范围。
    /// 参数说明:
    /// - tree: 当前窗口已确认的不可变原文。
    /// - start: 完整物理行的实际字节起点。
    /// - initial: 从同一正文取得的上一段扫描状态。
    /// - rules: 当前实际绑定的完整词表和样式。
    /// - budget: 取原文、解析和投影共享的工作额度。
    /// 返回：完整连续原字节范围及分类。终点无法证明或额度失效时抛错。
    static func preparedRow(
        in tree: PieceTree,
        at start: Int,
        initial: Mode,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (range: ByteRange, bytes: [UInt8], styles: [Style], ending: Mode)

    /// 业务作用：先取得同一完整原文中的词法和独立呈现警示，再向实际窗口申请投影。
    /// 参数说明:
    /// - tree: 当前高亮请求所固定的完整原文。
    /// - start: 完整物理行或续行组的实际起点。
    /// - initial: 同一来源上一范围完成后的词法状态。
    /// - rules: 与当前高亮绑定的完整词法规则。
    /// - budget: 词法及界面证据共享的额度。
    /// 返回：词法和需要附加显示的原始范围必须同时完整。
    static func preparedHighlight(
        in tree: PieceTree,
        at start: Int,
        initial: Mode,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> NativeHighlightedRow<Self>
}

extension NativeRowLexer {
    /// 业务作用：只要求启用独立词法呈现的语言另外提供诊断范围。
    /// 参数说明:
    /// - tree: 当前高亮使用的固定正文。
    /// - start: 同一正文中完整物理行或续行组的真实起点。
    /// - initial: 同一来源的上一范围状态。
    /// - rules: 当前有效词表与呈现规则。
    /// - budget: 源读取、词法和输出的共享额度。
    /// 返回：先确认完整词法，普通语言无需附加警示。
    static func preparedHighlight(
        in tree: PieceTree,
        at start: Int,
        initial: Mode,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> NativeHighlightedRow<Self> {
        let row = try preparedRow(in: tree, at: start, initial: initial, rules: rules, budget: &budget)
        return NativeHighlightedRow(
            range: row.range,
            bytes: row.bytes,
            styles: row.styles,
            ending: row.ending,
            indentationWarnings: []
        )
    }

    /// 业务作用：按实际词法器的续行规则取得完整正文，普通词法器沿物理行建立检查点。
    /// 参数说明: 无。
    /// 返回：需要用原字节反斜杠及紧邻换行合并输入时为真。
    static var readsBackslashContinuations: Bool {
        false
    }

    /// 业务作用：普通词法器按实际物理换行建立证据，原生反斜杠续行按同一完整原文保持传播。
    /// 参数说明:
    /// - tree: 当前窗口已确认的不可变原文。
    /// - start: 完整物理行的实际字节起点。
    /// - initial: 从同一正文取得的上一段扫描状态。
    /// - rules: 当前实际绑定的完整词表和样式。
    /// - budget: 取原文、解析和投影共享的工作额度。
    /// 返回：一个完整物理行或反斜杠行组；起点、容量或额度失效时抛错。
    static func preparedRow(
        in tree: PieceTree,
        at start: Int,
        initial: Mode,
        rules: NativeOrderedWordRules,
        budget: inout ANSILexingBudget
    ) throws -> (range: ByteRange, bytes: [UInt8], styles: [Style], ending: Mode) {
        let range: ByteRange
        let lastLine: Int
        if readsBackslashContinuations {
            range = try NativeBackslashLines.range(in: tree, at: start, budget: &budget)
            lastLine = tree.lineNumber(at: range.upper - 1)
        }
        else {
            lastLine = tree.lineNumber(at: start)
            range = tree.lineRange(lastLine)
            guard range.lower == start, range.upper > start, range.count <= 1_048_576 else {
                throw NateError.message("原生高亮需要完整物理行首，且单行最多 1 MiB。")
            }
        }
        let body = tree.lineRange(lastLine, includeEnding: false)
        let bytes = tree.bytes(in: range)
        let result = try scan(
            bytes,
            bodyEnd: body.upper - start,
            initial: initial,
            rules: rules,
            budget: &budget
        )
        return (range, bytes, result.styles, result.ending)
    }
}

enum NativeBackslashLines {
    /// 业务作用：按真实物理行及紧邻换行的反斜杠取得完整词法输入，防止提前提交词表候选。
    /// 参数说明:
    /// - tree: 此操作固定的原始正文。
    /// - start: 要读取的首个物理行实际起点。
    /// - budget: 读取、分类和发布共同使用的额度。
    /// 返回：连续原字节范围；超出 1 MiB、起点无效或额度耗尽时抛错。
    static func range(in tree: PieceTree, at start: Int, budget: inout ANSILexingBudget) throws -> ByteRange {
        var end = start
        while end < tree.byteCount {
            try budget.consume()
            let row = tree.lineRange(tree.lineNumber(at: end))
            guard row.lower == end, row.upper > end, row.upper - start <= 1_048_576 else {
                throw NateError.message("原生高亮需要完整物理行首，且连续行组最多 1 MiB。")
            }
            end = row.upper
            let final = tree.byte(at: end - 1)
            let ending = final == 10 && tree.byte(at: end - 2) == 13 ? 2 : 1
            if (final != 10 && final != 13) || tree.byte(at: end - ending - 1) != 92 {
                break
            }
        }
        guard end > start else {
            throw NateError.invalidRange
        }
        return ByteRange(start, end)
    }
}

struct NativeHighlightedRow<Lexer: NativeRowLexer> {
    let range: ByteRange
    let bytes: [UInt8]
    let styles: [Lexer.Style]
    let ending: Lexer.Mode
    let indentationWarnings: [ByteRange]
}

struct NativeRowCache<Lexer: NativeRowLexer>: Equatable, Sendable {
    var document: UUID?
    var revision: UInt64?
    var source: UUID?
    var rules: Data?
    var next = 0
    var mode = Lexer.initial
    var row: ByteRange?
    var runs: [NativeByteStyleRun<Lexer.Style>] = []
}

enum NativeRowLexing<Lexer: NativeRowLexer> {
    /// 业务作用：取得同源完整物理行的原生类别，仅发布当前窗口的已确认原字节范围。
    /// 参数说明:
    /// - text: 当前要显示的真实连续片段。
    /// - base: 片段在源文件中的真实起点。
    /// - snapshot: 可确认前后文与原字节的完整固定正文。
    /// - rules: 当前语言绑定的有序词表与全部原生样式。
    /// - deadline: 文件扫描、匹配及发布的共同截止。
    /// - cache: 当前语言独立持有的词法传播状态。
    /// 返回：完整有界投影。来源、预算或投影失败时抛错，缓存仍保留原状态。
    static func highlight(
        _ text: String,
        base: Int,
        snapshot: DocumentSnapshot?,
        rules: NativeOrderedWordRules?,
        deadline: ContinuousClock.Instant,
        cache: inout NativeRowCache<Lexer>
    ) throws -> [SyntaxToken] {
        var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 33_554_432)
        let count = text.utf8.count
        var prepared = cache
        // 跨行定义、注释和字面只能在相同规则与连续原字节之间继承。
        guard let rules, base >= 0, base <= Int.max - count,
            count <= 1_048_576, prepared.next == base,
            prepared.rules == nil || prepared.rules == rules.identity
        else {
            throw NateError.message("原生高亮缺少完整规则或连续原文。")
        }
        let requested = ByteRange(base, base + count)
        let tree: PieceTree
        if let snapshot {
            tree = snapshot.text
            guard
                prepared.rules == nil
                    || (prepared.document == snapshot.id && prepared.revision == snapshot.revision
                        && prepared.source == tree.sourceIdentity),
                tree.isBoundary(base), tree.isBoundary(requested.upper),
                !(tree.byte(at: base - 1) == 13 && tree.byte(at: base) == 10),
                !(tree.byte(at: requested.upper - 1) == 13 && tree.byte(at: requested.upper) == 10),
                tree.bytes(in: requested).elementsEqual(text.utf8)
            else {
                throw NateError.message("原生高亮范围与正文身份、修订或字节不一致。")
            }
            prepared.document = snapshot.id
            prepared.revision = snapshot.revision
            prepared.source = tree.sourceIdentity
        }
        else {
            guard prepared.rules == nil else {
                throw NateError.message("原生高亮续接需要完整固定正文。")
            }
            tree = PieceTree(text)
        }
        try budget.check()
        prepared.rules = rules.identity
        var cursor = base
        var result: [SyntaxToken] = []
        while cursor < requested.upper {
            if prepared.row == nil {
                try prepareRow(at: cursor, tree: tree, rules: rules, cache: &prepared, budget: &budget)
            }
            guard let row = prepared.row, row.lower <= cursor, cursor < row.upper else {
                throw NateError.invalidRange
            }
            let end = min(row.upper, requested.upper)
            try NativeByteStyleProjection.append(
                ByteRange(cursor, end),
                from: prepared.runs,
                identifier: Lexer.identifier,
                styles: rules.styles,
                to: &result,
                budget: &budget
            )
            cursor = end
            if end == row.upper {
                prepared.row = nil
                prepared.runs.removeAll()
            }
        }
        // 确认所有源字节、输出和取消之后才发布词法状态，失败后可从原检查点重新开始。
        try budget.check()
        prepared.next = requested.upper
        cache = prepared
        return result
    }

    /// 业务作用：先确认完整物理行或续行组的原始状态，防止视口切片成为字面或名称的虚假文件末尾。
    /// 参数说明:
    /// - start: 当前完整物理行的实际原字节起点。
    /// - tree: 已确认的完整不可变正文。
    /// - rules: 当前已确认的有序词表与样式。
    /// - cache: 尚未发布的同源物理行与词法状态。
    /// - budget: 行读取、分类和投影共用的额度。
    /// 返回：取得完整原生行证据。缺少行首、数据超量或状态失效时抛错。
    private static func prepareRow(
        at start: Int,
        tree: PieceTree,
        rules: NativeOrderedWordRules,
        cache: inout NativeRowCache<Lexer>,
        budget: inout ANSILexingBudget
    ) throws {
        try budget.check()
        let result = try Lexer.preparedHighlight(
            in: tree,
            at: start,
            initial: cache.mode,
            rules: rules,
            budget: &budget
        )
        let range = result.range
        // 词法器自选的继续范围仍必须从当前真实行开始，并取得同一完整原文。
        guard range.lower == start, range.upper > start, range.upper <= tree.byteCount,
            range.count <= 1_048_576, result.bytes.count == range.count
        else {
            throw NateError.invalidRange
        }
        cache.runs = try NativeByteStyleProjection.runs(
            result.styles,
            bytes: result.bytes,
            base: start,
            indentationWarnings: result.indentationWarnings,
            budget: &budget
        )
        cache.row = range
        cache.mode = result.ending
    }
}
