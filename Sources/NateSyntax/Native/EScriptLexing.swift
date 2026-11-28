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
    var tokens: [EScriptStyleRun] = []
}

struct EScriptStyleRun: Equatable, Sendable {
    let range: ByteRange
    let style: EScriptStyle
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
                    cache.tokens = try styleRuns(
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
                try append(
                    ByteRange(cursor, end),
                    from: cache.tokens,
                    rules: rules,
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

    /// 业务作用：将原生数字样式投影到完整 UTF-8 标量，保证渲染区间可使用原字节坐标。
    /// 参数说明:
    /// - styles: 原字节的连续数字样式。
    /// - bytes: 样式对应的完整原始字节。
    /// - base: 本组在正文中的起点。
    /// - budget: 样式准备与全局扫描的共同额度。
    /// 返回：最多 65536 个样式段；超过段数或字节不齐时整组拒绝。
    private static func styleRuns(
        _ styles: [EScriptStyle],
        bytes: [UInt8],
        base: Int,
        budget: inout ANSILexingBudget
    ) throws -> [EScriptStyleRun] {
        guard styles.count == bytes.count else {
            throw NateError.invalidRange
        }
        var result: [EScriptStyleRun] = []
        var start = 0
        while start < styles.count {
            try budget.consume()
            let style = styles[start]
            var end = start + 1
            while end < styles.count, styles[end] == style || bytes[end] & 0xC0 == 0x80 {
                try budget.consume()
                end += 1
            }
            guard result.count < 65_536 else {
                throw NateError.message("eScript 续行组样式超过 65536 段。")
            }
            result.append(EScriptStyleRun(range: ByteRange(base + start, base + end), style: style))
            start = end
        }
        return result
    }

    /// 业务作用：仅为与此窗口相交的有序样式发出真实的颜色、字体和数字类别。
    /// 参数说明:
    /// - requested: 已核对的本次原字节窗口。
    /// - runs: 同一组的完整有序候选。
    /// - rules: 产生候选时确认的原始样式配置。
    /// - result: 当前操作尚未对外发布的样式集合。
    /// - budget: 样式查找与完整扫描的共同额度。
    /// 返回：向候选结果发出完整区间；资源或容量失效时拒绝整个操作。
    private static func append(
        _ requested: ByteRange,
        from runs: [EScriptStyleRun],
        rules: EScriptRules,
        to result: inout [SyntaxToken],
        budget: inout ANSILexingBudget
    ) throws {
        var lower = 0
        var upper = runs.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if runs[middle].range.upper <= requested.lower {
                lower = middle + 1
            }
            else {
                upper = middle
            }
        }
        for run in runs.dropFirst(lower) {
            try budget.consume()
            if run.range.lower >= requested.upper {
                break
            }
            let id = String(run.style.rawValue)
            guard let style = rules.styles[id], result.count < 65_536 else {
                throw NateError.message("eScript 高亮缺少完整样式或超出 65536 个投影段。")
            }
            result.append(
                SyntaxToken(
                    range: ByteRange(
                        max(requested.lower, run.range.lower),
                        min(requested.upper, run.range.upper)
                    ),
                    kind: run.style.kind,
                    foreground: style.foreground,
                    background: style.background,
                    fontStyle: style.fontStyle,
                    lexicalStyle: "escript:" + id,
                    nativeStyle: run.style.rawValue
                )
            )
        }
    }
}
