import Foundation
import NateCore

extension CancellableMatcher {
    /// 业务作用：确定一个无捕获空白重复能否直接寻找后继字面，避免对同一空白段逐一回退。
    /// 参数说明:
    /// - repetition: 候选路径上的空白重复。
    /// - path: 原状态及实际待执行的后继。
    /// 返回：重复只消费普通空白类且紧接不属于该类的 ASCII 字面时为真。
    func hasDisjointWhitespaceExit(_ repetition: RegexRepeat, on path: RegexPath) -> Bool {
        guard acceleratesStructureRepetitions, repetition.canExpand, repetition.depth < 252,
            case .characterClass("s", false, let ranges) = repetition.child, ranges.isEmpty,
            case .node(var following, let depth)? = path.pending.last, depth < 253
        else {
            return false
        }
        if case .flags(_, _, _, let child) = following {
            following = child
        }
        // ASCII 可见字面不与任何空白的大小写折叠值重叠。
        guard case .literal(let unit) = following, (0x21...0x7E).contains(unit) else {
            return false
        }
        return true
    }

    /// 业务作用：在不改变原捕获和范围的前提下，为已证明的空白续接寻找唯一可能的退出位置。
    /// 参数说明:
    /// - repetition: 当前重复的次数和上下限。
    /// - state: 原搜索路径状态。
    /// 返回：满足最低次数时推进到可进入后继的位置，否则保持当前路径失败。
    mutating func consumeWhitespace(toExitOf repetition: RegexRepeat, state: inout MatchState) throws -> Bool {
        var position = state.position
        var count = repetition.count
        while position < inputEnd, count < repetition.maximum {
            try checkpoint()
            guard let scalar = Unicode.Scalar(input[position]), CharacterSet.whitespacesAndNewlines.contains(scalar) else {
                break
            }
            position += 1
            count += 1
        }
        guard count >= repetition.minimum else {
            return false
        }
        state.position = position
        return true
    }

    /// 业务作用：只有懒惰全字符重复紧接必须先通过行首的正向断言时，才能省去失败端点的调度。
    /// 参数说明:
    /// - repetition: 当前已进入执行的正则重复。
    /// - path: 当前路径的原始位置、模式及待执行续接。
    /// 返回：断言行首的真实多行模式；有其它作用、深度不足或无法证明时为空。
    func anchoredExit(of repetition: RegexRepeat, on path: RegexPath) -> Bool? {
        guard acceleratesStructureRepetitions, path.state.dot, !repetition.greedy, repetition.canExpand,
            repetition.count >= repetition.minimum, repetition.depth < 252,
            case .any = repetition.child,
            case .node(var following, let depth)? = path.pending.last, depth < 250
        else {
            return nil
        }
        var multiline = path.state.multiline
        if case .flags(_, _, let flag, let child) = following {
            multiline = flag ?? multiline
            following = child
        }
        guard case .assertion(var prefix, true, nil) = following else {
            return nil
        }
        if case .sequence(let children) = prefix, let first = children.first {
            prefix = first
        }
        if case .flags(_, _, let flag, let child) = prefix {
            multiline = flag ?? multiline
            prefix = child
        }
        guard case .anchor("^") = prefix else {
            return nil
        }
        return multiline
    }

    /// 业务作用：按当前范围找到下一个能进入此断言的完整位置，仍使用真实 UTF-16 计数。
    /// 参数说明:
    /// - state: 原搜索路径，捕获、起点与局部模式保持原值。
    /// - expansion: 该次重复尚可消费的 UTF-16 单元上限。
    /// - multiline: 已证明的实际断言行首模式。
    /// 返回：成功时推进位置并交回消费量。到目标末尾或重复上限仍无端点时为空。
    mutating func advanceToAnchoredExit(
        state: inout MatchState, expansion: Int, multiline: Bool
    ) throws -> Int? {
        let start = state.position
        var position = start
        let required = RegexRequiredStart.lineStart(multiline: multiline)
        while !admits(required, at: position) {
            guard position < inputEnd, position - start < expansion else {
                return nil
            }
            // 扫描的每个原单元仍计入同一执行预算，丢失搜索权限时不能继续向远端检查。
            try checkpoint()
            position += 1
        }
        state.position = position
        return position - start
    }

    /// 业务作用：将重复的扩展与退出路径按贪婪或懒惰优先级压入回溯栈，不预先枚举全部结果。
    /// 参数说明:
    /// - repetition: 当前次数、上下限、子表达式及扩展资格。
    /// - path: 当前优先执行的路径，完成后继续其外层表达式。
    /// - choices: 仅在当前路径失败时再尝试的候选。
    /// 返回：必需次数不足时安排子表达式，否则保留有序退出；空成功不无限重复。
    mutating func scheduleRepeat(_ repetition: RegexRepeat, path: inout RegexPath, choices: inout [RegexPath])
        throws
    {
        let expand = repetition.canExpand && repetition.count < repetition.maximum
        let accept = repetition.count >= repetition.minimum
        if accept {
            if expand {
                if repetition.greedy {
                    try fork([], from: path, into: &choices)
                    try push(.repeated(repetition, path.state.position), onto: &path)
                    try push(.node(repetition.child, repetition.depth + 1), onto: &path)
                }
                else {
                    try fork(
                        [
                            .repeated(repetition, path.state.position),
                            .node(repetition.child, repetition.depth + 1),
                        ],
                        from: path,
                        into: &choices
                    )
                }
            }
        }
        else {
            try push(.repeated(repetition, path.state.position), onto: &path)
            try push(.node(repetition.child, repetition.depth + 1), onto: &path)
        }
    }
}
