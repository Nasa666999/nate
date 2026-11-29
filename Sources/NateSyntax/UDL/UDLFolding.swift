import Foundation
import NateCore

enum UDLFolding {
    private struct Line {
        var level: Int
        var next: Int
        var empty: Bool
        var header: Bool? = nil

        /// 业务作用：统一读取当前行的折叠标题资格，保留注释成组时写回的独立标记。
        /// 参数说明: 无。
        /// 返回：注释写回的标题值，或普通行由前后层级确定的标题值。
        var isHeader: Bool {
            header ?? (level < next)
        }
    }

    /// 业务作用：按同一份 UDL 词法证据推进折叠槽位，保留同一物理行可能连续发生的结算和注释分组。
    /// 参数说明:
    /// - snapshot: 本次固定文档及修订。
    /// - definition: 当前完整 UDL 规则代次。
    /// - deadline: 词法传播和范围转换共用的截止。
    /// 返回：至多 65536 个完整非空多行范围；取消、词法失败或容量不足时不提供部分隐藏结构。
    static func regions(
        snapshot: DocumentSnapshot,
        definition: UDLDefinition,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        let physicalCount = snapshot.text.lineCount
        guard snapshot.text.byteCount <= 67_108_864, physicalCount <= 1_048_576 else {
            throw NateError.message("UDL 折叠超过 64 MiB 或一百万物理行。")
        }
        var state = UDLState()
        state.foldBoundary = .ordinary
        if definition.allowFoldOfComments {
            state.foldCommentCoverage = UDLFoldCommentCoverage()
        }
        var rows: [Line] = []
        var level = 0
        var commentBlock = false
        var previousComment = false
        var movement: UDLFoldMovement?
        var carried: Line?
        var escapedCoverage: UDLFoldCommentCoverage?
        var skippedEscapeBoundary = false
        // 额外保留一个正文之外的槽位，避免后续原生注释回写覆盖最后一个真实槽位。
        let slotLimit = physicalCount + 1
        for line in 0..<physicalCount {
            try check(deadline)
            let range = snapshot.text.lineRange(line)
            guard range.count <= 1_048_576 else {
                throw NateError.message("UDL 折叠单行超过 1 MiB。")
            }
            let text = snapshot.text.text(in: range)
            // 多行字面可以延续行注释中的词法颜色，只有最外层真实注释决定后续物理行能否折叠成组。
            let commentOwner = state.contexts.first { $0.style == "COMMENTS" || $0.style == "LINE COMMENTS" }
            let continuedLine = commentOwner?.style == "LINE COMMENTS"
            // 未闭合块注释跨越末尾换行时，真正存在的空白末行仍属于相同注释，不能提前收束注释组。
            let emptyBlockTail = range.count == 0 && commentOwner?.style == "COMMENTS"
            let emptyLineContinuation = range.count == 0 && continuedLine
            // 未闭合分隔符继续读到原生末端哨兵，该槽位不具备紧凑空白资格。
            let emptyDelimiterTail =
                range.count == 0 && state.contexts.last?.style.hasPrefix("DELIMITERS") == true
            let tokens = UDLLexer.highlight(
                text,
                base: range.lower,
                definition: definition,
                state: &state,
                source: snapshot,
                deadline: deadline
            )
            if let diagnostic = state.diagnostic {
                // 缺少后续词法证据时不能把余下原文当成普通代码隐藏，保留全部行可见。
                throw NateError.message(diagnostic)
            }
            var minimum = carried?.level ?? level
            var next = carried?.next ?? level
            for token in tokens {
                if let action = token.foldMarker?.action {
                    switch action {
                    case .open:
                        minimum = min(minimum, next)
                        next += 1
                    case .middle:
                        next -= 1
                        minimum = min(minimum, next)
                        next += 1
                    case .close:
                        // 编辑中的孤立结束标记仍改变原生相对层级，后续开端要在该层恢复。
                        next -= 1
                    case .continuation:
                        break
                    }
                    guard (-65_536...65_536).contains(next) else {
                        throw NateError.message("UDL 折叠层级超过 65536。")
                    }
                }
            }
            let ending = text.utf8.last
            let hasEnding = ending == 10 || ending == 13
            let coverage = state.foldCommentCoverage
            if let advance = state.foldMovement {
                movement = UDLFoldMovement(
                    end: advance.end,
                    lineEndings: advance.lineEndings + (movement?.lineEndings ?? 0),
                    repeatsLandingBoundary: advance.repeatsLandingBoundary
                )
            }
            if let movement, hasEnding, movement.end >= range.upper {
                // 短语读头已经越过本行真实结束符；保留结构动作，等待能够结算的实际边界。
                carried = Line(level: minimum, next: next, empty: state.foldWhite && (carried?.empty ?? true))
                if !movement.repeatsLandingBoundary {
                    // 被转义的实际行尾也可能处于外层注释内，结算时仍需保留原注释与代码归属。
                    skippedEscapeBoundary = true
                    if let coverage {
                        escapedCoverage = UDLFoldCommentCoverage(
                            hasComment: coverage.hasComment || escapedCoverage?.hasComment == true,
                            hasCode: coverage.hasCode || escapedCoverage?.hasCode == true
                        )
                    }
                }
                continue
            }
            let repeatsInComment = state.foldBoundary == .repeatInBlockComment
            let repeatBoundary =
                repeatsInComment || state.foldBoundary == .repeatOutsideComment
                || hasEnding && movement?.repeatsLandingBoundary == true && movement?.end == range.upper - 1
            let priorEmpty = carried?.empty ?? true
            carried = nil
            // 续行必须经真实行尾继续传播才可加入分组；无结束符的末行保留注释颜色，缺少独立折叠资格。
            let commentEligible =
                !continuedLine
                || (hasEnding && state.contexts.last?.style == "LINE COMMENTS")
            let comment =
                (coverage?.hasComment == true || escapedCoverage?.hasComment == true || emptyBlockTail)
                && coverage?.hasCode == false && escapedCoverage?.hasCode != true
                && (priorEmpty || escapedCoverage != nil) && level == next && commentEligible
            escapedCoverage = nil
            if definition.allowFoldOfComments {
                if commentBlock, !comment, previousComment {
                    next -= 1
                    if let previous = rows.indices.last {
                        // 注释组收尾按本次最小层级写回前一行，不保留旧槽位的层级、空白或标题身份。
                        rows[previous] = Line(level: minimum, next: next, empty: false, header: false)
                    }
                    minimum -= 1
                    commentBlock = false
                }
                if !commentBlock, comment, previousComment, let previous = rows.indices.last {
                    next += 1
                    // 原生注释组把本行最小层级和显式标题写回前一行，紧凑折叠以独立标题为边界。
                    rows[previous] = Line(level: minimum, next: next, empty: false, header: true)
                    minimum = next
                    commentBlock = true
                }
            }
            if let movement, movement.lineEndings > 0, rows.count < slotLimit {
                // 原生计入的短语行尾覆盖当前槽位，再留一个初始层级槽位给随后实际边界。
                let count = min(movement.lineEndings, slotLimit - rows.count)
                rows.append(
                    contentsOf: repeatElement(Line(level: next, next: next, empty: false), count: count)
                )
                if rows.count < slotLimit {
                    rows.append(Line(level: 0, next: 0, empty: false))
                }
            }
            else if rows.count < slotLimit {
                rows.append(
                    Line(
                        level: minimum,
                        next: next,
                        // 行注释最后的显式续行保留实际注释端点，不把缺少正文的后继附进紧凑折叠。
                        empty: priorEmpty && state.foldWhite && !emptyLineContinuation && !emptyDelimiterTail
                    )
                )
            }
            movement = nil
            if repeatBoundary {
                if repeatsInComment, comment, !commentBlock, let previous = rows.indices.last {
                    // 两次行尾都仍在块注释内时，先前槽位取得标题，后一次结算保持同一注释层级。
                    guard next < 65_536 else {
                        throw NateError.message("UDL 折叠层级超过 65536。")
                    }
                    rows[previous] = Line(level: next, next: next + 1, empty: false, header: true)
                    next += 1
                    commentBlock = true
                }
                else if !repeatsInComment, commentBlock, comment {
                    // 已经离开注释时先收束刚形成的注释组，再推进空白槽位。
                    next -= 1
                    rows[rows.count - 1].next = next
                    commentBlock = false
                }
                if rows.count < slotLimit {
                    rows.append(
                        Line(
                            level: next,
                            next: next,
                            empty: hasEnding
                        )
                    )
                }
            }
            previousComment = comment && (!repeatBoundary || repeatsInComment)
            level = next
        }
        if rows.count < physicalCount {
            // 原生读头在真实 EOF 之后还会结算一次。只有前面跳过槽位时，这个结果才落在实际正文行内。
            if skippedEscapeBoundary, previousComment, !commentBlock,
                state.contexts.first?.style == "COMMENTS", let previous = rows.indices.last
            {
                // 转义跳过末行且仍在块注释时，原生 EOF 结算可形成连续注释，让前一实际槽位取得标题。
                guard level < 65_536 else {
                    throw NateError.message("UDL 折叠层级超过 65536。")
                }
                rows[previous] = Line(level: level, next: level + 1, empty: false, header: true)
                level += 1
            }
            // 此处没有可验证的物理空白，紧凑折叠在该槽位仍须比较实际层级。
            let emptyDefaultTail =
                skippedEscapeBoundary && state.contexts.isEmpty
                && snapshot.text.lineRange(physicalCount - 1).count == 0
            let trailingBoundaries = min(emptyDefaultTail ? 2 : 1, physicalCount - rows.count)
            rows.append(
                contentsOf: repeatElement(
                    Line(level: level, next: level, empty: false),
                    count: trailingBoundaries
                )
            )
            let missing = physicalCount - rows.count
            rows.append(contentsOf: repeatElement(Line(level: 0, next: 0, empty: false), count: missing))
        }
        if rows.count > physicalCount {
            // 重复结算可推进原生折叠槽位，实际正文以外的槽位没有可隐藏的物理行。
            rows.removeSubrange(physicalCount...)
        }
        return try convert(rows, snapshot: snapshot, compact: definition.foldCompact, deadline: deadline)
    }

