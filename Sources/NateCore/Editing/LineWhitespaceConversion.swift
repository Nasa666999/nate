import Foundation

extension SelectionState {
    /// 业务作用：只授权跨越至少两条物理行的普通选区合并，保留末参与行自己的结束符。
    /// 参数说明:
    /// - text: 选择所属的不可变原正文。
    /// 返回：首参与行行首至末参与行正文末的原字节范围，光标、单行和无法证明的来源为空。
    public func selectedLineJoinRange(in text: PieceTree) -> ByteRange? {
        // 无真实跨行选择或来源不是普通正文时，不能采用换行转空格的默认全文范围。
        guard let rows = selectedPhysicalRows(in: text), rows.lowerBound < rows.upperBound else {
            return nil
        }
        return ByteRange(
            text.lineStart(rows.lowerBound),
            text.lineRange(rows.upperBound, includeEnding: false).upper
        )
    }
}

extension PreparedTransaction {
    /// 业务作用：按命令选择实际正文转换计划，统一菜单、宏和内核的原文范围及撤销语义。
    /// 参数说明:
    /// - snapshot: 转换获准时固定的原正文、选择和文档格式。
    /// - command: 后台支持的行尾、制表、空白、词句大小写或正文行操作。
    /// - tabWidth: 制表转换采用的当前语言列宽，其它命令不读取。
    /// - bookmarks: 删除物理行时采用的同源书签与控制代次。
    /// 返回：全部准备成功时提供同一个可撤销事务；不支持的命令、无效范围及取消不返回部分结果。
    public init(
        convertingTextIn snapshot: DocumentSnapshot,
        command: TextCommand,
        tabWidth: Int,
        bookmarks: DocumentBookmarkSnapshot? = nil
    ) throws {
        if let target = command.lineEndingTarget {
            try self.init(convertingLineEndingsIn: snapshot, to: target, name: command.rawValue)
        }
        else if command.isTabConversion {
            try self.init(convertingTabsIn: snapshot, command: command, tabWidth: tabWidth)
        }
        else if let casing = WordSentenceCase(command) {
            try self.init(
                convertingCaseIn: snapshot,
                usesSingleCaretWholeDocument: false,
                name: command.rawValue,
                visit: casing.visit
            )
        }
        else if let casing = BasicTextCase(rawValue: command.rawValue) {
            try self.init(
                convertingCaseIn: snapshot,
                usesSingleCaretWholeDocument: true,
                name: command.rawValue,
                visit: casing.visit
            )
        }
        else if command == .duplicate {
            try self.init(duplicatingTextIn: snapshot)
        }
        else if command.removesPhysicalRows {
            // 删除行和书签必须同一提交，缺少当前书签证据不能只准备正文。
            guard let bookmarks else {
                throw NateError.message("删除行需要同一正文的书签状态。")
            }
            if command == .deleteLines {
                try self.init(deletingPhysicalLinesIn: snapshot, bookmarks: bookmarks)
            }
            else if command.isLineDeduplication {
                try self.init(removingDuplicateLinesIn: snapshot, command: command, bookmarks: bookmarks)
            }
            else {
                try self.init(removingBlankLinesIn: snapshot, command: command, bookmarks: bookmarks)
            }
        }
        else {
            try self.init(convertingLineWhitespaceIn: snapshot, command: command)
        }
    }

