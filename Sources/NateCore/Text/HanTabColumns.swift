import Foundation

public struct HanTabColumns: Sendable {
    public static let maximumAdjacentScriptContext = 1024

    public struct AdjacentScriptCoverage: Sendable, Equatable {
        private let koreanIdeographs: Set<UInt16>
        let includesExtensionA: Bool

        /// 业务作用：固定原生韩文级联实际拥有的汉字字形，混排上下文沿此证据复用同一宽度。
        /// 参数说明:
        /// - koreanIdeographs: 原生字体已验证属于韩文级联并确认为同一字距的汉字集合。
        /// - includesExtensionA: 实际汉字字体已独立取得扩展 A 的完整等宽资格时为真。
        /// 返回：保存不可变字形归属。未列入集合的汉字继续采用原生汉字字体。
        public init(koreanIdeographs: Set<UInt16>, includesExtensionA: Bool) {
            self.koreanIdeographs = koreanIdeographs
            self.includesExtensionA = includesExtensionA
        }

        /// 业务作用：韩文先导的连续字形段优先使用实际可用的韩文字体。
        /// 参数说明:
        /// - value: 完整的 UTF-16 单元，已确认属于汉字。
        /// 返回：真实韩文级联字体已有该等宽汉字时为真。
        func usesKoreanAdvance(for value: UInt16) -> Bool {
            koreanIdeographs.contains(value)
        }

        /// 业务作用：相邻混排的级联证据覆盖完整汉字及韩文范围，按原字粒度排除标点和未知字体。
        /// 参数说明:
        /// - value: 完整可直接比较的 UTF-16 单元。
        /// 返回：已确认存在于独立汉字字体和混排验证类别时为真。
        func containsIdeograph(_ value: UInt16) -> Bool {
            (0x4E00...0x9FFF).contains(value) || includesExtensionA && (0x3400...0x4DBF).contains(value)
        }
    }

    public struct Metrics: Sendable, Equatable {
        public let asciiAdvance: Double
        public let hanAdvance: Double
        public let tabWidth: Int
        public let hangulAdvance: Double?

        /// 业务作用：把同一字体配置下的实际窄字距、全角步距和真实 Tab 网格绑定到完整原文。
        /// 参数说明:
        /// - asciiAdvance: 当前字体实测的一个普通 ASCII 的横向距离。
        /// - hanAdvance: 当前级联字体实测的一个全角字形或希伯来字母横向距离。
        /// - tabWidth: 当前语言实际配置的 Tab 列数。
        /// - hangulAdvance: 只有汉字和韩文均取得独立实际字体资格时提供的预组韩文步距。
        /// 返回：全部实际步距与制表间隔均有限且适合最大正文时建立度量。
        public init?(asciiAdvance: Double, hanAdvance: Double, tabWidth: Int, hangulAdvance: Double? = nil) {
            guard (0.015625...4096).contains(asciiAdvance), (0.015625...4096).contains(hanAdvance),
                (1...32).contains(tabWidth),
                hangulAdvance.map({ (0.015625...4096).contains($0) }) ?? true
            else {
                return nil
            }
            self.asciiAdvance = asciiAdvance
            self.hanAdvance = hanAdvance
            self.tabWidth = tabWidth
            self.hangulAdvance = hangulAdvance
        }

        /// 业务作用：原生窗口满足当前语言制表停靠的同一完整坐标格。
        /// 参数说明: 无。
        /// 返回：实际原生 Tab 距离。
        public var interval: Double {
            Double(tabWidth) * asciiAdvance
        }

        /// 业务作用：原生软换行窗口按同一制表距离复验每条视觉行的实际末尾。
        /// 参数说明:
        /// - units: 从视觉行首读取的有界原始 UTF-16 字符。
        /// - usesHangulFont: 第二字距采用当前索引证明的预组韩文步距时为真。
        /// - containsCombining: 视觉行来自已完整确认的窄字形与汉字混排，附标宽度由基字母承担。
        /// 返回：实际行首到行尾的距离，出现超出同源字形资格的原文时为空。
        public func visualWidth(
            of units: String.UTF16View,
            usesHangulFont: Bool = false,
            containsCombining: Bool = false
        ) -> Double? {
            guard units.count <= ASCIIWordWrapIndex.maximumRowBytes else {
                return nil
            }
            var cursor = Cursor()
            for unit in units {
                if unit == 9 {
                    cursor.advance(9, using: self)
                }
                else if (32...126).contains(unit)
                    || !usesHangulFont && hangulAdvance == nil
                        && (PlainNarrowUnicodeLine.contains(unit) || (0x1E00...0x1EFF).contains(unit))
                {
                    cursor.addASCII(1)
                }
                else if usesHangulFont ? PlainHanLine.isHangulSyllable(unit) : PlainHanLine.usesHanFont(unit)
                {
                    cursor.addHan()
                }
                else if hangulAdvance != nil, PlainHanLine.isHangulSyllable(unit) {
                    cursor.addHan(measuredAsHangul: true)
                }
                else if containsCombining, !usesHangulFont, hangulAdvance == nil,
                    (0x0300...0x036F).contains(unit)
                {
                    cursor.addCombiningMark()
                }
                else {
                    return nil
                }
            }
            return cursor.distance(using: self)
        }

