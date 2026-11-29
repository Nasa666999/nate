enum RegexRequiredStart: Sendable, Equatable {
    case literal(UInt16, sensitive: Bool)
    case lineStart(multiline: Bool)

    /// 业务作用：证明结构规则在进入回溯前必经的首个条件，跳过不可能产生结果的候选。
    /// 参数说明:
    /// - node: 从解析树得到的当前前缀。
    /// - sensitive: 进入此节点时的初始大小写模式。
    /// - multiline: 进入此节点时的初始多行模式。
    /// 返回：全部路径共有且必经的条件；空路径、控制动词或证据不足时为空。
    static func proven(
        in node: RegexNode,
        sensitive: Bool,
        multiline: Bool = true
    ) -> Self? {
        var remaining = 128
        return prove(node, sensitive: sensitive, multiline: multiline, remaining: &remaining)
    }

    /// 业务作用：沿不会改变匹配位置及重启控制的表达式前缀提取条件，限制证明成本。
    /// 参数说明:
    /// - node: 当前前缀节点，已经由正式解析器核对语法。
    /// - sensitive: 当前大小写模式。
    /// - multiline: 当前多行模式。
    /// - remaining: 全部前缀分支共用的剩余证明节点数。
    /// 返回：必经的字面或行起点。任一未知分支或额度用尽时保留完整候选搜索。
    private static func prove(
        _ node: RegexNode,
        sensitive: Bool,
        multiline: Bool,
        remaining: inout Int
    ) -> Self? {
        guard remaining > 0 else {
            return nil
        }
        remaining -= 1
        switch node {
        case .literal(let unit):
            return .literal(unit, sensitive: sensitive)
        case .anchor("^"):
            return .lineStart(multiline: multiline)
        case .sequence(let children):
            guard let first = children.first else {
                return nil
            }
            return prove(first, sensitive: sensitive, multiline: multiline, remaining: &remaining)
        case .alternate(let children), .resetAlternate(let children):
            guard let first = children.first,
                let required = prove(first, sensitive: sensitive, multiline: multiline, remaining: &remaining)
            else {
                return nil
            }
            for child in children.dropFirst() {
                // 任一分支能从其它位置开始时仍须执行原回溯，保持分支及重启语义。
                guard prove(child, sensitive: sensitive, multiline: multiline, remaining: &remaining) == required
                else {
                    return nil
                }
            }
            return required
        case .capture(_, let child):
            return prove(child, sensitive: sensitive, multiline: multiline, remaining: &remaining)
        case .flags(let localSensitive, _, let localMultiline, let child):
            return prove(
                child,
                sensitive: localSensitive ?? sensitive,
                multiline: localMultiline ?? multiline,
                remaining: &remaining
            )
        default:
            return nil
        }
    }
}

extension CancellableMatcher {
    /// 业务作用：明确以字面开头的结构分支可以先检查该字形，免去分配必然失败的续接。
    /// 参数说明:
    /// - node: 即将按原有优先级进入的表达式分支。
    /// - state: 不可变起点及实际大小写模式。
    /// - depth: 分支在当前回溯路径中的深度。
    /// 返回：首字面不可能匹配时为假。遇到其它前缀或临近深度门禁时交回原执行路径。
    func admitsStructureBranch(_ node: RegexNode, state: MatchState, depth: Int) -> Bool {
        guard reducesStructureBacktracking, depth < 253 else {
            return true
        }
        var prefix = node
        var sensitive = state.sensitive
        if case .sequence(let children) = prefix, let first = children.first {
            prefix = first
        }
        if case .flags(let flag, _, _, let child) = prefix {
            sensitive = flag ?? sensitive
            prefix = child
        }
        if case .literal(let unit) = prefix {
            return admits(.literal(unit, sensitive: sensitive), at: state.position)
        }
        return true
    }

    /// 业务作用：在当前目标范围复验结构规则共有的首条件，保留原扫描起点和完整匹配状态。
    /// 参数说明:
    /// - required: 已从完整规则证明的必要条件。
    /// - position: UTF-16 候选位置，条件使用原始上下文终点。
    /// 返回：候选可能通过首条件时为真；实际匹配仍由回溯执行器完成。
    func admits(_ required: RegexRequiredStart, at position: Int) -> Bool {
        switch required {
        case .literal(let unit, let sensitive):
            return position < inputEnd && equal(input[position], unit, sensitive: sensitive)
        case .lineStart(let multiline):
            let before = position > 0 ? input[position - 1] : nil
            let after = position < inputEnd ? input[position] : nil
            return Self.isLineStart(position, before: before, after: after, multiline: multiline)
        }
    }
}
