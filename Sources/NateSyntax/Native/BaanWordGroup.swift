struct BaanWordGroup {
    private struct Infix {
        let prefix: [UInt8]
        let suffix: [UInt8]
    }

    let hasSection: Bool
    let hasAbridged: Bool
    private let exact: Set<[UInt8]>
    private let trailing: [[UInt8]]
    private let infixByFirst: [UInt8: [Infix]]

    /// 业务作用：保留 BaanC 每一组的冒号及缩写语义，并按首字节限制同组候选。
    /// 参数说明:
    /// - words: 当前固定语言资源中的一组完整原词。
    /// 返回：可进行原字节精确、后缀及中间任意段查询的固定索引。
    init(_ words: [String]) {
        hasSection = words.contains { $0.utf8.contains(58) }
        hasAbridged = words.contains { $0.utf8.contains(126) }
        var exact: Set<[UInt8]> = []
        var trailing: [[UInt8]] = []
        var infixByFirst: [UInt8: [Infix]] = [:]
        for word in words {
            let bytes = Array(word.utf8)
            if let marker = bytes.firstIndex(of: 126), let first = bytes.first {
                if marker == 0 {
                    trailing.append(Array(bytes.dropFirst()))
                }
                else {
                    infixByFirst[first, default: []].append(
                        Infix(prefix: Array(bytes[..<marker]), suffix: Array(bytes[(marker + 1)...]))
                    )
                }
            }
            else {
                exact.insert(bytes)
            }
        }
        self.exact = exact
        self.trailing = trailing
        self.infixByFirst = infixByFirst
    }

    /// 业务作用：缩写组只允许原始前后缀同时成立，词中段长度不能借用不属于词元的字节。
    /// 参数说明:
    /// - word: 已由同一词法确认且包含可用冒号的原字节候选。
    /// - budget: 当前整个词法准备的共同额度。
    /// 返回：同组实际词元匹配时为真，候选总工作量失效时抛错。
    func matches(_ word: [UInt8], budget: inout ANSILexingBudget) throws -> Bool {
        try budget.consume()
        if exact.contains(word) {
            return true
        }
        if let first = word.first, let patterns = infixByFirst[first] {
            for pattern in patterns {
                try budget.consume()
                if word.count >= pattern.prefix.count + pattern.suffix.count,
                    word.starts(with: pattern.prefix),
                    word.suffix(pattern.suffix.count).elementsEqual(pattern.suffix)
                {
                    return true
                }
            }
        }
        for suffix in trailing {
            try budget.consume()
            if word.count >= suffix.count && word.suffix(suffix.count).elementsEqual(suffix) {
                return true
            }
        }
        return false
    }
}
