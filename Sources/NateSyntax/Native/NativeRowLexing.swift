import Foundation
import NateCore

protocol NativeRowLexer {
    associatedtype Style: NativeByteStyle
    associatedtype Mode: Equatable & Sendable

    static var identifier: String { get }
    static var initial: Mode { get }

    /// 业务作用：适配按完整物理行推进的原生词法器，显示片段不承担跨行语法判断。
    /// 参数说明:
    /// - bytes: 包含实际换行符的物理行原字节。
    /// - bodyEnd: 此行正文的相对字节端点。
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

    /// 业务作用：先确认完整物理行的原始状态，防止视口切片成为字面或名称的虚假文件末尾。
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
        let line = tree.lineNumber(at: start)
        let range = tree.lineRange(line)
        guard range.lower == start, range.upper > start, range.count <= 1_048_576 else {
            throw NateError.message("原生高亮需要完整物理行首，且单行最多 1 MiB。")
        }
        let body = tree.lineRange(line, includeEnding: false)
        let bytes = tree.bytes(in: range)
        let result = try Lexer.scan(
            bytes,
            bodyEnd: body.count,
            initial: cache.mode,
            rules: rules,
            budget: &budget
        )
        cache.runs = try NativeByteStyleProjection.runs(
            result.styles,
            bytes: bytes,
            base: start,
            budget: &budget
        )
        cache.row = range
        cache.mode = result.ending
    }
}