        /// 业务作用：以当前视觉行的右端为制表原点复验希伯来文原生窗口的横向范围。
        /// 参数说明:
        /// - units: 一条完整视觉行中的希伯来字母、普通空格、可选附标、ASCII 文字与真实 Tab。
        /// - permitsSingleMarks: 已证明允许基字母后附着一个希伯来附标时为真。
        /// - permitsDoubleMarks: 已证明允许基字母后最多附着两个希伯来附标时为真。
        /// - permitsASCIIWords: 同一字体已确认混排时拉丁字母和数字与空格等宽。
        /// 返回：当前右端至真实行末的像素距离；词形或范围不受支持时为空。
        public func hebrewVisualWidth(
            of units: some Collection<UInt16>,
            permitsSingleMarks: Bool = false,
            permitsDoubleMarks: Bool = false,
            permitsASCIIWords: Bool = false
        ) -> Double? {
            guard units.count <= ASCIIWordWrapIndex.maximumRowBytes else {
                return nil
            }
            var cursor = Cursor()
            let markLimit = permitsDoubleMarks ? 2 : (permitsSingleMarks ? 1 : 0)
            var remaining = 0
            for unit in units {
                switch unit {
                case 9:
                    cursor.advance(9, using: self, hebrew: true)
                    remaining = 0
                case 32:
                    cursor.addASCII(1)
                    remaining = 0
                case 48...57, 65...90, 97...122:
                    guard permitsASCIIWords else {
                        return nil
                    }
                    cursor.addASCII(1)
                    remaining = 0
                case 0x05D0...0x05EA:
                    cursor.addHan(byteCount: 2)
                    remaining = markLimit
                case let mark where remaining > 0 && PlainHebrewLine.isMark(mark):
                    cursor.addCombiningMark()
                    remaining -= 1
                default:
                    return nil
                }
            }
            return cursor.distance(using: self)
        }
    }

    struct Cursor: Sendable {
        var byte = 0
        var character = 0
        var logical = 0
        var tabStop = 0
        var ascii = 0
        var han = 0
        var hangul = 0
        var scriptAnchor: Int?
        var scriptRunStartsWithHangul = false

        /// 业务作用：像素从上一真实停靠位与各字形类别的数量求得，避免逐字加法在远端累积误差。
        /// 参数说明:
        /// - metrics: 当前索引及 TextKit 2 共用的已确认度量。
        /// 返回：正文行首到实际字符端点的横向距离。
        func distance(using metrics: Metrics) -> Double {
            Double(tabStop) * metrics.interval
                + Double(ascii) * metrics.asciiAdvance + Double(han) * metrics.hanAdvance
                + Double(hangul) * (metrics.hangulAdvance ?? 0)
        }

        /// 业务作用：有界窗口能沿同一整个物理行的网格继续排版，保留开始位置相对上一停靠位的偏量。
        /// 参数说明:
        /// - metrics: 当前确切的字体步距和制表规则。
        /// 返回：经过相邻网格定位的原生段落起始偏量。
        func phase(using metrics: Metrics) -> Double {
            remainder(using: metrics).truncatingRemainder(dividingBy: metrics.interval)
        }

        /// 业务作用：取得最后完整 ASCII 制表组之后的实际剩余宽度，纯 ASCII 整数列不会受浮点整除影响。
        /// 参数说明:
        /// - metrics: 当前有效的实际字形宽度及 Tab 间隔。
        /// 返回：不含已确认整组 ASCII 距离的原始宽度。
        private func remainder(using metrics: Metrics) -> Double {
            Double(ascii % metrics.tabWidth) * metrics.asciiAdvance + Double(han) * metrics.hanAdvance
                + Double(hangul) * (metrics.hangulAdvance ?? 0)
        }

        /// 业务作用：Tab 分别使用实际原生像素间距和抽象逻辑列，保持所有正文位置与原字节相互关联。
        /// 参数说明:
        /// - scalar: 已验证范围内的实际 ASCII、Tab、窄字母或全角字符首字节。
        /// - metrics: 当前明确配置及实测字体宽度。
        /// - hebrew: 双字节标量属于独立的希伯来字母并使用实测第二种步距时为真。
        /// 返回：推进一个完整字符和两个各自正确的制表坐标。
        mutating func advance(_ scalar: UInt8, using metrics: Metrics, hebrew: Bool = false) {
            if scalar != 9, scalar < 128 {
                addASCII(1)
                return
            }
            if (194...223).contains(scalar) {
                if hebrew {
                    addHan(byteCount: 2)
                }
                else {
                    addASCII(1)
                    byte += 1
                }
                return
            }
            if scalar == 0xE1 {
                // 三字节预组字母的视觉宽度与 ASCII 相同，只有原字节偏移多推进两位。
                addASCII(1)
                byte += 2
                return
            }
            if scalar == 9 {
                scriptAnchor = nil
                character += 1
                let relative = remainder(using: metrics) / metrics.interval
                tabStop += ascii / metrics.tabWidth + Int(relative.rounded(.down)) + 1
                ascii = 0
                han = 0
                hangul = 0
                byte += 1
                logical += metrics.tabWidth - logical % metrics.tabWidth
            }
            else {
                addHan()
            }
        }

        /// 业务作用：不可变树已证明的纯可打印 ASCII 区间可直接推进，长前缀无需逐字确定字符类型。
        /// 参数说明:
        /// - count: 当前已确认的连续 ASCII 数量。
        /// 返回：原字节、逻辑列与像素计数共享相同前缀。
        mutating func addASCII(_ count: Int) {
            scriptAnchor = nil
            character += count
            ascii += count
            byte += count
            logical += count
        }

        /// 业务作用：宽字形只占一个逻辑列，同时按已经验证的字体独立累计实际距离。
        /// 参数说明:
        /// - byteCount: 当前字形的完整原始 UTF-8 字节数。
        /// - utf16Count: 当前完整字形占用的 UTF-16 单元数。
        /// - measuredAsHangul: 当前混排行内已经被确认为采用独立韩文字距的预组音节。
        /// 返回：随后续真实 Tab 共同参与计算的横坐标前缀。
        mutating func addHan(byteCount: Int = 3, utf16Count: Int = 1, measuredAsHangul: Bool = false) {
            character += utf16Count
            if measuredAsHangul {
                hangul += 1
            }
            else {
                han += 1
            }
            byte += byteCount
            logical += 1
        }

