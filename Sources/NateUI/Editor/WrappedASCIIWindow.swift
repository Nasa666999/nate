import AppKit
import NateCore

struct WrappedASCIIGeometry {
    let columns: Int
    let pitch: CGFloat
    let firstTop: CGFloat
    let firstBottom: CGFloat
}

@MainActor
final class WrappedASCIIWindow: VisualLineProjection {
    private let snapshot: DocumentSnapshot
    private let range: ByteRange
    private let lineOriginUTF16: Int
    private let font: NSFont
    private let appearance: NSAppearance
    private let containerWidth: CGFloat
    private let theme: EditorThemeDefinition?
    private let language: String?
    private let fontZoomAdjustment: CGFloat
    private let advance: CGFloat
    private let metrics: WrappedASCIIGeometry
    private let wordIndex: ASCIIWordWrapIndex?
    private let hanFont: NativeHanLineFont?
    private let markedKana: PlainHanLine?
    private let emoticonUnits: Int?
    private let skinToneClusters: EmoticonClusterLine?
    private let fixedByteWidth: Int
    let rowCount: Int
    private var rows: Range<Int>
    private var publishedCoverage: WindowCoverage?

    private struct WindowCoverage {
        let rows: Range<Int>
        let bytes: ByteRange
    }
    private var native: LineLayout
    private(set) var unavailableReason: String?

    var content: EditorContentManager {
        native.content
    }
    var manager: NSTextLayoutManager {
        native.manager
    }
    var renderedRange: ByteRange {
        publishedCoverage?.bytes ?? native.range
    }
    var characterCount: Int {
        wordIndex?.characterCount ?? skinToneClusters?.characterCount ?? range.count / fixedByteWidth
    }
    var width: CGFloat {
        if wordIndex?.hebrewMetrics != nil {
            return containerWidth
        }
        if let kana = wordIndex?.fullwidthKanaWrapMetrics, kana.includesMarks {
            return max(containerWidth, kana.glyphs.maximumClusterAdvance)
        }
        if let marked = wordIndex?.mixedKanaWrapMetrics?.markedKana {
            return max(containerWidth, marked.maximumClusterAdvance)
        }
        if let glyphs = wordIndex?.indexedKanaGlyphs {
            return max(containerWidth, glyphs.maximumAdvance)
        }
        return CGFloat(max(metrics.columns, wordIndex?.maximumRowLength ?? 0)) * advance
    }
    var height: CGFloat {
        if let variable = wordIndex?.variableOffset(at: rowCount) {
            return max(20, CGFloat(variable))
        }
        return max(20, metrics.firstBottom + CGFloat(rowCount - 1) * metrics.pitch)
    }
    private var variableWindowOffset: CGFloat?
    private var offsetY: CGFloat {
        variableWindowOffset ?? CGFloat(rows.lowerBound) * metrics.pitch
    }

