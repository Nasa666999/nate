import Foundation

public struct PreparedPhysicalLineMove: Sendable {
    public let transaction: PreparedTransaction

    /// 业务作用：菜单按实际选区和可移动邻行启用，文件末尾的虚拟空位置不授权正文重排。
    /// 参数说明:
    /// - command: 当前请求的上移或下移。
    /// - snapshot: 固定的原文档、原正文和实际选区。
    /// 返回：确有可移动的完整物理行时为真。
    public static func isAvailable(_ command: LineEditCommand, in snapshot: DocumentSnapshot) -> Bool {
        scope(command, snapshot: snapshot) != nil
    }

    /// 业务作用：按方向移动连续的物理行块及当前元数据，保留原字节、选择身份和一次撤销。
    /// 参数说明:
    /// - command: 用户或宏明确指定的上移或下移。
    /// - snapshot: 与当前选择、权限和原文对应的固定正文。
    /// - marks: 同源颜色位置快照。
    /// - bookmarks: 同源书签位置快照。
    /// 返回：确有邻行时准备完整的双向事务；无范围时为空，容量或边界失效时整体拒绝。
    public init?(
        _ command: LineEditCommand,
        snapshot: DocumentSnapshot,
        marks: DocumentMarkSnapshot,
        bookmarks: DocumentBookmarkSnapshot
    ) throws {
        guard let state = snapshot.selectionState, let move = Self.scope(command, snapshot: snapshot) else {
            return nil
        }
        let text = snapshot.text
        let first = move.affected.lowerBound
        let range = ByteRange(text.lineStart(first), text.lineRange(move.affected.upperBound).upper)
        // 只处理原选区和一条邻行，超出行表容量时不能移动其中一部分。
        guard move.affected.count <= 100_000, range.count <= 256 * 1024 * 1024 else {
            throw NateError.message("移动行最多涉及十万行和 256 MiB 原文，未移动任何行。")
        }
        let budget = LineSortBudget(
            deadline: .now.advanced(by: .seconds(5)),
            permit: { true },
            timeoutMessage: "移动行超过五秒预算，未移动任何行。"
        )
        let rows = try SortLineTable.collect(
            in: text,
            range: range,
            expectedCount: move.affected.count,
            budget: budget
        )
        let order =
            move.delta < 0 ? Array(1..<rows.count) + [0] : [rows.count - 1] + Array(0..<(rows.count - 1))
        let endings = PreparedLineSort.endingsPreservingPhysicalRows(rows, order: order)
        let built = try PreparedLineSort.build(
            text,
            rows: rows,
            order: order,
            endings: endings,
            scope: range,
            budget: budget
        )
        // 区间边缘若会拼合原独立 CR 和 LF，移入外部字节会超出原命令权限。
        guard built.text.lineCount == text.lineCount else {
            throw NateError.message("移动范围边缘的 CR 与 LF 会合并，未移动任何行。")
        }
        let selection = try Self.map(
            state.primary.selection,
            from: text,
            into: built.text,
            selected: move.selected,
            delta: move.delta
        )
        let result = try state.replacingGeometries([selection])
        let deadline = budget.deadline
        let prepared = try PreparedTransaction(
            permuting: snapshot,
            to: built.text,
            using: built.permutation,
            selectionStateAfter: result,
            marks: marks,
            name: command.title,
            permit: {
                ContinuousClock.now < deadline
            }
        )
        // 书签随原行身份一起进入提交门禁，后到的标记不能被旧行序覆盖。
        transaction = try PreparedLineSort.movingBookmarks(
            bookmarks,
            transaction: prepared,
            sourceLines: order.map { first + $0 },
            first: first,
            budget: budget
        )
    }

    /// 业务作用：从单个普通选择确定原行块与邻行，选区终点处的下一行不随动作移动。
    /// 参数说明:
    /// - command: 当前请求的上移或下移。
    /// - snapshot: 当前文档和统一的原字节选择来源。
    /// 返回：被选物理行、含相邻行的影响范围和移动方向；边界、虚拟行或不支持的选择返回空。
    private static func scope(
        _ command: LineEditCommand,
        snapshot: DocumentSnapshot
    ) -> (selected: ClosedRange<Int>, affected: ClosedRange<Int>, delta: Int)? {
        guard command == .moveLineUp || command == .moveLineDown,
            let selected = snapshot.selectionState?.selectedPhysicalRows(in: snapshot.text)
        else {
            return nil
        }
        let text = snapshot.text
        let last = text.lineCount - 1
        let lastPhysical = text.lineStart(last) == text.byteCount ? last - 1 : last
        let delta = command == .moveLineUp ? -1 : 1
        let firstAffected = selected.lowerBound + min(0, delta)
        let lastAffected = selected.upperBound + max(0, delta)
        guard firstAffected >= 0, lastAffected <= lastPhysical else {
            return nil
        }
        return (selected, firstAffected...lastAffected, delta)
    }

    /// 业务作用：主选区端点跟随原行内字节，恰在下行行首的排他端点继续包住被移动行块。
    /// 参数说明:
    /// - selection: 当前保存方向的单个普通选择。
    /// - original: 移动前原文。
    /// - destination: 完整行序已构造的新正文。
    /// - selected: 原选择覆盖的实际物理行。
    /// - delta: 当前移动的单行方向。
    /// 返回：保留原方向的完整有效新选择；端点位于行尾内部时拒绝移动。
    private static func map(
        _ selection: TextSelection,
        from original: PieceTree,
        into destination: PieceTree,
        selected: ClosedRange<Int>,
        delta: Int
    ) throws -> TextSelection {
        let lower = try mapBodyOffset(selection.range.lower, from: original, into: destination, delta: delta)
        let upper: Int
        if !selection.range.isEmpty, selected.upperBound + 1 < original.lineCount,
            selection.range.upper == original.lineStart(selected.upperBound + 1)
        {
            // 该端点属于选区的最后一行边缘，跟随被调换的邻行会把未选择文字带入结果。
            upper = destination.lineRange(selected.upperBound + delta).upper
        }
        else {
            upper = try mapBodyOffset(selection.range.upper, from: original, into: destination, delta: delta)
        }
        return selection.anchor <= selection.head
            ? TextSelection(anchor: lower, head: upper) : TextSelection(anchor: upper, head: lower)
    }

    /// 业务作用：按原物理行内的字节偏移重建同一正文位置，真实行尾字节不充当正文位置。
    /// 参数说明:
    /// - offset: 移动前的正文端点。
    /// - original: 原端点所属的原正文。
    /// - destination: 已验证的移动后正文。
    /// - delta: 原行移动方向。
    /// 返回：同一原文端点的新字节位置；切开原 CRLF 时失败。
    private static func mapBodyOffset(
        _ offset: Int,
        from original: PieceTree,
        into destination: PieceTree,
        delta: Int
    ) throws -> Int {
        let row = original.lineNumber(at: offset)
        let body = original.lineRange(row, includeEnding: false)
        guard body.lower <= offset, offset <= body.upper else {
            throw NateError.message("选择端点位于原换行内部，未移动任何行。")
        }
        return destination.lineStart(row + delta) + offset - body.lower
    }
}