        /// 业务作用：在制表和像素坐标中保持附标与原基字母共享同一个完整字形簇。
        /// 参数说明: 无。
        /// 返回：推进原字节和 UTF-16 端点，逻辑列与像素距离沿用基字母。
        mutating func addCombiningMark() {
            character += 1
            byte += 2
        }

        /// 业务作用：从已验证的原始索引块恢复字形列，保留组合内部零增量的真实坐标。
        /// 参数说明:
        /// - bytes: 已验证的当前稀疏索引块。
        /// - index: 块内的完整标量起点。
        /// - metrics: 当前语言和字体的真实制表度量。
        /// - hebrew: 当前索引是否用希伯来字形作为第二种宽度。
        /// - mixedCombining: 当前原文已单独验证拉丁、希腊和西里尔附标时为真。
        /// - adjacent: 当前字体已确认的相邻汉字与韩文级联资格。
        /// 返回：推进一个真实字符；附标只推进原文端点。
        mutating func advance(
            in bytes: [UInt8],
            at index: Int,
            using metrics: Metrics,
            hebrew: Bool,
            mixedCombining: Bool = false,
            adjacent: AdjacentScriptCoverage? = nil
        ) {
            if bytes[index] == 0xF0, index + 3 < bytes.count {
                // 四字节标量只来自已确认表情。肤色属于前一个完整字形，像素和编辑列都沿原基字保留。
                if bytes[index + 2] == EmoticonSkinTone.modifierThirdByte {
                    byte += 4
                    character += 2
                }
                else {
                    addHan(byteCount: 4, utf16Count: 2)
                }
            }
            else if index + 1 < bytes.count,
                hebrew && PlainHebrewLine.mark(bytes[index], following: bytes[index + 1]) != nil
                    || mixedCombining && PlainCombiningLine.isMarkLead(bytes[index])
            {
                addCombiningMark()
            }
            else if metrics.hangulAdvance != nil, (224...239).contains(bytes[index]), index + 2 < bytes.count
            {
                let value =
                    UInt16(bytes[index] & 15) << 12 | UInt16(bytes[index + 1] & 63) << 6
                    | UInt16(bytes[index + 2] & 63)
                let syllable = PlainHanLine.isHangulSyllable(value)
                if let adjacent {
                    if scriptAnchor == nil {
                        scriptRunStartsWithHangul = syllable
                    }
                    if scriptRunStartsWithHangul == syllable {
                        scriptAnchor = character
                    }
                    addHan(
                        measuredAsHangul: syllable
                            || scriptRunStartsWithHangul && adjacent.usesKoreanAdvance(for: value)
                    )
                }
                else {
                    addHan(measuredAsHangul: syllable)
                }
            }
            else {
                advance(bytes[index], using: metrics, hebrew: hebrew)
            }
        }
    }

    public let range: ByteRange
    public let metrics: Metrics
    public let characterCount: Int
    public let logicalColumnCount: Int
    public let width: Double
    public let hasFullWidthCharacters: Bool
    public let containsExtendedIdeographs: Bool
    public let usesHangulFont: Bool
    public let containsTab: Bool
    public let usesEmoticons: Bool
    public let usesSkinToneEmoticons: Bool
    public let narrowScalars: [UInt16]
    public let hebrewMarkedPairs: [UInt32]
    public let hebrewMarkedDoubles: [UInt64]
    public let combiningLine: PlainCombiningLine?
    public let adjacentScripts: AdjacentScriptCoverage?
    private let sourceIdentity: UUID
    private let text: PieceTree
    private let checkpoints: [Cursor]
    let hebrewLetters: Bool
    private static let interval = 2048

    private enum UnsupportedText: Error {
        case scalar
    }

    private enum WideScript: Equatable {
        case han
        case hangul
    }