    /// 业务作用：实际字体、原文和全部断行范围均有证据时才以原生窗口呈现超长软换行。
    /// 参数说明:
    /// - snapshot: 当前完整固定正文。
    /// - range: 本行的真实正文范围，排除原始物理行结束字节。
    /// - font: 当前视图字体，实际主题字体在下方求取。
    /// - appearance: 所属窗口当前外观。
    /// - containerWidth: 当前正文实际的软换行容器宽度。
    /// - theme: 当前编辑器的完整主题。
    /// - language: 当前绑定的原语言。
    /// - fontZoomAdjustment: 当前视图实际缩放差值。
    /// - tabWidth: 当前语言实际确认的制表宽度。
    /// - wordIndex: 含空格的同一原文及实际宽度已得到的完整断行索引。
    /// - ideographs: 可选的无制表全角字形证据，包含真实 Tab 的混排行从断行索引取得源证据。
    /// 返回：具备完整原生断行证据的初始窗口；不支持的内容、字体或宽度交回普通段落门禁。
    init?(
        snapshot: DocumentSnapshot,
        range: ByteRange,
        font: NSFont,
        appearance: NSAppearance,
        containerWidth: CGFloat,
        theme: EditorThemeDefinition?,
        language: String?,
        fontZoomAdjustment: CGFloat,
        tabWidth: Int = 4,
        wordIndex: ASCIIWordWrapIndex? = nil,
        ideographs: PlainHanLine? = nil
    ) {
        let actual = EditorThemePresentation.baseFont(
            font,
            theme: theme,
            language: language,
            adjustment: fontZoomAdjustment
        )
        let mixed = wordIndex?.mixedHanMetrics
        let hebrew = wordIndex?.hebrewMetrics
        let markedKana = ideographs.flatMap { source in
            source.containsHalfwidthKanaMarks || source.containsFullwidthKanaMarks ? source : nil
        }
        let variableKana = wordIndex?.fullwidthKanaWrapMetrics
        let variableMixedKana = wordIndex?.mixedKanaWrapMetrics
        let mixedScripts = mixed?.hangulAdvance != nil
        let han: NativeHanLineFont?
        if let mixed, mixedScripts {
            // 两种全角文字保持实际系统级联，独立字体坐标须与背景索引的三种度量一致。
            guard
                let grid = NativeHanProjection.separatedGrid(
                    base: actual,
                    ascii: mixed.asciiAdvance,
                    width: tabWidth,
                    appearance: appearance
                ), grid.metrics.hanAdvance == mixed.hanAdvance,
                grid.metrics.hangulAdvance == mixed.hangulAdvance
            else {
                return nil
            }
            han = nil
        }
        else if let mixed {
            let script: NativeHanLineFont.Script = mixed.usesHangulFont ? .hangul : .han
            guard ideographs.map({ $0.range == range && $0.matches(snapshot.text) }) != false,
                !mixed.usesHangulFont || ideographs?.containsHangulSyllables == true
                    || wordIndex?.tabWidth != nil,
                let resolved = NativeHanLineFont.resolve(from: actual, script: script)
            else {
                return nil
            }
            han = resolved
        }
        else if let ideographs, let first = ideographs.firstFullwidthKanaScalar {
            // 每个裁剪窗口沿完整物理段首的已确认级联绘制，软换行首字不能替换它。
            guard wordIndex?.usesFullwidthKanaFont == true,
                ideographs.range == range, ideographs.matches(snapshot.text),
                let kana = NativeHanLineFont.fullwidthKana(from: actual, first: first),
                let measured = ideographs.containsFullwidthKanaMarks
                    ? NativeFullwidthKanaFont.markedMetrics(
                        from: actual,
                        first: first,
                        appearance: appearance,
                        validatesCascade: true
                    )
                    : kana.kanaMetrics,
                (variableKana?.includesMarks == true) == ideographs.containsFullwidthKanaMarks,
                variableKana.map({ $0.glyphs == measured }) ?? measured.isUniform
            else {
                return nil
            }
            han = kana
        }
        else if let ideographs, let first = ideographs.firstMixedKanaScalar,
            let companion = ideographs.kanaCompanion
        {
            let marks =
                ideographs.containsFullwidthKanaMarks
                ? NativeHanKanaFont.markedMetrics(
                    from: actual,
                    first: first,
                    companion: companion,
                    appearance: appearance
                )
                : nil
            // 原始段首及连续假名级联必须与后台记录一致，视口切片首字不能更换原断点。
            guard wordIndex?.kanaCompanion == companion, ideographs.range == range,
                ideographs.matches(snapshot.text),
                let measured = NativeHanLineFont.mixedKana(from: actual, first: first, companion: companion),
                let metrics = measured.hanKanaMetrics,
                ideographs.containsFullwidthKanaMarks == (marks != nil),
                variableMixedKana?.markedKana == marks,
                variableMixedKana.map({ $0.glyphs == metrics })
                    ?? (metrics.isUniform && !metrics.hasKanaContext),
                ideographs.mixedKanaMetrics == nil
            else {
                return nil
            }
            han = measured
        }
        else if let ideographs {
            let script: NativeHanLineFont.Script
            if ideographs.containsOnlyHalfwidthKana || ideographs.containsHalfwidthKanaMarks {
                guard wordIndex?.usesHalfwidthKanaFont == true else {
                    return nil
                }
                script = .halfwidthKana
            }
            else {
                guard (wordIndex == nil && ideographs.hasFixedByteStride)
                    || (wordIndex?.usesFullWidthFont == true && !ideographs.containsHangulSyllables)
                else {
                    return nil
                }
                script = ideographs.containsOnlyHangulSyllables ? .hangul : .han
            }
            // 原断点和当前容器的字体必须属于同一字形类别，行首条件也必须与原文一致。
            guard ideographs.range == range, ideographs.matches(snapshot.text),
                ideographs.characterCount * 3 == range.count,
                let resolved = NativeHanLineFont.resolve(from: actual, script: script)
            else {
                return nil
            }
            han = resolved
        }
        else {
            guard wordIndex?.usesFullWidthFont != true, wordIndex?.usesHalfwidthKanaFont != true,
                wordIndex?.usesFullwidthKanaFont != true, wordIndex?.usesHanAndKanaFont != true
            else {
                return nil
            }
            han = nil
        }
        // 基本汉字和扩展 A 必须共享已确认的级联字体及原生步距，缺少证据时不能发布断点和光标位置。
        let needsExtensionA =
            ideographs?.containsExtendedIdeographs == true || wordIndex?.containsExtendedIdeographs == true
        guard
            !needsExtensionA || han?.permitsExtensionA == true
                || mixedScripts
                    && NativeHanLineFont.resolve(from: actual, script: .han)?.permitsExtensionA == true
        else {
            return nil
        }
        // 断行必须拥有完整原文与实际字体证据，纯全角正文的步距来自对应文字的实际级联字体。
        guard range.count > EditorNativeLayoutPolicy.maximumParagraphBytes,
            snapshot.text.byteCount <= EditorNativeLayoutPolicy.maximumDocumentBytes,
            containerWidth.isFinite, containerWidth > 0
        else {
            return nil
        }
        let needsEmoticonProof = wordIndex == nil && ideographs == nil
        let independent = needsEmoticonProof && snapshot.text.containsOnlyEmoticons(in: range)
        let includesSkinTone =
            needsEmoticonProof && !independent && snapshot.text.containsOnlyEmoticonSkinTones(in: range)
        let emoticonUnits = independent ? 2 : includesSkinTone ? 4 : nil
        let skinToneClusters =
            needsEmoticonProof && emoticonUnits == nil
            ? EmoticonClusterLine(text: snapshot.text, range: range) : nil
        let emoticonAdvance = emoticonUnits.flatMap { units in
            NativeEmoticonGeometry.advance(
                font: actual,
                appearance: appearance,
                source: includesSkinTone ? .skinTones : .independent
            )
            .map { $0 / CGFloat(units) }
        }
        let mixedEmoticonAdvance =
            skinToneClusters == nil
            ? nil
            : NativeEmoticonGeometry.advance(font: actual, appearance: appearance, source: .mixedSkinTones)
        // 原生彩色字形按完整簇验证，只有确认整簇步距后才能按 UTF-16 单元换算实际列数。
        guard emoticonUnits == nil || emoticonAdvance != nil,
            skinToneClusters == nil || mixedEmoticonAdvance != nil,
            let advance = emoticonAdvance ?? mixedEmoticonAdvance ?? hebrew.map({ CGFloat($0.letterAdvance) })
                ?? (mixed == nil ? han?.advance : nil)
                    ?? NativeMonospaceGeometry.uniformAdvance(actual, appearance: appearance),
            hebrew != nil || containerWidth / advance <= 8192,
            let lineOrigin = snapshot.text.utf16Offset(byte: range.lower)
        else {
            return nil
        }
        if let hebrew {
            // 视图字体或宽度已变化时不能沿旧索引回放原生断点。
            guard hebrew.width == Double(containerWidth),
                let measured = HebrewAdvances(font: actual, appearance: appearance),
                Double(measured.letter) == hebrew.letterAdvance,
                Double(measured.space) == hebrew.spaceAdvance,
                wordIndex?.usesMixedHebrewWords != true
                    || measured.provesLeftToRightText(
                        usesDigits: wordIndex?.mixedHebrewUsesDigits == true,
                        font: actual,
                        appearance: appearance
                    ),
                measured.proves(
                    wordIndex?.hebrewMarkedPairs ?? [],
                    doubles: wordIndex?.hebrewMarkedDoubles ?? [],
                    font: actual,
                    appearance: appearance
                )
            else {
                return nil
            }
        }
        if let mixed {
            // 后台纵坐标和断点只属于同一容器与已确认的字体，重新定位前须确认原测量仍匹配。
            guard mixed.width == Double(containerWidth), mixed.asciiAdvance == Double(advance),
                mixedScripts || han.map({ Double($0.advance) }) == mixed.hanAdvance
            else {
                return nil
            }
        }
        let byteWidth = emoticonUnits != nil ? 2 : (han == nil ? 1 : 3)
        let total = wordIndex?.characterCount ?? range.count / byteWidth
        let totalColumns = skinToneClusters?.glyphCount ?? total
        let sample: ByteRange
        let expected: WrappedASCIIGeometry?
        let indexedRows: [ByteRange]?
        if let wordIndex {
            if let width = wordIndex.tabWidth {
                guard width == tabWidth,
                    hebrew != nil
                        || NativeMonospaceGeometry.provesTabStops(
                            actual,
                            width: width,
                            advance: advance,
                            appearance: appearance
                        )
                else {
                    return nil
                }
            }
            if !wordIndex.narrowScalars.isEmpty,
                !NativeNarrowUnicodeFont.proves(
                    wordIndex.narrowScalars,
                    font: actual,
                    advance: advance,
                    appearance: appearance
                )
            {
                return nil
            }
            if !wordIndex.combiningPairs.isEmpty || !wordIndex.combiningTriples.isEmpty,
                !NativeNarrowUnicodeFont.provesCombining(
                    wordIndex.combiningPairs,
                    triples: wordIndex.combiningTriples,
                    font: actual,
                    advance: advance,
                    appearance: appearance,
                    tabWidth: wordIndex.tabWidth
                )
            {
                return nil
            }
            let grid: WrappedASCIIGeometry?
            if let variableKana, let han {
                // 容器和字体变更会改变视觉断点。原始段首级联与已发布索引都要复验。
                guard
                    let measured = Self.measuredFullwidthKana(
                        font: actual,
                        width: containerWidth,
                        appearance: appearance,
                        kana: han,
                        marked: variableKana.includesMarks ? variableKana.glyphs : nil
                    ), measured.metrics == variableKana
                else {
                    return nil
                }
                grid = measured.geometry
            }
            else if let variableMixedKana, let han {
                // 宽度或真实级联变化后，旧坐标不能用于当前混排容器。
                guard
                    let measured = Self.measuredHanKana(
                        font: actual,
                        width: containerWidth,
                        appearance: appearance,
                        hanKana: han,
                        marked: variableMixedKana.markedKana
                    ), measured.metrics == variableMixedKana
                else {
                    return nil
                }
                grid = measured.geometry
            }
            else if hebrew == nil {
                grid = Self.referenceGeometry(
                    font: actual,
                    width: containerWidth,
                    appearance: appearance,
                    hanFont: mixed == nil ? han : nil
                )
            }
            else {
                grid = nil
            }
            guard let columns = hebrew?.columns ?? grid?.columns,
                wordIndex.range == range, wordIndex.matches(snapshot.text, columns: columns),
                let first = wordIndex.rows(startingAt: 0, count: 1)?.first
            else {
                return nil
            }
            sample = first
            indexedRows = [first]
            expected = grid
        }
        else if let skinToneClusters {
            let glyphs = min(skinToneClusters.glyphCount, max(1, Int(containerWidth / advance)) * 4)
            guard let end = skinToneClusters.character(atGlyph: glyphs),
                let byte = skinToneClusters.byte(at: end)
            else {
                return nil
            }
            sample = ByteRange(range.lower, byte)
            indexedRows = nil
            expected = nil
        }
        else {
            guard emoticonUnits != nil || han != nil || snapshot.text.isAlphanumericASCII(in: range) else {
                return nil
            }
            let clusterUnits = emoticonUnits ?? 1
            let guess = max(1, Int(containerWidth / (advance * CGFloat(clusterUnits)))) * clusterUnits
            sample = ByteRange(range.lower, range.lower + min(total, guess * 4) * byteWidth)
            indexedRows = nil
            expected = nil
        }
        var sampleRange = sample
        var sampleRows = indexedRows
        var coverage: WindowCoverage?
        if let wordIndex, wordIndex.usesAdjacentHanAndHangul {
            guard let context = Self.adjacentContext(in: wordIndex, around: 0..<1) else {
                return nil
            }
            sampleRange = context.source
            sampleRows = context.spans
            coverage = context.coverage
        }
        else if let wordIndex, wordIndex.mixedHebrewRequiresContext {
            // 启动窗口和远处窗口采用同一原文方向边界，首行测量不能只保留数字字串的一部分。
            guard
                let context = Self.hebrewContext(in: wordIndex, around: 0..<1)
                    ?? Self.hebrewContext(in: wordIndex, around: 0..<1, padding: 0)
            else {
                return nil
            }
            sampleRange = context.source
            sampleRows = context.spans
            coverage = context.coverage
        }
        // 全角分解字形沿用物理段首的级联，在同一字体范围内排版基字和附标。
        let renderingHan =
            markedKana?.containsHalfwidthKanaMarks == true
            ? nil
            : (markedKana == nil ? han : han?.keepingFullwidthKanaClusters())
        var verified: (LineLayout, WrappedASCIIGeometry)?
        for attempt in 0...1 {
            if attempt == 1 {
                // 独立空白片段可能改变 TextKit 的方向和尾部断行，只用相邻真实行补足上下文。
                guard let wordIndex,
                    let context = wordIndex.usesAdjacentHanAndHangul
                        ? Self.adjacentContext(in: wordIndex, around: 0..<1, padding: 32)
                        : Self.hebrewContext(in: wordIndex, around: 0..<1)
                else {
                    break
                }
                sampleRange = context.source
                sampleRows = context.spans
                coverage = context.coverage
            }
            let candidate = Self.layout(
                snapshot: snapshot,
                range: sampleRange,
                font: font,
                appearance: appearance,
                width: containerWidth,
                theme: theme,
                language: language,
                fontZoomAdjustment: fontZoomAdjustment,
                hanFont: renderingHan?.startingKanaContext(
                    wordIndex?.kanaContext(before: sampleRange.lower) ?? .ordinary
                ),
                tabWidth: wordIndex?.tabWidth ?? 4,
                rightToLeft: hebrew != nil
            )
            if let geometry = Self.measured(
                candidate,
                advance: advance,
                wordIndex: wordIndex,
                indexedRows: sampleRows,
                confirmedRows: coverage?.rows,
                halfwidthKanaMarks: markedKana?.containsHalfwidthKanaMarks == true,
                emoticonUnits: emoticonUnits,
                variableEmoticonUnits: skinToneClusters != nil,
                expected: expected
            ) {
                verified = (candidate, geometry)
                break
            }
        }
        // 字形比容器宽时，候选仍须确认同一完整字形两侧的原生插入点。
        guard let (native, metrics) = verified else {
            return nil
        }
        self.snapshot = snapshot
        self.range = range
        lineOriginUTF16 = lineOrigin
        self.font = font
        self.appearance = appearance
        self.containerWidth = containerWidth
        self.theme = theme
        self.language = language
        self.fontZoomAdjustment = fontZoomAdjustment
        self.advance = advance
        self.metrics = metrics
        self.wordIndex = wordIndex
        hanFont = renderingHan
        self.markedKana = markedKana
        self.emoticonUnits = emoticonUnits
        self.skinToneClusters = skinToneClusters
        fixedByteWidth = byteWidth
        rowCount = wordIndex?.rowCount ?? (totalColumns - 1) / metrics.columns + 1
        // 只有末行也属于固定列边界时可复用试样窗口，避免将试样截断处冒用为完整长行的真实行末。
        let sampleColumns: Int
        if let skinToneClusters {
            guard let count = skinToneClusters.glyphColumn(at: sampleRange.count / 2) else {
                return nil
            }
            sampleColumns = count
        }
        else {
            sampleColumns = sampleRange.count / byteWidth
        }
        let completeSample = sampleRows != nil || sampleColumns.isMultiple(of: metrics.columns)
        rows = completeSample ? 0..<(sampleRows?.count ?? sampleColumns / metrics.columns) : 0..<0
        self.native = native
        publishedCoverage = coverage
        if !completeSample {
            project(covering: 0...0)
        }
    }

