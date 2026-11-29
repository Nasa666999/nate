import Foundation
import NateCore

public struct UDLContext: Sendable, Equatable {
    var style: String
    var ends: [String]
    var escapes: [String]
    var lineOnly: Bool
    var continues: [String] = []
    var ruleGroup = 0
    var inComment = false

    /// 业务作用：同一样式的不同开端具有各自的起止与转义证据，不能共用另一位置的匹配索引。
    /// 参数说明: 无。
    /// 返回：当前原始样式与对应位置组成的稳定规则身份。
    var ruleKey: String {
        style + ":group:" + String(ruleGroup)
    }
}

struct UDLFoldCommentCoverage: Sendable, Equatable {
    var hasComment = false
    var hasCode = false
}

struct UDLFoldMovement: Sendable, Equatable {
    let end: Int
    let lineEndings: Int
    var repeatsLandingBoundary = true
}

enum UDLFoldBoundary: Sendable, Equatable {
    case ordinary
    case repeatOutsideComment
    case repeatInBlockComment
}

public struct UDLState: Sendable, Equatable {
    var contexts: [UDLContext] = []
    var ruleGeneration: UUID?
    var atLineStart = true
    var hasVisible = false
    var foldWhite = true
    var foldCommentCoverage: UDLFoldCommentCoverage?
    var foldBoundary: UDLFoldBoundary?
    var foldMovement: UDLFoldMovement?
    var wordContinuation: UDLWordContinuation?
    public fileprivate(set) var diagnostic: String?

    /// 业务作用：建立独立 UDL 行首状态，供跨行分隔符和注释传播。
    /// 参数说明: 无。
    /// 返回：中性词法状态。
    public init() {}
}

public enum UDLLexer {
    /// 业务作用：按 UDL 字面规则与 nesting 权限执行，不将规则改写成通用正则。
    /// 参数说明:
    /// - text: 连续文本片段。
    /// - base: 文档内字节起点。
    /// - definition: 已校验完整 UDL。
    /// - state: 安全边界处的跨行状态。
    /// - source: 同一固定完整正文，跨行短语需据此取得后续证据。
    /// - deadline: 所属分析的共同截止，省略时本行仍至多五秒。
    /// - permit: 整份分析继续准备的资格。
    /// 返回：完整样式与上下文一次发布；取消、容量或规则代次不符时保留原上下文并记录原因。
    public static func highlight(
        _ text: String,
        base: Int,
        definition: UDLDefinition,
        state: inout UDLState,
        source: DocumentSnapshot? = nil,
        deadline: ContinuousClock.Instant? = nil,
        permit: @escaping @Sendable () -> Bool = {
            true
        }
    ) -> [SyntaxToken] {
        guard state.diagnostic == nil else {
            return []
        }
        let budget = UDLScanBudget(deadline: deadline, permit: permit)
        do {
            try budget.check()
            guard text.utf8.count <= 1_048_576, base >= 0, base <= Int.max - text.utf8.count,
                state.contexts.count <= 128,
                state.ruleGeneration == nil || state.ruleGeneration == definition.generation
            else {
                throw NateError.message("UDL 行范围、嵌套容量或规则代次不一致。")
            }
            try budget.validate(definition)
            if let source {
                guard base <= source.text.byteCount, text.utf8.count <= source.text.byteCount - base,
                    !definition.requiresSourceLookahead || source.text.byteCount <= 67_108_864
                else {
                    throw NateError.message("UDL 短语缺少完整来源范围，或正文超过 64 MiB。")
                }
                try budget.consume(text.utf8.count)
                guard
                    source.text.text(in: ByteRange(base, base + text.utf8.count)).utf8.elementsEqual(
                        text.utf8
                    )
                else {
                    throw NateError.message("UDL 片段与固定正文原字节不一致。")
                }
            }
            if let pending = state.wordContinuation {
                // 后续样式只属于取得前瞻证据的不可变正文，旧修订或非连续片段不能复用其范围。
                guard let source, source.id == pending.documentID, source.revision == pending.revision,
                    source.text.sourceIdentity == pending.sourceIdentity, pending.next == base,
                    pending.end <= source.text.byteCount
                else {
                    throw NateError.message("UDL 短语后续状态与正文身份、修订或连续位置不一致。")
                }
            }
            var candidate = state
            let tokens = try scan(
                text,
                base: base,
                definition: definition,
                state: &candidate,
                source: source,
                budget: budget
            )
            try budget.check()
            candidate.ruleGeneration = definition.generation
            state = candidate
            return tokens
        }
        catch {
            // 先保留完整旧上下文再报告失败，不能截去较早开端或发布已完成的部分样式。
            state.diagnostic = error.localizedDescription
            return []
        }
    }

