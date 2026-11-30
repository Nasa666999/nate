import Foundation

public struct ASCIIWordWrapIndex: Sendable {
    public let range: ByteRange
    public let columns: Int
    public let rowCount: Int
    public let maximumRowLength: Int
    public let characterCount: Int
    public let narrowScalars: [UInt16]
    public let combiningPairs: [UInt32]
    public let combiningTriples: [UInt64]
    public let usesFullWidthFont: Bool
    public let usesHalfwidthKanaFont: Bool
    public let usesFullwidthKanaFont: Bool
    public let containsExtendedIdeographs: Bool
    public let mixedHanMetrics: MixedHanWrapMetrics?
    public let hebrewMarkedPairs: [UInt32]
    public let hebrewMarkedDoubles: [UInt64]
    private let totalHeight: Double

    private struct Anchor: Sendable {
        let row: Int
        let byte: Int
        let y: Double
        var kanaContext: EastAsianGlyphMetrics.KanaContext = .ordinary
    }

    enum Refusal: Error {
        case character
        case row
        case punctuation
    }

    enum Script: Equatable, Sendable {
        case ascii
        case narrow
        case han
        case halfwidthKana
        case fullwidthKana
        case variableFullwidthKana(FullwidthKanaWrapMetrics)
        case mixedKana(PlainHanLine.KanaCompanion)
        case variableMixedKana(HanKanaWrapMetrics)
        case mixedHan(MixedHanWrapMetrics)
        case mixedHanTabs(
            MixedHanWrapMetrics,
            HanTabColumns.Metrics,
            contentEnd: Int,
            containsTab: Bool,
            containsCombining: Bool,
            koreanWidths: [UInt64]?
        )
        case tabbed(width: Int, contentEnd: Int, narrowLetters: Bool)
        case combining(width: Int?, contentEnd: Int)
        case hebrew(HebrewWrapMetrics, markLimit: Int)
        case mixedHebrew(HebrewWrapMetrics, markLimit: Int)
        case hebrewTabs(
            HebrewWrapMetrics,
            HanTabColumns.Metrics,
            contentEnd: Int,
            markLimit: Int,
            includesASCII: Bool
        )
    }

    private let text: PieceTree
    private let script: Script
    private let adjacentSource: HanTabColumns?
    private let mixedHebrewSource: MixedHebrewLine?
    private let punctuation: MonospaceLineBreaks?
    private let anchors: [Anchor]
    private static let anchorDistance = 4096
    static let maximumRowBytes = 65_536

    /// 业务作用：让原生视口按真实混排段首复验字体级联和已有日文断点。
    /// 参数说明: 无。
    /// 返回：当前断点来自基本汉字与全角假名混排时为真。
    public var usesHanAndKanaFont: Bool {
        kanaCompanion == .han
    }

    /// 业务作用：原生视口按实际物理段首与连续假名规则复验混排换行。
    /// 参数说明: 无。
    /// 返回：多步距混排及其容器的完整度量，其它脚本为空。
    public var hanKanaWrapMetrics: HanKanaWrapMetrics? {
        kanaCompanion == .han ? mixedKanaWrapMetrics : nil
    }

    /// 业务作用：让原生视口按该索引确认的文字组合复验完整物理段首级联。
    /// 参数说明: 无。
    /// 返回：与全角假名混排的实际文字；其它索引为空。
    public var kanaCompanion: PlainHanLine.KanaCompanion? {
        switch script {
        case .mixedKana(let companion): companion
        case .variableMixedKana(let metrics): metrics.glyphs.kanaCompanion
        default: nil
        }
    }

    /// 业务作用：同一原生视口复验真实混排容器和实际多步距。
    /// 参数说明: 无。
    /// 返回：多步距全角假名混排的实际断行度量；同宽或其它脚本为空。
    public var mixedKanaWrapMetrics: HanKanaWrapMetrics? {
        if case .variableMixedKana(let metrics) = script {
            return metrics
        }
        return nil
    }

    /// 业务作用：原生视口按当前索引的字形证据逐个核对视觉行插入点。
    /// 参数说明: 无。
    /// 返回：需逐字形复验的假名字宽，等步距或其它脚本为空。
    public var indexedKanaGlyphs: EastAsianGlyphMetrics? {
        if let fullwidthKanaWrapMetrics, !fullwidthKanaWrapMetrics.includesMarks {
            return fullwidthKanaWrapMetrics.glyphs.glyphs
        }
        guard let mixedKanaWrapMetrics, mixedKanaWrapMetrics.markedKana == nil else {
            return nil
        }
        return mixedKanaWrapMetrics.glyphs
    }

    /// 业务作用：从完整原文的有界锚点恢复任意裁剪起点的连续假名状态。
    /// 参数说明:
    /// - byte: 当前逻辑行的真实 UTF-8 插入端点。
    /// 返回：该端点开始时的字体级联。无需上下文的行或无效端点使用原始级联。
    public func kanaContext(before byte: Int) -> EastAsianGlyphMetrics.KanaContext {
        guard let glyphs = mixedKanaWrapMetrics?.glyphs, glyphs.hasKanaContext,
            range.lower <= byte, byte <= range.upper, (byte - range.lower).isMultiple(of: 3)
        else {
            return .ordinary
        }
        let anchor = anchor(at: byte, by: \.byte)
        var cursor = Cursor(text: text, range: range, script: script, punctuation: nil,
                            kanaContext: anchor.kanaContext)
        cursor.advanceKanaContext(in: ByteRange(anchor.byte, byte), glyphs: glyphs)
        return cursor.kanaContext
    }

    /// 业务作用：原生视口使用后台选定的两种步距复验断点和每个插入点。
    /// 参数说明: 无。
    /// 返回：双步距全角假名的原生断行度量，其它脚本为空。
    public var fullwidthKanaWrapMetrics: FullwidthKanaWrapMetrics? {
        if case .variableFullwidthKana(let metrics) = script {
            return metrics
        }
        return nil
    }

    /// 业务作用：实际制表视觉行沿同一语言设置取得原生像素网格。
    /// 参数说明: 无。
    /// 返回：原制表宽度；其它字形范围为空。
    public var tabWidth: Int? {
        if case .tabbed(let width, _, _) = script {
            return width
        }
        if case .mixedHanTabs(_, let metrics, _, true, _, _) = script {
            return metrics.tabWidth
        }
        if case .combining(let width, _) = script {
            return width
        }
        if case .hebrewTabs(_, let grid, _, _, _) = script {
            return grid.tabWidth
        }
        return nil
    }

    /// 业务作用：为右到左的原生窗口保留已经固定的两种字形步距和实际容器宽度。
    /// 参数说明: 无。
    /// 返回：希伯来语索引的原生度量，其它脚本为空。
    public var hebrewMetrics: HebrewWrapMetrics? {
        switch script {
        case .hebrew(let metrics, _), .mixedHebrew(let metrics, _), .hebrewTabs(let metrics, _, _, _, _):
            return metrics
        default:
            return nil
        }
    }

    /// 业务作用：原生软换行窗口据此选择允许方向变化的行内坐标，不能按单向端点定位。
    /// 参数说明: 无。
    /// 返回：当前断点索引已确认希伯来与 ASCII 文字共存时为真。
    public var usesMixedHebrewWords: Bool {
        mixedHebrewSource != nil
    }

