import Foundation
import NateCore

struct RebolLexicalCache: Equatable, Sendable {
    var document: UUID?
    var revision: UInt64?
    var source: UUID?
    var rules: Data?
    var next = 0
    var mode = RebolMode()
    var row: ByteRange?
    var runs: [NativeByteStyleRun<RebolStyle>] = []
}

enum RebolLexing {
    /// 业务作用：保持八组词表的原生逆序优先级，并让随包未定义的第八组沿用原生默认样式。
    /// 参数说明:
    /// - language: 本次选择的固定语言定义。
    /// - deadline: 词表整理及分析的共同截止。
    /// 返回：完整且有界的规则，缺少必需的内置定义时为空。
    static func rules(language: LanguageDefinition, deadline: ContinuousClock.Instant)
        -> NativeOrderedWordRules?
    {
        guard language.id == "rebol", var groups = language.keywordGroups,
            var styles = language.lexicalStyles, let defaultStyle = styles["32"]
        else {
            return nil
        }
        var configured = language
        if groups["type6"] == nil {
            groups["type6"] = []
        }
        if styles["28"] == nil {
            styles["28"] = defaultStyle
        }
        configured.keywordGroups = groups
        configured.lexicalStyles = styles
        return NativeOrderedWordRules(
            language: configured,
            identifier: "rebol",
            channels: ["type6", "type5", "type4", "type3", "type2", "type1", "instre2", "instre1"],
            styleIDs: 0...28,
            deadline: deadline
        )
    }

    /// 业务作用：在同一固定正文的完整物理行里取得 Rebol 原生类别，只返回当前窗口请求的原字节范围。
    /// 参数说明:
    /// - text: 当前要显示的真实连续片段。
    /// - base: 片段在源文件中的真实起点。
    /// - snapshot: 可确认前后文与原字节的完整固定正文。
    /// - rules: 当前绑定的有序词表与全部原生样式。
    /// - deadline: 文件扫描、匹配及发布的共同截止。
    /// - state: 调用流程独立持有的词法传播状态。
    /// 返回：完整有界投影。来源或预算失效时仅设置诊断，正文和历史保持。
    static func highlight(
        _ text: String,
        base: Int,
        snapshot: DocumentSnapshot?,
        rules: NativeOrderedWordRules?,
        deadline: ContinuousClock.Instant,
        state: inout SyntaxState
    ) -> [SyntaxToken] {
        guard state.diagnostic == nil else {
            return []
        }
        do {
            var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 33_554_432)
            let count = text.utf8.count
            var cache = state.rebol
            var unrelated = state
            unrelated.rebol = RebolLexicalCache()
            // 当前状态可能仍处于先前行的前言或字面，只有同一语言、资源及连续原字节可以承接。
            guard let rules, unrelated == SyntaxState(), base >= 0, base <= Int.max - count,
                count <= 1_048_576, cache.next == base, cache.rules == nil || cache.rules == rules.identity
            else {
                throw NateError.message("REBOL 高亮缺少完整规则或连续原文。")
            }
            let requested = ByteRange(base, base + count)
            let tree: PieceTree
            if let snapshot {
                tree = snapshot.text
                guard
                    cache.rules == nil
                        || (cache.document == snapshot.id && cache.revision == snapshot.revision
                            && cache.source == tree.sourceIdentity),
                    tree.isBoundary(base), tree.isBoundary(requested.upper),
                    !(tree.byte(at: base - 1) == 13 && tree.byte(at: base) == 10),
                    !(tree.byte(at: requested.upper - 1) == 13 && tree.byte(at: requested.upper) == 10),
                    tree.bytes(in: requested).elementsEqual(text.utf8)
                else {
                    throw NateError.message("REBOL 范围与原正文身份、修订或字节不一致。")
                }
                cache.document = snapshot.id
                cache.revision = snapshot.revision
                cache.source = tree.sourceIdentity
            }
            else {
                guard cache.rules == nil else {
                    throw NateError.message("REBOL 续接需要完整固定正文。")
                }
                tree = PieceTree(text)
            }
            try budget.check()
            cache.rules = rules.identity
            var cursor = base
            var result: [SyntaxToken] = []
            while cursor < requested.upper {
                if cache.row == nil {
                    try prepareRow(at: cursor, tree: tree, rules: rules, cache: &cache, budget: &budget)
                }
                guard let row = cache.row, row.lower <= cursor, cursor < row.upper else {
                    throw NateError.invalidRange
                }
                let end = min(row.upper, requested.upper)
                try NativeByteStyleProjection.append(
                    ByteRange(cursor, end),
                    from: cache.runs,
                    identifier: "rebol",
                    styles: rules.styles,
                    to: &result,
                    budget: &budget
                )
                cursor = end
                if end == row.upper {
                    cache.row = nil
                    cache.runs.removeAll()
                }
            }
            // 后续源字节、完整样式范围以及取消全部复验后才提交本轮词法状态。
            try budget.check()
            cache.next = requested.upper
            state.rebol = cache
            return result
        }
        catch {
            state.diagnostic = error.localizedDescription
            return []
        }
    }

    /// 业务作用：完整物理行先推进 REBOL 的跨行状态，显示切片不能将局部字面解释成真实文件末尾。
    /// 参数说明:
    /// - start: 本轮第一次读取该行的实际原字节位置。
    /// - tree: 当前完整不可变正文。
    /// - rules: 已确认的 REBOL 词表和样式。
    /// - cache: 尚未发布的同源行与词法状态。
    /// - budget: 行读取、分类和投影共用的额度。
    /// 返回：取得完整原生行证据。超量、缺少行首或状态失效时抛错。
    private static func prepareRow(
        at start: Int,
        tree: PieceTree,
        rules: NativeOrderedWordRules,
        cache: inout RebolLexicalCache,
        budget: inout ANSILexingBudget
    ) throws {
        try budget.check()
        let line = tree.lineNumber(at: start)
        let range = tree.lineRange(line)
        guard range.lower == start, range.upper > start, range.count <= 1_048_576 else {
            throw NateError.message("REBOL 高亮需要完整物理行首，且单行最多 1 MiB。")
        }
        let bytes = tree.bytes(in: range)
        let result = try RebolScanner.scan(
            bytes,
            atEnd: range.upper == tree.byteCount,
            rules: rules,
            mode: cache.mode,
            budget: &budget
        )
        cache.runs = try NativeByteStyleProjection.runs(
            result.styles,
            bytes: bytes,
            base: start,
            budget: &budget
        )
        cache.row = range
        cache.mode = result.mode
    }
}
