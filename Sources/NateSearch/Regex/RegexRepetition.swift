import Foundation
import NateCore

enum RegexRepeatUnit {
    case whitespace
    case word
}

extension CancellableMatcher {
    private enum RepeatExit {
        case optional
        case required
        case unknown
    }

    /// 业务作用：确定无捕获的字符类重复是否具有唯一可行的退出位置。
    /// 参数说明:
    /// - repetition: 候选路径上的字符类重复。
    /// - path: 原状态及实际待执行的后继。
    /// 返回：续接必先消费该类之外的字符时返回可扫描的类，其它表达式走原回溯。
    func exclusiveRepeatUnit(_ repetition: RegexRepeat, on path: RegexPath) -> RegexRepeatUnit? {
        guard reducesStructureBacktracking, repetition.canExpand, repetition.depth < 244,
            case .characterClass(let kind, false, let ranges) = repetition.child, ranges.isEmpty
        else {
            return nil
        }
        if kind == "s" {
            guard case .node(var following, let depth)? = path.pending.last, depth < 253 else {
                return nil
            }
            if case .flags(_, _, _, let child) = following {
                following = child
            }
            // ASCII 可见字面不与任何空白的大小写折叠值重叠。
            guard case .literal(let unit) = following, (0x21...0x7E).contains(unit) else {
                return nil
            }
            return .whitespace
        }
        guard kind == "w" else {
            return nil
        }
        var visits = 18
        for next in path.pending.reversed().prefix(8) {
            switch next {
            case .capture, .modes:
                continue
            case .node(let node, let depth):
                guard depth < 238 else {
                    return nil
                }
                switch wordExit(node, visits: &visits) {
                case .required: return .word
                case .optional: continue
                case .unknown: return nil
                }
            default: return nil
            }
        }
        return nil
    }

    /// 业务作用：验证续接在进入任何控制分支前只能消费非单词字符，或显式交回后续检查。
    /// 参数说明:
    /// - node: 当前路径上按原顺序出现的语法节点。
    /// - visits: 此候选共享的证明节点数。
    /// 返回：消费必需、可以为空或无法证明。模式、控制动词和断言存在不确定性时保守退回。
    private func wordExit(_ node: RegexNode, visits: inout Int) -> RepeatExit {
        guard visits > 0 else {
            return .unknown
        }
        visits -= 1
        switch node {
        case .empty, .directive:
            return .optional
        case .literal(let unit):
            return unit < 128 && !word(unit) ? .required : .unknown
        case .characterClass("s", false, let ranges) where ranges.isEmpty:
            return .required
        case .capture(_, let child), .flags(_, _, _, let child):
            return wordExit(child, visits: &visits)
        case .sequence(let nodes):
            for child in nodes {
                let result = wordExit(child, visits: &visits)
                if result != .optional {
                    return result
                }
            }
            return .optional
        case .repeatNode(let child, let minimum, let maximum, _, _):
            if maximum == 0 {
                return .optional
            }
            let result = wordExit(child, visits: &visits)
            return minimum == 0 && result == .required ? .optional : result
        default:
            return .unknown
        }
    }

    /// 业务作用：按实际字符类扫描，使完整续接从唯一可能匹配的边界开始。
    /// 参数说明:
    /// - unit: 续接已证明可直接扫描的基本字符类。
    /// - repetition: 当前重复的次数和上下限。
    /// - state: 原搜索路径状态。
    /// 返回：满足最低次数时推进到可进入后继的位置，否则保持当前路径失败。
    mutating func consumeUnits(_ unit: RegexRepeatUnit, toExitOf repetition: RegexRepeat, state: inout MatchState)
        throws -> Bool
    {
        var position = state.position
        var count = repetition.count
        while position < inputEnd, count < repetition.maximum {
            try checkpoint()
            let current = input[position]
            let allowed: Bool
            switch unit {
            case .whitespace:
                allowed = Unicode.Scalar(current).map(CharacterSet.whitespacesAndNewlines.contains) == true
            case .word:
                allowed = word(current)
            }
            guard allowed else {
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
        guard reducesStructureBacktracking, path.state.dot, !repetition.greedy, repetition.canExpand,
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