    /// 业务作用：含 ASCII 数字的混排窗口需要保留非本视觉行的强方向证据。
    /// 参数说明: 无。
    /// 返回：来源确认含数字并需要方向上下文时为真。
    public var mixedHebrewUsesDigits: Bool {
        mixedHebrewSource?.hasASCIIDigits == true
    }

    /// 业务作用：数字与制表混排必须沿同一原文保留可见范围两侧的实际强方向。
    /// 参数说明: 无。
    /// 返回：当前混排包含需要段落方向上下文的数字或实际 Tab 时为真。
    public var mixedHebrewRequiresContext: Bool {
        mixedHebrewUsesDigits || mixedHebrewSource?.containsTab == true
    }

    /// 业务作用：相邻文字的远处视觉行仅在原生布局保留段落字体级联时可以交付坐标。
    /// 参数说明: 无。
    /// 返回：当前断点索引依赖相邻汉字及韩文级联时为真。
    public var usesAdjacentHanAndHangul: Bool {
        adjacentSource != nil
    }

    /// 业务作用：用同一段落字距从视觉行原点重放所有插入位置，实际 Tab 不继承前一视觉行的像素。
    /// 参数说明:
    /// - row: 已纳入可见范围的完整视觉行原字节端点。
    /// 返回：包含行首和行末的像素前缀，来源、端点或容量无效时为空。
    public func adjacentCaretPositions(in row: ByteRange) -> [Double]? {
        guard adjacentSource != nil, range.lower <= row.lower, row.lower < row.upper,
            row.upper <= range.upper, row.count <= Self.maximumRowBytes,
            text.isBoundary(row.lower), text.isBoundary(row.upper),
            case .mixedHanTabs(_, let grid, _, _, _, _?) = script
        else {
            return nil
        }
        var cursor = Cursor(text: text, range: range, script: script, punctuation: nil)
        return cursor.adjacentCaretPositions(in: row, grid: grid)
    }

    /// 业务作用：从真实视觉行首重建段落字体级联，目标视口之前保留可用的原文行。
    /// 参数说明:
    /// - visible: 这一视口必须交付的真实视觉行范围。
    /// - leadingRows: 允许向前补齐的最多视觉行数。
    /// - trailingRows: 允许向后预留的最多视觉行数。
    /// - capacity: 本次原生排版允许复制的原字节数。
    /// 返回：包含真实字体锚点与上下文的范围和原始断点，找不到有界锚点时为空。
    public func adjacentContext(
        around visible: Range<Int>,
        leadingRows: Int,
        trailingRows: Int,
        capacity: Int
    ) -> (rows: Range<Int>, spans: [ByteRange])? {
        guard let adjacentSource, !visible.isEmpty, visible.lowerBound >= 0, visible.upperBound <= rowCount,
            visible.count <= 4096, (1...4096).contains(leadingRows), (0...4096).contains(trailingRows),
            (1...Self.maximumRowBytes).contains(capacity),
            let origin = text.utf16Offset(byte: range.lower)
        else {
            return nil
        }
        let first = max(0, visible.lowerBound - leadingRows)
        let last = visible.upperBound + min(trailingRows, rowCount - visible.upperBound)
        guard let spans = rows(startingAt: first, count: last - first) else {
            return nil
        }
        let minimumEnd = visible.upperBound - first - 1
        // 片段第一行可能吞并段落尾部的真实 Tab，保留多条前行以维持原段落的分行状态。
        let latestStart = max(0, visible.lowerBound - min(3, leadingRows)) - first
        for index in (0...latestStart).reversed() {
            let start = spans[index].lower
            // 只有完整视觉行原点才能保留 Tab 网格，同类字体锚点刚好在行内时只能继续向前。
            guard spans[minimumEnd].upper - start <= capacity,
                let utf16 = text.utf16Offset(byte: start)
            else {
                break
            }
            let character = utf16 - origin
            guard adjacentSource.projectionStart(at: character) == character else {
                continue
            }
            var end = spans.count - 1
            while end > minimumEnd, spans[end].upper - start > capacity {
                end -= 1
            }
            return ((first + index)..<(first + end + 1), Array(spans[index...end]))
        }
        return nil
    }

    /// 业务作用：把真实制表混排的原字节选区转换为单一已确认视觉行上的有序字形槽位。
    /// 参数说明:
    /// - row: 本索引给出的完整视觉行原字节范围。
    /// - selection: 已裁剪至该视觉行的原字节选区。
    /// 返回：相对该视觉行右端的 UTF-16 槽位。失去同一原文边界时为空。
    public func mixedHebrewVisualSlots(in row: ByteRange, selecting selection: ByteRange) -> [Range<Int>] {
        guard let source = mixedHebrewSource, source.containsTab, row.lower <= selection.lower,
            selection.lower < selection.upper, selection.upper <= row.upper,
            let start = source.character(atByte: row.lower), let end = source.character(atByte: row.upper),
            let lower = source.character(atByte: selection.lower),
            let upper = source.character(atByte: selection.upper)
        else {
            return []
        }
        // 软换行保留实际行尾空格，但排版会把这些空格恢复为段落方向，不能随前面的拉丁字串一起反转。
        var directionEnd = end
        var cursor = row.upper
        while cursor > row.lower, text.byte(at: cursor - 1) == 32 {
            cursor -= 1
            directionEnd -= 1
        }
        let leadingEnd = min(upper, directionEnd)
        var visual =
            lower < leadingEnd
            ? source.visualUnitRanges(lower..<leadingEnd, within: start..<directionEnd) : []
        if upper > directionEnd {
            visual.append(max(lower, directionEnd)..<upper)
        }
        return visual.map {
            ($0.lowerBound - start)..<($0.upperBound - start)
        }
    }

    /// 业务作用：补齐视觉行切到的方向字串，制表混排同时保留两侧真实强方向与相邻排版行。
    /// 参数说明:
    /// - visualRows: 当前窗口在整段中的原始视觉行范围。
    /// 返回：所请求视觉行需要的原文范围。额外行只提供上下文，来源端点缺失或超量时为空。
    public func mixedHebrewContextRows(_ visualRows: Range<Int>) -> Range<Int>? {
        guard let source = mixedHebrewSource, mixedHebrewRequiresContext, !visualRows.isEmpty,
            visualRows.lowerBound >= 0, visualRows.upperBound <= rowCount, visualRows.count <= 4096,
            let complete = completeMixedHebrewRows(visualRows, source: source)
        else {
            return nil
        }
        guard source.containsTab else {
            return complete
        }
        // 先补完整字串再取得相邻强方向，范围内的数字或空格不能当作 Tab 之外的实际方向。
        guard let first = rows(startingAt: complete.lowerBound, count: 1)?.first,
            let last = rows(startingAt: complete.upperBound - 1, count: 1)?.first,
            let begin = source.character(atByte: first.lower),
            let end = source.character(atByte: last.upper),
            let strong = source.tabContext(for: begin..<end, capacity: Self.maximumRowBytes),
            let left = source.byte(at: strong.lowerBound), let right = source.byte(at: strong.upperBound),
            let firstRow = row(at: left, downstream: true), let lastRow = row(at: right, downstream: false),
            let context = completeMixedHebrewRows(firstRow..<(lastRow + 1), source: source)
        else {
            return nil
        }
        // 排版切片末端可能赋予尾随 Tab 新的文件末端语义，相邻真实行隔开此边界与允许访问的原文。
        let range = max(0, context.lowerBound - 1)..<min(rowCount, context.upperBound + 1)
        return range.count <= 4096 ? range : nil
    }