    /// 业务作用：用同一真实等宽字体和容器取得视觉列与行距，供后台读原文计算字间断点。
    /// 参数说明:
    /// - font: 已根据实际主题和缩放选定的原生字体。
    /// - width: 当前原生正文容器的真实宽度。
    /// - appearance: 当前编辑视图的外观。
    /// - hanFont: 测量实际全角网格时采用的已确认级联字体。
    /// - sample: 需要用指定真实字形步距校准列数时提供的字形和宽度。
    /// 返回：TextKit 实测的固定网格；字体或容器不能形成该网格时为空。
    static func referenceGeometry(
        font: NSFont,
        width: CGFloat,
        appearance: NSAppearance,
        hanFont: NativeHanLineFont? = nil,
        sample: (glyph: String, advance: CGFloat)? = nil
    ) -> WrappedASCIIGeometry? {
        guard width.isFinite, width > 0,
            let advance = sample?.advance ?? hanFont?.advance
                ?? NativeMonospaceGeometry.uniformAdvance(font, appearance: appearance),
            width / advance <= 8192
        else {
            return nil
        }
        let size = max(1, Int(width / advance)) * 4
        let tree = PieceTree(String(repeating: sample?.glyph ?? hanFont?.wrapSample ?? "A", count: size))
        let native = Self.layout(
            snapshot: DocumentSnapshot(id: UUID(), revision: 0, text: tree),
            range: ByteRange(0, tree.byteCount),
            font: font,
            appearance: appearance,
            width: width,
            theme: nil,
            language: nil,
            fontZoomAdjustment: 0,
            hanFont: hanFont
        )
        return native.uniformWrapping(advance: advance)
    }

