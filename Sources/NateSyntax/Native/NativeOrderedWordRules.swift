import Foundation

struct NativeOrderedWordRules: Sendable {
    private struct Specification: Encodable {
        let language: String
        let words: [[String]]
        let styles: [String: LanguageTokenStyle]
    }

    private struct WordGroup {
        let spellings: Set<[UInt8]>
        let prefixes: Set<[UInt8]>
        let prefixLengths: [Int]

        /// 业务作用：从一个已验证的词表准备原字节精确查询和前缀查询。
        /// 参数说明:
        /// - words: 一个完整且保留原始拼写的资源组。
        /// - comparisonBytes: 对应词法器能交给词表比较的最大实际名称字节数。
        /// - lowercasesASCII: 原生载入词表时将 ASCII 字母折叠为小写时为真。
        /// 返回：前缀长度按实际词表占用建立，超过原生比较容量的候选不参与查询。
        init(_ words: [String], comparisonBytes: Int, lowercasesASCII: Bool) {
            let normalized = words.map { word in
                lowercasesASCII ? word.utf8.map(NativeBasicCharacters.lowercase) : Array(word.utf8)
            }
            spellings = Set(normalized.filter { $0.count <= comparisonBytes })
            prefixes = Set(
                normalized.lazy.filter { $0.first == 94 && $0.count <= comparisonBytes + 1 }.map {
                    Array($0.dropFirst())
                }
            )
            prefixLengths = Set(prefixes.map(\.count)).sorted()
        }

        /// 业务作用：在单一有序组内为字面拼写或前缀提供完整分类依据。
        /// 参数说明:
        /// - word: 已按当前词法比较规则归一的原字节名称。
        /// - acceptsPrefixes: 此组允许使用原生前缀语义时为真。
        /// - budget: 文件词法和词表查询的共同额度。
        /// 返回：组内有精确或前缀匹配时为真，额度失效则中止扫描。
        func contains(
            _ word: [UInt8],
            acceptsPrefixes: Bool = true,
            budget: inout ANSILexingBudget
        ) throws -> Bool {
            try budget.consume()
            if spellings.contains(word) {
                return true
            }
            guard acceptsPrefixes else {
                return false
            }
            for length in prefixLengths {
                try budget.consume()
                if length > word.count {
                    break
                }
                if prefixes.contains(Array(word.prefix(length))) {
                    return true
                }
            }
            return false
        }
    }

    let identity: Data
    let styles: [String: LanguageTokenStyle]
    private let groups: [WordGroup]
    private let baanGroups: [BaanWordGroup]?
    private let comparisonBytes: Int