    /// 业务作用：把切到从左到右字串的视觉范围扩展到该原始字串的真实首尾。
    /// 参数说明:
    /// - visualRows: 已验证的整段视觉行范围。
    /// - source: 同根原文的混排证据。
    /// 返回：保留连续原断点的范围；证据缺失或超过窗口容量时为空。
    private func completeMixedHebrewRows(_ visualRows: Range<Int>, source: MixedHebrewLine) -> Range<Int>? {
        guard
            let first = rows(startingAt: visualRows.lowerBound, count: 1)?.first,
            let last = rows(startingAt: visualRows.upperBound - 1, count: 1)?.first,
            let begin = source.character(atByte: first.lower),
            let end = source.character(atByte: last.upper)
        else {
            return nil
        }
        var lower = visualRows.lowerBound
        var upper = visualRows.upperBound
        // 只扩展与请求范围相交的实际字串，否则相邻行相继切到无关词串时会耗尽窗口。
        if let run = source.leftToRightRun(containing: begin), run.lowerBound < begin {
            guard let byte = source.byte(at: run.lowerBound), let row = row(at: byte, downstream: true),
                row < lower
            else {
                return nil
            }
            lower = row
        }
        if let run = source.leftToRightRun(containing: end - 1), run.upperBound > end {
            guard let byte = source.byte(at: run.upperBound), let row = row(at: byte, downstream: false),
                row + 1 > upper
            else {
                return nil
            }
            upper = row + 1
        }
        return upper - lower <= 4096 ? lower..<upper : nil
    }

    /// 业务作用：为固定希伯来和 ASCII 文字建立软换行原字节断点，保留整行视觉行计数。
    /// 参数说明:
    /// - text: 已提交的同一原文。
    /// - range: 排除真实物理结束符的完整逻辑行。
    /// - source: 与同一根绑定的两种方向文字和字符资格。
    /// - metrics: 当前原生字体和真实容器确认的共同度量。
    /// - tabs: 原文含真实 Tab 时与同一来源及字体匹配的逻辑列和真实停靠证据。
    /// - deadline: 来源、断点和发布准备的共同截止。
    /// 返回：所有断点都在受支持的原标量边界时提供索引，来源不符或超过容量时为空。
    public static func withMixedHebrewWords(
        text: PieceTree,
        range: ByteRange,
        source: MixedHebrewLine,
        metrics: HebrewWrapMetrics,
        tabs: HanTabColumns? = nil,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        try Self(
            text: text,
            range: range,
            columns: metrics.columns,
            narrow: nil,
            han: nil,
            mixedHebrew: (source, metrics, tabs),
            deadline: deadline
        )
    }

    /// 业务作用：让基本希伯来字母、已确认的单附标及空格沿完整字形簇的原字节端点软换行。
    /// 参数说明:
    /// - text: 同一已提交不可变正文。
    /// - range: 完整逻辑行的原字节范围，排除物理行结束符。
    /// - source: 与完整原文相符的希伯来字形资格。
    /// - metrics: 已由当前原生视图确认的横向度量。
    /// - deadline: 来源与全部断点共享的准备截止。
    /// 返回：同一原文的全部视觉行范围；改动、超量或取消时整体拒绝。
    public static func withHebrewWords(
        text: PieceTree,
        range: ByteRange,
        source: PlainHebrewLine,
        metrics: HebrewWrapMetrics,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        try Self(
            text: text,
            range: range,
            columns: metrics.columns,
            narrow: nil,
            han: nil,
            hebrew: (source, metrics),
            deadline: deadline
        )
    }

    /// 业务作用：希伯来文软换行中的真实 Tab 沿每条视觉行的右端重新寻找停靠点。
    /// 参数说明:
    /// - text: 完整且已提交的同一原文。
    /// - range: 排除行结束符的完整原字节范围。
    /// - source: 已确认希伯来字母、普通空格、可选单附标及真实 Tab 的全行逻辑列证据。
    /// - metrics: 当前视图确认的实际容器宽度与两类字形步距。
    /// - deadline: 全部视觉行和源文件资格的共同截止。
    /// 返回：原字节与当前制表栅格匹配的完整断点，来源或度量不一致时为空。
    public static func withHebrewTabs(
        text: PieceTree,
        range: ByteRange,
        source: HanTabColumns,
        metrics: HebrewWrapMetrics,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        try Self(
            text: text,
            range: range,
            columns: metrics.columns,
            narrow: nil,
            han: nil,
            hebrewTabs: (source, metrics),
            deadline: deadline
        )
    }

    /// 业务作用：固定等宽 ASCII 文本的真实字间断行，在接近视口的位置保留完整的原字节起点。
    /// 参数说明:
    /// - text: 已提交的不可变正文。
    /// - range: 同一正文内不含物理结束符的逻辑行。
    /// - columns: 当前容器和实际等宽字形共同确认的视觉列数。
    /// - deadline: 完整行的共同准备截止。
    /// 返回：完整的稀疏视觉行索引；非 ASCII 字母、数字或空格返回空，超限或取消拒绝全部证据。
    public init?(text: PieceTree, range: ByteRange, columns: Int, deadline: ContinuousClock.Instant) throws {
        try self.init(text: text, range: range, columns: columns, narrow: nil, deadline: deadline)
    }

    /// 业务作用：支持已确认独立窄字母的软换行，原字节、字符与视觉行的计数相互独立。
    /// 参数说明:
    /// - text: 当前提交的不可变正文。
    /// - range: 排除原始物理结束符后的完整逻辑行。
    /// - columns: 当前真实视口和实际字体确认的视觉列。
    /// - narrow: 此原文已通过的多字节窄字母证据；纯 ASCII 请求为空。
    /// - deadline: 完整原文及窗口准备共用的截止。
    /// 返回：全部原字节断点及稀疏锚点，字符、原文或容量无法确认时不发布。
    public init?(
        text: PieceTree,
        range: ByteRange,
        columns: Int,
        narrow: PlainNarrowUnicodeLine?,
        deadline: ContinuousClock.Instant
    ) throws {
        try self.init(
            text: text,
            range: range,
            columns: columns,
            narrow: narrow,
            han: nil,
            deadline: deadline
        )
    }

    /// 业务作用：全角汉字与明确标点采用实测级联字体的固定字形数及原始断行边界。
    /// 参数说明:
    /// - text: 当前提交的不可变正文。
    /// - range: 排除原始结束符的完整逻辑行。
    /// - columns: 当前容器和实际全角字体确认的每行字形数。
    /// - han: 同一完整原行的全角字符证据。
    /// - deadline: 全部字体范围的共同准备截止。
    /// 返回：原始字节软换行，遇到窄字形、超限或源变化时不发布部分索引。
    public init?(
        text: PieceTree,
        range: ByteRange,
        columns: Int,
        fullWidth han: PlainHanLine,
        deadline: ContinuousClock.Instant
    ) throws {
        // 韩文和假名有各自的字体与断行条件，不能沿用汉字的标点模型。
        guard !han.containsHangulSyllables, !han.containsOnlyHalfwidthKana, !han.containsHalfwidthKanaMarks,
            !han.containsOnlyFullwidthKana, !han.containsFullwidthKanaMarks, !han.containsHanAndKana
        else {
            return nil
        }
        try self.init(text: text, range: range, columns: columns, narrow: nil, han: han, deadline: deadline)
    }

