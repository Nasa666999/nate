import Foundation
import NateCore

struct MMIXALLexicalCache: Equatable, Sendable {
    var document: UUID?
    var revision: UInt64?
    var source: UUID?
    var rules: Data?
    var next = 0
    var startsInOperands = false
    var row: ByteRange?
    var runs: [NativeByteStyleRun<MMIXALStyle>] = []
}

enum MMIXALLexing {
    /// 业务作用：根据完整物理行解析列和末尾词元，仅为请求的原字节范围发布原生类别。
    /// 参数说明:
    /// - text: 当前实际可显示的连续片段。
    /// - base: 片段的原文 UTF-8 起点。
    /// - snapshot: 用于确认片段、行尾和全部原字节的固定正文。
    /// - rules: 与当前语言一起发布的三组词表及样式。
    /// - deadline: 原文读取、分类和投影的共同截止。
    /// - state: 本次分析独立持有的完整检查点。
    /// 返回：完整原生样式。缺少资源、来源不一致或额度失效时仅给出诊断。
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
            var cache = state.mmixal
            var unrelated = state
            unrelated.mmixal = MMIXALLexicalCache()
            // 行首的归属受前行字面影响，词表和原文任何一项改变都需重新建立完整资格。
            guard let rules, unrelated == SyntaxState(), base >= 0, base <= Int.max - count,
                count <= 1_048_576, cache.next == base, cache.rules == nil || cache.rules == rules.identity
            else {
                throw NateError.message("MMIXAL 高亮缺少完整规则或连续原文。")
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
                    throw NateError.message("MMIXAL 高亮范围与原正文身份、修订或字节不一致。")
                }
                cache.document = snapshot.id
                cache.revision = snapshot.revision
                cache.source = tree.sourceIdentity
            }
            else {
                guard cache.rules == nil else {
                    throw NateError.message("MMIXAL 高亮续接需要完整固定正文。")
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
                    identifier: "mmixal",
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
            // 样式和行首资格同时提交，预算不足时不能向下一次窗口解释提供半个物理行。
            try budget.check()
            cache.next = requested.upper
            state.mmixal = cache
            return result
        }
        catch {
            state.diagnostic = error.localizedDescription
            return []
        }
    }

    /// 业务作用：完整读取同一正文的物理行，保留词元拼写和跨行首字符判定。
    /// 参数说明:
    /// - start: 该物理行在源正文中的实际起点。
    /// - tree: 同源的固定正文。
    /// - rules: 当前完整的词表与样式。
    /// - cache: 仍由本次动作私有的物理行和过渡状态。
    /// - budget: 行读取、分类与投影的共同额度。
    /// 返回：准备完整行及下一个行首的有效依据；来源不符或超量时抛错。
    private static func prepareRow(
        at start: Int,
        tree: PieceTree,
        rules: NativeOrderedWordRules,
        cache: inout MMIXALLexicalCache,
        budget: inout ANSILexingBudget
    ) throws {
        try budget.check()
        let range = tree.lineRange(tree.lineNumber(at: start))
        guard range.lower == start, range.upper > start, range.count <= 1_048_576 else {
            throw NateError.message("MMIXAL 高亮需要完整物理行首，且单行最多 1 MiB。")
        }
        let bytes = tree.bytes(in: range)
        let row = try MMIXALScanner.scan(
            bytes,
            atEnd: range.upper == tree.byteCount,
            startsInOperands: cache.startsInOperands,
            rules: rules,
            budget: &budget
        )
        cache.runs = try NativeByteStyleProjection.runs(
            row.styles,
            bytes: bytes,
            base: start,
            budget: &budget
        )
        cache.row = range
        cache.startsInOperands = row.nextStartsInOperands
    }
}
