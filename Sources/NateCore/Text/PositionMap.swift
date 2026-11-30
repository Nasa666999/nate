import Foundation

private struct MappedChange: Sendable {
    let lower: Int
    let upper: Int
    let resultEnd: Int
    let resultStart: Int
    let deltaAfter: Int
}

public struct PositionMap: Sendable {
    private let entries: [MappedChange]
    let permutation: TextPermutation?
    let lineEndings: LineEndingPositionMap?
    var changeCount: Int {
        permutation?.indexedCount ?? lineEndings?.originalStarts.count ?? entries.count
    }
    var retainedBytes: Int {
        entries.count * MemoryLayout<MappedChange>.stride + (permutation?.retainedBytes ?? 0)
            + (lineEndings?.originalStarts.count ?? 0) * MemoryLayout<Int>.stride
    }
    var preservesRectangleGeometry: Bool {
        changeCount == 0 || permutation != nil || lineEndings != nil
    }

    /// 业务作用：无正文变化时保留全部位置，格式事务也可记录同一修订链。
    /// 参数说明: 无。
    /// 返回：恒等映射。
    public init() {
        entries = []
        permutation = nil
        lineEndings = nil
    }

    /// 业务作用：行重排采用真实片段位置，不能把整个排序区间中的光标统一收拢到末尾。
    /// 参数说明:
    /// - permutation: 已验证完整覆盖的双向移动索引。
    /// 返回：区间外恒等、区间内随原文移动的位置映射；恒等重排不保留多余索引。
    public init(permutation: TextPermutation) {
        entries = []
        self.permutation = permutation.isIdentity ? nil : permutation
        lineEndings = nil
    }

    /// 业务作用：转换物理行尾后保留正文锚点与原行布局，避免把整段文本按普通替换收束。
    /// 参数说明:
    /// - lineEndings: 对应同一次完整转换的宽度索引。
    /// 返回：按原行内容和行尾两端定位的映射。
    init(lineEndings: LineEndingPositionMap) {
        entries = []
        permutation = nil
        self.lineEndings = lineEndings
    }

    /// 业务作用：为原子修改建立二分位置索引，避免多光标与书签逐项扫描全部编辑。
    /// 参数说明:
    /// - edits: 同一修改前快照上的非交叠编辑。
    /// 返回：合法映射；负范围、交叠或位置溢出时拒绝。
    public init(edits: [TextEdit]) throws {
        let ordered = edits.sorted {
            $0.range.lower == $1.range.lower
                ? $0.range.upper < $1.range.upper : $0.range.lower < $1.range.lower
        }
        var previous: ByteRange?
        var delta = 0
        for edit in ordered {
            guard edit.range.lower >= 0, edit.range.upper >= edit.range.lower else {
                throw NateError.invalidRange
            }
            if let previous {
                guard previous.upper <= edit.range.lower, !(previous.isEmpty && previous == edit.range) else {
                    throw NateError.overlappingEdits
                }
            }
            let start = edit.range.lower.addingReportingOverflow(delta)
            let end = start.partialValue.addingReportingOverflow(edit.text.utf8.count)
            let next = delta.addingReportingOverflow(edit.text.utf8.count - edit.range.count)
            guard !start.overflow, !end.overflow, !next.overflow else {
                throw NateError.invalidRange
            }
            delta = next.partialValue
            previous = edit.range
        }
        self.init(
            validatedChanges: ordered.map {
                PositionChange(range: $0.range, insertedByteCount: $0.text.utf8.count)
            }
        )
    }

    /// 业务作用：已校验事务及其反向变化共享同一索引，保留重合端点的原始优先级。
    /// 参数说明:
    /// - validatedChanges: 非交叠事务或已完成构造的反向位置变化。
    /// 返回：可在快照与历史之间共享的不可变索引。
    init(validatedChanges: [PositionChange]) {
        permutation = nil
        lineEndings = nil
        var delta = 0
        entries = validatedChanges.map {
            change in
            let result = change.range.lower + delta + change.insertedByteCount
            delta += change.insertedByteCount - change.range.count
            return MappedChange(
                lower: change.range.lower,
                upper: change.range.upper,
                resultEnd: result,
                resultStart: result - change.insertedByteCount,
                deltaAfter: delta
            )
        }
    }