    /// 业务作用：根据实际容器的半角步距记录完整断点，保留单附标组合及假名行首约束。
    /// 参数说明:
    /// - text: 当前已提交的不可变正文。
    /// - range: 排除实际结束符后的完整物理行范围。
    /// - columns: 当前实际字体及容器可容纳的半角步距。
    /// - source: 绑定同一正文的独立半角假名或已确认单附标组合。
    /// - deadline: 完整断点计算共同遵守的截止。
    /// 返回：完整断点和稀疏锚点。来源或字形范围失配时为空，取消和超限终止本次准备。
    public static func withHalfwidthKana(
        text: PieceTree,
        range: ByteRange,
        columns: Int,
        source: PlainHanLine,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        guard source.containsOnlyHalfwidthKana || source.containsHalfwidthKanaMarks else {
            return nil
        }
        return try Self(
            text: text,
            range: range,
            columns: columns,
            narrow: nil,
            han: source,
            deadline: deadline
        )
    }

    /// 业务作用：为实际原生等步距的纯全角假名建立带日文行首约束的完整断点。
    /// 参数说明:
    /// - text: 当前已提交的完整不可变正文。
    /// - range: 排除实际结束符后的原字节行范围。
    /// - columns: 当前字体与原生容器确认可容纳的完整字形数。
    /// - source: 已证明与当前行同源的独立全角假名。
    /// - deadline: 本次布局所有准备共用的截止。
    /// 返回：完整的实际原字节断点。来源失配或不具备等步距资格时为空。
    public static func withFullwidthKana(
        text: PieceTree,
        range: ByteRange,
        columns: Int,
        source: PlainHanLine,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        guard source.containsOnlyFullwidthKana, source.fullwidthKanaMetrics == nil else {
            return nil
        }
        return try Self(text: text, range: range, columns: columns, narrow: nil, han: source, deadline: deadline)
    }

    /// 业务作用：用真实字形宽度和日文行首规则为纯全角假名建立原始软换行索引。
    /// 参数说明:
    /// - text: 当前已提交的完整不可变正文。
    /// - range: 排除物理行尾的完整原字节范围。
    /// - source: 当前行已证明的纯全角假名原文，可能含已确认的单附标组合。
    /// - metrics: 原生字体、当前容器和实际拟合上界。
    /// - deadline: 整条逻辑行的共同测量截止。
    /// 返回：完整的原生断点。来源不同、配置不足、取消或超量时无法发布。
    public static func withMeasuredFullwidthKana(
        text: PieceTree,
        range: ByteRange,
        source: PlainHanLine,
        metrics: FullwidthKanaWrapMetrics,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        guard source.containsOnlyFullwidthKana || source.containsFullwidthKanaMarks,
            source.containsFullwidthKanaMarks == metrics.includesMarks
        else {
            return nil
        }
        return try Self(
            text: text,
            range: range,
            columns: metrics.columns,
            narrow: nil,
            han: source,
            variableKana: metrics,
            deadline: deadline
        )
    }

    /// 业务作用：按实际同宽字形容量为基本汉字与全角假名记录日文行首约束。
    /// 参数说明:
    /// - text: 当前不可变的完整文档。
    /// - range: 排除原始行尾的逻辑行范围。
    /// - columns: 在当前字体和容器内实测的完整字形上限。
    /// - source: 同一原文的完整混排证据。
    /// - deadline: 当前测量使用的统一截止。
    /// 返回：复验后的完整断点，来源或字形证据不足时为空。
    public static func withHanAndKana(
        text: PieceTree,
        range: ByteRange,
        columns: Int,
        source: PlainHanLine,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        guard source.containsHanAndKana else {
            return nil
        }
        return try withMixedKana(
            text: text,
            range: range,
            columns: columns,
            source: source,
            deadline: deadline
        )
    }

    /// 业务作用：为实际同宽的全角假名混排行保存原生容量和合法行首。
    /// 参数说明:
    /// - text: 当前完整原文的不可变快照。
    /// - range: 排除原结束符的完整物理行。
    /// - columns: 当前容器实测的完整字形容量。
    /// - source: 同一原文的合格全角假名混排证据。
    /// - deadline: 当前正文、容器与辅助索引共用的截止。
    /// 返回：来源和字形都有效时生成完整断点；已知多步距时拒绝固定容量。
    public static func withMixedKana(
        text: PieceTree,
        range: ByteRange,
        columns: Int,
        source: PlainHanLine,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        guard source.kanaCompanion != nil, source.mixedKanaMetrics == nil, !source.containsFullwidthKanaMarks
        else {
            return nil
        }
        return try Self(
            text: text,
            range: range,
            columns: columns,
            narrow: nil,
            han: source,
            deadline: deadline
        )
    }

    /// 业务作用：为有不同原生步距或连续假名上下文的混排行记录真实断点和级联锚点。
    /// 参数说明:
    /// - text: 当前不可变的完整文档。
    /// - range: 排除原物理结束符的真实字节范围。
    /// - source: 同一原文的混排行独立字形证据。
    /// - metrics: 当前物理段首、字体和实际容器的原生拟合条件。
    /// - deadline: 整条原文断点准备前固定的截止。
    /// 返回：完整断点与稀疏级联状态；来源、配置或范围不可用时为空。
    public static func withMeasuredHanAndKana(
        text: PieceTree,
        range: ByteRange,
        source: PlainHanLine,
        metrics: HanKanaWrapMetrics,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        guard source.containsHanAndKana else {
            return nil
        }
        return try withMeasuredMixedKana(
            text: text,
            range: range,
            source: source,
            metrics: metrics,
            deadline: deadline
        )
    }

    /// 业务作用：为全角假名混排行记录使用当前实际步距与容器计算的完整断点。
    /// 参数说明:
    /// - text: 当前完整原文的不可变快照。
    /// - range: 排除原结束符的完整物理行。
    /// - source: 同一原文的完整混排行资格。
    /// - metrics: 已按该混排行原物理段首和容器确认的步距。
    /// - deadline: 当前行布局与索引共用的截止。
    /// 返回：复验原字节、文字组合及实际配置后的完整断点，证据不一致时为空。
    public static func withMeasuredMixedKana(
        text: PieceTree,
        range: ByteRange,
        source: PlainHanLine,
        metrics: HanKanaWrapMetrics,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        guard source.kanaCompanion == metrics.glyphs.kanaCompanion,
            source.containsFullwidthKanaMarks == (metrics.markedKana != nil),
            source.mixedKanaMetrics == nil || source.mixedKanaMetrics == metrics.glyphs
        else {
            return nil
        }
        return try Self(
            text: text,
            range: range,
            columns: metrics.columns,
            narrow: nil,
            han: source,
            variableMixedKana: metrics,
            deadline: deadline
        )
    }

