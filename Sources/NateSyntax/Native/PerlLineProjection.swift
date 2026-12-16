import NateCore

struct PerlLineProjection: Sendable, Equatable {
    struct Run: Sendable, Equatable {
        let range: ByteRange
        let kind: SyntaxKind
        let style: String
    }

    var source: PerlSourceContinuation
    let keywords: Set<String>
    let grammar: Set<String>?
    let lineComment: String
    let blockStart: String
    let blockEnd: String
    var remaining: ArraySlice<Run>

    /// 业务作用：从已分类的物理行逐段取出样式，包限定符和引号即使位于切分点也只参与一次语法判定。
    /// 参数说明:
    /// - end: 调用者已提供且核对过的原文排他终点。
    /// 返回：裁切到本片段内的样式。横跨终点的词元仍保留给下一片段。
    mutating func take(through end: Int) -> [SyntaxToken] {
        var output: [SyntaxToken] = []
        while let run = remaining.first, run.range.lower < end {
            let start = max(source.next, run.range.lower)
            let stop = min(end, run.range.upper)
            if start < stop {
                output.append(
                    SyntaxToken(
                        range: ByteRange(start, stop),
                        kind: run.kind,
                        lexicalStyle: run.style
                    )
                )
            }
            if run.range.upper > end {
                break
            }
            remaining.removeFirst()
        }
        source.next = end
        return output
    }
}

extension SyntaxScanner {
    /// 业务作用：当 Perl 片段在物理行中间截断时，从同一快照一次性确认行尾语境，避免切开限定名称。
    /// 参数说明:
    /// - text: 当前完整行或连续片段的实际内容。
    /// - base: 片段的绝对 UTF-8 起点。
    /// - state: 调用前的词法状态，成功时接收行尾状态和未交付的样式。
    /// 返回：受限于本次输入的样式；整行或无可用快照时交回逐行扫描，续片段失配时拒绝发布。
    func perlFragment(_ text: String, base: Int, state: inout SyntaxState) -> [SyntaxToken]? {
        guard state.diagnostic == nil else {
            return []
        }
        let count = text.utf8.count
        var projection: PerlLineProjection
        var updated: SyntaxState
        if let pending = state.perlLineProjection {
            // 行尾状态已包含本行余下代码的影响，来源、规则或位置变化时必须从可信行首重读。
            guard count <= pending.source.end - pending.source.next,
                pending.source.matches(text, base: base, snapshot: snapshot),
                pending.keywords == keywords, pending.grammar == perlGrammarKeywords,
                pending.lineComment == language.lineComment, pending.blockStart == language.blockStart,
                pending.blockEnd == language.blockEnd
            else {
                state.diagnostic = "Perl 行内续片段与已确认的正文范围或词法规则不一致。"
                return []
            }
            projection = pending
            updated = state
        }
        else {
            // 完整物理行直接扫描。CRLF 两字节之间的切分仍在同一行内。
            guard let snapshot, base >= 0, count > 0, count < snapshot.text.byteCount - base,
                text.utf8.last != 10, text.utf8.last != 13 || snapshot.text.byte(at: base + count) == 10
            else {
                return nil
            }
            let row = snapshot.text.lineRange(snapshot.text.lineNumber(at: base))
            guard base + count < row.upper else {
                return nil
            }
            // 比对仅复制实际片段，先限制本次输入，避免为超长前缀分配整行容量。
            let lineLimit = 1_048_576
            guard count <= lineLimit, !Task.isCancelled, ContinuousClock.now < deadline else {
                state.diagnostic = "Perl 行内高亮超过单行容量或共同截止。"
                return []
            }
            // 首段原字节失配时退回独立扫描，无关快照中的行长和后续名称都不能影响实际输入。
            guard snapshot.text.bytes(in: ByteRange(base, base + count)).elementsEqual(text.utf8) else {
                return nil
            }
            // 只有同源片段才能预读行尾，仍须在复制余下原文之前核对完整物理行的容量。
            guard row.count <= lineLimit else {
                state.diagnostic = "Perl 行内高亮超过单行容量。"
                return []
            }
            updated = state
            let tokens = SyntaxEngine.scan(
                snapshot.text.text(in: ByteRange(base, row.upper)),
                base: base,
                language: language,
                keywords: keywords,
                perlGrammarKeywords: perlGrammarKeywords,
                snapshot: snapshot,
                state: &updated,
                deadline: deadline
            )
            // 无法完整保存整行结果时不得单独交付前缀，否则后继片段会从错误的行尾状态开始。
            guard updated.diagnostic == nil, tokens.count <= 262_144 else {
                state.diagnostic = updated.diagnostic ?? "Perl 行内高亮超过词法片段容量。"
                return []
            }
            projection = PerlLineProjection(
                source: PerlSourceContinuation(
                    snapshot: snapshot,
                    next: base,
                    end: row.upper
                ),
                keywords: keywords,
                grammar: perlGrammarKeywords,
                lineComment: language.lineComment,
                blockStart: language.blockStart,
                blockEnd: language.blockEnd,
                remaining: tokens.map { token in
                    PerlLineProjection.Run(
                        range: token.range,
                        kind: token.kind,
                        style: token.lexicalStyle
                    )
                }[...]
            )
        }
        let end = base + count
        let output = projection.take(through: end)
        // 截止后既不发布部分样式，也不推进调用者持有的检查点。
        guard !Task.isCancelled, ContinuousClock.now < deadline else {
            state.diagnostic = "Perl 行内高亮已超过共同截止。"
            return []
        }
        updated.perlLineProjection = end < projection.source.end ? projection : nil
        state = updated
        return output
    }
}
