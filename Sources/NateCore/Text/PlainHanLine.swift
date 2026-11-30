import Foundation

public struct PlainHanLine: Sendable {
    public let range: ByteRange
    public let characterCount: Int
    public let containsOnlyUnifiedIdeographs: Bool
    public let containsOnlyHangulSyllables: Bool
    public let containsOnlyHalfwidthKana: Bool
    public let containsHalfwidthKanaMarks: Bool
    public let containsOnlyFullwidthKana: Bool
    public let containsFullwidthKanaMarks: Bool
    public enum KanaCompanion: Sendable, Equatable, Hashable {
        case han
        case hangul
    }

    public let kanaCompanion: KanaCompanion?
    public let containsHangulSyllables: Bool
    public let containsExtendedIdeographs: Bool
    let containsFullwidthPunctuation: Bool
    private let sourceIdentity: UUID
    private let text: PieceTree
    private let checkpoints: [Int]
    private var glyphDistances: EastAsianGlyphDistances? = nil
    private static let interval = 1024
    public static let fullwidthPunctuation = Array("　、。〈〉《》「」『』【】〔〕！（），：；？［］｛｝".utf16)
    private static let punctuationScalars = Set(fullwidthPunctuation)
    private static let fullwidthKanaRanges: [ClosedRange<UInt16>] = [
        0x3041...0x3096,
        0x30A1...0x30FA,
        0x30FC...0x30FC,
    ]
    public static let fullwidthKanaScalars = fullwidthKanaRanges.flatMap {
        Array($0)
    }
    static let voicedKanaBases = Set("かきくけこさしすせそたちつてとはひふへほうカキクケコサシスセソタチツテトハヒフヘホウワヰヱヲ".utf16)
    static let semivoicedKanaBases = Set("はひふへほハヒフヘホ".utf16)
    public static let basicHanScalars = Array(UInt16(0x4E00)...UInt16(0x9FFF))
    public static let precomposedHangulScalars = Array(UInt16(0xAC00)...UInt16(0xD7A3))
    static let hanAndKanaScalars = fullwidthKanaScalars + basicHanScalars
    static let hangulAndKanaScalars = fullwidthKanaScalars + precomposedHangulScalars

    private enum UnsupportedText: Error {
        case scalar
    }