    /// 业务作用：为 ASCII 字母数字和真正的 Tab 保留每个视觉行的完整原始断点。
    /// 参数说明:
    /// - text: 当前提交的不可变正文。
    /// - range: 排除实际结束符后的完整逻辑行。
    /// - columns: 当前真实容器及原生字体提供的普通列数。
    /// - tabs: 已确认同一原文及当前语言制表宽度的索引。
    /// - deadline: 制表与视觉断行准备共用的截止。
    /// 返回：完整的视觉行字节坐标；出现其它字符、源失配或超限时拒绝。
    public init?(
        text: PieceTree,
        range: ByteRange,
        columns: Int,
        tabs: ASCIITabColumns,
        deadline: ContinuousClock.Instant
    ) throws {
        try self.init(
            text: text,
            range: range,
            columns: columns,
            narrow: nil,
            han: nil,
            tabs: tabs,
            deadline: deadline
        )
    }

    /// 业务作用：可打印 ASCII 的普通标点采用系统分词器的实际断行，范围超过有界分页时须有明确自然边界。
    /// 参数说明:
    /// - text: 当前已提交的不可变正文。
    /// - range: 完整物理行排除真实换行后的原始字节范围。
    /// - columns: 由当前容器与实际等宽字体共同确认的视觉列数。
    /// - tabs: 含真实制表时提供同一原文及当前语言制表宽度的完整索引。
    /// - deadline: 本次完整断行准备的共享截止。
    /// 返回：全部真实原字节断点及就近查询索引，无法得到完整原生分页时为空。
    public static func withASCIIPunctuation(
        text: PieceTree,
        range: ByteRange,
        columns: Int,
        tabs: ASCIITabColumns? = nil,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        try Self(
            text: text,
            range: range,
            columns: columns,
            narrow: nil,
            han: nil,
            tabs: tabs,
            allowsPunctuation: true,
            deadline: deadline
        )
    }

    /// 业务作用：等宽标点可与实际确认的窄字母混排，断行始终定位到完整 UTF-8 字符边界。
    /// 参数说明:
    /// - text: 当前已提交的不可变正文。
    /// - range: 整个物理行排除实际换行后的原字节范围。
    /// - columns: 当前等宽字体与容器确认的完整字形列数。
    /// - narrow: 同一原文的独立窄字母集合和字节位置证明。
    /// - deadline: 所有原生断行和坐标准备共用的截止。
    /// 返回：原生分词页、均匀视觉列数与原字节完整对应时发布索引。
    public static func withNarrowPunctuation(
        text: PieceTree,
        range: ByteRange,
        columns: Int,
        narrow: PlainNarrowUnicodeLine,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        try Self(
            text: text,
            range: range,
            columns: columns,
            narrow: narrow,
            han: nil,
            allowsPunctuation: true,
            deadline: deadline
        )
    }

    /// 业务作用：窄字母、ASCII 标点与真实 Tab 混排时保留各视觉行的制表原点及原文断点。
    /// 参数说明:
    /// - text: 当前已提交的不可变正文。
    /// - range: 排除换行符后的完整原字节范围。
    /// - columns: 实际容器与等宽字体测得的完整列数。
    /// - tabs: 同一原文的混排制表证据，范围必须只有独立窄字形。
    /// - deadline: 原字节、断行与制表索引共享的截止。
    /// 返回：全部视觉行确认后发布；包含全角字符或来源不一致时不建立索引。
    public static func withNarrowTabs(
        text: PieceTree,
        range: ByteRange,
        columns: Int,
        tabs: HanTabColumns,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        try Self(
            text: text,
            range: range,
            columns: columns,
            narrow: nil,
            han: nil,
            narrowTabs: tabs,
            allowsPunctuation: true,
            deadline: deadline
        )
    }

    /// 业务作用：保留已证实的拉丁、希腊和西里尔组合、窄字母与标点边界，制表以各视觉行首为起点。
    /// 参数说明:
    /// - text: 当前已提交的不可变正文。
    /// - range: 排除物理换行的完整原字节范围。
    /// - columns: 实际字体和容器测得的列数。
    /// - source: 同一正文中已经确认的组合字形、独立字母及制表网格。
    /// - deadline: 本次资格检查和断行共用的截止。
    /// 返回：所有视觉行均可定位时提供索引。存在无法解释的原生断点或不能复用原文时为空。
    public static func withCombiningWords(
        text: PieceTree,
        range: ByteRange,
        columns: Int,
        source: PlainCombiningLine,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        try Self(
            text: text,
            range: range,
            columns: columns,
            narrow: nil,
            han: nil,
            combining: source,
            allowsPunctuation: source.containsASCIIPunctuation,
            deadline: deadline
        )
    }

    /// 业务作用：基本汉字、已支持标点和 ASCII 词共用真实容器，每个视觉行按自身字体组成确认高度。
    /// 参数说明:
    /// - text: 当前不可变正文。
    /// - range: 排除实际换行符后的完整物理行范围。
    /// - columns: 当前基础字体的原生列数，用于确认视口身份。
    /// - source: 已证明属于同一行的汉字与 ASCII 字形范围。
    /// - metrics: 当前真实基础及级联字体的容器、步距与行高。
    /// - deadline: 所有实际断行与垂直定位共用的截止。
    /// 返回：全部字形及可用断点确认后提供索引，存在无法定位的段落语境时为空。
    public static func withMixedHan(
        text: PieceTree,
        range: ByteRange,
        columns: Int,
        source: PlainHanLine,
        metrics: MixedHanWrapMetrics,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        try mixedHanIndex(
            text: text,
            range: range,
            columns: columns,
            han: source,
            tabs: nil,
            metrics: metrics,
            deadline: deadline
        )
    }

    /// 业务作用：以同一组全角和窄字形步距建立混排断点，存在真实 Tab 时从各视觉行首计算停靠。
    /// 参数说明:
    /// - text: 当前不可变正文。
    /// - range: 排除物理行尾的完整逻辑行。
    /// - columns: 当前容器采用的基础字体列数。
    /// - source: 同一正文中已确认的全角字符、窄字母及可选真实 Tab 的原字节和逻辑列证据。
    /// - metrics: 当前真实容器的两种字体步距及行高。
    /// - deadline: 同一测量请求的完整截止。
    /// 返回：确认行宽、标点断点及两类字体后提供完整索引，缺少原生证据时为空。
    public static func withMixedHanTabs(
        text: PieceTree,
        range: ByteRange,
        columns: Int,
        source: HanTabColumns,
        metrics: MixedHanWrapMetrics,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        try mixedHanIndex(
            text: text,
            range: range,
            columns: columns,
            han: nil,
            tabs: source,
            metrics: metrics,
            deadline: deadline
        )
    }

    /// 业务作用：有无真实制表的混排行共享标点分词与整行发布条件。
    /// 参数说明:
    /// - text: 固定的完整原正文。
    /// - range: 当前逻辑行正文的原字节范围。
    /// - columns: 当前基础字体实际列数。
    /// - han: 无制表行的完整字形证据。
    /// - tabs: 含预组窄字母或真实 Tab 的混排行字形及逻辑列证据。
    /// - metrics: 当前两种实际字体及容器度量。
    /// - deadline: 两次原生断行尝试共同遵守的截止。
    /// 返回：原位置和度量确认为同一段时提供完整索引；缺少断点或字形证据时为空。
    private static func mixedHanIndex(
        text: PieceTree,
        range: ByteRange,
        columns: Int,
        han: PlainHanLine?,
        tabs: HanTabColumns?,
        metrics: MixedHanWrapMetrics,
        deadline: ContinuousClock.Instant
    ) throws -> Self? {
        // 断点和行高必须绑定实际字形与制表来源，字体步距相近也不能混用两种文字资格。
        guard (han?.containsHangulSyllables ?? tabs?.usesHangulFont) == metrics.usesHangulFont,
            tabs?.metrics.hangulAdvance == metrics.hangulAdvance
        else {
            return nil
        }
        do {
            return try Self(
                text: text,
                range: range,
                columns: columns,
                narrow: nil,
                han: han,
                mixedHan: metrics,
                narrowTabs: tabs,
                deadline: deadline
            )
        }
        catch Refusal.punctuation {
            // 确认标点后须在同一截止内重算整个逻辑行，前后断点才能使用同一份分词证据。
            return try Self(
                text: text,
                range: range,
                columns: columns,
                narrow: nil,
                han: han,
                mixedHan: metrics,
                narrowTabs: tabs,
                allowsPunctuation: true,
                deadline: deadline
            )
        }
    }