    /// 业务作用：在明确的行范围裁剪 ASCII 空格和 Tab，或在明确的字节范围把物理行尾变成空格。
    /// 参数说明:
    /// - snapshot: 带一个普通选择及原文格式的固定快照。
    /// - command: 当前裁剪、合并行、换行转空格或复合命令。
    /// 返回：所有空白及物理行尾差异共用一个事务，失去选择或预算时保留原文。
    init(convertingLineWhitespaceIn snapshot: DocumentSnapshot, command: TextCommand) throws {
        let text = snapshot.text
        // 缺少普通范围不等于单个空光标，拒绝虚拟、矩形和多项来源以免转换扩散到全文。
        guard command.isLineWhitespaceConversion, let selected = snapshot.selectionState?.singleStreamRange,
            text.isBoundary(selected.lower), text.isBoundary(selected.upper)
        else {
            throw NateError.message("空白转换需要单个普通光标或连续选区。")
        }
        let range: ByteRange
        if command == .joinLines {
            // 合并行只改选定行之间的分隔，原选择未跨行时不授权任何替换。
            guard let joined = snapshot.selectionState?.selectedLineJoinRange(in: text) else {
                try self.init(snapshot: snapshot, edits: [], name: command.rawValue)
                return
            }
            range = joined
        }
        else {
            range = selected.isEmpty ? ByteRange(0, text.byteCount) : selected
        }
        let joinsEndings = command == .eolToSpaces || command == .trimAndEOLToSpaces || command == .joinLines
        if joinsEndings {
            for endpoint in [range.lower, range.upper] {
                // CRLF 只允许作为完整物理结束符处理。半个结束符不能授权删除自己的相邻字节。
                guard endpoint == 0 || text.byte(at: endpoint - 1) != 13 || text.byte(at: endpoint) != 10
                else {
                    throw NateError.message("选区端点位于 CRLF 内部，未转换任何换行。")
                }
            }
        }
        var conversion = LineWhitespaceConversion(
            text: text,
            trimsLeading: command == .trimLeading || command == .trimBoth || command == .trimAndEOLToSpaces,
            trimsTrailing: command == .trimTrailing || command == .trimBoth || command == .trimAndEOLToSpaces
        )
        let rows = LineIndentationEdits.rows(for: range, in: text)
        for row in rows {
            try conversion.budget.check()
            let body = text.lineRange(row, includeEnding: false)
            let trimmed = try conversion.trim(body)
            if joinsEndings {
                let ending = ByteRange(body.upper, text.lineRange(row).upper)
                if !ending.isEmpty, ending.lower >= range.lower, ending.upper <= range.upper {
                    try conversion.join(ending, after: trimmed)
                }
            }
        }
        let deadline = conversion.budget.deadline
        try self.init(snapshot: snapshot, edits: conversion.edits, name: command.rawValue) {
            ContinuousClock.now < deadline
        }
    }
}

private struct LineWhitespaceConversion {
    let text: PieceTree
    let trimsLeading: Bool
    let trimsTrailing: Bool
    let budget = SelectionPreparationBudget(permit: { true })
    var edits: [TextEdit] = []
    var joinedSpace = false

    /// 业务作用：只登记物理正文边缘的 ASCII 空格和 Tab，裁剪结果仍以原字节范围表示。
    /// 参数说明:
    /// - body: 不包含实际行尾的原物理行。
    /// 返回：裁剪后仍保留的原字节范围，长度为零也不会扩大当前动作。
    mutating func trim(_ body: ByteRange) throws -> ByteRange {
        var lower = body.lower
        var upper = body.upper
        if trimsLeading {
            while lower < upper, let byte = text.byte(at: lower), byte == 32 || byte == 9 {
                lower += 1
                if (lower - body.lower) & 4095 == 0 {
                    try budget.check()
                }
            }
            if lower > body.lower {
                try append(TextEdit(ByteRange(body.lower, lower), ""))
            }
        }
        if trimsTrailing {
            while upper > lower, let byte = text.byte(at: upper - 1), byte == 32 || byte == 9 {
                upper -= 1
                if (body.upper - upper) & 4095 == 0 {
                    try budget.check()
                }
            }
            if upper < body.upper {
                try append(TextEdit(ByteRange(upper, body.upper), ""))
            }
        }
        return ByteRange(lower, upper)
    }

    /// 业务作用：选中结束符变成必要的分隔空格，保留正文已提供的分隔及相邻空行的单一分隔。
    /// 参数说明:
    /// - ending: 选区内完整的原 CR、LF 或 CRLF。
    /// - body: 当前行裁剪后仍保留的原正文部分。
    /// 返回：登记原行尾的删除或替换，后继空行继承已有 ASCII 空格证据。
    mutating func join(_ ending: ByteRange, after body: ByteRange) throws {
        if !body.isEmpty {
            joinedSpace = text.byte(at: body.upper - 1) == 32
        }
        try append(TextEdit(ending, joinedSpace ? "" : " "))
        joinedSpace = true
    }

    /// 业务作用：按实际改变的原空白收集替换，正文和未选中的行尾无需经过整段重写。
    /// 参数说明:
    /// - edit: 对同一原快照的单个裁剪或完整行尾变化。
    /// 返回：计入整次转换，超过空白范围上限时全部拒绝。
    private mutating func append(_ edit: TextEdit) throws {
        // 全份编辑表准备完整后才能发布，不能留下只裁剪或只合并了前几行的正文。
        guard edits.count < 100_000 else {
            throw NateError.message("空白转换超过十万个片段，未提交任何修改。")
        }
        edits.append(edit)
    }
}