    /// 业务作用：用当前容器的最窄原生假名校准多步距或分解组合的最大列数及真实行距。
    /// 参数说明:
    /// - font: 当前实际的基础字体。
    /// - width: 真实编辑容器的原生宽度。
    /// - appearance: 当前原生视图外观。
    /// - kana: 由完整物理段首确认的字形与实际级联。
    /// - marked: 原文含分解附标时采用的实际组合度量，独立字形原文为空。
    /// 返回：原生试样在实际拟合边界都一致时提供断点度量和行距，否则为空。
    static func measuredFullwidthKana(
        font: NSFont,
        width: CGFloat,
        appearance: NSAppearance,
        kana: NativeHanLineFont,
        marked: FullwidthKanaMetrics? = nil
    ) -> (metrics: FullwidthKanaWrapMetrics, geometry: WrappedASCIIGeometry)? {
        guard let glyphs = marked ?? kana.kanaMetrics, marked != nil || !glyphs.isUniform else {
            return nil
        }
        guard
            let proof = measureKanaCapacity(
                font: font,
                width: width,
                appearance: appearance,
                han: marked == nil ? kana : nil,
                narrow: glyphs.narrowestGlyph
            ),
            let metrics = FullwidthKanaWrapMetrics(
                glyphs: glyphs,
                width: width,
                columns: proof.geometry.columns,
                fittingWidth: proof.fittingWidth,
                includesMarks: marked != nil
            )
        else {
            return nil
        }
        return (metrics, proof.geometry)
    }

    /// 业务作用：用最窄真实字形校准全角假名混排软换行的原生容量与行高。
    /// 参数说明:
    /// - font: 当前窗口真实的基础字体。
    /// - width: TextKit 正文容器的实际宽度。
    /// - appearance: 当前原生编辑视图外观。
    /// - hanKana: 当前物理段首已确认的完整混排字体。
    /// - marked: 混排行实际包含已确认的分解假名时使用对应组合宽度。
    /// 返回：实际字形和边界都通过复验时提供断点度量及原生行距。
    static func measuredHanKana(
        font: NSFont,
        width: CGFloat,
        appearance: NSAppearance,
        hanKana: NativeHanLineFont,
        marked: FullwidthKanaMetrics? = nil
    ) -> (metrics: HanKanaWrapMetrics, geometry: WrappedASCIIGeometry)? {
        guard let glyphs = hanKana.hanKanaMetrics,
            let proof = measureKanaCapacity(
                font: font, width: width, appearance: appearance, han: hanKana, narrow: glyphs.narrowestGlyph
            ), let metrics = HanKanaWrapMetrics(
                glyphs: glyphs,
                width: width,
                columns: proof.geometry.columns,
                fittingWidth: proof.fittingWidth,
                markedKana: marked
            )
        else {
            return nil
        }
        return (metrics, proof.geometry)
    }

    /// 业务作用：以原生试样确认当前字体在实际拟合容差两侧的断点和最大字形容量。
    /// 参数说明:
    /// - font: 实际原生编辑视图的基础字体。
    /// - width: 本视图的真实容器宽度。
    /// - appearance: 当前原生外观。
    /// - han: 已确认的原文级联字体。
    /// - narrow: 当前级联最窄实际字形及对应步距。
    /// 返回：实际拟合边界、视觉行容量与几何，存在差异时为空。
    private static func measureKanaCapacity(
        font: NSFont,
        width: CGFloat,
        appearance: NSAppearance,
        han: NativeHanLineFont?,
        narrow: (scalar: UInt16, advance: Double)
    ) -> (geometry: WrappedASCIIGeometry, fittingWidth: CGFloat)? {
        let sample = (String(decoding: [narrow.scalar], as: UTF16.self), CGFloat(narrow.advance))
        let doubleWidth = CGFloat(narrow.advance) * 2
        // 原生引擎在字形拟合时接受千分之一点余量。两侧实际试样和当前容器的最大列数必须都吻合。
        let allowance: CGFloat = 0.001
        guard width.isFinite, width > 0, width / narrow.advance <= 8192,
            referenceGeometry(font: font, width: doubleWidth - 0.000_99, appearance: appearance,
                              hanFont: han, sample: sample)?.columns == 2,
            referenceGeometry(font: font, width: doubleWidth - 0.001_01, appearance: appearance,
                              hanFont: han, sample: sample)?.columns == 1,
            let geometry = referenceGeometry(font: font, width: width, appearance: appearance,
                                             hanFont: han, sample: sample),
            geometry.columns == max(1, Int((width + allowance) / narrow.advance))
        else {
            return nil
        }
        return (geometry, width + allowance)
    }

    /// 业务作用：用实际视口的纵坐标推导原生行窗口，远处滚动不排版先前的全部字形。
    /// 参数说明:
    /// - viewport: 相对本逻辑行起点的实际可见矩形。
    /// 返回：可见视觉行获得完整投影，超过窗口限额时撤回坐标权限。
    func updateViewport(_ viewport: NSRect) {
        let visible = row(at: viewport.minY)...row(at: max(viewport.minY, viewport.maxY))
        project(covering: visible)
    }

    /// 业务作用：只在真实命中行所在的有界 TextKit 窗口解释横纵坐标。
    /// 参数说明:
    /// - point: 相对完整逻辑行的视图坐标。
    /// 返回：UTF-16 原位置；超出实际行底时采用文件行尾端点。
    func character(at point: NSPoint) -> Int {
        let line = row(at: point.y)
        project(covering: line...line)
        guard unavailableReason == nil, point.x.isFinite, point.y.isFinite else {
            return 0
        }
        if point.y >= height {
            return characterCount
        }
        let base = native.originUTF16 - lineOriginUTF16
        if emoticonUnits != nil || skinToneClusters != nil {
            return emoticonHit(in: line - rows.lowerBound, x: point.x).map { base + $0 } ?? 0
        }
        let hit = native.character(at: NSPoint(x: point.x, y: point.y - offsetY))
        return base + kanaHit(hit, in: line - rows.lowerBound, x: point.x)
    }

    /// 业务作用：真实软换行边界保留上游和下游视觉行的独立光标坐标。
    /// 参数说明:
    /// - local: 相对完整逻辑行的 UTF-16 端点。
    /// - downstream: 字符边缘请求使用下一个视觉行时为真。
    /// 返回：经原生确认的光标坐标；窗口无法验证时返回空矩形。
    func caret(at local: Int, downstream: Bool) -> NSRect {
        let bounded = min(characterCount, max(0, local))
        let position =
            skinToneClusters?.boundary(at: bounded, forward: false)
            ?? bounded - bounded % (emoticonUnits ?? 1)
        guard let byte = byte(at: position) else {
            return .zero
        }
        if byte <= renderedRange.lower || byte >= renderedRange.upper || unavailableReason != nil {
            // 上游及下游必须从同一原字形端点定位，缺少实际断点时不能保持旧窗口的光标。
            guard let prev = visualRow(containing: position, downstream: false),
                let row = visualRow(containing: position, downstream: true)
            else {
                unavailableReason = "超长软换行缺少当前光标的真实原字节断点。"
                return .zero
            }
            project(covering: prev...row)
        }
        guard unavailableReason == nil else {
            return .zero
        }
        return native.caret(
            at: position - (native.originUTF16 - lineOriginUTF16),
            downstream: downstream && position < characterCount
        ).offsetBy(dx: 0, dy: offsetY)
    }

    /// 业务作用：将完整长行的真实插入位置还原为所属视觉行，保留断点两侧的位置。
    /// 参数说明:
    /// - offset: 逻辑行相对的 UTF-16 原位置。
    /// - downstream: 共享端点采用后面的视觉行时为真。
    /// 返回：对应视觉行，与本窗口已经排版的原字节位置一致。
    func visualRow(containing offset: Int, downstream: Bool) -> Int? {
        if let wordIndex {
            guard let byte = byte(at: offset) else {
                return nil
            }
            return wordIndex.row(at: byte, downstream: downstream)
        }
        if let skinToneClusters {
            let boundary = skinToneClusters.boundary(at: offset, forward: false)
            guard let column = skinToneClusters.glyphColumn(at: boundary) else {
                return nil
            }
            let position = downstream ? column : max(0, column - 1)
            return min(rowCount - 1, position / metrics.columns)
        }
        let boundary = offset - offset % (emoticonUnits ?? 1)
        let position = downstream ? boundary : max(0, boundary - 1)
        return min(rowCount - 1, position / metrics.columns)
    }