    /// 业务作用：不同字体类型复用同一完整视觉行索引和有界稀疏锚点。
    /// 参数说明:
    /// - text: 当前固定的原正文。
    /// - range: 待确认的完整逻辑行原字节范围。
    /// - columns: 实际对应字体和容器的列数。
    /// - narrow: 可选的同源多字节窄字母证明。
    /// - han: 可选的同源全角字形证明。
    /// - mixedHan: 存在窄字形及全角字形时采用的实际原生度量。
    /// - tabs: 可选的同源原始 ASCII 制表证明。
    /// - narrowTabs: 可选的已确认包含独立窄字母或全角字形的同源制表证明。
    /// - combining: 可选的同源组合字形边界及制表网格。
    /// - hebrew: 可选的同源希伯来字母证据及真实容器度量。
    /// - mixedHebrew: 同一希伯来与 ASCII 混排的方向来源、容器度量和可选制表证据。
    /// - hebrewTabs: 可选的希伯来字母与实际制表证据及右到左容器度量。
    /// - allowsPunctuation: 已请求逐页解释原生可用标点断行时为真。
    /// - deadline: 准备任务的共同截止。
    /// 返回：字体类别和所有边界已经核对的完整索引，超量或非法字符时拒绝。
    private init?(
        text: PieceTree,
        range: ByteRange,
        columns: Int,
        narrow: PlainNarrowUnicodeLine?,
        han: PlainHanLine?,
        variableKana: FullwidthKanaWrapMetrics? = nil,
        variableMixedKana: HanKanaWrapMetrics? = nil,
        mixedHan: MixedHanWrapMetrics? = nil,
        tabs: ASCIITabColumns? = nil,
        narrowTabs: HanTabColumns? = nil,
        combining: PlainCombiningLine? = nil,
        hebrew: (source: PlainHebrewLine, metrics: HebrewWrapMetrics)? = nil,
        mixedHebrew: (source: MixedHebrewLine, metrics: HebrewWrapMetrics, tabs: HanTabColumns?)? = nil,
        hebrewTabs: (source: HanTabColumns, metrics: HebrewWrapMetrics)? = nil,
        allowsPunctuation: Bool = false,
        deadline: ContinuousClock.Instant
    ) throws {
        guard range.lower >= 0, range.upper > range.lower, range.upper <= text.byteCount,
            range.count <= 1_073_741_824, (1...8192).contains(columns)
        else {
            return nil
        }
        let script: Script
        if let hebrew {
            guard hebrew.source.range == range, hebrew.source.matches(text) else {
                return nil
            }
            let marks =
                (hebrew.source.markedPairs.isEmpty ? 0 : 1) + (hebrew.source.markedDoubles.isEmpty ? 0 : 1)
            script = .hebrew(hebrew.metrics, markLimit: marks)
        }
        else if let mixedHebrew {
            // 扫描器只解读已确认的同根字节，未确认的方向控制符不能取得视觉行发布资格。
            guard mixedHebrew.source.containsTab == (mixedHebrew.tabs != nil),
                mixedHebrew.source.range == range, mixedHebrew.source.matches(text)
            else {
                return nil
            }
            let marks =
                (mixedHebrew.source.markedPairs.isEmpty ? 0 : 1)
                + (mixedHebrew.source.markedDoubles.isEmpty ? 0 : 1)
            if let tabs = mixedHebrew.tabs {
                let grid = tabs.metrics
                let metrics = mixedHebrew.metrics
                // 仅接受同一原文及确定的制表停靠，设置或字体变化必须重新生成断点和逻辑列。
                guard tabs.hebrewLetters, tabs.containsTab, tabs.range == range,
                    tabs.matches(text, tabWidth: grid.tabWidth),
                    grid.asciiAdvance == metrics.spaceAdvance, grid.hanAdvance == metrics.letterAdvance
                else {
                    return nil
                }
                let end = try Self.finalContentEnd(in: text, range: range, deadline: deadline)
                script = .hebrewTabs(metrics, grid, contentEnd: end, markLimit: marks, includesASCII: true)
            }
            else {
                script = .mixedHebrew(mixedHebrew.metrics, markLimit: marks)
            }
        }
        else if let hebrewTabs {
            let source = hebrewTabs.source
            let metrics = hebrewTabs.metrics
            let grid = source.metrics
            // 逻辑列必须来自同一个希伯来文范围，通用全角及 ASCII 证据不能代替当前制表网格。
            guard source.hebrewLetters, source.containsTab, source.range == range,
                source.matches(text, tabWidth: grid.tabWidth),
                grid.asciiAdvance == metrics.spaceAdvance, grid.hanAdvance == metrics.letterAdvance
            else {
                return nil
            }
            let end = try Self.finalContentEnd(in: text, range: range, deadline: deadline)
            let marks =
                (source.hebrewMarkedPairs.isEmpty ? 0 : 1) + (source.hebrewMarkedDoubles.isEmpty ? 0 : 1)
            script = .hebrewTabs(metrics, grid, contentEnd: end, markLimit: marks, includesASCII: false)
        }
        else if let han {
            guard han.range == range, han.matches(text) else {
                return nil
            }
            if let mixedHan, han.characterCount * 3 != range.count {
                script = .mixedHan(mixedHan)
            }
            else if mixedHan == nil, han.characterCount * 3 == range.count {
                if han.containsOnlyHalfwidthKana || han.containsHalfwidthKanaMarks {
                    script = .halfwidthKana
                }
                else if let companion = han.kanaCompanion {
                    // 保留附标的混排行必须使用同一文字和字体的组合证据，不能采用固定列估算。
                    guard han.containsFullwidthKanaMarks == (variableMixedKana?.markedKana != nil) else {
                        return nil
                    }
                    script = variableMixedKana.map(Script.variableMixedKana) ?? .mixedKana(companion)
                }
                else if han.containsFullwidthKanaMarks {
                    // 附标不能进入独立字形的固定列索引，必须具备当前字体的完整组合度量。
                    guard let variableKana, variableKana.includesMarks else {
                        return nil
                    }
                    script = .variableFullwidthKana(variableKana)
                }
                else if han.containsOnlyFullwidthKana {
                    script = variableKana.map(Script.variableFullwidthKana) ?? .fullwidthKana
                }
                else {
                    script = .han
                }
            }
            else {
                return nil
            }
        }
        else if let narrow {
            guard narrow.range == range, narrow.matches(text) else {
                return nil
            }
            script = .narrow
        }
        else if let combining {
            guard combining.range == range, combining.matches(text, tabWidth: combining.tabWidth ?? 4) else {
                return nil
            }
            let end = try Self.finalContentEnd(in: text, range: range, deadline: deadline)
            script = .combining(width: combining.tabWidth, contentEnd: end)
        }
        else if let tabs {
            guard tabs.range == range, tabs.matches(text, width: tabs.tabWidth) else {
                return nil
            }
            let end = try Self.finalContentEnd(in: text, range: range, deadline: deadline)
            script = .tabbed(width: tabs.tabWidth, contentEnd: end, narrowLetters: false)
        }
        else if let narrowTabs {
            let width = narrowTabs.metrics.tabWidth
            guard narrowTabs.range == range, narrowTabs.matches(text, tabWidth: width) else {
                return nil
            }
            if let mixedHan {
                let grid = narrowTabs.metrics
                guard narrowTabs.hasFullWidthCharacters,
                    grid.asciiAdvance == mixedHan.asciiAdvance, grid.hanAdvance == mixedHan.hanAdvance,
                    grid.hangulAdvance == mixedHan.hangulAdvance
                else {
                    return nil
                }
                let end = try Self.finalContentEnd(
                    in: text,
                    range: range,
                    includesFullwidthSpace: true,
                    deadline: deadline
                )
                script = .mixedHanTabs(
                    mixedHan,
                    grid,
                    contentEnd: end,
                    containsTab: narrowTabs.containsTab,
                    containsCombining: narrowTabs.combiningLine != nil,
                    koreanWidths: try narrowTabs.wrappedKoreanWidths(deadline: deadline)
                )
            }
            else {
                guard !narrowTabs.hasFullWidthCharacters, !narrowTabs.narrowScalars.isEmpty else {
                    return nil
                }
                let end = try Self.finalContentEnd(in: text, range: range, deadline: deadline)
                script = .tabbed(width: width, contentEnd: end, narrowLetters: true)
            }
        }
        else {
            guard text.isPrintableASCII(in: range) else {
                return nil
            }
            script = .ascii
        }
        let clusters = combining ?? narrowTabs?.combiningLine
        let punctuation: MonospaceLineBreaks?
        let fullwidthPunctuation = mixedHan != nil && han?.containsFullwidthPunctuation == true
        if allowsPunctuation || fullwidthPunctuation {
            guard
                let pages = try MonospaceLineBreaks(
                    text: text,
                    range: range,
                    allowsNarrowLetters: narrow != nil || narrowTabs != nil || clusters != nil,
                    allowsFullwidth: mixedHan != nil,
                    usesHangulFont: mixedHan?.usesHangulFont == true,
                    usesSeparatedScripts: mixedHan?.hangulAdvance != nil,
                    protectsCombining: clusters != nil,
                    deadline: deadline
                )
            else {
                return nil
            }
            punctuation = pages
        }
        else {
            punctuation = nil
        }
        var cursor = Cursor(text: text, range: range, script: script, punctuation: punctuation)
        var anchors = [Anchor(row: 0, byte: range.lower, y: 0)]
        var row = 0
        var start = range.lower
        var widest = 0
        var height = 0.0
        let narrowScalars =
            narrow?.scalars ?? narrowTabs?.narrowScalars ?? combining?.independentScalars ?? []
        do {
            repeat {
                // 全部逻辑行先完成并确认仍属同一次计算，才交给主线程用于远端导航。
                if row & 127 == 0 {
                    try Task.checkCancellation()
                    guard ContinuousClock.now < deadline else {
                        throw NateError.message("超长自动换行的原字节索引超过共同截止。")
                    }
                }
                if start - anchors[anchors.count - 1].byte >= Self.anchorDistance {
                    anchors.append(Anchor(row: row, byte: start, y: height, kanaContext: cursor.kanaContext))
                }
                let next = try cursor.nextRow(after: start, columns: columns)
                widest = max(widest, next.cells)
                if let mixedHan {
                    height += try Self.height(
                        of: ByteRange(start, next.end),
                        in: text,
                        metrics: mixedHan,
                        containsNarrowLetters: !narrowScalars.isEmpty || clusters != nil
                    )
                }
                start = next.end
                row += 1
            } while start < range.upper
        }
        catch Refusal.character {
            return nil
        }
        catch Refusal.row {
            throw NateError.message("超长自动换行的单个视觉行超过 65536 个原字节。")
        }
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else {
            throw NateError.message("超长自动换行的原字节索引超过共同截止。")
        }
        self.text = text
        self.script = script
        adjacentSource = narrowTabs?.adjacentScripts == nil ? nil : narrowTabs
        self.punctuation = punctuation
        self.range = range
        self.columns = columns
        self.anchors = anchors
        rowCount = row
        maximumRowLength = widest
        let hebrewCharacters =
            hebrew?.source.characterCount ?? mixedHebrew?.source.characterCount
            ?? hebrewTabs?.source.characterCount
        characterCount =
            han?.characterCount ?? narrow?.characterCount ?? narrowTabs?.characterCount
            ?? combining?.characterCount ?? hebrewCharacters ?? range.count
        self.narrowScalars = narrowScalars
        combiningPairs = clusters?.combiningPairs ?? []
        combiningTriples = clusters?.combiningTriples ?? []
        usesFullWidthFont = script == .han
        usesHalfwidthKanaFont = script == .halfwidthKana
        usesFullwidthKanaFont = script == .fullwidthKana || variableKana != nil
        containsExtendedIdeographs =
            han?.containsExtendedIdeographs == true || narrowTabs?.containsExtendedIdeographs == true
        mixedHanMetrics = mixedHan
        hebrewMarkedPairs =
            hebrew?.source.markedPairs ?? mixedHebrew?.source.markedPairs ?? hebrewTabs?.source
            .hebrewMarkedPairs ?? []
        hebrewMarkedDoubles =
            hebrew?.source.markedDoubles ?? mixedHebrew?.source.markedDoubles ?? hebrewTabs?.source
            .hebrewMarkedDoubles
            ?? []
        mixedHebrewSource = mixedHebrew?.source
        totalHeight = height
    }

