import NateCore

struct RegexCollatedRange: Sendable {
    let lower: RegexCollatingElement
    let upper: RegexCollatingElement
}

struct RegexCollatedSet: Sendable {
    let singles: [RegexCollatingElement]
    let ranges: [RegexCollatedRange]
    let primary: Set<UInt16>
    let kinds: String
    let inverted: Bool
    let hasDigraphs: Bool
}

extension CancellableMatcher {
    /// 业务作用：匹配含排序元素的集合，按原生顺序先确认单项，再核对范围、等价类和字符属性。
    /// 参数说明:
    /// - set: 编译完成的排序元素、范围、等价类及集合否定标志。
    /// - state: 当前输入位置与局部大小写模式。
    /// 返回：真实命中时消费一个或两个 UTF-16 单位。范围、执行额度或否定判断不允许时不消费正文。
    mutating func consumeCollatedSet(_ set: RegexCollatedSet, _ state: MatchState) throws -> MatchState? {
        guard state.position < inputEnd else {
            return nil
        }
        let unit = RegexCollatingElement.translated(input[state.position], sensitive: state.sensitive)
        var next = state
        for entry in set.singles {
            try checkpoint()
            guard unit == RegexCollatingElement.translated(entry.first, sensitive: state.sensitive) else {
                continue
            }
            let length: Int
            if let second = entry.second {
                // 双单位词元需要完整源范围，选区结束处不得借用额外正文证明命中。
                guard state.position + 1 < inputEnd,
                    RegexCollatingElement.translated(input[state.position + 1], sensitive: state.sensitive)
                        == RegexCollatingElement.translated(second, sensitive: state.sensitive)
                else {
                    continue
                }
                length = 2
            }
            else {
                length = 1
            }
            next.position += length
            return set.inverted ? nil : next
        }
        let key = UInt32(unit) << 16
        var matches = false
        for range in set.ranges {
            try checkpoint()
            let lower = range.lower.order(sensitive: state.sensitive)
            let upper = range.upper.order(sensitive: state.sensitive)
            if lower <= key, key <= upper {
                matches = true
                break
            }
        }
        if !matches, !set.primary.isEmpty {
            try checkpoint()
            matches = set.primary.contains(RegexCollatingElement.translated(unit, sensitive: false))
        }
        if !matches {
            for kind in set.kinds {
                try checkpoint()
                if Self.classicCollatedKind(kind, unit: input[state.position], sensitive: state.sensitive) {
                    matches = true
                    break
                }
            }
        }
        guard matches != set.inverted else {
            return nil
        }
        next.position += 1
        return next
    }

    /// 业务作用：在固定排序集合中按同一经典地区分类字符属性，旧普通字符类继续执行自身规则。
    /// 参数说明:
    /// - kind: 已解析的原生字符属性，小写表示成员，大写表示否定。
    /// - unit: 当前原始 UTF-16 单位。
    /// - sensitive: 大小写模式是否区分大小写属性。
    /// 返回：该属性对当前排序元素成立时为真。
    private static func classicCollatedKind(_ kind: Character, unit: UInt16, sensitive: Bool) -> Bool {
        guard let code = kind.asciiValue else {
            return false
        }
        let negative = (65...90).contains(code)
        let lower = (97...122).contains(unit)
        let upper = (65...90).contains(unit)
        let alpha = lower || upper
        let digit = (48...57).contains(unit)
        let space = unit == 32 || (9...13).contains(unit)
        let vertical = unit == 11 || isLineSeparator(unit)
        let member: Bool
        switch code | 32 {
        case 97: member = alpha
        case 99: member = unit < 32 || unit == 127
        case 100: member = digit
        case 103: member = (33...126).contains(unit)
        case 104: member = space && !vertical
        case 108: member = sensitive ? lower : alpha
        case 110: member = alpha || digit
        case 111: member = unit >= 256
        case 112: member = (32...126).contains(unit)
        case 113: member = (33...126).contains(unit) && !alpha && !digit
        case 115: member = space
        case 116: member = space && !isLineSeparator(unit)
        case 117: member = sensitive ? upper : alpha
        case 118: member = vertical
        case 119: member = alpha || digit || unit == 95
        case 120: member = digit || (65...70).contains(unit) || (97...102).contains(unit)
        default: return false
        }
        return member != negative
    }
}