    /// 业务作用：跨越长行视口时先建立目标视觉行的原生段落，再取得真实插入端点。
    /// 参数说明:
    /// - row: 完整逻辑行内已确认的视觉行号。
    /// - x: 当前视图的像素横坐标。
    /// 返回：完整行 UTF-16 位置及当前视觉行前沿，原生证据不足时为空。
    func visualCaret(in row: Int, x: CGFloat) -> LineVisualCaret? {
        project(covering: row...row)
        let nativeRow = row - rows.lowerBound
        guard unavailableReason == nil, x.isFinite, let local = native.visualCaret(in: nativeRow, x: x) else {
            return nil
        }
        let offset: Int
        if emoticonUnits != nil || skinToneClusters != nil {
            guard let cluster = emoticonHit(in: nativeRow, x: x) else {
                return nil
            }
            offset = cluster
        }
        else {
            offset = kanaHit(local.offset, in: nativeRow, x: x)
        }
        return LineVisualCaret(
            offset: native.originUTF16 - lineOriginUTF16 + offset,
            atLeadingEdge: offset == local.offset
                ? local.atLeadingEdge : native.visualBoundary(in: nativeRow, atStart: true) == offset
        )
    }

    /// 业务作用：指针和纵向导航使用一个完整表情两侧的实际插入点，字形内部不形成正文位置。
    /// 参数说明:
    /// - rowIndex: 当前已核对原生窗口中的视觉行号。
    /// - x: 相对本逻辑行起点的横向像素。
    /// 返回：同一原生视觉行内距离最近的合法 UTF-16 端点，无法确认完整字形时为空。
    private func emoticonHit(in rowIndex: Int, x: CGFloat) -> Int? {
        guard native.nativeLines.indices.contains(rowIndex) else {
            return nil
        }
        let row = native.nativeLines[rowIndex]
        let first: Int
        let last: Int
        if let skinToneClusters {
            let base = native.originUTF16 - lineOriginUTF16
            guard let start = skinToneClusters.glyphColumn(at: base + row.lower),
                let end = skinToneClusters.glyphColumn(at: base + row.upper)
            else {
                return nil
            }
            let column = start + Int(min(CGFloat(end - start), max(0, floor(x / advance))))
            guard let begin = skinToneClusters.character(atGlyph: column),
                let upper = skinToneClusters.character(atGlyph: min(end, column + 1))
            else {
                return nil
            }
            first = begin - base
            last = upper - base
        }
        else if let units = emoticonUnits {
            let cells = (row.upper - row.lower) / units
            let column = Int(min(CGFloat(cells), max(0, floor(x / (advance * CGFloat(units))))))
            first = row.lower + column * units
            last = min(row.upper, first + units)
        }
        else {
            return nil
        }
        return abs(x - row.caret(at: first).minX) <= abs(x - row.caret(at: last).minX) ? first : last
    }

    /// 业务作用：假名附标与基字共用完整字形，鼠标和纵向光标使用同样的两端距离。
    /// 参数说明:
    /// - position: 已投影原生窗口中的 UTF-16 命中位置。
    /// - rowIndex: 此窗口中真实可见的原生视觉行号。
    /// - x: 当前视觉行的横坐标。
    /// 返回：可用组合两侧的最近合法插入点；其它文字继续采用原生结果。
    private func kanaHit(_ position: Int, in rowIndex: Int, x: CGFloat) -> Int {
        guard let markedKana, x.isFinite, native.nativeLines.indices.contains(rowIndex) else {
            return position
        }
        let row = native.nativeLines[rowIndex]
        let base = native.originUTF16 - lineOriginUTF16
        if markedKana.containsFullwidthKanaMarks {
            return fullwidthKanaHit(x, row: row, source: markedKana, base: base)
        }
        let rowX = row.caret(at: row.lower).minX
        let cell = Int(min(CGFloat(row.upper - row.lower), max(0, floor((x - rowX) / advance))))
        let approximate = row.lower + cell
        let first: Int
        if markedKana.isInsideHalfwidthKanaCluster(at: base + approximate) {
            first = approximate - 1
        }
        else if markedKana.isInsideHalfwidthKanaCluster(at: base + approximate + 1) {
            first = approximate
        }
        else if markedKana.isInsideHalfwidthKanaCluster(at: base + position) {
            first = position - 1
        }
        else {
            return position
        }
        // 原生像素和真实行边界是最后证据，组合内的标量不能冒用独立的插入位置。
        guard first >= row.lower, first + 2 <= row.upper else {
            return position
        }
        let last = first + 2
        let before = row.caret(at: first).minX
        let after = row.caret(at: last).minX
        return abs(x - before) <= abs(x - after) ? first : last
    }