    /// 业务作用：整个段落仅有一行时，原生布局允许最后的制表空白留在该行。
    /// 参数说明:
    /// - text: 当前真实制表索引所属的原文。
    /// - range: 完整物理行原字节范围。
    /// - includesFullwidthSpace: 原文已确认可含 Unicode 全角空格时为真。
    /// - deadline: 当前断行准备的共同截止。
    /// 返回：最后一个非空白字节之后的端点；全部为空白时返回行首。
    private static func finalContentEnd(
        in text: PieceTree,
        range: ByteRange,
        includesFullwidthSpace: Bool = false,
        deadline: ContinuousClock.Instant
    ) throws -> Int {
        var end = range.upper
        while end > range.lower {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw NateError.message("超长自动换行的尾随制表超过共同截止。")
            }
            var start = max(range.lower, end - 8192)
            if includesFullwidthSpace {
                // 从完整原标量开始扫描，尾部全角空格不会被读取分页的边界拆开。
                while !text.isBoundary(start) {
                    start += 1
                }
            }
            let bytes = text.bytes(in: ByteRange(start, end))
            var suffix = bytes.count
            while suffix > 0 {
                if bytes[suffix - 1] == 9 || bytes[suffix - 1] == 32 {
                    suffix -= 1
                }
                else if includesFullwidthSpace, suffix >= 3, bytes[suffix - 3] == 227,
                    bytes[suffix - 2] == 128, bytes[suffix - 1] == 128
                {
                    suffix -= 3
                }
                else {
                    return start + suffix
                }
            }
            end = start
        }
        return range.lower
    }

    /// 业务作用：不同修订、排版宽度或正文根不能使用另一份视觉行范围。
    /// 参数说明:
    /// - text: 当前视图使用的原正文。
    /// - columns: 视口重新确认的实际列数。
    /// 返回：当前宽度及来源均匹配时为真。
    public func matches(_ text: PieceTree, columns: Int) -> Bool {
        self.columns == columns && self.text.sourceIdentity == text.sourceIdentity
    }

    /// 业务作用：从最近已确认的视觉行起点恢复原位置，无需从长行开端重新扫描。
    /// 参数说明:
    /// - byte: 当前完整逻辑行内的原字节插入端点。
    /// - downstream: 是否采用断点之后的视觉行，文件行尾始终属于最后一个视觉行。
    /// 返回：实际视觉行号；原字节越界或证据不足时为空。
    public func row(at byte: Int, downstream: Bool) -> Int? {
        guard range.lower <= byte, byte <= range.upper, script == .ascii || text.isBoundary(byte) else {
            return nil
        }
        let target = max(range.lower, min(range.upper - 1, downstream ? byte : byte - 1))
        let anchor = anchor(at: target, by: \.byte)
        var row = anchor.row
        var start = anchor.byte
        var cursor = Cursor(text: text, range: range, script: script, punctuation: punctuation,
                            kanaContext: anchor.kanaContext)
        while let next = try? cursor.nextRow(after: start, columns: columns) {
            if target < next.end {
                return row
            }
            start = next.end
            row += 1
        }
        return nil
    }

    /// 业务作用：生成附近的完整视觉行，调用方可按原字节容量裁剪至实际渲染窗口。
    /// 参数说明:
    /// - row: 请求的起始真实视觉行号。
    /// - count: 请求的连续视觉行数，最多 4096。
    /// 返回：该窗口的完整原始范围，越界或计算失败时为空。
    public func rows(startingAt row: Int, count: Int) -> [ByteRange]? {
        guard row >= 0, (1...4096).contains(count), row < rowCount, count <= rowCount - row else {
            return nil
        }
        let anchor = anchor(at: row, by: \.row)
        var cursor = Cursor(text: text, range: range, script: script, punctuation: punctuation,
                            kanaContext: anchor.kanaContext)
        var start = anchor.byte
        var output: [ByteRange] = []
        output.reserveCapacity(count)
        for current in anchor.row..<(row + count) {
            guard let next = try? cursor.nextRow(after: start, columns: columns) else {
                return nil
            }
            if current >= row {
                output.append(ByteRange(start, next.end))
            }
            start = next.end
        }
        return output
    }

    /// 业务作用：为混排文本的小窗口恢复完整逻辑行中的原生纵向偏移。
    /// 参数说明:
    /// - row: 完整逻辑行内的视觉行号；末行之后可取得总高。
    /// 返回：经当前字体组合确认的累计高度，固定行高或无效位置为空。
    public func variableOffset(at row: Int) -> Double? {
        guard let mixedHanMetrics, (0...rowCount).contains(row) else {
            return nil
        }
        if row == rowCount {
            return totalHeight
        }
        let anchor = anchor(at: row, by: \.row)
        var cursor = Cursor(text: text, range: range, script: script, punctuation: punctuation)
        var start = anchor.byte
        var y = anchor.y
        for _ in anchor.row..<row {
            guard let next = try? cursor.nextRow(after: start, columns: columns),
                let height = try? Self.height(
                    of: ByteRange(start, next.end),
                    in: text,
                    metrics: mixedHanMetrics,
                    containsNarrowLetters: !narrowScalars.isEmpty || !combiningPairs.isEmpty
                        || !combiningTriples.isEmpty
                )
            else {
                return nil
            }
            y += height
            start = next.end
        }
        return y
    }

    /// 业务作用：字体高度不同的视觉行仍沿同一原始几何定位真实可见行。
    /// 参数说明:
    /// - y: 相对完整逻辑行顶部的实际纵向像素。
    /// 返回：包含位置的视觉行；超过范围时定位到相应首尾行，非混排索引为空。
    public func variableRow(at y: Double) -> Int? {
        guard let mixedHanMetrics, y.isFinite else {
            return nil
        }
        if y >= totalHeight {
            return rowCount - 1
        }
        let anchor = anchor(at: max(0, y), by: \.y)
        var cursor = Cursor(text: text, range: range, script: script, punctuation: punctuation)
        var start = anchor.byte
        var offset = anchor.y
        for row in anchor.row..<rowCount {
            guard let next = try? cursor.nextRow(after: start, columns: columns),
                let height = try? Self.height(
                    of: ByteRange(start, next.end),
                    in: text,
                    metrics: mixedHanMetrics,
                    containsNarrowLetters: !narrowScalars.isEmpty || !combiningPairs.isEmpty
                        || !combiningTriples.isEmpty
                )
            else {
                return nil
            }
            if y < offset + height {
                return row
            }
            offset += height
            start = next.end
        }
        return rowCount - 1
    }

    /// 业务作用：每个已确认的混排范围按实际存在的较高字体取得真实行高。
    /// 参数说明:
    /// - row: 已完整确认的视觉行原字节范围。
    /// - text: 原不可变正文。
    /// - metrics: 同一容器和字体的真实度量。
    /// - containsNarrowLetters: 逻辑行含两字节窄字母或附标，需单独辨别真正的全角字形时为真。
    /// 返回：全为窄字形或含全角字形的真实行高，原端点无效时终止。
    private static func height(
        of row: ByteRange,
        in text: PieceTree,
        metrics: MixedHanWrapMetrics,
        containsNarrowLetters: Bool
    ) throws -> Double {
        guard let positions = text.nsRange(row) else {
            throw Refusal.row
        }
        if metrics.hangulAdvance != nil {
            // 当前两种全角原生级联已确认使用同一段落行距，可直接保持无裁剪的纵坐标。
            return metrics.asciiHeight
        }
        guard positions.length != row.count else {
            return metrics.asciiHeight
        }
        // 双字节字母仍使用窄字形行高，只有经同源验证的三字节全角字形会抬高当前行。
        let hasHan = !containsNarrowLetters || text.bytes(in: row).contains { $0 >= 227 }
        return hasHan ? metrics.hanHeight : metrics.asciiHeight
    }

    /// 业务作用：按字节、视觉行或纵坐标定位最近的已证明锚点，只读取当前需要的局部原文。
    /// 参数说明:
    /// - target: 已验证的字节、实际视觉行或原生纵坐标。
    /// - order: 目标采用的单调索引字段。
    /// 返回：不超过目标的最后一个索引锚点。
    private func anchor<Value: Comparable>(at target: Value, by order: KeyPath<Anchor, Value>) -> Anchor {
        var lower = 0
        var upper = anchors.count
        while lower + 1 < upper {
            let middle = (lower + upper) / 2
            if anchors[middle][keyPath: order] <= target {
                lower = middle
            }
            else {
                upper = middle
            }
        }
        return anchors[lower]
    }
}