    /// 业务作用：用单次逆向栈找到每个标题的真实结束行，密集嵌套不逐标题重新扫描剩余文件。
    /// 参数说明:
    /// - rows: 完整词法传播后的实际行层级。
    /// - snapshot: 同一固定正文。
    /// - compact: 是否让明确空行随前一折叠范围收起。
    /// - deadline: 整份分析的共同截止。
    /// 返回：来源边界内的完整多行范围，超量或取消时整体失败。
    private static func convert(
        _ rows: [Line],
        snapshot: DocumentSnapshot,
        compact: Bool,
        deadline: ContinuousClock.Instant
    ) throws -> [FoldRegion] {
        var stack: [Int] = []
        var boundaries = Array(repeating: rows.count, count: rows.count)
        for line in rows.indices.reversed() {
            if line & 255 == 0 {
                try check(deadline)
            }
            while let next = stack.last, rows[next].level > rows[line].level || compact && rows[next].empty {
                stack.removeLast()
            }
            boundaries[line] = stack.last ?? rows.count
            stack.append(line)
        }
        var output: [FoldRegion] = []
        for line in rows.indices where rows[line].isHeader {
            try check(deadline)
            let end = boundaries[line] - 1
            guard end > line else {
                continue
            }
            guard output.count < 65_536 else {
                throw NateError.message("UDL 折叠范围超过 65536 个。")
            }
            output.append(
                FoldRegion(
                    range: ByteRange(snapshot.text.lineStart(line), snapshot.text.lineRange(end).upper),
                    startLine: line,
                    endLine: end,
                    level: 0
                )
            )
        }
        try check(deadline)
        return output
    }

    /// 业务作用：词法、注释分组和范围转换沿同一截止响应取消，不让完成配对后的整理重新获得执行时间。
    /// 参数说明:
    /// - deadline: 本次完整折叠的共同截止。
    /// 返回：任务仍有效时继续，取消或超时明确失败。
    private static func check(_ deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else {
            throw NateError.message("UDL 折叠已取消或超过共同截止。")
        }
    }
}