    /// 业务作用：按已复验的原生横坐标定位宽度不等的完整全角组合，鼠标与纵向导航共用合法端点。
    /// 参数说明:
    /// - x: 当前视觉行的真实横坐标。
    /// - row: 局部窗口内经过断点验证的原生视觉行。
    /// - source: 同一不可变正文的全角假名及附标证据。
    /// - base: 局部窗口在完整逻辑行内的原始 UTF-16 起点。
    /// 返回：距命中位置最近的完整字形端点，等距时返回靠前端点。
    private func fullwidthKanaHit(_ x: CGFloat, row: NativeLineGeometry, source: PlainHanLine, base: Int)
        -> Int
    {
        var lower = row.lower
        var upper = row.upper
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            let isInterior = source.isInsideFullwidthKanaCluster(at: base + middle)
            let caret = row.caret(at: isInterior ? middle - 1 : middle).minX
            if caret < x {
                lower = middle + 1
            }
            else {
                upper = middle
            }
        }
        // 位于附标前的原位置归入组合起点，两侧候选始终是同一原生行内的完整端点。
        let last = source.isInsideFullwidthKanaCluster(at: base + lower) ? lower - 1 : lower
        let previous = max(row.lower, last - 1)
        let first = source.isInsideFullwidthKanaCluster(at: base + previous) ? previous - 1 : previous
        return abs(x - row.caret(at: first).minX) <= abs(x - row.caret(at: last).minX) ? first : last
    }

    /// 业务作用：为长行边缘导航重用当前字形窗口及其语境，保持完整正文坐标。
    /// 参数说明:
    /// - row: 完整逻辑行中的视觉行号。
    /// - atStart: 为真取视觉行的原文起点，否则取原文终点。
    /// 返回：核对过的完整逻辑行偏移；有界原生重排无法覆盖目标时为空。
    func visualBoundary(in row: Int, atStart: Bool) -> Int? {
        project(covering: row...row)
        // 有界裁剪的行数和前后语境经过重排核对，失去资格时不能把裁剪边缘当作正文行边缘。
        guard unavailableReason == nil,
            let local = native.visualBoundary(in: row - rows.lowerBound, atStart: atStart)
        else {
            return nil
        }
        return native.originUTF16 - lineOriginUTF16 + local
    }

    /// 业务作用：由当前真实字形投影正文选择，离开视口的文本恢复为核心原范围。
    /// 参数说明:
    /// - selection: 完整逻辑行使用的原字节选择范围。
    /// 返回：当前有界布局中的选择矩形。
    func selectionRects(_ selection: ByteRange) -> [NSRect] {
        let lower = max(selection.lower, renderedRange.lower)
        let upper = min(selection.upper, renderedRange.upper)
        guard unavailableReason == nil, lower < upper else {
            return []
        }
        if let wordIndex, wordIndex.usesMixedHebrewWords, let tabWidth = wordIndex.tabWidth,
            let metrics = wordIndex.hebrewMetrics,
            let grid = HanTabColumns.Metrics(
                asciiAdvance: metrics.spaceAdvance,
                hanAdvance: metrics.letterAdvance,
                tabWidth: tabWidth
            )
        {
            return mixedHebrewSelectionRects(ByteRange(lower, upper), index: wordIndex, grid: grid)
        }
        return native.selectionRects(ByteRange(lower, upper)).map {
            $0.offsetBy(dx: 0, dy: offsetY)
        }
    }

    /// 业务作用：实际制表混排的选区沿同一视觉行的真实停靠及字形顺序绘制，保留宽度不足一点的 Tab。
    /// 参数说明:
    /// - selection: 当前已核对原文范围内的原字节选区。
    /// - index: 绑定此行原字节、字形方向及真实断点的索引。
    /// - grid: 已核对的本语言字体步距及制表宽度。
    /// 返回：仅真实被选择的字形区域，缺少原字节边界时不绘制该区域。
    private func mixedHebrewSelectionRects(
        _ selection: ByteRange,
        index: ASCIIWordWrapIndex,
        grid: HanTabColumns.Metrics
    ) -> [NSRect] {
        let text = snapshot.text
        let marked = !index.hebrewMarkedPairs.isEmpty
        let doubles = !index.hebrewMarkedDoubles.isEmpty
        guard let right = index.hebrewMetrics?.width else {
            return []
        }
        var result: [NSRect] = []
        for line in native.nativeLines {
            guard let start = text.byteOffset(utf16: native.originUTF16 + line.lower),
                let end = text.byteOffset(utf16: native.originUTF16 + line.upper),
                start < selection.upper, selection.lower < end
            else {
                continue
            }
            let range = ByteRange(start, end)
            let local = ByteRange(max(start, selection.lower), min(end, selection.upper))
            let units = text.text(in: range).utf16
            // TextKit 对真实 Tab 可产生零宽选区，必须由已确认的视觉字形槽位和同一行的实际制表网格取界。
            for slots in index.mixedHebrewVisualSlots(in: range, selecting: local) {
                guard
                    let first = grid.hebrewVisualWidth(
                        of: units.prefix(slots.lowerBound),
                        permitsSingleMarks: marked,
                        permitsDoubleMarks: doubles,
                        permitsASCIIWords: true
                    ),
                    let last = grid.hebrewVisualWidth(
                        of: units.prefix(slots.upperBound),
                        permitsSingleMarks: marked,
                        permitsDoubleMarks: doubles,
                        permitsASCIIWords: true
                    ), last > first
                else {
                    continue
                }
                result.append(
                    NSRect(
                        x: right - last,
                        y: line.bounds.minY + offsetY,
                        width: last - first,
                        height: line.bounds.height
                    )
                )
            }
        }
        return result
    }

    /// 业务作用：查找标记及辅助读取按同一视口内的实际原生行取得可见正文。
    /// 参数说明:
    /// - viewport: 相对完整逻辑行的真实视口。
    /// 返回：有界原字节范围，窗口外正文不复制到绘制层。
    func visibleByteRanges(in viewport: NSRect) -> [ByteRange] {
        guard unavailableReason == nil else {
            return []
        }
        let allowed = renderedRange
        let slices = native.visibleByteRanges(
            in: viewport.offsetBy(dx: 0, dy: -offsetY),
            clipsOrderedText: markedKana != nil
                || wordIndex?.hebrewMetrics != nil && wordIndex?.usesMixedHebrewWords != true
        ).compactMap { span in
            let first = max(allowed.lower, span.lower)
            let last = min(allowed.upper, span.upper)
            return last > first ? ByteRange(first, last) : nil
        }
        guard markedKana != nil || wordIndex?.hebrewMarkedPairs.isEmpty == false else {
            return slices
        }
        let rendered = native.content.rendered.string as NSString
        // 局部命中可落在附标的 UTF-16 位置，可见原字节范围仍须覆盖整个字形簇。
        return slices.compactMap { range in
            guard let raw = snapshot.text.nsRange(range) else {
                return nil
            }
            let local = NSRange(location: raw.location - native.originUTF16, length: raw.length)
            guard local.location >= 0, local.location <= rendered.length,
                local.length <= rendered.length - local.location
            else {
                return nil
            }
            let expanded = rendered.rangeOfComposedCharacterSequences(for: local)
            return snapshot.text.byteRange(
                NSRange(location: expanded.location + native.originUTF16, length: expanded.length)
            )
        }
    }

    /// 业务作用：在完整逻辑行的正确纵坐标呈现局部原生段落。
    /// 参数说明:
    /// - origin: 完整逻辑行在视图中的起点。
    /// - context: 实际绘制上下文。
    /// 返回：当前可见段落完成绘制，正文和布局之外的选择保持。
    func draw(at origin: NSPoint, in context: CGContext) {
        drawConfirmed(at: origin, in: context) { translated in
            native.draw(at: translated, in: context)
        }
    }

    /// 业务作用：明确选择前景使用原来的软换行容器及字距证明。
    /// 参数说明:
    /// - origin: 完整逻辑行当前绘制起点。
    /// - color: 主题指定的选择前景色。
    /// - context: 已裁剪为原生选择片段的上下文。
    /// 返回：只更改绘制前景。
    func drawForeground(at origin: NSPoint, color: NSColor, in context: CGContext) {
        drawConfirmed(at: origin, in: context) { translated in
            native.drawForeground(at: translated, color: color, in: context)
        }
    }

    /// 业务作用：原生正文及选择前景只绘制已核对坐标的行，补充上下文只参与排版。
    /// 参数说明:
    /// - origin: 完整逻辑行在绘制坐标系中的起点。
    /// - context: 本次接收原生文字绘制的上下文。
    /// - drawing: 使用平移后原生段落坐标的实际绘制操作。
    /// 返回：只授权覆盖确认行的实际像素范围，原生行边界缺失时暂停绘制。
    private func drawConfirmed(at origin: NSPoint, in context: CGContext, drawing: (NSPoint) -> Void) {
        let translated = NSPoint(x: origin.x, y: origin.y + offsetY)
        guard let covered = publishedCoverage?.rows else {
            drawing(translated)
            return
        }
        let first = covered.lowerBound - rows.lowerBound
        let last = covered.upperBound - rows.lowerBound - 1
        guard native.nativeLines.indices.contains(first), native.nativeLines.indices.contains(last) else {
            return
        }
        // 上下文内的额外原文只用于排版，绘制前沿严格限制在完成坐标复验的行。
        let top = native.nativeLines[first].bounds.minY
        let bottom = native.nativeLines[last].bounds.maxY
        let clip = context.boundingBoxOfClipPath
        context.saveGState()
        defer {
            context.restoreGState()
        }
        context.clip(to: NSRect(x: clip.minX, y: translated.y + top, width: clip.width, height: bottom - top))
        drawing(translated)
    }

    /// 业务作用：先采用同一混排字形的实际累计高度；固定字体可用真实行距直接换算。
    /// 参数说明:
    /// - y: 相对完整逻辑行的原生纵坐标。
    /// 返回：合法范围内的视觉行号。
    func row(at y: CGFloat) -> Int {
        guard y.isFinite else {
            return 0
        }
        if let variable = wordIndex?.variableRow(at: Double(y)) {
            return variable
        }
        let number = floor((y - metrics.firstBottom) / metrics.pitch) + 1
        return Int(min(CGFloat(rowCount - 1), max(0, number)))
    }

    /// 业务作用：用原正文换算长视觉行的实际插入字节，固定步距的表情只接受完整字形端点。
    /// 参数说明:
    /// - character: 当前逻辑行内的 UTF-16 相对位置。
    /// 返回：同一完整逻辑行的绝对原字节端点，无效位置为空。
    private func byte(at character: Int) -> Int? {
        if let skinToneClusters {
            return skinToneClusters.byte(at: character)
        }
        guard (0...characterCount).contains(character), character.isMultiple(of: emoticonUnits ?? 1) else {
            return nil
        }
        if wordIndex?.narrowScalars.isEmpty == false || wordIndex?.mixedHanMetrics != nil
            || wordIndex?.hebrewMetrics != nil
        {
            return snapshot.text.byteOffset(utf16: lineOriginUTF16 + character)
        }
        return range.lower + character * fixedByteWidth
    }

    /// 业务作用：从真实视觉行开始重新交付原生段落，复验字形后才撤换旧片段。
    /// 参数说明:
    /// - requested: 本次需要完整覆盖的真实视觉行范围。
    /// 返回：取得相关有界窗口或明确暂停，不使用部分测量提供新坐标。
    private func project(covering requested: ClosedRange<Int>) {
        let confirmed = publishedCoverage?.rows ?? rows
        if confirmed.contains(requested.lowerBound), confirmed.contains(requested.upperBound) {
            unavailableReason = nil
            return
        }
        let maximumUnitsPerRow = metrics.columns * (skinToneClusters == nil ? 1 : 4)
        let maximum =
            wordIndex == nil ? EditorNativeLayoutPolicy.maximumWindowCharacters / maximumUnitsPerRow : 4096
        let needed = requested.count
        guard needed <= maximum else {
            unavailableReason = "超长软换行的视口超过 65536 个字形的容量，已暂停当前呈现。"
            return
        }
        let count = min(rowCount, min(maximum, max(8, needed + 12)))
        var first = min(rowCount - count, max(0, requested.lowerBound - (count - needed) / 2))
        var last = first + count
        var segment: ByteRange
        var indexedRows: [ByteRange]?
        var coverage: WindowCoverage?
        let requestedRows = requested.lowerBound..<(requested.upperBound + 1)
        if let wordIndex {
            var planned = wordIndex.rows(startingAt: first, count: count)
            if let current = planned, let begin = current.first, let end = current.last,
                end.upper - begin.lower > EditorNativeLayoutPolicy.maximumWindowCharacters
            {
                first = requested.lowerBound
                last = requested.upperBound + 1
                planned = wordIndex.rows(startingAt: first, count: needed)
            }
            guard let planned, let start = planned.first, let end = planned.last,
                end.upper - start.lower <= EditorNativeLayoutPolicy.maximumWindowCharacters
            else {
                unavailableReason = "超长软换行的视口超过 65536 个字形的容量，已暂停当前呈现。"
                return
            }
            indexedRows = planned
            segment = ByteRange(start.lower, end.upper)
        }
        else if let skinToneClusters {
            // 混排视觉行按字形数断开，须回到原文索引取得完整簇之间的字节界线。
            guard let start = skinToneClusters.character(atGlyph: first * metrics.columns),
                let end = skinToneClusters.character(
                    atGlyph: min(skinToneClusters.glyphCount, last * metrics.columns)
                ),
                let lower = skinToneClusters.byte(at: start), let upper = skinToneClusters.byte(at: end)
            else {
                unavailableReason = "超长软换行缺少完整表情的原字节断点。"
                return
            }
            indexedRows = nil
            segment = ByteRange(lower, upper)
        }
        else {
            indexedRows = nil
            segment = ByteRange(
                range.lower + first * metrics.columns * fixedByteWidth,
                range.lower + min(characterCount, last * metrics.columns) * fixedByteWidth
            )
        }
        if let wordIndex, wordIndex.usesAdjacentHanAndHangul {
            guard
                let context = Self.adjacentContext(in: wordIndex, around: first..<last)
                    ?? Self.adjacentContext(in: wordIndex, around: requestedRows)
            else {
                unavailableReason = "超长软换行的相邻文字没有可用的原文字体锚点。"
                return
            }
            first = context.rows.lowerBound
            last = context.rows.upperBound
            segment = context.source
            indexedRows = context.spans
            coverage = context.coverage
        }
        else if let wordIndex, wordIndex.mixedHebrewRequiresContext {
            // 数字的光标位置可能依赖更早的强方向，即使局部断点已经相同也要补齐原文。
            guard
                let context = Self.hebrewContext(in: wordIndex, around: first..<last)
                    ?? Self.hebrewContext(
                        in: wordIndex,
                        around: requestedRows,
                        padding: 0
                    )
            else {
                unavailableReason = "超长混排数字所在的完整方向范围超过当前窗口容量。"
                return
            }
            first = context.rows.lowerBound
            last = context.rows.upperBound
            segment = context.source
            indexedRows = context.spans
            coverage = context.coverage
        }
        let hebrew = wordIndex?.hebrewMetrics
        var verified: LineLayout?
        for attempt in 0...1 {
            if attempt == 1 {
                // 只考虑已确认且连续的相邻原文，不能为确认断点改写正文或制表方向。
                guard let wordIndex,
                    let context = wordIndex.usesAdjacentHanAndHangul
                        ? Self.adjacentContext(in: wordIndex, around: requestedRows, padding: 32)
                        : Self.hebrewContext(in: wordIndex, around: first..<last)
                else {
                    break
                }
                first = context.rows.lowerBound
                last = context.rows.upperBound
                segment = context.source
                indexedRows = context.spans
                coverage = context.coverage
            }
            let candidate = Self.layout(
                snapshot: snapshot,
                range: segment,
                font: font,
                appearance: appearance,
                width: containerWidth,
                theme: theme,
                language: language,
                fontZoomAdjustment: fontZoomAdjustment,
                hanFont: hanFont?.startingKanaContext(wordIndex?.kanaContext(before: segment.lower) ?? .ordinary),
                tabWidth: wordIndex?.tabWidth ?? 4,
                rightToLeft: hebrew != nil
            )
            // 放行前同时复验完整范围、原生端点和行高，旧窗之外的坐标不能沿用。
            if Self.measured(
                candidate,
                advance: advance,
                wordIndex: wordIndex,
                indexedRows: indexedRows,
                confirmedRows: coverage.map {
                    ($0.rows.lowerBound - first)..<($0.rows.upperBound - first)
                },
                halfwidthKanaMarks: markedKana?.containsHalfwidthKanaMarks == true,
                emoticonUnits: emoticonUnits,
                variableEmoticonUnits: skinToneClusters != nil,
                expected: metrics
            ) != nil {
                verified = candidate
                break
            }
        }
        guard let candidate = verified else {
            unavailableReason = "超长软换行的原生断行位置无法确认，已暂停当前呈现。"
            return
        }
        let variable = wordIndex?.variableOffset(at: first)
        guard wordIndex?.mixedHanMetrics == nil || variable != nil else {
            unavailableReason = "超长软换行缺少当前原生窗口的纵坐标。"
            return
        }
        native = candidate
        rows = first..<last
        publishedCoverage = coverage
        variableWindowOffset = variable.map { CGFloat($0) }
        unavailableReason = nil
    }

    /// 业务作用：相邻文字的原生布局保留实际分行前后的真实文字，只有请求范围通过复验后才可呈现。
    /// 参数说明:
    /// - index: 同一段落的实际字体、字节和断点索引。
    /// - visibleRows: 使用真实视觉行号表示的待交付范围。
    /// - padding: 每侧可以补充的原文视觉行预算。
    /// 返回：原始排版范围和独立的可呈现范围；无法得到合适的真实锚点时为空。
    private static func adjacentContext(
        in index: ASCIIWordWrapIndex,
        around visibleRows: Range<Int>,
        padding: Int = 16
    ) -> (
        rows: Range<Int>, spans: [ByteRange], source: ByteRange, coverage: WindowCoverage?
    )? {
        guard
            let context = index.adjacentContext(
                around: visibleRows,
                leadingRows: padding,
                trailingRows: padding,
                capacity: EditorNativeLayoutPolicy.maximumWindowCharacters
            ), let begin = context.spans.first?.lower, let end = context.spans.last?.upper
        else {
            return nil
        }
        let first = visibleRows.lowerBound - context.rows.lowerBound
        let last = visibleRows.upperBound - context.rows.lowerBound - 1
        return (
            context.rows,
            context.spans,
            ByteRange(begin, end),
            WindowCoverage(
                rows: visibleRows,
                bytes: ByteRange(context.spans[first].lower, context.spans[last].upper)
            )
        )
    }

    /// 业务作用：为真实制表和混排数字保留相邻原文，方向字串需要时扩至整个连续范围。
    /// 参数说明:
    /// - index: 当前原文及字体已确认的完整视觉行索引。
    /// - visibleRows: 原窗口的真实视觉行范围。
    /// - padding: 每侧为原生排版额外保留的最多相邻行。
    /// 返回：原生排版范围与实际可用的方向范围，超出预算或没有可用候选时为空。
    private static func hebrewContext(
        in index: ASCIIWordWrapIndex,
        around visibleRows: Range<Int>,
        padding: Int = 16
    ) -> (
        rows: Range<Int>, spans: [ByteRange], source: ByteRange, coverage: WindowCoverage?
    )? {
        guard index.hebrewMetrics != nil, index.tabWidth != nil || index.usesMixedHebrewWords else {
            return nil
        }
        let requested =
            max(0, visibleRows.lowerBound - padding)..<min(index.rowCount, visibleRows.upperBound + padding)
        let expanded: Range<Int>
        if index.mixedHebrewRequiresContext {
            guard let confirmed = index.mixedHebrewContextRows(requested) else {
                return nil
            }
            expanded = confirmed
        }
        else {
            expanded = requested
        }
        guard (expanded != visibleRows || index.mixedHebrewRequiresContext), expanded.count <= 4096,
            let spans = index.rows(startingAt: expanded.lowerBound, count: expanded.count),
            let begin = spans.first?.lower, let end = spans.last?.upper,
            end - begin <= EditorNativeLayoutPolicy.maximumWindowCharacters
        else {
            return nil
        }
        let coverage: WindowCoverage?
        if index.mixedHebrewRequiresContext {
            let first = requested.lowerBound - expanded.lowerBound
            let last = requested.upperBound - expanded.lowerBound - 1
            coverage = WindowCoverage(
                rows: requested,
                bytes: ByteRange(spans[first].lower, spans[last].upper)
            )
        }
        else {
            coverage = nil
        }
        return (expanded, spans, ByteRange(begin, end), coverage)
    }

    /// 业务作用：初始试样与滚动窗口采用相同的原生断点及像素资格，任一差异都保留原来的保护态。
    /// 参数说明:
    /// - candidate: 当前尚未发布的局部 TextKit 排版。
    /// - advance: 实际字体使用的基准步距。
    /// - wordIndex: 完整原始文字的可选视觉行索引。
    /// - indexedRows: 本片段必须复现的完整原始视觉行。
    /// - confirmedRows: 本片段中待确认的局部视觉行号，附加原文只参与排版。
    /// - halfwidthKanaMarks: 当前原始正文含已确认的半角假名单附标。
    /// - emoticonUnits: 需要按完整表情复验时提供已确认的 UTF-16 单元数。
    /// - variableEmoticonUnits: 当独立表情和肤色组合均存在，按实际字形数核对行边界。
    /// - expected: 首个已接受窗口的既有几何，为空时从当前真实布局取得。
    /// 返回：候选完全匹配时提供可发布的真实原生几何。
    private static func measured(
        _ candidate: LineLayout,
        advance: CGFloat,
        wordIndex: ASCIIWordWrapIndex?,
        indexedRows: [ByteRange]?,
        confirmedRows: Range<Int>? = nil,
        halfwidthKanaMarks: Bool = false,
        emoticonUnits: Int? = nil,
        variableEmoticonUnits: Bool = false,
        expected: WrappedASCIIGeometry?
    ) -> WrappedASCIIGeometry? {
        if variableEmoticonUnits {
            return candidate.emoticonClusterWrapping(advance: advance, expected: expected)
        }
        if let wordIndex, wordIndex.usesAdjacentHanAndHangul {
            guard let indexedRows, let confirmedRows, let expected else {
                return nil
            }
            return candidate.adjacentHanWrapping(
                using: wordIndex,
                indexedRows: indexedRows,
                confirmedRows: confirmedRows,
                expected: expected
            )
        }
        if let hebrew = wordIndex?.hebrewMetrics, let indexedRows {
            return candidate.hebrewWrapping(
                hebrew,
                tabWidth: wordIndex?.tabWidth,
                marked: wordIndex?.hebrewMarkedPairs.isEmpty == false,
                doubleMarks: wordIndex?.hebrewMarkedDoubles.isEmpty == false,
                mixed: wordIndex?.usesMixedHebrewWords == true,
                indexedRows: indexedRows,
                expected: expected
            )
        }
        let kana = wordIndex?.fullwidthKanaWrapMetrics
        return candidate.uniformWrapping(
            advance: advance,
            expected: expected,
            indexedRows: indexedRows,
            tabWidth: wordIndex?.tabWidth,
            narrowLetters: wordIndex?.narrowScalars.isEmpty == false,
            combiningLetters: wordIndex?.combiningPairs.isEmpty == false
                || wordIndex?.combiningTriples.isEmpty == false,
            halfwidthKanaMarks: halfwidthKanaMarks,
            fullwidthKanaMarks: kana?.includesMarks == true
                ? kana?.glyphs : wordIndex?.mixedKanaWrapMetrics?.markedKana,
            mixedHan: wordIndex?.mixedHanMetrics,
            kanaGlyphs: wordIndex?.indexedKanaGlyphs,
            kanaContext: wordIndex?.kanaContext(before: candidate.range.lower) ?? .ordinary,
            emoticonUnits: emoticonUnits
        )
    }

    /// 业务作用：在当前真实宽度和方向下用 TextKit 排版同一原文片段，等宽字体沿确认的字距呈现。
    /// 参数说明:
    /// - snapshot: 当前完整固定正文。
    /// - range: 当前有界原始字节段。
    /// - font: 当前视图源字体。
    /// - appearance: 当前视图的实际外观。
    /// - width: 所属视口采用的完整排版宽度。
    /// - theme: 当前主题。
    /// - language: 当前语言。
    /// - fontZoomAdjustment: 所属视图真实缩放差值。
    /// - hanFont: 已确认的汉字或纯预组韩文级联字体。
    /// - tabWidth: 该段落使用的完整原生制表设置。
    /// - rightToLeft: 按原生右到左段落和希伯来字形启用时为真。
    /// 返回：绑定原字节的真实 TextKit 软换行段落。
    private static func layout(
        snapshot: DocumentSnapshot,
        range: ByteRange,
        font: NSFont,
        appearance: NSAppearance,
        width: CGFloat,
        theme: EditorThemeDefinition?,
        language: String?,
        fontZoomAdjustment: CGFloat,
        hanFont: NativeHanLineFont? = nil,
        tabWidth: Int = 4,
        rightToLeft: Bool = false
    ) -> LineLayout {
        LineLayout(
            snapshot: snapshot,
            range: range,
            font: font,
            fontZoomAdjustment: fontZoomAdjustment,
            width: width,
            tokens: [],
            rtl: rightToLeft,
            appearance: appearance,
            softWrapping: rightToLeft,
            nativeASCII: !rightToLeft,
            nativeHanFont: hanFont,
            tabWidth: tabWidth,
            theme: theme,
            language: language
        )
    }
}