    /// 业务作用：在独立候选状态内执行全部字面规则，成功前不改动调用方的有效行首状态。
    /// 参数说明:
    /// - text: 当前完整物理行或明确连续片段。
    /// - base: 原文起点。
    /// - definition: 本次固定规则代次。
    /// - state: 仅本次扫描使用的候选状态。
    /// - source: 已确认原字节和身份的固定正文。
    /// - budget: 规则索引、匹配及输出共用的预算。
    /// 返回：完整样式和后继上下文。折叠扫描同时保留已确认的重复行尾，失败时继续使用旧状态。
    private static func scan(
        _ text: String,
        base: Int,
        definition: UDLDefinition,
        state: inout UDLState,
        source: DocumentSnapshot?,
        budget: UDLScanBudget
    ) throws -> [SyntaxToken] {
        let bytes = Array(text.utf8)
        state.foldWhite = true
        if state.foldCommentCoverage != nil {
            state.foldCommentCoverage = UDLFoldCommentCoverage()
        }
        if state.foldBoundary != nil {
            state.foldBoundary = .ordinary
            state.foldMovement = nil
        }
        try budget.consume(bytes.count)
        let commentRules = try UDLForwardRules(
            words: definition.lists["Comments"] ?? [],
            maximumField: 4,
            budget: budget
        )
        let delimiterRules = try UDLForwardRules(
            words: definition.lists["Delimiters"] ?? [],
            maximumField: 23,
            budget: budget
        )
        let comments = commentRules.flattened
        let delimiters = delimiterRules.flattened
        let quoted = try UDLQuotedRules(
            definition: definition,
            comments: comments,
            delimiters: delimiters,
            budget: budget
        )
        let numbers = try UDLNumberRules(definition: definition, budget: budget)
        let folders = UDLFoldRules(definition: definition)
        let forwardStarts =
            bytes.count >= 256
            ? try UDLASCIIForwardStarts(
                definition: definition,
                comments: comments,
                delimiters: delimiters,
                budget: budget
            ) : nil
        var numberEnds: [String: Set<UInt8>] = [:]
        var numberBlocked: [String: Int] = [:]
        var tokens: [SyntaxToken] = []
        var backwardStart = true
        var i = 0
        while i < bytes.count {
            try budget.consume()
            guard tokens.count <= 65_536 else {
                throw NateError.message("UDL 单行词法片段超过 65536 个。")
            }
            let start = i
            var forwardBoundary = false
            var compactForward = false
            var foldNeutralToken = false
            var ownedByComment = state.contexts.last?.inComment == true
            defer {
                UDLPhysicalLine.advance(bytes[start..<i], state: &state)
                if i > start {
                    backwardStart = forwardBoundary || bytes[i - 1] > 0 && bytes[i - 1] < 33
                    let visible =
                        (!compactForward || state.foldCommentCoverage != nil)
                        && bytes[start..<i].contains(where: { $0 == 0 || $0 >= 33 })
                    // 数字和嵌套分隔符可以有自己的呈现样式，折叠仍沿包含它们的真实注释范围确认。
                    if ownedByComment {
                        state.foldCommentCoverage?.hasComment = true
                    }
                    else if visible, !foldNeutralToken {
                        state.foldCommentCoverage?.hasCode = true
                    }
                    // 前向符号消费后观察真实后继；已跳过的起止文字不再被当作普通正文重复计入紧凑层级。
                    if compactForward {
                        if i == bytes.count || bytes[i] == 0 || bytes[i] >= 33 {
                            state.foldWhite = false
                        }
                    }
                    else if visible {
                        state.foldWhite = false
                    }
                }
            }
            if consumeContinuation(
                bytes: bytes,
                base: base,
                position: &i,
                state: &state,
                definition: definition,
                tokens: &tokens
            ) {
                forwardBoundary = state.wordContinuation == nil
                continue
            }
            let context = state.contexts.last
            let nesting =
                context.map {
                    definition.styles[$0.style]?.nesting ?? 0
                } ?? UInt32.max
            if let context,
                let escape = try budget.longest(
                    key: context.ruleKey + ":escape",
                    patterns: context.escapes,
                    bytes: bytes,
                    offset: i,
                    ignoreCase: definition.caseIgnored
                )
            {
                i = min(bytes.count, i + escape.utf8.count)
                if i < bytes.count {
                    i += 1
                    while i < bytes.count && bytes[i] & 0xC0 == 0x80 {
                        i += 1
                    }
                }
                if state.foldBoundary != nil, i == bytes.count,
                    bytes.last == 10 || bytes.last == 13
                {
                    // 转义已消耗完整的物理结束符，折叠读头应在下一个可观察行尾才结算本段层级。
                    let movement = state.foldMovement
                    let end = base + i
                    state.foldMovement = UDLFoldMovement(
                        end: max(end, movement?.end ?? end),
                        lineEndings: movement?.lineEndings ?? 0,
                        repeatsLandingBoundary: movement.map { $0.end > end && $0.repeatsLandingBoundary }
                            ?? false
                    )
                }
                emit(
                    &tokens,
                    start: base + start,
                    end: base + i,
                    style: context.style,
                    definition: definition
                )
                continue
            }
            if let context,
                let end = try budget.longest(
                    key: context.ruleKey + ":end",
                    patterns: context.ends,
                    bytes: bytes,
                    offset: i,
                    ignoreCase: definition.caseIgnored
                )
            {
                i += end.utf8.count
                emit(
                    &tokens,
                    start: base + start,
                    end: base + i,
                    style: context.style,
                    definition: definition
                )
                state.contexts.removeLast()
                if state.foldBoundary == .ordinary, context.style == "COMMENTS", state.contexts.isEmpty,
                    i == bytes.count - 1, bytes[i] == 10 || bytes[i] == 13
                {
                    // 块注释直接落在独立行尾时先结算注释覆盖，再消费同一个没有注释归属的行尾。
                    state.foldBoundary = .repeatOutsideComment
                }
                if state.foldBoundary == .ordinary, context.style.hasPrefix("DELIMITERS"),
                    state.contexts.isEmpty,
                    i == bytes.count, base + i == source?.text.byteCount
                {
                    // 分隔符闭合恰好抵达真实 EOF 时，原生读头先结算有效样式，再从默认状态结算同一位置。
                    state.foldBoundary = .repeatOutsideComment
                }
                forwardBoundary = true
                compactForward = context.style != "LINE COMMENTS"
                // 跨行分隔符只在本行留下闭合端时，闭合符本身不阻止紧随的真正注释取得行归属。
                foldNeutralToken = context.style.hasPrefix("DELIMITERS")
                continue
            }
            if let context, context.lineOnly, bytes[i] == 10 || bytes[i] == 13 {
                if context.style == "LINE COMMENTS" {
                    let continued = try UDLPhysicalLine.continues(
                        bytes: bytes,
                        before: i,
                        patterns: context.continues,
                        ignoreCase: definition.caseIgnored,
                        budget: budget
                    )
                    if !continued {
                        state.contexts.removeLast()
                    }
                    i += bytes[i] == 13 && i + 1 < bytes.count && bytes[i + 1] == 10 ? 2 : 1
                    emit(
                        &tokens,
                        start: base + start,
                        end: base + i,
                        style: context.style,
                        definition: definition
                    )
                    continue
                }
                else {
                    state.contexts.removeLast()
                    continue
                }
            }
            var entered = false
            if nesting & 0x100 != 0,
                let opener = try commentRules.match(
                    field: 3,
                    key: "Comments3",
                    bytes: bytes,
                    offset: i,
                    ignoreCase: definition.caseIgnored,
                    budget: budget
                )
            {
                state.contexts.append(
                    UDLContext(
                        style: "COMMENTS",
                        ends: commentRules.patterns(field: 4, group: opener.group),
                        escapes: [],
                        lineOnly: false,
                        ruleGroup: opener.group,
                        inComment: true
                    )
                )
                i += opener.text.utf8.count
                entered = true
                ownedByComment = true
                compactForward = true
            }
            else if nesting & 0x200 != 0,
                UDLPhysicalLine.permits(
                    definition.lineCommentPosition,
                    atLineStart: state.atLineStart,
                    hasVisible: state.hasVisible
                ),
                let opener = try commentRules.match(
                    field: 0,
                    key: "Comments0",
                    bytes: bytes,
                    offset: i,
                    ignoreCase: definition.caseIgnored,
                    budget: budget
                )
            {
                state.contexts.append(
                    UDLContext(
                        style: "LINE COMMENTS",
                        ends: commentRules.patterns(field: 2, group: opener.group),
                        escapes: [],
                        lineOnly: true,
                        continues: commentRules.patterns(field: 1, group: opener.group),
                        ruleGroup: opener.group,
                        inComment: true
                    )
                )
                i += opener.text.utf8.count
                entered = true
                ownedByComment = true
            }
            else {
                for group in 0..<8 where nesting & (1 << group) != 0 {
                    if let opener = try delimiterRules.match(
                        field: group * 3,
                        key: "Delimiter\(group)",
                        bytes: bytes,
                        offset: i,
                        ignoreCase: definition.caseIgnored,
                        budget: budget
                    ) {
                        let ends = delimiterRules.patterns(field: group * 3 + 2, group: opener.group)
                        state.contexts.append(
                            UDLContext(
                                style: "DELIMITERS\(group + 1)",
                                ends: ends,
                                escapes: delimiterRules.patterns(field: group * 3 + 1, group: opener.group),
                                lineOnly: false,
                                ruleGroup: opener.group,
                                inComment: ownedByComment
                            )
                        )
                        i += opener.text.utf8.count
                        entered = true
                        compactForward = true
                        if state.foldBoundary == .ordinary,
                            i == bytes.count - 1, bytes[i] == 10 || bytes[i] == 13
                        {
                            if context?.style == "LINE COMMENTS" {
                                // 行注释内先进入嵌套，再由同一个行尾结束外层注释。
                                state.foldBoundary = .repeatOutsideComment
                            }
                            else if context?.style == "COMMENTS" {
                                // 块注释仍开放，原生重复行尾继续参与当前注释组。
                                state.foldBoundary = .repeatInBlockComment
                            }
                        }
                        break
                    }
                }
            }
            if entered {
                forwardBoundary = true
                if state.contexts.count > 128 {
                    throw NateError.message("UDL 嵌套超过 128 层，原上下文保留。")
                }
                emit(
                    &tokens,
                    start: base + start,
                    end: base + i,
                    style: state.contexts.last?.style ?? "DEFAULT",
                    definition: definition
                )
                continue
            }
            // 普通标点仍属于当前候选词，只有实际空白或已确认的前向符号之后才能开始数值。
            if nesting & 0x4000000 != 0, backwardStart {
                let identity = context?.ruleKey ?? "DEFAULT"
                let key = context?.style ?? "DEFAULT"
                var ends: Set<UInt8>
                if let existing = numberEnds[key] {
                    ends = existing
                }
                else {
                    ends = try numbers.terminators(
                        definition: definition,
                        comments: comments,
                        delimiters: delimiters,
                        nesting: nesting,
                        contextEnds: [],
                        budget: budget
                    )
                    numberEnds[key] = ends
                }
                // 通用结束外观按样式共享，当前位置的闭合证据只在本次数值判断中补入，避免逐位置复制整份规则。
                for marker in context?.ends ?? [] {
                    try budget.consume()
                    if let byte = marker.utf8.first, byte != 0 {
                        ends.insert(byte)
                        if definition.caseIgnored, (65...90).contains(byte) {
                            ends.insert(byte + 32)
                        }
                        else if definition.caseIgnored, (97...122).contains(byte) {
                            ends.insert(byte - 32)
                        }
                    }
                }
                if i >= numberBlocked[identity, default: 0] {
                    let candidate = UDLNumberScanner(
                        rules: numbers,
                        bytes: bytes,
                        start: i,
                        ends: ends,
                        budget: budget
                    )
                    if let length = try candidate.length() {
                        i += length
                        // 默认上下文的原生数值在进入普通代码之前消费，紧随的真实注释仍可延续上一注释行的折叠。
                        foldNeutralToken = context == nil
                        compactForward = context == nil
                        emit(
                            &tokens,
                            start: base + start,
                            end: base + i,
                            style: "NUMBERS",
                            definition: definition
                        )
                        continue
                    }
                    numberBlocked[identity] = try UDLNumberRules.failedEnd(
                        in: bytes,
                        from: i,
                        ends: ends,
                        budget: budget
                    )
                }
            }
            if backwardStart,
                let match = try quoted.match(
                    bytes: bytes,
                    offset: i,
                    base: base,
                    snapshot: source,
                    context: context,
                    nesting: nesting,
                    tracksFoldMovement: state.foldBoundary != nil,
                    budget: budget
                )
            {
                let replay = try UDLQuotedReplay.prepare(
                    bytes: bytes,
                    offset: i,
                    state: state,
                    nesting: nesting,
                    comments: commentRules,
                    delimiters: delimiterRules,
                    folders: folders,
                    definition: definition,
                    budget: budget
                )
                consumeQuoted(
                    match,
                    bytes: bytes,
                    base: base,
                    position: &i,
                    state: &state,
                    source: source,
                    replay: replay,
                    definition: definition,
                    tokens: &tokens
                )
                // 完整整词或短语结束后重新取得词起点资格，短语后紧邻的带符号数字可以独立识别。
                forwardBoundary = state.wordContinuation == nil
                continue
            }
            if let folder = try folders.match(
                bytes: bytes,
                offset: i,
                context: context?.ruleKey,
                nesting: nesting,
                budget: budget
            ) {
                i += folder.text.utf8.count
                forwardBoundary = folder.style == "FOLDER IN CODE1"
                compactForward = forwardBoundary
                emit(
                    &tokens,
                    start: base + start,
                    end: base + i,
                    style: folder.style,
                    definition: definition,
                    merge: false,
                    foldMarker: SyntaxFoldMarker(
                        action: folder.action,
                        insideComment: context?.style.contains("COMMENT") == true
                    )
                )
                continue
            }
            if nesting & 0x1000000 != 0,
                let op = try budget.longest(
                    key: "Operators1",
                    patterns: definition.lists["Operators1"] ?? [],
                    bytes: bytes,
                    offset: i,
                    ignoreCase: definition.caseIgnored
                )
            {
                i += op.utf8.count
                forwardBoundary = true
                compactForward = true
                // 默认上下文的前向运算符与数值一样在确定普通代码之前消费，后续真实注释仍可参与连续折叠。
                foldNeutralToken = context == nil
                emit(
                    &tokens,
                    start: base + start,
                    end: base + i,
                    style: "OPERATORS",
                    definition: definition
                )
                continue
            }
            i += 1
            while i < bytes.count && bytes[i] & 0xC0 == 0x80 {
                i += 1
            }
            // 普通 ASCII 已消耗词起点。同一连续段在下一个前向标记或真实边界之前仍只产生默认呈现。
            if let forwardStarts, context == nil, state.wordContinuation == nil,
                (33...126).contains(bytes[start])
            {
                i = try forwardStarts.ordinaryEnd(in: bytes, after: i, budget: budget)
            }
            emit(
                &tokens,
                start: base + start,
                end: base + i,
                style: context?.style ?? "DEFAULT",
                definition: definition
            )
        }
        guard tokens.count <= 65_536 else {
            throw NateError.message("UDL 单行词法片段超过 65536 个。")
        }
        return tokens
    }

}
