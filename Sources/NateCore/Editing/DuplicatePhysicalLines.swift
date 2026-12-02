import Foundation

extension PreparedTransaction {
    /// 业务作用：从明确物理行范围去除重复正文，保留首行身份、原结束符和未删除行的标记。
    /// 参数说明:
    /// - snapshot: 单个普通光标或连续选择及其实际正文。
    /// - command: 全局或只在连续相同原行之间去重。
    /// - bookmarks: 同一正文及修订对应的书签。
    /// 返回：原字节相同的后继行形成一次删除，超限、取消或破坏未选中行的结束符时全部拒绝。
    init(
        removingDuplicateLinesIn snapshot: DocumentSnapshot,
        command: TextCommand,
        bookmarks: DocumentBookmarkSnapshot
    ) throws {
        let text = snapshot.text
        let rows = try snapshot.physicalLineRemovalScope()
        let budget = SelectionPreparationBudget(permit: { true })
        try budget.check()
        guard rows.count > 1 else {
            try self.init(snapshot: snapshot, edits: [], name: command.rawValue)
            return
        }
        let byteLimit = 64 * 1024 * 1024
        // 先固定全部可处理行及原字节总量，超限不能留下去重到一半的文档。
        guard rows.count <= 100_000,
            text.lineStart(rows.upperBound) - text.lineStart(rows.lowerBound) <= byteLimit
        else {
            throw NateError.message("去重最多处理十万行和 64 MiB 原文，未删除任何行。")
        }
        let adjacentOnly = command == .uniqueAdjacent
        let deadline = budget.deadline
        var remainingComparisonBytes = byteLimit
        var seen: [PhysicalLineBodyKey: [PieceTree]] = [:]
        var previous: PieceTree?
        var removals = PhysicalLineRemovalGroups()
        for row in rows {
            try budget.check()
            let body = try text.slicing(text.lineRange(row, includeEnding: false))
            let key = PhysicalLineBodyKey(
                byteCount: body.byteCount,
                fingerprint: body.root.contentFingerprint
            )
            let candidates = adjacentOnly ? previous.map { [$0] } ?? [] : seen[key, default: []]
            var isDuplicate = false
            for candidate in candidates {
                try budget.check()
                guard candidate.byteCount == key.byteCount,
                    candidate.root.contentFingerprint == key.fingerprint
                else {
                    continue
                }
                // 指纹只筛候选。原字节复验和碰撞消耗都受限，以免误删不同正文或阻塞编辑。
                guard candidate.byteCount <= remainingComparisonBytes else {
                    throw NateError.message("去重超过 64 MiB 比较容量，未删除任何行。")
                }
                remainingComparisonBytes -= candidate.byteCount
                if try candidate.byteEqual(to: body, permit: { ContinuousClock.now < deadline }) {
                    isDuplicate = true
                    break
                }
            }
            if isDuplicate {
                try removals.append(row)
            }
            else if adjacentOnly {
                previous = body
            }
            else {
                seen[key, default: []].append(body)
            }
        }
        try self.init(
            removingPhysicalRows: removals.rows,
            from: snapshot,
            bookmarks: bookmarks,
            name: command.rawValue,
            budget: budget
        )
    }
}

private struct PhysicalLineBodyKey: Hashable {
    let byteCount: Int
    let fingerprint: UInt64
}
