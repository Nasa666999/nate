import Foundation
import NateCore

struct EScriptLexicalCache: Equatable, Sendable {
    var document: UUID?
    var revision: UInt64?
    var source: UUID?
    var rules: Data?
    var next = 0
    var mode = EScriptStyle.plain
    var group: ByteRange?
    var tokens: [NativeByteStyleRun<EScriptStyle>] = []
}

enum EScriptLexing {
    /// 业务作用：对同一修订的完整 eScript 实际行分类，只呈现当前请求的原字节范围。
    /// 参数说明:
    /// - text: 当前呈现的连续原文片段。
    /// - base: 片段在真实文档中的字节起点。
    /// - snapshot: 用于核对上下文和后继续行的固定文档。
    /// - rules: 实际生效的完整 eScript 词表和样式。
    /// - deadline: 本次操作的共同截止。
    /// - state: 归调用流程独立持有的连续词法状态。
    /// 返回：有限且完整的样式投影；来源不符、超量、取消或超时只设置诊断，不发布半组状态。
    static func highlight(
        _ text: String,
        base: Int,
        snapshot: DocumentSnapshot?,
        rules: EScriptRules?,
        deadline: ContinuousClock.Instant,
        state: inout SyntaxState
    ) -> [SyntaxToken] {
        guard state.diagnostic == nil else {
            return []
        }
        do {
            var budget = ANSILexingBudget(deadline: deadline, maximumSteps: 33_554_432)
            let count = text.utf8.count
            var cache = state.escript
            var unrelated = state
            unrelated.escript = EScriptLexicalCache()
            // 只有固定语言和连续来源才能承接跨行注释或字面状态，切换语言须重新分析。
            guard let rules, unrelated == SyntaxState(), count <= 1_048_576,
                base >= 0, base <= Int.max - count, cache.next == base,
                cache.rules == nil || cache.rules == rules.identity
            else {
                throw NateError.message("eScript 高亮缺少完整词法资源或连续原文。")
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
                    throw NateError.message("eScript 高亮片段与固定的实际原文或修订不一致。")
                }
                cache.document = snapshot.id
                cache.revision = snapshot.revision
                cache.source = tree.sourceIdentity
            }
            else {
                guard cache.rules == nil else {
                    throw NateError.message("eScript 词法续接需要完整固定正文。")
                }
                tree = PieceTree(text)
            }
            try budget.check()
            cache.rules = rules.identity
            var cursor = base
            var result: [SyntaxToken] = []
            while cursor < requested.upper {
                if cache.group == nil {
                    let group = try readGroup(in: tree, at: cursor, budget: &budget)
                    let output = try EScriptScanner.scan(
                        group.bytes,
                        initial: cache.mode,
                        rules: rules,
                        budget: &budget
                    )
                    cache.tokens = try NativeByteStyleProjection.runs(
                        output.styles,
                        bytes: group.bytes,
                        base: cursor,
                        budget: &budget
                    )
                    cache.group = group.range
                    cache.mode = output.ending
                }
                guard let group = cache.group, group.lower <= cursor, cursor < group.upper else {
                    throw NateError.invalidRange
                }
                let end = min(group.upper, requested.upper)
                try NativeByteStyleProjection.append(
                    ByteRange(cursor, end),
                    from: cache.tokens,
                    identifier: "escript",
                    styles: rules.styles,
                    to: &result,
                    budget: &budget
                )
                cursor = end
                if end == group.upper {
                    cache.group = nil
                    cache.tokens.removeAll()
                }
            }
            // 后继字节与投影身份均确认后才发布词法状态，取消时保留原来源、正文和历史。
            try budget.check()
            cache.next = requested.upper
            state.escript = cache
            return result
        }
        catch {
            state.diagnostic = error.localizedDescription
            return []
        }
    }

    /// 业务作用：使用真实 CR、LF 或 CRLF 界限保留反斜杠持续的原字节证据，避免半个词表候选提前发布。
    /// 参数说明:
    /// - tree: 整个操作固定的原始正文。
    /// - start: 当前续行组的真实物理行首。
    /// - budget: 续行查找与正文分类的共同额度。
    /// 返回：原字节及覆盖范围。续行组超过 1 MiB、缺少完整行首或预算失效时拒绝。
    static func readGroup(
        in tree: PieceTree,
        at start: Int,
        budget: inout ANSILexingBudget
    ) throws -> (range: ByteRange, bytes: [UInt8]) {
        var end = start
        while end < tree.byteCount {
            try budget.consume()
            let row = tree.lineRange(tree.lineNumber(at: end))
            guard row.lower == end, row.upper > end, row.upper - start <= 1_048_576 else {
                throw NateError.message("eScript 高亮需要完整物理行首，且连续行组最多 1 MiB。")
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
        let range = ByteRange(start, end)
        return (range, tree.bytes(in: range))
    }
}