    /// 业务作用：在源可证、字体实测时为混合真实 Tab 的长行准备稀疏字节、像素与逻辑制表坐标。
    /// 参数说明:
    /// - source: 当前完整不可变正文。
    /// - range: 已确认的完整逻辑行范围，排除结束符。
    /// - metrics: 此视图实际测得的字体及当前语言 Tab 设置。
    /// - deadline: 所有前置尝试与本次测量共用的截止。
    /// 返回：包含受支持多字节文字和真实 Tab 的完整索引；未知文字、取消或超限不交付部分索引。
    public init?(
        text source: PieceTree,
        range: ByteRange,
        metrics: Metrics,
        deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(5))
    ) throws {
        try self.init(
            text: source,
            range: range,
            metrics: metrics,
            permitsFullWidthCharacters: true,
            deadline: deadline
        )
    }

    /// 业务作用：把同一原文中已确认的窄组合字形、汉字和真实 Tab 绑定到两种实测步距。
    /// 参数说明:
    /// - source: 当前视图绑定的固定正文。
    /// - range: 完整逻辑行，不含原始结束符。
    /// - metrics: 真实窄字距、汉字字距及制表规则。
    /// - deadline: 原始组合和坐标建立共用的截止。
    /// 返回：可按组合边界裁剪的完整混排行索引，缺少任一类别或出现不支持的组合时为空。
    public static func mixedCombining(
        text source: PieceTree,
        range: ByteRange,
        metrics: Metrics,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        guard
            let combining = try PlainCombiningLine(
                text: source,
                range: range,
                tabWidth: metrics.tabWidth,
                requiresHan: true,
                deadline: deadline
            )
        else {
            return nil
        }
        return try Self(
            text: source,
            range: range,
            metrics: metrics,
            permitsFullWidthCharacters: true,
            permitsTablessMixedText: true,
            hebrewLetters: false,
            combiningLine: combining,
            deadline: deadline
        )
    }

    /// 业务作用：以独立韩文字距准备可打印 ASCII、预组音节与真实 Tab 的混合原生行。
    /// 参数说明:
    /// - source: 当前固定正文树。
    /// - range: 完整物理行的原字节范围，不含行尾。
    /// - metrics: 同一个实际字体配置下的基础步距、韩文字距和 Tab 宽度。
    /// - deadline: 本次测量及先前尝试共用的截止。
    /// 返回：包含预组音节和真实 Tab 的行索引；语义或容量不成立时拒绝。
    public static func hangul(
        text source: PieceTree,
        range: ByteRange,
        metrics: Metrics,
        deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(5))
    ) throws -> Self? {
        try Self(
            text: source,
            range: range,
            metrics: metrics,
            permitsFullWidthCharacters: true,
            permitsTablessMixedText: false,
            hebrewLetters: false,
            permitsHangulSyllables: true,
            deadline: deadline
        )
    }

    /// 业务作用：为由可打印 ASCII 或真实 Tab 分隔的汉字和预组韩文建立独立字体度量。
    /// 参数说明:
    /// - source: 当前固定正文树。
    /// - range: 完整的不换行原文，排除真实行尾。
    /// - metrics: 基础字体、汉字级联和韩文级联使用的三种实测宽度及独立制表规则。
    /// - deadline: 完整正文与可见原生窗口的共同截止。
    /// 返回：两种全角文字均存在并分属独立连续段时提供坐标；原文字形上下文不足时为空。
    public static func separatedHanAndHangul(
        text source: PieceTree,
        range: ByteRange,
        metrics: Metrics,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        guard metrics.hangulAdvance != nil else {
            return nil
        }
        return try Self(
            text: source,
            range: range,
            metrics: metrics,
            permitsFullWidthCharacters: true,
            permitsTablessMixedText: true,
            hebrewLetters: false,
            deadline: deadline
        )
    }

    /// 业务作用：按相邻文字段的首原字保持汉字与韩文的实际级联，远端窗口可沿同类实际字形重放。
    /// 参数说明:
    /// - source: 包含完整原逻辑行的正文树。
    /// - range: 需要有界投影且排除真实行尾的完整原字节范围。
    /// - metrics: 原生基础字体、汉字与韩文的完整步距和实际制表属性。
    /// - coverage: 仅与该原生字体及实际汉字覆盖共同有效的级联证据。
    /// - deadline: 正文验证与绘制准备共用的截止。
    /// 返回：相邻混排合法且每处均有有界级联锚点时提供原坐标，否则为空或终止。
    public static func adjacentHanAndHangul(
        text source: PieceTree,
        range: ByteRange,
        metrics: Metrics,
        coverage: AdjacentScriptCoverage,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        guard metrics.hangulAdvance != nil else {
            return nil
        }
        return try Self(
            text: source,
            range: range,
            metrics: metrics,
            permitsFullWidthCharacters: true,
            permitsTablessMixedText: true,
            hebrewLetters: false,
            adjacent: coverage,
            deadline: deadline
        )
    }

    /// 业务作用：在确认全角字体后为混排行建立原字节、逻辑列与原生宽度证据。
    /// 参数说明:
    /// - source: 当前完整不可变正文。
    /// - range: 已确认的完整逻辑行范围，排除结束符。
    /// - metrics: 此视图实际测得的字体及当前语言 Tab 设置。
    /// - permitsFullWidthCharacters: 当前字体已确认可用的全角步距时为真。
    /// - permitsTablessMixedText: 软换行可为同时含全角与预组窄字母的无 Tab 原文使用同一组字体度量。
    /// - permitsExtendedLatinWithHan: 配套的制表路径已分别确认三字节窄字母与全角字形。
    /// - deadline: 所有前置尝试与本次测量共用的截止。
    /// 返回：原文、逻辑列、实际宽度及原字符集的完整证据，任一条件缺失时返回空或终止。
    public init?(
        text source: PieceTree,
        range: ByteRange,
        metrics: Metrics,
        permitsFullWidthCharacters: Bool,
        permitsTablessMixedText: Bool = false,
        permitsExtendedLatinWithHan: Bool = false,
        deadline: ContinuousClock.Instant
    ) throws {
        try self.init(
            text: source,
            range: range,
            metrics: metrics,
            permitsFullWidthCharacters: permitsFullWidthCharacters,
            permitsTablessMixedText: permitsTablessMixedText,
            hebrewLetters: false,
            permitsExtendedLatinWithHan: permitsExtendedLatinWithHan,
            deadline: deadline
        )
    }

    /// 业务作用：为明确采用右到左方向、基本希伯来字母及真实 Tab 的整行固定逻辑列和视觉制表距离。
    /// 参数说明:
    /// - source: 当前完整不可变正文。
    /// - range: 排除物理结束符后的完整行原字节范围。
    /// - letterAdvance: 实测基本希伯来字母的横向步距。
    /// - spaceAdvance: 实测普通空格宽度，真实 Tab 使用同一制表间距。
    /// - tabWidth: 当前语言的逻辑制表宽度。
    /// - permitsSingleMarks: 当前窗口支持同一基字母后最多一个实测附标时为真。
    /// - permitsDoubleMarks: 当前窗口支持同一基字母后最多两个实测附标时为真。
    /// - permitsASCIIWords: 当前混排来源允许用窄字距显示 ASCII 字母和数字时为真。
    /// - deadline: 此行的原字节及字体资格准备共同截止。
    /// 返回：同一正文的基本字母、真实 Tab 和允许的单附标均通过时返回有界索引。
    public static func hebrew(
        text source: PieceTree,
        range: ByteRange,
        letterAdvance: Double,
        spaceAdvance: Double,
        tabWidth: Int,
        permitsSingleMarks: Bool = false,
        permitsDoubleMarks: Bool = false,
        permitsASCIIWords: Bool = false,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        guard let metrics = Metrics(asciiAdvance: spaceAdvance, hanAdvance: letterAdvance, tabWidth: tabWidth)
        else {
            return nil
        }
        return try Self(
            text: source,
            range: range,
            metrics: metrics,
            permitsFullWidthCharacters: false,
            permitsTablessMixedText: false,
            hebrewLetters: true,
            permitsSingleMarks: permitsSingleMarks,
            permitsDoubleMarks: permitsDoubleMarks,
            permitsASCIIWords: permitsASCIIWords,
            deadline: deadline
        )
    }

    /// 业务作用：通过同一制表索引保留独立表情、可打印 ASCII 和实际 Tab 的视觉与编辑列。
    /// 参数说明:
    /// - source: 当前不可变正文。
    /// - range: 含实际 Tab 和表情的完整物理行正文范围。
    /// - metrics: 同一视图的 ASCII、彩色表情步距及当前 Tab 设置。
    /// - permitsSkinTones: 当前真实级联已允许完整肤色组合时为真。
    /// - deadline: 本次测量与失权检查共用的截止。
    /// 返回：全部原字节证据一致时交付完整索引；不合格、超时或取消时拒绝发布。
    public static func emoticons(
        text source: PieceTree,
        range: ByteRange,
        metrics: Metrics,
        permitsSkinTones: Bool = false,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        let includesSkinTones = permitsSkinTones && source.containsTabbedSkinToneEmoticons(in: range)
        guard metrics.hangulAdvance == nil,
            includesSkinTones || source.containsOnlyTabbedEmoticonText(in: range)
        else {
            return nil
        }
        return try Self(
            text: source,
            range: range,
            metrics: metrics,
            permitsFullWidthCharacters: false,
            permitsTablessMixedText: false,
            hebrewLetters: false,
            usesEmoticons: true,
            usesSkinToneEmoticons: includesSkinTones,
            deadline: deadline
        )
    }

    /// 业务作用：为已经确认字体的文字建立共享稀疏索引，独立验证实际栅格和允许的原始标量。
    /// 参数说明:
    /// - source: 当前固定正文树。
    /// - range: 不含物理换行符的完整行范围。
    /// - metrics: 同一字体与制表设置下已实测的字形宽度和实际列宽。
    /// - permitsFullWidthCharacters: 是否允许采用第二种步距的全角候选。
    /// - permitsTablessMixedText: 是否允许软换行下已证明的全角和窄字母无 Tab 混排。
    /// - hebrewLetters: 是否采用独立的希伯来文及空格资格规则。
    /// - permitsSingleMarks: 希伯来文范围是否允许单附标组合。
    /// - permitsDoubleMarks: 希伯来文范围是否允许完整双附标组合。
    /// - permitsASCIIWords: 是否允许已知的希伯来文与 ASCII 字母数字混排。
    /// - permitsHangulSyllables: 第二字距是否绑定预组韩文音节，开启时只允许基础 ASCII 作为窄字形。
    /// - combiningLine: 与当前真实行绑定的汉字与窄组合字形资格证据。
    /// - adjacent: 允许原生相邻字形级联时使用的实际字体完整覆盖。
    /// - usesEmoticons: 整行已确认只含可打印 ASCII、真实 Tab 与允许的表情。
    /// - usesSkinToneEmoticons: 整行含当前字体已确认的完整肤色组合时为真。
    /// - permitsExtendedLatinWithHan: 调用方具备三字节窄字母与汉字各自的字体及行坐标证据。
    /// - deadline: 本次资格检查共用的截止。
    /// 返回：整行已确认时提供索引。缺少字符、宽度或来源证据时为空。
    private init?(
        text source: PieceTree,
        range: ByteRange,
        metrics: Metrics,
        permitsFullWidthCharacters: Bool,
        permitsTablessMixedText: Bool,
        hebrewLetters: Bool,
        permitsSingleMarks: Bool = false,
        permitsDoubleMarks: Bool = false,
        permitsASCIIWords: Bool = false,
        permitsHangulSyllables: Bool = false,
        combiningLine: PlainCombiningLine? = nil,
        adjacent: AdjacentScriptCoverage? = nil,
        usesEmoticons: Bool = false,
        usesSkinToneEmoticons: Bool = false,
        permitsExtendedLatinWithHan: Bool = false,
        deadline: ContinuousClock.Instant
    ) throws {
        guard range.lower >= 0, range.lower < range.upper, range.count <= ASCIITabColumns.maximumBytes,
            source.isBoundary(range.lower), source.isBoundary(range.upper),
            metrics.hangulAdvance == nil || !hebrewLetters && !permitsHangulSyllables && combiningLine == nil,
            combiningLine == nil
                || (combiningLine?.containsHan == true && combiningLine?.range == range
                    && combiningLine?.matches(source, tabWidth: metrics.tabWidth) == true)
        else {
            return nil
        }
        let slice = try source.slicing(range)
        guard slice.byteCount > slice.utf16Count else {
            return nil
        }
        var cursor = Cursor()
        var checkpoints = [cursor]
        var foundSecondWidth = false
        var foundExtendedLatin = false
        let usesSeparatedScripts = metrics.hangulAdvance != nil
        var foundHangul = false
        var scriptInRun: WideScript?
        var containsExtendedIdeographs = false
        var foundTab = false
        var narrow: Set<UInt16> = []
        var clusters = HebrewMarkCollector()
        let readsMarks = permitsSingleMarks || permitsDoubleMarks
        checkpoints.reserveCapacity(1 + slice.utf16Count / Self.interval)
        do {
            try slice.forEachChunk(maximumBytes: 65_536) { chunk in
                try Self.requireTime(until: deadline)
                if !hebrewLetters, chunk.tree.isPrintableASCII(in: ByteRange(0, chunk.byteCount)) {
                    scriptInRun = nil
                    var remaining = chunk.byteCount
                    while remaining > 0 {
                        let count = min(remaining, Self.interval - cursor.character % Self.interval)
                        cursor.addASCII(count)
                        remaining -= count
                        if cursor.character.isMultiple(of: Self.interval) {
                            checkpoints.append(cursor)
                        }
                    }
                    return
                }
                let bytes = chunk.bytes()
                var index = 0
                while index < bytes.count {
                    let byte = bytes[index]
                    let size: Int
                    if byte == 9 || byte == 32 || !hebrewLetters && (33...126).contains(byte)
                        || permitsASCIIWords && PieceNode.isASCIIAlphanumeric(byte)
                    {
                        size = 1
                        foundTab = foundTab || byte == 9
                        clusters.begin(nil)
                        scriptInRun = nil
                    }
                    else if usesEmoticons, byte == 0xF0, index + 3 < bytes.count {
                        foundSecondWidth = true
                        size = 4
                    }
                    else if hebrewLetters {
                        guard index + 1 < bytes.count else {
                            throw UnsupportedText.scalar
                        }
                        let second = bytes[index + 1]
                        if PlainHebrewLine.contains(byte, following: second) {
                            clusters.begin(UInt16(byte & 31) << 6 | UInt16(second & 63))
                            foundSecondWidth = true
                        }
                        else {
                            // 只有完整字形才能获得制表距离资格，未证实附着关系时交回普通排版。
                            guard readsMarks, let mark = PlainHebrewLine.mark(byte, following: second),
                                clusters.add(mark, permitsDouble: permitsDoubleMarks)
                            else {
                                throw UnsupportedText.scalar
                            }
                        }
                        size = 2
                    }
                    else if !permitsHangulSyllables, !usesSeparatedScripts,
                        (194...223).contains(byte), index + 1 < bytes.count
                    {
                        let scalar = UInt16(byte & 31) << 6 | UInt16(bytes[index + 1] & 63)
                        if PlainNarrowUnicodeLine.contains(scalar) {
                            narrow.insert(scalar)
                        }
                        else if combiningLine == nil || !PlainCombiningLine.isMarkLead(byte) {
                            // 只有同一原文已经验证附着关系时，附标才能只推进字节和 UTF-16 坐标。
                            throw UnsupportedText.scalar
                        }
                        size = 2
                    }
                    else if !permitsHangulSyllables, !usesSeparatedScripts, byte == 0xE1,
                        index + 2 < bytes.count
                    {
                        guard
                            let scalar = PlainNarrowUnicodeLine.extendedLatin(
                                second: bytes[index + 1],
                                third: bytes[index + 2]
                            )
                        else {
                            throw UnsupportedText.scalar
                        }
                        narrow.insert(scalar)
                        foundExtendedLatin = true
                        size = 3
                    }
                    else {
                        // 先确认实际独立标量，否则不能以代理宽度解释同一原字节范围。
                        guard permitsFullWidthCharacters, (224...239).contains(byte),
                            index + 2 < bytes.count
                        else {
                            throw UnsupportedText.scalar
                        }
                        let scalar =
                            (UInt16(byte & 15) << 12)
                            | (UInt16(bytes[index + 1] & 63) << 6) | UInt16(bytes[index + 2] & 63)
                        let hangul = PlainHanLine.isHangulSyllable(scalar)
                        if usesSeparatedScripts {
                            let script: WideScript = hangul ? .hangul : .han
                            if let adjacent {
                                // 同一段内只有与实际首字同类的原字能独立重建级联；缺少有界锚点时不交付坐标。
                                guard hangul || adjacent.containsIdeograph(scalar),
                                    cursor.scriptAnchor == nil || cursor.scriptRunStartsWithHangul == hangul
                                        || cursor.character - (cursor.scriptAnchor ?? cursor.character)
                                            < Self.maximumAdjacentScriptContext
                                else {
                                    throw UnsupportedText.scalar
                                }
                            }
                            else {
                                guard hangul || PlainHanLine.usesHanFont(scalar),
                                    scriptInRun == nil || scriptInRun == script
                                else {
                                    throw UnsupportedText.scalar
                                }
                            }
                            scriptInRun = script
                            foundHangul = foundHangul || hangul
                            foundSecondWidth = foundSecondWidth || !hangul
                        }
                        else {
                            guard permitsHangulSyllables ? hangul : PlainHanLine.usesHanFont(scalar) else {
                                throw UnsupportedText.scalar
                            }
                            foundSecondWidth = true
                        }
                        size = 3
                        containsExtendedIdeographs =
                            containsExtendedIdeographs || (0x3400...0x4DBF).contains(scalar)
                    }
                    cursor.advance(
                        in: bytes,
                        at: index,
                        using: metrics,
                        hebrew: hebrewLetters,
                        mixedCombining: combiningLine != nil,
                        adjacent: adjacent
                    )
                    // 跨过检查点的代理项对从后端登记，半代理项不会被后续查询采用。
                    if cursor.character / Self.interval > (checkpoints.last?.character ?? 0) / Self.interval {
                        checkpoints.append(cursor)
                    }
                    index += size
                }
            }
        }
        catch UnsupportedText.scalar {
            return nil
        }
        try Self.requireTime(until: deadline)
        // 无 Tab 时也必须有两种字体证据，普通单宽字形沿用原有索引入口。
        // 只有能分别识别三字节窄字母和全角字形的布局路径，才可使用两类字形混排的坐标。
        guard foundSecondWidth || !narrow.isEmpty,
            permitsExtendedLatinWithHan || !foundExtendedLatin || !foundSecondWidth,
            !usesSeparatedScripts || foundSecondWidth && foundHangul,
            foundTab || usesSeparatedScripts
                || (permitsTablessMixedText && foundSecondWidth && (!narrow.isEmpty || combiningLine != nil))
        else {
            return nil
        }
        self.range = range
        self.metrics = metrics
        characterCount = cursor.character
        logicalColumnCount = cursor.logical
        width = cursor.distance(using: metrics)
        hasFullWidthCharacters = foundSecondWidth && !hebrewLetters && !usesEmoticons
        self.containsExtendedIdeographs = containsExtendedIdeographs
        usesHangulFont = permitsHangulSyllables
        containsTab = foundTab
        self.usesEmoticons = usesEmoticons
        self.usesSkinToneEmoticons = usesSkinToneEmoticons
        narrowScalars = narrow.sorted()
        hebrewMarkedPairs = clusters.pairs.sorted()
        hebrewMarkedDoubles = clusters.doubles.sorted()
        self.combiningLine = combiningLine
        adjacentScripts = adjacent
        sourceIdentity = source.root.identity
        text = slice
        self.checkpoints = checkpoints
        self.hebrewLetters = hebrewLetters
    }

    /// 业务作用：布局或编辑权限只沿本索引的真实正文根和实际制表设置延续。
    /// 参数说明:
    /// - source: 当前编辑或呈现的原文。
    /// - tabWidth: 当前语言用于实际操作的真实制表宽度。
    /// 返回：原文与配置都一致时为真。
    public func matches(_ source: PieceTree, tabWidth: Int) -> Bool {
        source.root.identity == sourceIdentity && metrics.tabWidth == tabWidth
    }

    /// 业务作用：原生投影使用严格 UTF-16 到 UTF-8 映射，窗口边缘不能截断整簇。
    /// 参数说明:
    /// - character: 相对行首的完整 UTF-16 端点。
    /// 返回：原文绝对位置，行外为空。
    public func byte(at character: Int) -> Int? {
        guard let local = text.byteOffset(utf16: character),
            !usesSkinToneEmoticons || !EmoticonSkinTone.beginsModifier(in: text, at: local)
        else {
            return nil
        }
        return range.lower + local
    }

    /// 业务作用：原生制表的可见边缘必须位于完整表情两端，避免把肤色当作下一个可编辑字形。
    /// 参数说明:
    /// - character: 整行相对的原 UTF-16 位置。
    /// - forward: 为真时返回原组合后端。
    /// 返回：本索引的完整表情端点，其它字体来源为空。
    public func emoticonBoundary(at character: Int, forward: Bool) -> Int? {
        guard usesEmoticons else {
            return nil
        }
        return EmoticonSkinTone.clusterBoundary(
            in: text,
            at: character,
            forward: forward,
            includesSkinTones: usesSkinToneEmoticons
        )
    }

    /// 业务作用：横向滚动及实际视口切片使用同一完整行距离和原生段落起始偏量。
    /// 参数说明:
    /// - character: 已确认行内的真实 UTF-16 端点。
    /// 返回：距行首像素和局部原生起始偏量；端点无效为空。
    public func geometry(at character: Int) -> (distance: Double, phase: Double)? {
        guard let cursor = cursor(at: character) else {
            return nil
        }
        return (cursor.distance(using: metrics), cursor.phase(using: metrics))
    }

    /// 业务作用：原生裁剪进入相邻全角段时保留与段首同一文字类别的真实锚点。
    /// 参数说明:
    /// - character: 新窗口期望使用的实际 UTF-16 起点。
    /// 返回：能延续同一原生级联的最近真实字形，其它位置沿用提议的起点。
    public func projectionStart(at character: Int) -> Int {
        guard let adjacentScripts, let first = cursor(at: character),
            let anchor = first.scriptAnchor,
            let byte = text.byte(at: first.byte), (224...239).contains(byte),
            first.byte + 3 <= text.byteCount
        else {
            return character
        }
        let bytes = text.bytes(in: ByteRange(first.byte, first.byte + 3))
        var current = first
        current.advance(in: bytes, at: 0, using: metrics, hebrew: false, adjacent: adjacentScripts)
        return current.scriptAnchor ?? anchor
    }

    /// 业务作用：把整段原生级联决定保存在原字节上，软换行后的真实 Tab 重新计距但继续使用段落字形。
    /// 参数说明:
    /// - deadline: 原文、断点和字体证据共用的截止。
    /// 返回：按三字节字形起点分组的韩文字距标记，非相邻文字来源为空，超时或取消时不交付部分标记。
    func wrappedKoreanWidths(deadline: ContinuousClock.Instant) throws -> [UInt64]? {
        guard let adjacentScripts else {
            return nil
        }
        // 只有三字节字形需要标记，两个完整字形的起点至少相差三字节，压缩后仍不会共享标记。
        var words = [UInt64](repeating: 0, count: (text.byteCount + 191) / 192)
        var cursor = Cursor()
        try text.forEachChunk(maximumBytes: 65_536) { chunk in
            try Self.requireTime(until: deadline)
            if chunk.tree.isPrintableASCII(in: ByteRange(0, chunk.byteCount)) {
                cursor.addASCII(chunk.byteCount)
                return
            }
            let bytes = chunk.bytes()
            let base = cursor.byte
            while cursor.byte - base < bytes.count {
                let offset = cursor.byte
                let korean = cursor.hangul
                cursor.advance(
                    in: bytes,
                    at: offset - base,
                    using: metrics,
                    hebrew: false,
                    adjacent: adjacentScripts
                )
                if cursor.hangul > korean {
                    let slot = offset / 3
                    words[slot / 64] |= 1 << (slot % 64)
                }
            }
        }
        try Self.requireTime(until: deadline)
        return words
    }

    /// 业务作用：有界原生窗口需要把装饰和基字母一起取出，避免截取端点改变实际制表间距。
    /// 参数说明:
    /// - character: 完整逻辑行内的相对 UTF-16 端点。
    /// - roundingUp: 向字形簇末尾扩张为真，向字形簇首部扩张为假。
    /// 返回：完整原文字形簇端点，行外为空。
    public func hebrewClusterBoundary(at character: Int, roundingUp: Bool) -> Int? {
        guard (0...characterCount).contains(character) else {
            return nil
        }
        if hebrewMarkedPairs.isEmpty {
            return character
        }
        return PlainHebrewLine.completeMarkCluster(
            in: text,
            at: character,
            roundingUp: roundingUp,
            hasDoubles: !hebrewMarkedDoubles.isEmpty
        )
    }

    /// 业务作用：用原始字节制表坐标截取远处窗口，Tab 内仍指向其前的真实端点。
    /// 参数说明:
    /// - x: 完整行范围内的实际横坐标。
    /// 返回：不越过指定像素的 UTF-16 端点，非法坐标为空。
    public func character(atOrBefore x: Double) -> Int? {
        guard x.isFinite, (0...width).contains(x) else {
            return nil
        }
        let character = cursor(atOrBefore: x) { $0.distance(using: metrics) }.character
        return usesSkinToneEmoticons ? emoticonBoundary(at: character, forward: true) : character
    }

    /// 业务作用：空格 Tab 和退 Tab 使用抽象逻辑列，与实际显示字体宽度独立。
    /// 参数说明:
    /// - offset: 相对完整逻辑行首的原字节端点。
    /// 返回：对应的准确逻辑列；标量中间和行外为空。
    public func column(at offset: Int) -> Int? {
        guard let index = text.utf16Offset(byte: offset) else {
            return nil
        }
        return cursor(at: index)?.logical
    }

    /// 业务作用：由逻辑制表列取得实际可编辑端点，已有 Tab 的内部仍属于 Tab 前位置。
    /// 参数说明:
    /// - column: 从逻辑行首起算的合法抽象列。
    /// 返回：最后一个未越过该列的相对原字节，行外为空。
    public func offset(atOrBefore column: Int) -> Int? {
        guard (0...logicalColumnCount).contains(column) else {
            return nil
        }
        let edge = cursor(atOrBefore: Double(column)) { Double($0.logical) }
        if usesSkinToneEmoticons, let character = emoticonBoundary(at: edge.character, forward: true) {
            return byte(at: character).map { $0 - range.lower }
        }
        return edge.byte
    }

    /// 业务作用：只重读一个稀疏索引分块，恢复真实前缀点的三种坐标。
    /// 参数说明:
    /// - index: 已验证行内的真实 UTF-16 偏移。
    /// 返回：这一处完整原字节、逻辑列和像素计数；行外为空。
    private func cursor(at index: Int) -> Cursor? {
        guard let byte = byte(at: index) else {
            return nil
        }
        let end = byte - range.lower
        var cursor = checkpoints[index / Self.interval]
        let start = cursor.byte
        let bytes = text.bytes(in: ByteRange(start, end))
        while cursor.byte < end {
            cursor.advance(
                in: bytes,
                at: cursor.byte - start,
                using: metrics,
                hebrew: hebrewLetters,
                mixedCombining: combiningLine != nil,
                adjacent: adjacentScripts
            )
        }
        return cursor
    }

    /// 业务作用：像素与逻辑列共用稀疏有序检查点，两种查询都不顺序重读完整前缀。
    /// 参数说明:
    /// - target: 当前已确认在合法坐标区间内的位置。
    /// - value: 从原始游标证据读取像素或逻辑列的映射。
    /// 返回：不越过该值的最后一个真实端点。
    private func cursor(atOrBefore target: Double, value: (Cursor) -> Double) -> Cursor {
        var lower = 0, upper = checkpoints.count
        while lower + 1 < upper {
            let middle = lower + (upper - lower) / 2
            if value(checkpoints[middle]) <= target {
                lower = middle
            }
            else {
                upper = middle
            }
        }
        var cursor = checkpoints[lower]
        let start = cursor.byte
        let end = upper < checkpoints.count ? checkpoints[upper].byte : range.count
        let bytes = text.bytes(in: ByteRange(start, end))
        while cursor.byte < end {
            var next = cursor
            next.advance(
                in: bytes,
                at: cursor.byte - start,
                using: metrics,
                hebrew: hebrewLetters,
                mixedCombining: combiningLine != nil,
                adjacent: adjacentScripts
            )
            guard value(next) <= target else {
                break
            }
            cursor = next
        }
        return cursor
    }

    /// 业务作用：有界布局后台工作只在整行证据仍有效时继续，过期不交付半个映射。
    /// 参数说明:
    /// - deadline: 该真实逻辑行所有尝试的共同截止。
    /// 返回：有效时继续，取消或超时明确退出。
    private static func requireTime(until deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else {
            throw NateError.message("超长行的制表列测量超过五秒预算。")
        }
    }
}