    /// 业务作用：为合格的东亚文字及 ASCII 建立有界原字节索引。
    /// 参数说明:
    /// - source: 当前文档的不可变正文。
    /// - range: 逻辑行正文的 UTF-8 范围，排除物理行尾。
    /// - deadline: 此行测量的共同截止。
    /// - allowsHalfwidthKana: 当前视口可以为纯半角假名单独确认实际级联和独立字形。
    /// - allowsHalfwidthKanaMarks: 当前横向视口保留单附标的完整组合及实际原生位置。
    /// - allowsFullwidthKana: 当前视口可以为纯全角假名单独确认实际级联和独立字形。
    /// - allowsFullwidthKanaMarks: 当前横向视口能复验全角基字与已知分解附标的原生位置。
    /// - allowsHanAndKana: 当前视口会确认基本汉字与全角假名共用的实际级联和步距。
    /// - allowsHangulAndKana: 当前视口会确认预组韩文与全角假名共用的实际级联和步距。
    /// - allowsMixedKanaMarks: 混排视口能按相邻文字和假名段级联复验原始单附标。
    /// 返回：原标量、已启用的完整组合与有界查找证据；未知组合、方向控制和超限正文不能取得此布局资格。
    public init?(
        text source: PieceTree,
        range: ByteRange,
        deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(5)),
        allowsHalfwidthKana: Bool = false,
        allowsHalfwidthKanaMarks: Bool = false,
        allowsFullwidthKana: Bool = false,
        allowsFullwidthKanaMarks: Bool = false,
        allowsHanAndKana: Bool = false,
        allowsHangulAndKana: Bool = false,
        allowsMixedKanaMarks: Bool = false
    ) throws {
        guard range.lower >= 0, range.lower < range.upper, range.upper <= source.byteCount,
            source.isBoundary(range.lower), source.isBoundary(range.upper),
            range.count <= ASCIITabColumns.maximumBytes
        else {
            return nil
        }
        let slice = try source.slicing(range)
        guard slice.byteCount > slice.utf16Count else {
            return nil
        }
        let onlyIdeographs = source.containsOnlyUnifiedIdeographs(in: range)
        let onlyHangul = slice.root.hangulSyllables
        let kanaEvidence = slice.root.halfwidthKanaContent
        let hasHalfwidthKanaMarks =
            allowsHalfwidthKana && allowsHalfwidthKanaMarks
            && kanaEvidence?.hasMarks == true && kanaEvidence?.startsWithMark == false
        let onlyHalfwidthKana = allowsHalfwidthKana && slice.root.independentHalfwidthKana
        let onlyFullwidthKana = allowsFullwidthKana && slice.root.independentFullwidthKana
        let eastAsian = slice.root.eastAsianLine
        let hasMarks = eastAsian?.hasMarks == true && eastAsian?.leadingMark == nil
        let canUseCompanion = eastAsian?.hasMarks != true || (allowsMixedKanaMarks && hasMarks)
        let companion: KanaCompanion?
        if allowsHanAndKana, canUseCompanion, eastAsian?.scripts == [.han, .kana] {
            companion = .han
        }
        else if allowsHangulAndKana, canUseCompanion, eastAsian?.scripts == [.hangul, .kana] {
            companion = .hangul
        }
        else {
            companion = nil
        }
        let hasFullwidthKanaMarks =
            hasMarks
            && (companion != nil
                || (allowsFullwidthKana && allowsFullwidthKanaMarks && eastAsian?.scripts == .kana))
        if onlyIdeographs || onlyHangul || onlyHalfwidthKana || hasHalfwidthKanaMarks || onlyFullwidthKana
            || hasFullwidthKanaMarks || companion != nil
        {
            // 固定三字节宽度已由不可变节点确认，可跳过逐块构建检查点，仍保留同一正文和时限门禁。
            try Self.requireTime(until: deadline)
            self.range = range
            sourceIdentity = source.root.identity
            text = slice
            characterCount = range.count / 3
            containsOnlyUnifiedIdeographs = onlyIdeographs
            containsOnlyHangulSyllables = onlyHangul
            containsOnlyHalfwidthKana = onlyHalfwidthKana
            containsHalfwidthKanaMarks = hasHalfwidthKanaMarks
            containsOnlyFullwidthKana = onlyFullwidthKana
            containsFullwidthKanaMarks = hasFullwidthKanaMarks
            kanaCompanion = companion
            containsHangulSyllables = onlyHangul || companion == .hangul
            containsExtendedIdeographs = slice.root.extendedIdeographs
            containsFullwidthPunctuation = false
            checkpoints = []
            return
        }
        var bytes = 0
        var characters = 0
        var containsFullwidthPunctuation = false
        var containsExtendedIdeographs = false
        var needsHanFont = false
        var needsHangulFont = false
        var next = Self.interval
        var checkpoints = [0]
        checkpoints.reserveCapacity(1 + slice.utf16Count / Self.interval)
        do {
            try slice.forEachChunk(maximumBytes: 65_536) { chunk in
                try Self.requireTime(until: deadline)
                if chunk.tree.isPrintableASCII(in: ByteRange(0, chunk.byteCount)) {
                    let end = characters + chunk.byteCount
                    while next <= end {
                        checkpoints.append(bytes + next - characters)
                        next += Self.interval
                    }
                    bytes += chunk.byteCount
                    characters = end
                    return
                }
                let data = chunk.bytes()
                var index = 0
                while index < data.count {
                    let leading = data[index]
                    let size: Int
                    if (32...126).contains(leading) {
                        size = 1
                    }
                    else if index + 2 < data.count,
                        let extended = PieceNode.ideographContent(first: leading, second: data[index + 1])
                    {
                        needsHanFont = true
                        containsExtendedIdeographs = containsExtendedIdeographs || extended
                        size = 3
                    }
                    else if leading == 227 || leading == 239 {
                        let scalar =
                            (UInt16(leading & 15) << 12)
                            | (UInt16(data[index + 1] & 63) << 6) | UInt16(data[index + 2] & 63)
                        guard Self.punctuationScalars.contains(scalar) else {
                            throw UnsupportedText.scalar
                        }
                        needsHanFont = true
                        containsFullwidthPunctuation = containsFullwidthPunctuation || scalar != 0x3000
                        size = 3
                    }
                    else if (234...237).contains(leading), index + 2 < data.count {
                        let scalar =
                            (UInt16(leading & 15) << 12)
                            | (UInt16(data[index + 1] & 63) << 6) | UInt16(data[index + 2] & 63)
                        guard Self.isHangulSyllable(scalar) else {
                            throw UnsupportedText.scalar
                        }
                        needsHangulFont = true
                        size = 3
                    }
                    else {
                        throw UnsupportedText.scalar
                    }
                    // 每份混排行只固定两种步距，汉字与韩文同时出现时不能共用第二种字体度量。
                    if needsHanFont && needsHangulFont {
                        throw UnsupportedText.scalar
                    }
                    index += size
                    bytes += size
                    characters += 1
                    if characters == next {
                        checkpoints.append(bytes)
                        next += Self.interval
                    }
                }
            }
        }
        catch UnsupportedText.scalar {
            return nil
        }
        try Self.requireTime(until: deadline)
        self.range = range
        self.sourceIdentity = source.root.identity
        self.text = slice
        self.characterCount = characters
        containsOnlyUnifiedIdeographs = false
        containsOnlyHangulSyllables = false
        containsOnlyHalfwidthKana = false
        containsHalfwidthKanaMarks = false
        containsOnlyFullwidthKana = false
        containsFullwidthKanaMarks = false
        kanaCompanion = nil
        containsHangulSyllables = needsHangulFont
        self.containsExtendedIdeographs = containsExtendedIdeographs
        self.containsFullwidthPunctuation = containsFullwidthPunctuation
        self.checkpoints = checkpoints
    }

    /// 业务作用：辨认可能切开半角假名的一处 UTF-16 端点，原文选择和裁剪始终可沿组合两端定位。
    /// 参数说明:
    /// - character: 相对逻辑行的 UTF-16 端点。
    /// 返回：该端点位于基字和单附标中间时为真；其它脚本和越界端点为假。
    public func isInsideHalfwidthKanaCluster(at character: Int) -> Bool {
        guard containsHalfwidthKanaMarks, character > 0, character < characterCount,
            let lastByte = text.byte(at: character * 3 + 2)
        else {
            return false
        }
        // 已有完整纯半角假名证据，只有两个标记使用这两个尾字节。
        return lastByte == 158 || lastByte == 159
    }

    /// 业务作用：从原始全角假名的 UTF-16 端点辨认分解附标，以便裁剪和命中只使用完整字形两边。
    /// 参数说明:
    /// - character: 行首起算的 UTF-16 端点。
    /// 返回：当前端点恰好位于可用全角基字与附标之间时为真。
    public func isInsideFullwidthKanaCluster(at character: Int) -> Bool {
        guard containsFullwidthKanaMarks, character > 0, character < characterCount,
            text.byte(at: character * 3) == 227,
            let second = text.byte(at: character * 3 + 1), let third = text.byte(at: character * 3 + 2)
        else {
            return false
        }
        return Self.isFullwidthKanaMark(PieceNode.fullwidthKanaScalar(second: second, third: third))
    }

    /// 业务作用：区分会与全角基字同一排版的两个附标，不把独立的浊音符号误并入当前字形。
    /// 参数说明:
    /// - scalar: 原文 UTF-16 单元。
    /// 返回：U+3099 或 U+309A 时为真。
    static func isFullwidthKanaMark(_ scalar: UInt16) -> Bool {
        scalar == 0x3099 || scalar == 0x309A
    }

    /// 业务作用：只允许已知全角分解组合进入完整字形宽度的字体复验。
    /// 参数说明:
    /// - mark: 原始附标。
    /// - base: 实际紧邻在前的假名基字。
    /// 返回：两者属于已知全角分解组合时为真。
    static func permitsFullwidthKanaMark(_ mark: UInt16, after base: UInt16) -> Bool {
        if mark == 0x3099 {
            return voicedKanaBases.contains(base)
        }
        return mark == 0x309A && semivoicedKanaBases.contains(base)
    }

    /// 业务作用：为已确认同一字形类别的纯正文复用原字节比例与固定断点。
    /// 参数说明: 无。
    /// 返回：已确认的三字节原文按标量定位，半角附标的内部端点依然不作为独立字形边界。
    public var hasFixedByteStride: Bool {
        containsOnlyUnifiedIdeographs || containsOnlyHangulSyllables
            || containsOnlyHalfwidthKana || containsHalfwidthKanaMarks || containsOnlyFullwidthKana
            || containsFullwidthKanaMarks || kanaCompanion != nil
    }

    /// 业务作用：保留已有汉字和假名断行入口的专用资格。
    /// 参数说明: 无。
    /// 返回：完全由基本汉字及独立全角假名组成且两类均出现时为真。
    public var containsHanAndKana: Bool {
        kanaCompanion == .han
    }

    /// 业务作用：让共享正文的标量判定与原生字体证明使用同一完整字形集合。
    /// 参数说明:
    /// - scalar: 当前未经规范化的原 UTF-16 单元。
    /// 返回：基础平假名、基础片假名或全角长音符时为真。
    static func usesFullwidthKana(_ scalar: UInt16) -> Bool {
        fullwidthKanaRanges.contains {
            $0.contains(scalar)
        }
    }

    /// 业务作用：为已确认的纯假名行保留实际双步距索引，原正文、编辑列与字节范围继续共用。
    /// 参数说明:
    /// - metrics: 当前原生字体实际确认的全角假名步距。
    /// - deadline: 此行布局的共同截止，不能为二次测量重新计时。
    /// 返回：以同一原文计数建立的完整索引。字体只有一种步距时沿用固定坐标，原文不合格时为空。
    public func measuringFullwidthKana(
        with metrics: FullwidthKanaMetrics,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        guard kanaCompanion == nil, containsOnlyFullwidthKana || containsFullwidthKanaMarks,
            metrics.glyphs.kanaCompanion == nil
        else {
            return nil
        }
        try Self.requireTime(until: deadline)
        var measured = self
        if metrics.isUniform && !containsFullwidthKanaMarks {
            measured.glyphDistances = nil
        }
        else {
            measured.glyphDistances = try EastAsianGlyphDistances(
                text: text,
                metrics: metrics.glyphs,
                markedKana: containsFullwidthKanaMarks ? metrics : nil,
                deadline: deadline
            )
        }
        return measured
    }

    /// 业务作用：原生投影采用双步距前复验当前设置与建立索引时一致。
    /// 参数说明: 无。
    /// 返回：该行已固定的双步距度量，固定步距行为空。
    public var fullwidthKanaMetrics: FullwidthKanaMetrics? {
        guard kanaCompanion == nil, containsOnlyFullwidthKana || containsFullwidthKanaMarks,
            let glyphDistances
        else {
            return nil
        }
        return glyphDistances.markedKana ?? FullwidthKanaMetrics(glyphs: glyphDistances.metrics)
    }

    /// 业务作用：为汉字与全角假名混排行保留按实际段首测得的前缀宽度。
    /// 参数说明:
    /// - metrics: 当前原生字体已为整个许可集合确认的实际步距。
    /// - deadline: 原文和字体度量共用的完整准备截止。
    /// 返回：使用同一原文的完整宽度索引，同宽时沿用固定坐标，非混排行为空。
    public func measuringHanAndKana(
        with metrics: EastAsianGlyphMetrics,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        guard containsHanAndKana else {
            return nil
        }
        return try measuringMixedKana(with: metrics, deadline: deadline)
    }

    /// 业务作用：为全角假名及其相邻文字建立同一原文的实际前缀字宽。
    /// 参数说明:
    /// - metrics: 与该行文字组合相同的原生字距证据。
    /// - markedKana: 原文另含分解附标时，已按实际混排级联测得的完整字形度量。
    /// - deadline: 正文准备与字距索引共同遵守的截止。
    /// 返回：真实多步距或固定坐标的完整正文索引，文字或度量不吻合时为空。
    public func measuringMixedKana(
        with metrics: EastAsianGlyphMetrics,
        markedKana: FullwidthKanaMetrics? = nil,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        // 含附标的混排行必须先取得同一字体及相邻文字的完整字距，不能套用独立假名点位。
        guard let kanaCompanion, kanaCompanion == metrics.kanaCompanion,
            containsFullwidthKanaMarks == (markedKana != nil),
            markedKana.map({ $0.glyphs == metrics }) != false
        else {
            return nil
        }
        try Self.requireTime(until: deadline)
        var measured = self
        if metrics.isUniform && !metrics.hasKanaContext && markedKana == nil {
            measured.glyphDistances = nil
        }
        else {
            measured.glyphDistances = try EastAsianGlyphDistances(
                text: text,
                metrics: metrics,
                markedKana: markedKana,
                deadline: deadline
            )
        }
        return measured
    }

    /// 业务作用：使用背景混排索引前，原生视口复验当前真实字体的各个步距和原字形分组。
    /// 参数说明: 无。
    /// 返回：混排行采用的多步距表，同宽行及其它正文为空。
    public var hanKanaMetrics: EastAsianGlyphMetrics? {
        containsHanAndKana ? mixedKanaMetrics : nil
    }

    /// 业务作用：让原生视口复验当前字体的全部混排步距。
    /// 参数说明: 无。
    /// 返回：已保存的混排字距表，同宽行及其它正文为空。
    public var mixedKanaMetrics: EastAsianGlyphMetrics? {
        kanaCompanion == nil ? nil : glyphDistances?.metrics
    }

    /// 业务作用：原生混排裁剪复验建立完整前缀索引时采用的附标宽度。
    /// 参数说明: 无。
    /// 返回：含分解附标的混排度量，其它原文或尚未测量时为空。
    public var mixedKanaMarks: FullwidthKanaMetrics? {
        kanaCompanion == nil ? nil : glyphDistances?.markedKana
    }

    /// 业务作用：让有界原生窗口继承原文中从汉字到连续假名的真实字体状态。
    /// 参数说明:
    /// - character: 窗口开始前的完整原始 UTF-16 端点。
    /// 返回：重排该端点时的假名段起始状态。
    public func kanaContext(before character: Int) -> EastAsianGlyphMetrics.KanaContext {
        guard hanKanaMetrics?.hasKanaContext == true else {
            return .ordinary
        }
        return glyphDistances?.kanaContext(before: character) ?? .ordinary
    }

    /// 业务作用：保留物理行首对原生级联的决定权，裁剪视口不能以自己的首字代替。
    /// 参数说明: 无。
    /// 返回：已确认的纯全角假名物理行的首个原标量，其它行为空。
    public var firstFullwidthKanaScalar: UInt16? {
        guard kanaCompanion == nil, containsOnlyFullwidthKana || containsFullwidthKanaMarks else {
            return nil
        }
        let first = text.bytes(in: ByteRange(0, 3))
        return PieceNode.fullwidthKanaScalar(second: first[1], third: first[2])
    }

    /// 业务作用：用汉字与假名混排的真正段首选取整段级联。
    /// 参数说明: 无。
    /// 返回：源于该混排行的首个原 UTF-16 单元，其它行为空。
    public var firstHanKanaScalar: UInt16? {
        containsHanAndKana ? firstMixedKanaScalar : nil
    }

    /// 业务作用：以全角假名混排行的原物理首字选取整段级联。
    /// 参数说明: 无。
    /// 返回：该行的真实首标量，其它行为空。
    public var firstMixedKanaScalar: UInt16? {
        guard kanaCompanion != nil else {
            return nil
        }
        return String(decoding: text.bytes(in: ByteRange(0, 3)), as: UTF8.self).utf16.first
    }

    /// 业务作用：原字节索引和原生属性使用同一全角字符集合，窗口不能采用索引未覆盖的字体度量。
    /// 参数说明:
    /// - scalar: 已验证的单个 UTF-16 单元。
    /// 返回：属于受支持统一汉字或明确支持的全角标点时为真。
    public static func usesHanFont(_ scalar: UInt16) -> Bool {
        isUnifiedIdeograph(scalar) || punctuationScalars.contains(scalar)
    }

    /// 业务作用：统一原文和断行索引的汉字范围，避免夹在两个区块之间的符号获得相同宽度资格。
    /// 参数说明:
    /// - scalar: 已确认的一个原 UTF-16 标量。
    /// 返回：基本统一汉字或扩展 A 时为真。
    static func isUnifiedIdeograph(_ scalar: UInt16) -> Bool {
        (0x4E00...0x9FFF).contains(scalar) || (0x3400...0x4DBF).contains(scalar)
    }

    /// 业务作用：同一字形索引只接受完整预组音节，韩文字母及相邻区块需要其他原生排版证据。
    /// 参数说明:
    /// - scalar: 当前实际原字节确认的完整 BMP 标量。
    /// 返回：原标量属于预组韩文音节区间时为真。
    static func isHangulSyllable(_ scalar: UInt16) -> Bool {
        (0xAC00...0xD7A3).contains(scalar)
    }

    /// 业务作用：排版只能使用建立索引时的不可变正文根，相同长度的新修订也需重新测量。
    /// 参数说明:
    /// - source: 当前排版固定的正文树。
    /// 返回：当前树是产生本索引的同一根时为真。
    public func matches(_ source: PieceTree) -> Bool {
        sourceIdentity == source.root.identity
    }

    /// 业务作用：有界原生窗口由精确字符端点取正文，两个不等宽字符集仍共用原字节来源。
    /// 参数说明:
    /// - character: 行首起算的 UTF-16 偏移，经过验证的区间每标量占一个单元。
    /// 返回：完整正文的原 UTF-8 端点，行外偏移为空。
    public func byte(at character: Int) -> Int? {
        if hasFixedByteStride {
            return (0...characterCount).contains(character) ? range.lower + character * 3 : nil
        }
        return text.byteOffset(utf16: character).map { range.lower + $0 }
    }

    /// 业务作用：普通光标的逻辑列与实际长行共享原字节证据，每个已验证标量都是独立字素。
    /// 参数说明:
    /// - offset: 完整正文内的真实原字节端点。
    /// 返回：相对逻辑行首的字符数；行外或切开标量的偏移为空。
    public func character(atByte offset: Int) -> Int? {
        guard (range.lower...range.upper).contains(offset) else {
            return nil
        }
        let relative = offset - range.lower
        if hasFixedByteStride {
            return relative.isMultiple(of: 3) ? relative / 3 : nil
        }
        return text.utf16Offset(byte: relative)
    }

    /// 业务作用：原生行宽和窗口偏移使用实测字体距离，多步距行按原字形组整数计数。
    /// 参数说明:
    /// - character: 行首起算的真实 UTF-16 端点。
    /// - ascii: 已测的单个 ASCII 字形宽度。
    /// - han: 此行实际采用的全角字形步距。
    /// 返回：合法端点距完整行首的横坐标；无效端点或宽度为空。
    public func distance(through character: Int, ascii: Double, han: Double) -> Double? {
        if let glyphDistances {
            return glyphDistances.distance(through: character)
        }
        guard ascii.isFinite, han.isFinite,
            (0...4096).contains(ascii), (0...4096).contains(han), ascii > 0, han > 0,
            let offset = byte(at: character)
        else {
            return nil
        }
        return Self.distance(bytes: offset - range.lower, characters: character, ascii: ascii, han: han)
    }

    /// 业务作用：通过浏览位置选取附近原生片段，只访问一个已验证分块的原字节。
    /// 参数说明:
    /// - x: 相对逻辑行首的实际横坐标。
    /// - ascii: 此视图已测的 ASCII 单字符间距。
    /// - han: 此视图已测的全角字符的实测间距。
    /// 返回：不越过给定位置的实际 UTF-16 端点；未确认有效位置时为空。
    public func character(atOrBefore x: Double, ascii: Double, han: Double) -> Int? {
        if let glyphDistances {
            return glyphDistances.character(atOrBefore: x)
        }
        guard x.isFinite, x >= 0,
            let fullWidth = distance(through: characterCount, ascii: ascii, han: han), x <= fullWidth
        else {
            return nil
        }
        if hasFixedByteStride {
            let estimate = min(characterCount, Int((x / han).rounded(.down)))
            // 远端的浮点除法可能把原生端点舍入一列；用同一字形乘积复验相邻插入点。
            if estimate < characterCount, Double(estimate + 1) * han <= x {
                return estimate + 1
            }
            if estimate > 0, Double(estimate) * han > x {
                return estimate - 1
            }
            return estimate
        }
        var lower = 0
        var upper = checkpoints.count
        while lower + 1 < upper {
            let middle = lower + (upper - lower) / 2
            let distance = Self.distance(
                bytes: checkpoints[middle],
                characters: middle * Self.interval,
                ascii: ascii,
                han: han
            )
            if distance <= x {
                lower = middle
            }
            else {
                upper = middle
            }
        }
        var consumed = checkpoints[lower]
        var character = lower * Self.interval
        let end = upper < checkpoints.count ? checkpoints[upper] : range.count
        let bytes = text.bytes(in: ByteRange(consumed, end))
        var offset = 0
        while offset < bytes.count {
            let size = bytes[offset] < 128 ? 1 : 3
            let distance = Self.distance(
                bytes: consumed + size,
                characters: character + 1,
                ascii: ascii,
                han: han
            )
            guard distance <= x else {
                break
            }
            consumed += size
            offset += size
            character += 1
        }
        return character
    }

    /// 业务作用：同一已验证 UTF-16 前缀通过原字节差得到全角字符数，避免连续浮点累加造成远端误差。
    /// 参数说明:
    /// - bytes: 有效前缀的相对 UTF-8 字节数。
    /// - characters: 有效前缀的实际标量数。
    /// - ascii: 单个普通 ASCII 的实测间距。
    /// - han: 单个全角字符的实测间距。
    /// 返回：完整行首到该前缀末端的横向距离。
    private static func distance(bytes: Int, characters: Int, ascii: Double, han: Double) -> Double {
        let fullwidth = (bytes - characters) / 2
        return Double(characters - fullwidth) * ascii + Double(fullwidth) * han
    }

    /// 业务作用：当前索引只能在完整校验后交付，取消或测量超时不返回部分坐标。
    /// 参数说明:
    /// - deadline: 启动本行测量时冻结的截止。
    /// 返回：在共享预算内继续；取消或超时均抛出对应原因。
    static func requireTime(until deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else {
            throw NateError.message("超长全角字形行测量超过五秒预算。")
        }
    }
}