    /// 业务作用：普通替换内部位置收拢到末端，行重排沿原片段定位，行尾转换保留两端与正文位置。
    /// 参数说明:
    /// - position: 修改前的合法位置。
    /// 返回：修改后的字节位置，不重新解释 Unicode 或隐式夹断范围。
    public func map(_ position: Int) -> Int {
        if let lineEndings {
            return position + lineEndings.adjustment(at: position, affinity: .before)
        }
        if let permutation {
            return permutation.map(position)
        }
        var lower = 0
        var upper = entries.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if entries[middle].upper < position {
                lower = middle + 1
            }
            else {
                upper = middle
            }
        }
        guard lower < entries.count else {
            return position + (entries.last?.deltaAfter ?? 0)
        }
        let entry = entries[lower]
        if position < entry.lower {
            return position + (lower > 0 ? entries[lower - 1].deltaAfter : 0)
        }
        return entry.resultEnd
    }

    /// 业务作用：尚未绑定原正文的外部选择先检查系统哨兵和整数算术，不能把溢出当成有效锚点。
    /// 参数说明:
    /// - position: 待映射的非负原位置，不得为系统未命中哨兵。
    /// 返回：与无附着参数映射相同的可表示位置；负值、哨兵或溢出时失败，正文边界仍由目标快照复验。
    public func checkedMap(_ position: Int) throws -> Int {
        guard position >= 0, position != NSNotFound else {
            throw NateError.invalidRange
        }
        let value: Int
        if let lineEndings {
            return try checkedLineEndingMap(position, affinity: .before, lineEndings: lineEndings)
        }
        if let permutation {
            value = permutation.map(position)
        }
        else {
            var lower = 0, upper = entries.count
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                if entries[middle].upper < position {
                    lower = middle + 1
                }
                else {
                    upper = middle
                }
            }
            if lower < entries.count, position >= entries[lower].lower {
                value = entries[lower].resultEnd
            }
            else {
                let delta = lower > 0 ? entries[lower - 1].deltaAfter : 0
                let result = position.addingReportingOverflow(delta)
                guard !result.overflow else {
                    throw NateError.invalidRange
                }
                value = result.partialValue
            }
        }
        guard value >= 0, value != NSNotFound else {
            throw NateError.invalidRange
        }
        return value
    }

    /// 业务作用：范围锚点明确归属于边界前侧或后侧，边界插入不会无意扩张相邻颜色标记。
    /// 参数说明:
    /// - position: 修改前快照中的合法字节位置。
    /// - affinity: 同点插入和被替换位置归属前侧或后侧。
    /// 返回：当前事务后的合法位置；后侧跨过同点后续修改，前侧保留替换结束边界。
    public func map(_ position: Int, affinity: PositionAffinity) -> Int {
        if let lineEndings {
            return position + lineEndings.adjustment(at: position, affinity: affinity)
        }
        if let permutation {
            return permutation.map(position, affinity: affinity)
        }
        var lower = 0
        var upper = entries.count
        if affinity == .after {
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                if entries[middle].lower <= position {
                    lower = middle + 1
                }
                else {
                    upper = middle
                }
            }
            guard lower > 0 else {
                return position
            }
            let entry = entries[lower - 1]
            return position <= entry.upper ? entry.resultEnd : position + entry.deltaAfter
        }
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if entries[middle].upper < position {
                lower = middle + 1
            }
            else {
                upper = middle
            }
        }
        guard lower < entries.count else {
            return position + (entries.last?.deltaAfter ?? 0)
        }
        let entry = entries[lower]
        if position < entry.lower {
            return position + (lower > 0 ? entries[lower - 1].deltaAfter : 0)
        }
        return position == entry.upper && entry.lower < entry.upper ? entry.resultEnd : entry.resultStart
    }

    /// 业务作用：外部实际范围使用明确前后侧映射时仍拒绝哨兵和溢出，不能用非法投影扩大视觉编辑权限。
    /// 参数说明:
    /// - position: 修改前的非负合法位置，不得为系统哨兵。
    /// - affinity: 同点插入或替换边界的明确归属。
    /// 返回：可表示且非哨兵的完整位置；目标正文边界仍由所属快照复验。
    public func checkedMap(_ position: Int, affinity: PositionAffinity) throws -> Int {
        guard position >= 0, position != NSNotFound else {
            throw NateError.invalidRange
        }
        if let lineEndings {
            return try checkedLineEndingMap(position, affinity: affinity, lineEndings: lineEndings)
        }
        if let permutation {
            let value = permutation.map(position, affinity: affinity)
            guard value >= 0, value != NSNotFound else {
                throw NateError.invalidRange
            }
            return value
        }
        var lower = 0, upper = entries.count
        var exact: Int?
        var delta = 0
        if affinity == .after {
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                if entries[middle].lower <= position {
                    lower = middle + 1
                }
                else {
                    upper = middle
                }
            }
            if lower > 0 {
                let entry = entries[lower - 1]
                if position <= entry.upper {
                    exact = entry.resultEnd
                }
                else {
                    delta = entry.deltaAfter
                }
            }
        }
        else {
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                if entries[middle].upper < position {
                    lower = middle + 1
                }
                else {
                    upper = middle
                }
            }
            if lower < entries.count {
                let entry = entries[lower]
                if position < entry.lower {
                    delta = lower > 0 ? entries[lower - 1].deltaAfter : 0
                }
                else {
                    exact =
                        position == entry.upper && entry.lower < entry.upper
                        ? entry.resultEnd : entry.resultStart
                }
            }
            else {
                delta = entries.last?.deltaAfter ?? 0
            }
        }
        let value: Int
        if let exact {
            value = exact
        }
        else {
            let result = position.addingReportingOverflow(delta)
            guard !result.overflow else {
                throw NateError.invalidRange
            }
            value = result.partialValue
        }
        guard value >= 0, value != NSNotFound else {
            throw NateError.invalidRange
        }
        return value
    }

    /// 业务作用：把行尾宽度差应用于外部锚点，防止越界数值绕过目标正文复验。
    /// 参数说明:
    /// - position: 已排除负数和系统哨兵的原位置。
    /// - affinity: 被缩短的行尾内部位置依附哪一侧。
    /// - lineEndings: 当前转换方向对应的宽度索引。
    /// 返回：可表示的非负目标位置；溢出或撞上系统哨兵时拒绝。
    private func checkedLineEndingMap(
        _ position: Int,
        affinity: PositionAffinity,
        lineEndings: LineEndingPositionMap
    ) throws -> Int {
        let adjustment = lineEndings.adjustment(at: position, affinity: affinity)
        let result = position.addingReportingOverflow(adjustment)
        guard !result.overflow, result.partialValue >= 0, result.partialValue != NSNotFound else {
            throw NateError.invalidRange
        }
        return result.partialValue
    }
}

public enum PositionAffinity: Sendable {
    case before
    case after
}
