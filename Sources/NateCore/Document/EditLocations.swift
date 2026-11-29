public enum EditLocationDirection: String, Sendable {
    case earlier = "previousEditLocation"
    case later = "nextEditLocation"

    /// 业务作用：为宏说明提供实际历史方向名称。
    /// 参数说明: 无。
    /// 返回：当前方向的本地化命令名称。
    public var title: String {
        self == .earlier ? "上一处编辑位置" : "下一处编辑位置"
    }
}

public struct EditLocation: Equatable, Sendable {
    public let editRevision: UInt64
    public let offset: Int
}

extension DocumentBuffer {
    /// 业务作用：在正文事务确认后记录最接近原主选区的实际改动，连续在同一物理行编辑合并为一次定位。
    /// 参数说明:
    /// - changes: 当前已提交事务按源字节排序的实际修改。
    /// - positions: 该事务已经发布的原位置映射。
    /// - head: 提交前主选区的活动端。
    /// 返回：最多保留 128 个编辑位置，不复制旧正文，也不产生导航或撤销动作。
    func recordEditLocation(_ changes: [PositionChange], positions: PositionMap, head: Int) {
        guard !changes.isEmpty else {
            return
        }
        var lower = 0
        var upper = changes.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if changes[middle].range.lower <= head {
                lower = middle + 1
            }
            else {
                upper = middle
            }
        }
        var change = changes[max(0, lower - 1)]
        if lower < changes.count, head > change.range.upper,
            changes[lower].range.lower - head < head - change.range.upper
        {
            change = changes[lower]
        }
        let offset = positions.map(change.range.lower, affinity: .before)
        guard text.isBoundary(offset) else {
            return
        }
        if let last = editLocations.last, let mapped = resolveEditLocation(last),
            text.lineNumber(at: mapped) == text.lineNumber(at: offset)
        {
            editLocations.removeLast()
        }
        editLocations.append(EditLocation(editRevision: revision, offset: offset))
        if editLocations.count > 128 {
            editLocations.removeFirst()
        }
    }

    /// 业务作用：根据当前完整修订链沿历史顺序查找可用的编辑点，原坐标失去证据时跳过。
    /// 参数说明:
    /// - direction: 查找更早或更新的位置。
    /// - visited: 当前视图最后实际到达的编辑记录，开始回退时为空。
    /// - current: 当前主光标的原 UTF-8 位置。
    /// 返回：有效的完整字形簇边界或历史边界无目标；取消或超时让当前选择保持原状。
    public func editLocation(
        _ direction: EditLocationDirection,
        after visited: EditLocation?,
        current: Int
    ) throws -> EditLocation? {
        let visitedIndex = visited.flatMap { visit in
            editLocations.firstIndex { $0.editRevision == visit.editRevision }
        }
        let start: Int
        let end: Int
        let step: Int
        switch direction {
        case .earlier:
            start = (visitedIndex ?? editLocations.count) - 1
            end = -1
            step = -1
        case .later:
            guard let visitedIndex else {
                return nil
            }
            start = visitedIndex + 1
            end = editLocations.count
            step = 1
        }
        var graphemes = try GraphemeNavigation(text: text)
        let deadline = ContinuousClock.now + .milliseconds(100)
        for index in stride(from: start, to: end, by: step) {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw NateError.message("编辑位置导航超过共同计算截止。")
            }
            let entry = editLocations[index]
            // 修订链不足时不能直接沿旧字节位置移动，继续寻找其它已证实的记录。
            guard let mapped = resolveEditLocation(entry), mapped != current else {
                continue
            }
            let offset =
                try graphemes.isBoundary(at: mapped)
                ? mapped : graphemes.boundary(from: mapped, forward: false)
            if offset != current {
                return EditLocation(editRevision: entry.editRevision, offset: offset)
            }
        }
        return nil
    }

    /// 业务作用：沿已连续发表的修订映射维护编辑点的左侧附着，插入同一位置的字节不抢走原起点。
    /// 参数说明:
    /// - entry: 当前文档中带原始修订的编辑点。
    /// 返回：当前修订真实字节位置，如缺少修订链或边界失效则为空。
    private func resolveEditLocation(_ entry: EditLocation) -> Int? {
        var offset = entry.offset
        if entry.editRevision != revision {
            guard entry.editRevision < revision,
                let start = positionJournal.firstIndex(where: { $0.from == entry.editRevision }),
                positionJournal.last?.to == revision
            else {
                return nil
            }
            for transition in positionJournal[start...] {
                offset = transition.positions.map(offset, affinity: .before)
            }
        }
        return text.isBoundary(offset) ? offset : nil
    }
}
