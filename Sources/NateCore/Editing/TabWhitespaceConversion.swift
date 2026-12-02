import Foundation

extension SelectionState {
    /// 业务作用：需要整行范围的空白转换只接受一个普通正文光标或连续选区。
    /// 参数说明: 无。
    /// 返回：实际字节范围；多项、矩形或虚拟光标不能授权全文转换。
    public var tabConversionRange: ByteRange? {
        guard case .stream = shape, entries.count == 1, primary.selection.virtualColumn == 0 else {
            return nil
        }
        return primary.selection.range
    }
}

extension PreparedTransaction {
    /// 业务作用：沿当前语言逻辑制表网格准备空白替换，原正文、物理行尾和位置继续可追溯。
    /// 参数说明:
    /// - snapshot: 固定原正文和实际单一普通选区。
    /// - command: Tab 转空格、行首空格转 Tab 或全部空格转 Tab。
    /// - tabWidth: 当前编辑语言的完整 Tab 停靠间距。
    /// 返回：所有目标行准备完成后的同一撤销事务；选择、宽度或预算无效时没有部分结果。
    public init(convertingTabsIn snapshot: DocumentSnapshot, command: TextCommand, tabWidth: Int) throws {
        // 只有一个真实普通来源允许在空光标时使用全文，矩形和多选不会被推测为普通选区。
        guard command.isTabConversion, (1...32).contains(tabWidth),
            let range = snapshot.selectionState?.tabConversionRange,
            snapshot.text.isBoundary(range.lower), snapshot.text.isBoundary(range.upper)
        else {
            throw NateError.message("制表转换需要单个普通光标或连续选区，以及 1 到 32 的 Tab 宽度。")
        }
        let rows =
            range.isEmpty
            ? 0...(snapshot.text.lineCount - 1)
            : LineIndentationEdits.rows(for: range, in: snapshot.text)
        var conversion = TabWhitespaceConversion(command: command, width: tabWidth)
        for line in rows {
            try conversion.budget.check()
            let body = snapshot.text.lineRange(line, includeEnding: false)
            // 一次只读取一条物理行，超大行不能产生无界字符串或半份转换结果。
            guard body.count <= 64 * 1024 * 1024 else {
                throw NateError.message("制表转换单行超过 64 MiB，未提交任何修改。")
            }
            try conversion.collect(in: snapshot.text.text(in: body), start: body.lower)
        }
        let deadline = conversion.budget.deadline
        try self.init(snapshot: snapshot, edits: conversion.edits, name: command.rawValue) {
            ContinuousClock.now < deadline
        }
    }
}

private struct TabWhitespaceConversion {
    let command: TextCommand
    let width: Int
    let budget = SelectionPreparationBudget(permit: { true })
    var edits: [TextEdit] = []

    /// 业务作用：对物理行中的真正空格与 Tab 算停靠位置，其余完整字素各占一个逻辑列。
    /// 参数说明:
    /// - text: 同源物理行正文，不含 CR 或 LF。
    /// - start: 当前物理行首的原始字节位置。
    /// 返回：只登记需要替换的空白，行尾、NUL 与非空白字节不进入改动。
    mutating func collect(in text: String, start: Int) throws {
        var index = text.startIndex
        let end = text.endIndex
        var offset = start
        var phase = 0
        var checkpoint = start
        while index < end {
            if offset >= checkpoint {
                try budget.check()
                checkpoint = offset + 4096
            }
            let character = text[index]
            if character == " ", command != .tabsToSpaces {
                let first = offset
                repeat {
                    offset += 1
                    text.formIndex(after: &index)
                    if (offset - first) & 4095 == 0 {
                        try budget.check()
                    }
                } while index < end && text[index] == " "
                let followedByTab = index < end && text[index] == "\t"
                let absorbedTab = try compressSpaces(
                    ByteRange(first, offset),
                    phase: &phase,
                    followedByTab: followedByTab
                )
                if absorbedTab {
                    offset += 1
                    text.formIndex(after: &index)
                }
                continue
            }
            if character == "\t" {
                if command == .tabsToSpaces {
                    try append(ByteRange(offset, offset + 1), String(repeating: " ", count: width - phase))
                }
                phase = 0
            }
            else {
                if command == .leadingSpacesToTabs {
                    break
                }
                phase = (phase + 1) % width
            }
            let next = text.index(after: index)
            offset += text.utf8.distance(from: index, to: next)
            index = next
        }
    }

    /// 业务作用：压缩同一行的空格，保留首个停靠位后的剩余空白与原网格终点。
    /// 参数说明:
    /// - range: 同一物理行中连续的实际 ASCII 空格。
    /// - phase: 空格起点的列相位，完成后移至所消费空白的终点。
    /// - followedByTab: 空格后紧邻一个原 Tab 时可共同到达下一停靠位。
    /// 返回：后继 Tab 已被纳入替换时为真，孤立的一格空格保留原样。
    private mutating func compressSpaces(_ range: ByteRange, phase: inout Int, followedByTab: Bool) throws
        -> Bool
    {
        var lower = range.lower
        var step = width - phase
        while step <= range.upper - lower {
            let upper = lower + step
            if step > 1 || upper < range.upper || followedByTab {
                try append(ByteRange(lower, upper), "\t")
            }
            lower = upper
            step = width
        }
        phase = (phase + range.count) % width
        // 仅当空格未越过下一停靠位时和原 Tab 合并，两者原有的末端列因此不变。
        if followedByTab, lower < range.upper {
            try append(ByteRange(lower, range.upper + 1), "\t")
            phase = 0
            return true
        }
        return false
    }

    /// 业务作用：只保留需要发布的最小原字节范围，未改正文继续使用原位置映射。
    /// 参数说明:
    /// - range: 已确认的相邻空白或单个 Tab 原字节范围。
    /// - text: 同一列宽对应的实际新空白。
    /// 返回：计入本轮编辑容量；超过十万个子范围时无事务可提交。
    private mutating func append(_ range: ByteRange, _ text: String) throws {
        // 编辑表必须完整，超出容量时不交付先扫描到的部分行。
        guard edits.count < 100_000 else {
            throw NateError.message("制表转换超过十万个空白片段，未提交任何修改。")
        }
        if edits.count & 1023 == 0 {
            try budget.check()
        }
        edits.append(TextEdit(range, text))
    }
}