    /// 业务作用：把原生词表优先级和完整样式固定到同一分析，配置变化后拒绝复用旧状态。
    /// 参数说明:
    /// - language: 正文选择的完整语言资源。
    /// - identifier: 该词法器可接受的实际语言身份。
    /// - channels: 按实际原生优先级给出的完整词表组。
    /// - styleIDs: 识别全部合法类别所需的数字样式。
    /// - comparisonBytes: 该语言词法器原始比较缓冲区可用字节数。
    /// - lowercasesASCII: 词表载入需要按原生规则折叠 ASCII 大小写时为真。
    /// - deadline: 词表准备和源字节扫描的共同截止。
    /// 返回：至多 65536 个词、4 MiB 原字段及 8 MiB 编码的规则；资源缺失、超量或取消时为空。
    init?(
        language: LanguageDefinition,
        identifier: String,
        channels: [String],
        styleIDs: some Sequence<Int>,
        comparisonBytes: Int = 99,
        lowercasesASCII: Bool = false,
        deadline: ContinuousClock.Instant
    ) {
        guard language.id == identifier, let source = language.keywordGroups,
            let styles = language.lexicalStyles, styles.count <= 256,
            styleIDs.allSatisfy({ styles[String($0)] != nil }),
            (1...1_048_576).contains(comparisonBytes),
            !Task.isCancelled, ContinuousClock.now < deadline
        else {
            return nil
        }
        let words = channels.compactMap { source[$0] }
        guard words.count == channels.count else {
            return nil
        }
        var countRemaining = 65_536
        for group in words {
            guard group.count <= countRemaining else {
                return nil
            }
            countRemaining -= group.count
        }
        // 先核对实际源字段的上限，再分配词表索引和身份编码，避免草稿的着色设置提前消耗无界内存。
        var bytesRemaining = 4 * 1024 * 1024
        for word in words.joined() {
            let count = word.utf8.count
            guard count > 0, count <= bytesRemaining, !word.utf8.contains(where: { $0 <= 32 }),
                !Task.isCancelled, ContinuousClock.now < deadline
            else {
                return nil
            }
            bytesRemaining -= count
        }
        for (name, style) in styles {
            guard name.utf8.count <= 32 else {
                return nil
            }
            for value in [name, style.foreground ?? "", style.background ?? ""] {
                let count = value.utf8.count
                guard count <= bytesRemaining else {
                    return nil
                }
                bytesRemaining -= count
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard
            let identity = try? encoder.encode(
                Specification(language: identifier, words: words, styles: styles)
            ),
            identity.count <= 8 * 1024 * 1024, !Task.isCancelled, ContinuousClock.now < deadline
        else {
            return nil
        }
        self.identity = identity
        self.styles = styles
        self.comparisonBytes = comparisonBytes
        groups = words.map {
            WordGroup($0, comparisonBytes: comparisonBytes, lowercasesASCII: lowercasesASCII)
        }
        baanGroups = identifier == "baanc" ? words.map(BaanWordGroup.init) : nil
        guard !Task.isCancelled, ContinuousClock.now < deadline else {
            return nil
        }
    }

    /// 业务作用：按原生名称容量和默认 ASCII 大小写规则查询各组，先命中的词表决定样式。
    /// 参数说明:
    /// - bytes: 完整原词元，可以跨当前语言已经确认的物理续行。
    /// - budget: 按原字节分类所处的共同额度。
    /// 返回：首个实际命中的组位置或空值；词元的完整正文仍使用原字节。
    func matchingGroup(for bytes: ArraySlice<UInt8>, budget: inout ANSILexingBudget) throws -> Int? {
        let word = bytes.prefix(comparisonBytes).prefix(while: { $0 != 0 }).map { byte in
            (65...90).contains(byte) ? byte + 32 : byte
        }
        for (position, group) in groups.enumerated() {
            if try group.contains(word, budget: &budget) {
                return position
            }
        }
        return nil
    }

    /// 业务作用：为各词法列分别查询原生词表，保留源名称的 ASCII 大小写。
    /// 参数说明:
    /// - bytes: 原字节名称，调用方已移除不参与查询的语法前缀。
    /// - position: 当前语法区域对应的词表次序。
    /// - acceptsPrefixes: 当前组为支持前缀的原生词表时为真，精确用户标识符组为假。
    /// - budget: 分类及词表查找的共同额度。
    /// 返回：实际组内匹配为真，额度失效时抛错。
    func contains(
        _ bytes: ArraySlice<UInt8>,
        in position: Int,
        acceptsPrefixes: Bool = true,
        budget: inout ANSILexingBudget
    ) throws -> Bool {
        let word = Array(bytes.prefix(comparisonBytes).prefix(while: { $0 != 0 }))
        return try groups[position].contains(word, acceptsPrefixes: acceptsPrefixes, budget: &budget)
    }

    /// 业务作用：将 BaanC 词元交给有序词表，冒号和缩写只在确实声明相应规则的组内生效。
    /// 参数说明:
    /// - word: 已从完整词元取得的有界小写 ASCII 原字节。
    /// - position: 正在查询的实际词表组。
    /// - followedByColon: 源词元的下一个原字节是冒号时为真。
    /// - budget: 原文、词表和投影的共同工作额度。
    /// 返回：当前组真实匹配时为真，普通前缀及缩写分别沿原生规则处理。
    func containsBaan(
        _ word: [UInt8],
        in position: Int,
        followedByColon: Bool,
        budget: inout ANSILexingBudget
    ) throws -> Bool {
        guard let group = baanGroups?[position] else {
            return false
        }
        var candidate = word
        if group.hasSection, followedByColon, candidate.count < comparisonBytes {
            candidate.append(58)
        }
        if group.hasAbridged {
            return try group.matches(candidate, budget: &budget)
        }
        return try groups[position].contains(candidate, budget: &budget)
    }
}
