import AppKit
import NateCore

@MainActor
final class EditorWideTabLayout {
    struct Key: Hashable, Sendable {
        let documentID: UUID
        let revision: UInt64
        let range: ByteRange
        let tabGeneration: UUID
        let geometryGeneration: UUID
    }

    struct Entry: Sendable {
        let columns: ASCIITabColumns?
        var han: PlainHanLine?
        var hanTabs: HanTabColumns? = nil
        let status: String?
        var wordWrap: ASCIIWordWrapIndex? = nil
        var narrow: PlainNarrowUnicodeLine? = nil
        var combining: PlainCombiningLine? = nil
        var hebrew: PlainHebrewLine? = nil
        var mixedHebrew: MixedHebrewLine? = nil
        var hebrewTabs: HanTabColumns? = nil
        var arabic: ArabicLineIndex? = nil
        var nativeWrap: NativeSoftWrapIndex? = nil
        var singleVisualLine = false

        /// 业务作用：编辑与当前实际显示共用已经确认的长行原始字节证据。
        /// 参数说明: 无。
        /// 返回：可安全处理真实 Tab、独立字形与已确认组合字形的逻辑列来源。
        var logicalHan: HanLogicalColumns? {
            if let hanTabs {
                return .tabbed(hanTabs)
            }
            if let narrow {
                return .narrow(narrow)
            }
            if let combining {
                return .combining(combining)
            }
            if let hebrew {
                return .hebrew(hebrew)
            }
            if let hebrewTabs {
                return .tabbed(hebrewTabs)
            }
            if let mixedHebrew {
                return .mixedHebrew(mixedHebrew)
            }
            return han.map(HanLogicalColumns.plain)
        }
    }

    struct Reveal {
        let key: Key
        let selection: UUID
        let focus: UUID
        let viewport: NSPoint
        let asNavigation: Bool
    }

    static let measuring = "正在测量超长逻辑行的可见范围。"
    var entries: [Key: Entry] = [:]
    var geometryGeneration = UUID()
    var task: Task<Void, Never>?
    var pendingReveal: Reveal?

    /// 业务作用：变化后的视图不能沿旧正文或旧列宽使用延迟测量，只在实际任务返回后释放唯一任务位。
    /// 参数说明: 无。
    /// 返回：旧缓存及导航意图失效，仍在运行的测量收到取消。
    func reset() {
        geometryGeneration = UUID()
        pendingReveal = nil
        entries.removeAll()
        task?.cancel()
    }
}

extension EditorView {
    /// 业务作用：有限长行窗口只接受对应实际文档及语言设置的完整原文证据。
    /// 参数说明:
    /// - snapshot: 当前布局请求的固定正文。
    /// - range: 当前真实逻辑行的完整原字节范围。
    /// 返回：已确认的索引、测量中的明确说明或原生回退状态，不在主线程顺序测量超长正文。
    func wideTabPreparation(snapshot: DocumentSnapshot, range: ByteRange) -> EditorWideTabLayout.Entry {
        guard composition == nil,
            range.count > EditorNativeLayoutPolicy.maximumParagraphBytes,
            snapshot.text.byteCount <= EditorNativeLayoutPolicy.maximumDocumentBytes
        else {
            return EditorWideTabLayout.Entry(columns: nil, han: nil, status: nil)
        }
        let printable = snapshot.text.isPrintableASCII(in: range)
        if !rtl,
            (wrapLines ? snapshot.text.isAlphanumericASCII(in: range) : printable)
                || snapshot.text.containsOnlyEmoticons(in: range)
                || !wrapLines && snapshot.text.containsOnlyPrintableASCIIAndEmoticons(in: range)
                || !wrapLines && snapshot.text.containsPrintableASCIIAndSkinToneEmoticons(in: range)
                || snapshot.text.containsOnlyEmoticonSkinTones(in: range)
                || EmoticonClusterLine(text: snapshot.text, range: range) != nil
        {
            return EditorWideTabLayout.Entry(columns: nil, han: nil, status: nil)
        }
        let key = wideTabKey(range)
        if let entry = wideTabLayout.entries[key] {
            return entry
        }
        guard wideTabLayout.entries.count < ASCIITabColumns.maximumLineProjections else {
            return EditorWideTabLayout.Entry(columns: nil, han: nil, status: nil)
        }
        if wideTabLayout.task == nil {
            if wrapLines, rtl {
                prepareWideLine(
                    snapshot: snapshot,
                    key: key,
                    width: tabSettings.width,
                    rightToLeft: true,
                    rightToLeftWrapWidth: nativeBodyLayoutWidth
                )
            }
            else if wrapLines, !printable,
                snapshot.text.containsOnlyPrintableASCIIAndEmoticons(in: range)
                    || snapshot.text.containsOnlyTabbedEmoticonText(in: range)
                    || snapshot.text.containsPrintableASCIIAndSkinToneEmoticons(in: range)
                    || snapshot.text.containsTabbedSkinToneEmoticons(in: range)
            {
                prepareWideLine(
                    snapshot: snapshot,
                    key: key,
                    width: tabSettings.width,
                    emoticonWrapWidth: nativeBodyLayoutWidth
                )
            }
            else if wrapLines {
                let actual = EditorThemePresentation.baseFont(
                    font,
                    theme: editorTheme?.definition,
                    language: language?.id,
                    adjustment: fontZoomAdjustment
                )
                guard
                    let grid = WrappedASCIIWindow.referenceGeometry(
                        font: actual,
                        width: nativeBodyLayoutWidth,
                        appearance: effectiveAppearance
                    )
                else {
                    return EditorWideTabLayout.Entry(columns: nil, han: nil, status: nil)
                }
                let (hanColumns, variableKana, variableMixedKana) = wideHanWrappingCapacity(
                    snapshot: snapshot,
                    range: range,
                    font: actual
                )
                let mixedHan = wideMixedHanWrappingMetrics(
                    snapshot: snapshot,
                    range: range,
                    font: actual,
                    ascii: grid
                )
                let mixedHangul = wideMixedHanWrappingMetrics(
                    snapshot: snapshot,
                    range: range,
                    font: actual,
                    ascii: grid,
                    script: .hangul
                )
                let tabMetrics = NativeMonospaceGeometry.uniformAdvance(
                    actual,
                    appearance: effectiveAppearance
                )
                .flatMap {
                    HanTabColumns.Metrics(asciiAdvance: $0, hanAdvance: $0, tabWidth: tabSettings.width)
                }
                prepareWideLine(
                    snapshot: snapshot,
                    key: key,
                    width: tabSettings.width,
                    wrappingColumns: (
                        grid.columns, hanColumns, tabMetrics, mixedHan, mixedHangul,
                        variableKana, variableMixedKana
                    )
                )
            }
            else {
                let includesSkinTones = !rtl && snapshot.text.containsTabbedSkinToneEmoticons(in: range)
                let usesEmoticons =
                    !rtl && (includesSkinTones || snapshot.text.containsOnlyTabbedEmoticonText(in: range))
                let proof: (metrics: HanTabColumns.Metrics, permitsSkinTones: Bool)?
                if usesEmoticons {
                    let actual = EditorThemePresentation.baseFont(
                        font,
                        theme: editorTheme?.definition,
                        language: language?.id,
                        adjustment: fontZoomAdjustment
                    )
                    // 只有同一视图字体确认两类字形步距后，才让后台建立远端制表坐标。
                    let appearance = effectiveAppearance
                    let source: NativeEmoticonGeometry.Source =
                        includesSkinTones ? .mixedSkinTones : .independent
                    guard let ascii = NativeMonospaceGeometry.uniformAdvance(actual, appearance: appearance),
                        let face = NativeEmoticonGeometry.advance(
                            font: actual,
                            appearance: appearance,
                            source: source
                        ),
                        let metrics = HanTabColumns.Metrics(
                            asciiAdvance: Double(ascii),
                            hanAdvance: Double(face),
                            tabWidth: tabSettings.width
                        )
                    else {
                        return EditorWideTabLayout.Entry(columns: nil, han: nil, status: nil)
                    }
                    proof = (metrics, includesSkinTones)
                }
                else {
                    proof = nil
                }
                prepareWideLine(
                    snapshot: snapshot,
                    key: key,
                    width: tabSettings.width,
                    rightToLeft: rtl,
                    emoticonTabs: proof
                )
            }
        }
        return EditorWideTabLayout.Entry(columns: nil, han: nil, status: EditorWideTabLayout.measuring)
    }

    /// 业务作用：为跨线程测量和实际导航固定同一正文与视觉任务代次。
    /// 参数说明:
    /// - range: 请求的完整逻辑行原文范围。
    /// 返回：正文、修订、行范围和 Tab 代次共同构成的来源身份。
    func wideTabKey(_ range: ByteRange) -> EditorWideTabLayout.Key {
        EditorWideTabLayout.Key(
            documentID: document.id,
            revision: document.revision,
            range: range,
            tabGeneration: tabSettingsGeneration,
            geometryGeneration: wideTabLayout.geometryGeneration
        )
    }

    /// 业务作用：把超长行的原字节测量交给有限后台任务，发布前重新确认实际视图与行来源。
    /// 参数说明:
    /// - snapshot: 当前逻辑行所属的不可变正文。
    /// - key: 测量开始时固定的视图布局来源。
    /// - width: 当前真实 Tab 宽度。
    /// - rightToLeft: 是否为独立的右到左长行准备原文资格。
    /// - rightToLeftWrapWidth: 右到左软换行使用的实际容器，为空时采用单行视觉布局。
    /// - emoticonTabs: 同一视图实际测得的表情、ASCII、真实 Tab 网格度量和允许的肤色组合。
    /// - emoticonWrapWidth: 独立表情与可打印 ASCII 或真实 Tab 软换行的实际容器宽度。
    /// - wrappingColumns: 自动换行时实测的列数、制表与混排字体度量。
    /// 返回：同一来源内替换暂未排版窗口，迟到、取消或超量时保留原文和选择。
    private func prepareWideLine(
        snapshot: DocumentSnapshot,
        key: EditorWideTabLayout.Key,
        width: Int,
        rightToLeft: Bool = false,
        rightToLeftWrapWidth: CGFloat? = nil,
        emoticonTabs: (metrics: HanTabColumns.Metrics, permitsSkinTones: Bool)? = nil,
        emoticonWrapWidth: CGFloat? = nil,
        wrappingColumns: (
            narrow: Int, fullWidth: Int?, tabMetrics: HanTabColumns.Metrics?, mixedHan: MixedHanWrapMetrics?,
            mixedHangul: MixedHanWrapMetrics?, variableKana: FullwidthKanaWrapMetrics?,
            variableMixedKana: HanKanaWrapMetrics?
        )? = nil
    ) {
        let arabicMeasurement: NativeArabicLineMeasurement?
        if rightToLeft, rightToLeftWrapWidth == nil {
            let actual = EditorThemePresentation.baseFont(
                font,
                theme: editorTheme?.definition,
                language: language?.id,
                adjustment: fontZoomAdjustment
            )
            arabicMeasurement = NativeArabicLineMeasurement(font: actual, tabWidth: width)
        }
        else {
            arabicMeasurement = nil
        }
        wideTabLayout.task = Task { [weak self] in
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            let worker = Task.detached(priority: .userInitiated) {
                if emoticonWrapWidth != nil {
                    return EditorWideTabLayout.Entry(columns: nil, han: nil, status: nil)
                }
                if let emoticonTabs {
                    let columns = try HanTabColumns.emoticons(
                        text: snapshot.text,
                        range: key.range,
                        metrics: emoticonTabs.metrics,
                        permitsSkinTones: emoticonTabs.permitsSkinTones,
                        deadline: deadline
                    )
                    return EditorWideTabLayout.Entry(columns: nil, han: nil, hanTabs: columns, status: nil)
                }
                if rightToLeft {
                    let hebrew = try PlainHebrewLine(
                        text: snapshot.text,
                        range: key.range,
                        permitsSingleMarks: true,
                        permitsDoubleMarks: true,
                        deadline: deadline
                    )
                    let mixed: MixedHebrewLine?
                    if hebrew == nil {
                        mixed = try MixedHebrewLine(
                            text: snapshot.text,
                            range: key.range,
                            permitsMarks: true,
                            permitsTabs: true,
                            deadline: deadline
                        )
                    }
                    else {
                        mixed = nil
                    }
                    let arabic: ArabicLineIndex?
                    if hebrew == nil, mixed == nil, let arabicMeasurement {
                        // 使用任务开始时的实际字体，连写与双向字串通过原文接缝复验后才能提供长行坐标。
                        arabic = try ArabicLineIndex(
                            text: snapshot.text,
                            range: key.range,
                            deadline: deadline,
                            permitsLatinAndDigits: true,
                            permitsDirectionalIsolates: true,
                            permitsDirectionalEmbeddings: true,
                            permitsDirectionalMarks: true,
                            tabs: (arabicMeasurement.tabInterval, arabicMeasurement.measureTabbed),
                            measureIndependentContexts: arabicMeasurement.measureDirectionalContexts,
                            measure: arabicMeasurement.measure
                        )
                    }
                    else {
                        arabic = nil
                    }
                    return EditorWideTabLayout.Entry(
                        columns: nil,
                        han: nil,
                        status: nil,
                        hebrew: hebrew,
                        mixedHebrew: mixed,
                        arabic: arabic
                    )
                }
                if let wrappingColumns {
                    if ASCIITabColumns.contentFitsBeforeTrailingWhitespace(
                        in: snapshot.text,
                        range: key.range,
                        columns: wrappingColumns.narrow,
                        tabWidth: width
                    ) {
                        // 原生段落的非空白部分已经适合一行，只按完整原制表网格投影后续空白。
                        if snapshot.text.isPrintableASCII(in: key.range) {
                            return EditorWideTabLayout.Entry(
                                columns: nil,
                                han: nil,
                                status: nil,
                                singleVisualLine: true
                            )
                        }
                        if let tabs = try ASCIITabColumns(
                            text: snapshot.text,
                            range: key.range,
                            tabWidth: width,
                            deadline: deadline
                        ) {
                            return EditorWideTabLayout.Entry(
                                columns: tabs,
                                han: nil,
                                status: nil,
                                singleVisualLine: true
                            )
                        }
                    }
                    let narrow = try PlainNarrowUnicodeLine(
                        text: snapshot.text,
                        range: key.range,
                        deadline: deadline
                    )
                    let index = try ASCIIWordWrapIndex(
                        text: snapshot.text,
                        range: key.range,
                        columns: wrappingColumns.narrow,
                        narrow: narrow,
                        deadline: deadline
                    )
                    if index == nil, let narrow {
                        let punctuation = try ASCIIWordWrapIndex.withNarrowPunctuation(
                            text: snapshot.text,
                            range: key.range,
                            columns: wrappingColumns.narrow,
                            narrow: narrow,
                            deadline: deadline
                        )
                        return EditorWideTabLayout.Entry(
                            columns: nil,
                            han: nil,
                            status: nil,
                            wordWrap: punctuation,
                            narrow: punctuation == nil ? nil : narrow
                        )
                    }
                    if index == nil, snapshot.text.isPrintableASCII(in: key.range) {
                        let punctuation = try ASCIIWordWrapIndex.withASCIIPunctuation(
                            text: snapshot.text,
                            range: key.range,
                            columns: wrappingColumns.narrow,
                            deadline: deadline
                        )
                        return EditorWideTabLayout.Entry(
                            columns: nil,
                            han: nil,
                            status: nil,
                            wordWrap: punctuation
                        )
                    }
                    if index == nil,
                        wrappingColumns.fullWidth != nil || wrappingColumns.mixedHan != nil
                            || wrappingColumns.mixedHangul != nil || wrappingColumns.variableKana != nil
                            || wrappingColumns.variableMixedKana != nil,
                        let han = try PlainHanLine(
                            text: snapshot.text,
                            range: key.range,
                            deadline: deadline,
                            allowsHalfwidthKana: true,
                            allowsHalfwidthKanaMarks: true,
                            allowsFullwidthKana: true,
                            allowsFullwidthKanaMarks: true,
                            allowsHanAndKana: true,
                            allowsHangulAndKana: true,
                            allowsMixedKanaMarks: true
                        )
                    {
                        // 纯全角和混排行共享同一次原字节资格检查，给原生断行保留共同预算。
                        if let fullWidth = wrappingColumns.variableKana?.columns
                            ?? wrappingColumns.variableMixedKana?.columns ?? wrappingColumns.fullWidth,
                            han.characterCount * 3 == key.range.count
                        {
                            if han.containsOnlyHalfwidthKana || han.containsHalfwidthKanaMarks {
                                let wrapped = try ASCIIWordWrapIndex.withHalfwidthKana(
                                    text: snapshot.text,
                                    range: key.range,
                                    columns: fullWidth,
                                    source: han,
                                    deadline: deadline
                                )
                                return EditorWideTabLayout.Entry(
                                    columns: nil,
                                    han: wrapped == nil ? nil : han,
                                    status: nil,
                                    wordWrap: wrapped
                                )
                            }
                            if han.containsOnlyFullwidthKana
                                || han.containsFullwidthKanaMarks && han.kanaCompanion == nil
                            {
                                let wrapped: ASCIIWordWrapIndex?
                                if let metrics = wrappingColumns.variableKana {
                                    wrapped = try ASCIIWordWrapIndex.withMeasuredFullwidthKana(
                                        text: snapshot.text,
                                        range: key.range,
                                        source: han,
                                        metrics: metrics,
                                        deadline: deadline
                                    )
                                }
                                else {
                                    wrapped = try ASCIIWordWrapIndex.withFullwidthKana(
                                        text: snapshot.text,
                                        range: key.range,
                                        columns: fullWidth,
                                        source: han,
                                        deadline: deadline
                                    )
                                }
                                return EditorWideTabLayout.Entry(
                                    columns: nil,
                                    han: wrapped == nil ? nil : han,
                                    status: nil,
                                    wordWrap: wrapped
                                )
                            }
                            if han.kanaCompanion != nil {
                                let wrapped: ASCIIWordWrapIndex?
                                if let metrics = wrappingColumns.variableMixedKana {
                                    wrapped = try ASCIIWordWrapIndex.withMeasuredMixedKana(
                                        text: snapshot.text,
                                        range: key.range,
                                        source: han,
                                        metrics: metrics,
                                        deadline: deadline
                                    )
                                }
                                else {
                                    wrapped = try ASCIIWordWrapIndex.withMixedKana(
                                        text: snapshot.text,
                                        range: key.range,
                                        columns: fullWidth,
                                        source: han,
                                        deadline: deadline
                                    )
                                }
                                return EditorWideTabLayout.Entry(
                                    columns: nil,
                                    han: wrapped == nil ? nil : han,
                                    status: nil,
                                    wordWrap: wrapped
                                )
                            }
                            if han.hasFixedByteStride {
                                return EditorWideTabLayout.Entry(columns: nil, han: han, status: nil)
                            }
                            let full = try ASCIIWordWrapIndex(
                                text: snapshot.text,
                                range: key.range,
                                columns: fullWidth,
                                fullWidth: han,
                                deadline: deadline
                            )
                            return EditorWideTabLayout.Entry(
                                columns: nil,
                                han: full == nil ? nil : han,
                                status: nil,
                                wordWrap: full
                            )
                        }
                        let mixed =
                            han.containsHangulSyllables
                            ? wrappingColumns.mixedHangul : wrappingColumns.mixedHan
                        if let metrics = mixed,
                            let wrapped = try ASCIIWordWrapIndex.withMixedHan(
                                text: snapshot.text,
                                range: key.range,
                                columns: wrappingColumns.narrow,
                                source: han,
                                metrics: metrics,
                                deadline: deadline
                            )
                        {
                            return EditorWideTabLayout.Entry(
                                columns: nil,
                                han: han,
                                status: nil,
                                wordWrap: wrapped
                            )
                        }
                    }
                    if index == nil, narrow == nil, !snapshot.text.isPrintableASCII(in: key.range),
                        let tabs = try ASCIITabColumns(
                            text: snapshot.text,
                            range: key.range,
                            tabWidth: width,
                            deadline: deadline
                        )
                    {
                        let tabbed =
                            try ASCIIWordWrapIndex(
                                text: snapshot.text,
                                range: key.range,
                                columns: wrappingColumns.narrow,
                                tabs: tabs,
                                deadline: deadline
                            )
                            ?? ASCIIWordWrapIndex.withASCIIPunctuation(
                                text: snapshot.text,
                                range: key.range,
                                columns: wrappingColumns.narrow,
                                tabs: tabs,
                                deadline: deadline
                            )
                        return EditorWideTabLayout.Entry(
                            columns: tabbed == nil ? nil : tabs,
                            han: nil,
                            status: nil,
                            wordWrap: tabbed
                        )
                    }
                    let mixedTabGrid = wrappingColumns.mixedHan.flatMap {
                        HanTabColumns.Metrics(
                            asciiAdvance: $0.asciiAdvance,
                            hanAdvance: $0.hanAdvance,
                            tabWidth: width
                        )
                    }
                    if index == nil, let grid = mixedTabGrid ?? wrappingColumns.tabMetrics,
                        let tabs = try HanTabColumns(
                            text: snapshot.text,
                            range: key.range,
                            metrics: grid,
                            permitsFullWidthCharacters: mixedTabGrid != nil,
                            permitsTablessMixedText: true,
                            permitsExtendedLatinWithHan: mixedTabGrid != nil,
                            deadline: deadline
                        )
                            ?? (mixedTabGrid != nil
                                ? HanTabColumns.mixedCombining(
                                    text: snapshot.text,
                                    range: key.range,
                                    metrics: grid,
                                    deadline: deadline
                                ) : nil)
                    {
                        let wrapped: ASCIIWordWrapIndex?
                        if let mixed = wrappingColumns.mixedHan, tabs.hasFullWidthCharacters {
                            wrapped = try ASCIIWordWrapIndex.withMixedHanTabs(
                                text: snapshot.text,
                                range: key.range,
                                columns: wrappingColumns.narrow,
                                source: tabs,
                                metrics: mixed,
                                deadline: deadline
                            )
                        }
                        else {
                            wrapped = try ASCIIWordWrapIndex.withNarrowTabs(
                                text: snapshot.text,
                                range: key.range,
                                columns: wrappingColumns.narrow,
                                tabs: tabs,
                                deadline: deadline
                            )
                        }
                        if let wrapped {
                            return EditorWideTabLayout.Entry(
                                columns: nil,
                                han: nil,
                                hanTabs: tabs,
                                status: nil,
                                wordWrap: wrapped
                            )
                        }
                    }
                    if index == nil, let mixed = wrappingColumns.mixedHangul,
                        let grid = HanTabColumns.Metrics(
                            asciiAdvance: mixed.asciiAdvance,
                            hanAdvance: mixed.hanAdvance,
                            tabWidth: width
                        ),
                        let tabs = try HanTabColumns.hangul(
                            text: snapshot.text,
                            range: key.range,
                            metrics: grid,
                            deadline: deadline
                        ),
                        let wrapped = try ASCIIWordWrapIndex.withMixedHanTabs(
                            text: snapshot.text,
                            range: key.range,
                            columns: wrappingColumns.narrow,
                            source: tabs,
                            metrics: mixed,
                            deadline: deadline
                        )
                    {
                        // 实际制表视觉距离从每一视觉行重新起算，编辑逻辑列继续沿完整原始行取证。
                        return EditorWideTabLayout.Entry(
                            columns: nil,
                            han: nil,
                            hanTabs: tabs,
                            status: nil,
                            wordWrap: wrapped
                        )
                    }
                    if index == nil,
                        let combining = try PlainCombiningLine(
                            text: snapshot.text,
                            range: key.range,
                            tabWidth: width,
                            deadline: deadline
                        ),
                        let wrapped = try ASCIIWordWrapIndex.withCombiningWords(
                            text: snapshot.text,
                            range: key.range,
                            columns: wrappingColumns.narrow,
                            source: combining,
                            deadline: deadline
                        )
                    {
                        return EditorWideTabLayout.Entry(
                            columns: nil,
                            han: nil,
                            status: nil,
                            wordWrap: wrapped,
                            combining: combining
                        )
                    }
                    return EditorWideTabLayout.Entry(
                        columns: nil,
                        han: nil,
                        status: nil,
                        wordWrap: index,
                        narrow: index == nil ? nil : narrow
                    )
                }
                if let columns = try ASCIITabColumns(
                    text: snapshot.text,
                    range: key.range,
                    tabWidth: width,
                    deadline: deadline
                ) {
                    return EditorWideTabLayout.Entry(columns: columns, han: nil, status: nil)
                }
                if let narrow = try PlainNarrowUnicodeLine(
                    text: snapshot.text,
                    range: key.range,
                    deadline: deadline
                ) {
                    return EditorWideTabLayout.Entry(columns: nil, han: nil, status: nil, narrow: narrow)
                }
                let han = try PlainHanLine(
                    text: snapshot.text,
                    range: key.range,
                    deadline: deadline,
                    allowsHalfwidthKana: true,
                    allowsHalfwidthKanaMarks: true,
                    allowsFullwidthKana: true,
                    allowsFullwidthKanaMarks: true,
                    allowsHanAndKana: true,
                    allowsHangulAndKana: true,
                    allowsMixedKanaMarks: true
                )
                let combining =
                    han == nil
                    ? try PlainCombiningLine(
                        text: snapshot.text,
                        range: key.range,
                        tabWidth: width,
                        deadline: deadline
                    ) : nil
                return EditorWideTabLayout.Entry(columns: nil, han: han, status: nil, combining: combining)
            }
            let entry: EditorWideTabLayout.Entry?
            do {
                var measured = try await withTaskCancellationHandler(
                    operation: { try await worker.value },
                    onCancel: { worker.cancel() }
                )
                try Task.checkCancellation()
                if let emoticonWrapWidth, let self, self.wideTabKey(key.range) == key,
                    let projection = try await self.measureEmoticonWrapping(
                        snapshot: snapshot,
                        key: key,
                        width: emoticonWrapWidth,
                        deadline: deadline
                    )
                {
                    measured.nativeWrap = projection.index
                    measured.hanTabs = projection.tabs
                }
                if rightToLeft, let rightToLeftWrapWidth, measured.hebrew == nil, measured.mixedHebrew == nil,
                    let self, self.wideTabKey(key.range) == key
                {
                    measured.nativeWrap = try await self.measureArabicWrapping(
                        snapshot: snapshot,
                        key: key,
                        width: rightToLeftWrapWidth,
                        deadline: deadline
                    )
                }
                if rightToLeft,
                    measured.nativeWrap == nil,
                    rightToLeftWrapWidth != nil || measured.mixedHebrew?.containsTab == true
                        || measured.hebrew == nil && measured.mixedHebrew == nil && measured.arabic == nil,
                    let self, self.wideTabKey(key.range) == key
                {
                    let actual = EditorThemePresentation.baseFont(
                        self.font,
                        theme: self.editorTheme?.definition,
                        language: self.language?.id,
                        adjustment: self.fontZoomAdjustment
                    )
                    // 后台只接收同一视图确认的实际步距。字体、容器与制表代次变化后均收回旧断点资格。
                    if let advances = HebrewAdvances(font: actual, appearance: self.effectiveAppearance) {
                        let plain = measured.hebrew
                        let mixed = measured.mixedHebrew
                        let letter = Double(advances.letter)
                        let space = Double(advances.space)
                        let metrics = rightToLeftWrapWidth.flatMap {
                            HebrewWrapMetrics(width: Double($0), letterAdvance: letter, spaceAdvance: space)
                        }
                        let index = Task.detached(priority: .userInitiated) {
                            () throws -> (HanTabColumns?, ASCIIWordWrapIndex?) in
                            let tabs =
                                plain == nil && (mixed == nil || mixed?.containsTab == true)
                                ? try HanTabColumns.hebrew(
                                    text: snapshot.text,
                                    range: key.range,
                                    letterAdvance: letter,
                                    spaceAdvance: space,
                                    tabWidth: width,
                                    permitsSingleMarks: true,
                                    permitsDoubleMarks: true,
                                    permitsASCIIWords: mixed?.containsTab == true,
                                    deadline: deadline
                                ) : nil
                            let wordWrap: ASCIIWordWrapIndex?
                            if let metrics, let plain {
                                wordWrap = try ASCIIWordWrapIndex.withHebrewWords(
                                    text: snapshot.text,
                                    range: key.range,
                                    source: plain,
                                    metrics: metrics,
                                    deadline: deadline
                                )
                            }
                            else if let metrics, let mixed {
                                wordWrap = try ASCIIWordWrapIndex.withMixedHebrewWords(
                                    text: snapshot.text,
                                    range: key.range,
                                    source: mixed,
                                    metrics: metrics,
                                    tabs: tabs,
                                    deadline: deadline
                                )
                            }
                            else if let metrics, let tabs {
                                wordWrap = try ASCIIWordWrapIndex.withHebrewTabs(
                                    text: snapshot.text,
                                    range: key.range,
                                    source: tabs,
                                    metrics: metrics,
                                    deadline: deadline
                                )
                            }
                            else {
                                wordWrap = nil
                            }
                            return (tabs, wordWrap)
                        }
                        let (tabs, wordWrap) = try await withTaskCancellationHandler(
                            operation: { try await index.value },
                            onCancel: { index.cancel() }
                        )
                        try Task.checkCancellation()
                        measured.hebrewTabs = tabs
                        measured.wordWrap = wordWrap
                    }
                }
                if !rightToLeft, wrappingColumns == nil,
                    let plain = measured.han,
                    let first = plain.firstFullwidthKanaScalar ?? plain.firstMixedKanaScalar,
                    let self, self.wideTabKey(key.range) == key
                {
                    let actual = EditorThemePresentation.baseFont(
                        self.font,
                        theme: self.editorTheme?.definition,
                        language: self.language?.id,
                        adjustment: self.fontZoomAdjustment
                    )
                    // 多种实际步距或共用基字步距的附标需要全文索引，沿用本次布局的取消和截止。
                    let measurement: (@Sendable () throws -> PlainHanLine?)?
                    if let companion = plain.kanaCompanion {
                        let marks =
                            plain.containsFullwidthKanaMarks
                            ? NativeHanKanaFont.markedMetrics(
                                from: actual,
                                first: first,
                                companion: companion,
                                appearance: self.effectiveAppearance
                            )
                            : nil
                        if let metrics = NativeHanLineFont.mixedKana(
                            from: actual,
                            first: first,
                            companion: companion
                        )?.hanKanaMetrics,
                            plain.containsFullwidthKanaMarks == (marks != nil),
                            !metrics.isUniform || metrics.hasKanaContext || marks != nil
                        {
                            measurement = {
                                try plain.measuringMixedKana(
                                    with: metrics,
                                    markedKana: marks,
                                    deadline: deadline
                                )
                            }
                        }
                        else {
                            measurement = nil
                        }
                    }
                    else if let metrics = plain.containsFullwidthKanaMarks
                        ? NativeFullwidthKanaFont.markedMetrics(
                            from: actual,
                            first: first,
                            appearance: self.effectiveAppearance
                        )
                        : NativeHanLineFont.fullwidthKana(from: actual, first: first)?.kanaMetrics,
                        !metrics.isUniform || plain.containsFullwidthKanaMarks
                    {
                        measurement = {
                            try plain.measuringFullwidthKana(with: metrics, deadline: deadline)
                        }
                    }
                    else {
                        measurement = nil
                    }
                    if let measurement {
                        let index = Task.detached(priority: .userInitiated, operation: measurement)
                        measured.han = try await withTaskCancellationHandler(
                            operation: { try await index.value },
                            onCancel: { index.cancel() }
                        )
                        try Task.checkCancellation()
                    }
                }
                if !rightToLeft, wrappingColumns == nil, measured.columns == nil, measured.han == nil,
                    emoticonTabs == nil, emoticonWrapWidth == nil,
                    measured.narrow == nil, measured.combining == nil,
                    let self, self.wideTabKey(key.range) == key
                {
                    measured.hanTabs = try await self.measureWideHanTabs(
                        snapshot: snapshot,
                        key: key,
                        width: width,
                        deadline: deadline
                    )
                }
                if !rightToLeft, let wrappingColumns, measured.wordWrap == nil, measured.han == nil,
                    let self, self.wideTabKey(key.range) == key, self.wrapLines, self.composition == nil,
                    let (tabs, rows) = try await self.measureMixedScriptWrap(
                        snapshot: snapshot,
                        key: key,
                        columns: wrappingColumns.narrow,
                        tabWidth: width,
                        deadline: deadline
                    )
                {
                    measured.hanTabs = tabs
                    measured.wordWrap = rows
                }
                entry = measured
            }
            catch is CancellationError {
                entry = nil
            }
            catch {
                entry = EditorWideTabLayout.Entry(columns: nil, han: nil, status: error.localizedDescription)
            }
            guard let self else {
                return
            }
            self.wideTabLayout.task = nil
            // 等待中的其它长行也要取得下一次测量机会，已经排好的短行和长行继续复用。
            self.layouts = self.layouts.filter { $0.value.unavailableReason == nil }
            self.needsDisplay = true
            let wraps = wrappingColumns != nil || rightToLeftWrapWidth != nil || emoticonWrapWidth != nil
            guard let entry, self.wideTabKey(key.range) == key,
                self.wrapLines == wraps,
                self.rtl == rightToLeft, self.composition == nil
            else {
                return
            }
            self.wideTabLayout.entries[key] = entry
            guard let request = self.wideTabLayout.pendingReveal, request.key == key else {
                return
            }
            self.wideTabLayout.pendingReveal = nil
            // 后台完成只恢复原本等待的光标定位，用户后来滚动、换焦或修改选区都优先。
            if entry.columns != nil || entry.han != nil || entry.hanTabs != nil || entry.wordWrap != nil
                || entry.narrow != nil || entry.combining != nil || entry.hebrew != nil
                || entry.hebrewTabs != nil || entry.mixedHebrew != nil || entry.arabic != nil
                || entry.nativeWrap != nil || entry.singleVisualLine,
                self.selectionGeneration == request.selection, self.focusGeneration == request.focus,
                self.visibleRect.origin == request.viewport,
                self.layoutLine(snapshot.text.lineNumber(at: key.range.lower)).unavailableReason == nil
            {
                self.revealSelection(asNavigation: request.asNavigation)
            }
        }
    }

    /// 业务作用：让超长左到右混排行沿默认原生字距和词断点进行可取消的有界测量。
    /// 参数说明:
    /// - snapshot: 开始软换行请求时的不可变正文。
    /// - key: 当前文档、逻辑行和布局请求的身份。
    /// - width: 当前来源的真实 TextKit 容器宽度。
    /// - deadline: 原文资格和全部原生分段共用的截止。
    /// 返回：完整原生断点及已有真实 Tab 时的整行编辑列；来源或度量不足时为空。
    private func measureEmoticonWrapping(
        snapshot: DocumentSnapshot,
        key: EditorWideTabLayout.Key,
        width: CGFloat,
        deadline: ContinuousClock.Instant
    ) async throws -> (index: NativeSoftWrapIndex, tabs: HanTabColumns?)? {
        let includesSkinToneTabs = snapshot.text.containsTabbedSkinToneEmoticons(in: key.range)
        let includesTabs = includesSkinToneTabs || snapshot.text.containsOnlyTabbedEmoticonText(in: key.range)
        let includesSkinTones =
            includesSkinToneTabs || snapshot.text.containsPrintableASCIIAndSkinToneEmoticons(in: key.range)
        let eligibility = Task.detached(priority: .userInitiated) {
            try NativeSoftWrapIndex.emoticonBoundaries(
                in: snapshot.text,
                range: key.range,
                includesTabs: includesTabs,
                includesSkinTones: includesSkinTones,
                deadline: deadline
            )
        }
        let boundaries = try await withTaskCancellationHandler(
            operation: { try await eligibility.value },
            onCancel: { eligibility.cancel() }
        )
        try Task.checkCancellation()
        // 布局选项或来源更换后不可继续用旧参数获得坐标，测量期间也须固定同一字体和外观。
        guard let boundaries, self.wideTabKey(key.range) == key, wrapLines, !rtl else {
            return nil
        }
        let originalFont = font
        let zoom = fontZoomAdjustment
        let appearance = effectiveAppearance
        let theme = editorTheme?.definition
        let language = self.language?.id
        let tabWidth = tabSettings.width
        let actual = EditorThemePresentation.baseFont(
            originalFont,
            theme: theme,
            language: language,
            adjustment: zoom
        )
        let emoticons: NativeEmoticonGeometry.Source = includesSkinTones ? .mixedSkinTones : .independent
        guard let ascii = NativeMonospaceGeometry.uniformAdvance(actual, appearance: appearance),
            let face = NativeEmoticonGeometry.advance(
                font: actual,
                appearance: appearance,
                source: emoticons
            ),
            NativeEmoticonGeometry.provesPrintableASCIIMixture(
                font: actual,
                appearance: appearance,
                asciiAdvance: ascii,
                emoticonAdvance: face,
                source: emoticons
            )
        else {
            return nil
        }
        let tabs: HanTabColumns?
        if includesTabs {
            // 每条视觉行由 TextKit 从自己的起点断行，编辑列仍采用同一完整逻辑行的实际 Tab 设置。
            guard
                NativeMonospaceGeometry.provesTabStops(
                    actual,
                    width: tabWidth,
                    advance: ascii,
                    appearance: appearance
                ),
                let metrics = HanTabColumns.Metrics(
                    asciiAdvance: Double(ascii),
                    hanAdvance: Double(face),
                    tabWidth: tabWidth
                )
            else {
                return nil
            }
            let worker = Task.detached(priority: .userInitiated) {
                try HanTabColumns.emoticons(
                    text: snapshot.text,
                    range: key.range,
                    metrics: metrics,
                    permitsSkinTones: includesSkinToneTabs,
                    deadline: deadline
                )
            }
            tabs = try await withTaskCancellationHandler(
                operation: { try await worker.value },
                onCancel: { worker.cancel() }
            )
            try Task.checkCancellation()
            // 后台期间字体、实际制表设置或原文更换时不允许继续发布旧测量。
            guard tabs != nil, self.wideTabKey(key.range) == key else {
                return nil
            }
        }
        else {
            tabs = nil
        }
        let index = try await NativeSoftWrapIndex.measure(
            snapshot: snapshot,
            range: key.range,
            boundaries: boundaries,
            containerWidth: width,
            rightToLeft: false,
            tabWidth: includesTabs ? tabWidth : nil,
            skinToneMetrics: includesSkinTones && !includesTabs ? (Double(ascii), Double(face)) : nil,
            skinToneTabs: includesSkinToneTabs ? tabs : nil,
            deadline: deadline
        ) { range in
            LineLayout(
                snapshot: snapshot,
                range: range,
                font: originalFont,
                fontZoomAdjustment: zoom,
                width: width,
                tokens: [],
                rtl: false,
                appearance: appearance,
                softWrapping: true,
                tabWidth: tabWidth,
                theme: theme,
                language: language
            )
        }
        return index.map { ($0, tabs) }
    }

    /// 业务作用：先在后台确认完整原文，再在主线程以有界 TextKit 段取得真实阿拉伯文折返点。
    /// 参数说明:
    /// - snapshot: 开始软换行请求时的不可变正文。
    /// - key: 当前修订、字体、方向和容器对应的视图来源。
    /// - width: 当前 TextKit 容器的实际宽度。
    /// - deadline: 此原文与排版任务的共同截止。
    /// 返回：仍由当前视图请求且相邻原生段一致时提供断点；取消、失效或证据不足时不发布。
    private func measureArabicWrapping(
        snapshot: DocumentSnapshot,
        key: EditorWideTabLayout.Key,
        width: CGFloat,
        deadline: ContinuousClock.Instant
    ) async throws -> NativeSoftWrapIndex? {
        let eligibility = Task.detached(priority: .userInitiated) {
            try ArabicLineIndex.sourceSections(
                in: snapshot.text,
                range: key.range,
                deadline: deadline,
                permitsLatinAndDigits: true,
                permitsNumericPunctuation: true,
                permitsPairedPunctuation: true,
                permitsTabs: true,
                permitsDirectionalIsolates: true,
                permitsDirectionalEmbeddings: true,
                permitsDirectionalMarks: true
            )
        }
        let evidence = try await withTaskCancellationHandler(
            operation: { try await eligibility.value },
            onCancel: { eligibility.cancel() }
        )
        try Task.checkCancellation()
        // 原文扫描期间字体或视图可能已变化，旧来源不应在主线程创建任何后续窗口。
        guard let evidence, self.wideTabKey(key.range) == key else {
            return nil
        }
        let originalFont = font
        let zoom = fontZoomAdjustment
        let appearance = effectiveAppearance
        let theme = editorTheme?.definition
        let language = self.language?.id
        let tabWidth = tabSettings.width
        return try await NativeSoftWrapIndex.measure(
            snapshot: snapshot,
            range: key.range,
            boundaries: evidence.boundaries.map { ($0.character, $0.byte) },
            containerWidth: width,
            tabWidth: tabWidth,
            hasMixedDirection: evidence.mixed,
            protectsPairedPunctuation: evidence.pairedPunctuation,
            protectsDirectionalIsolates: evidence.isolates,
            protectsDirectionalEmbeddings: evidence.embeddings,
            deadline: deadline
        ) { range in
            LineLayout(
                snapshot: snapshot,
                range: range,
                font: originalFont,
                fontZoomAdjustment: zoom,
                width: width,
                tokens: [],
                rtl: true,
                appearance: appearance,
                softWrapping: true,
                tabWidth: tabWidth,
                theme: theme,
                language: language
            )
        }
    }

    /// 业务作用：依据当前原文和实测字体验证汉字、窄组合字形或预组韩文混排的有界窗口。
    /// 参数说明:
    /// - snapshot: 当前编辑器的完整不可变快照。
    /// - key: 文档、修订、范围与当前显示代次。
    /// - width: 语言配置的实际制表宽度。
    /// - deadline: 所有实际字体测量和后继发布共用的截止。
    /// 返回：真实字符步距及制表坐标的完整索引；视图代次改变或没有相符原文时为空。
    private func measureWideHanTabs(
        snapshot: DocumentSnapshot,
        key: EditorWideTabLayout.Key,
        width: Int,
        deadline: ContinuousClock.Instant
    ) async throws -> HanTabColumns? {
        let actual = EditorThemePresentation.baseFont(
            font,
            theme: editorTheme?.definition,
            language: language?.id,
            adjustment: fontZoomAdjustment
        )
        guard let ascii = NativeMonospaceGeometry.uniformAdvance(actual, appearance: effectiveAppearance)
        else {
            return nil
        }
        for script in [NativeHanLineFont.Script.han, .hangul] {
            try Task.checkCancellation()
            // 上一后台尝试返回时，字体、逻辑行或语言设置可能已变更，旧窗口不得取得第二次授权。
            guard wideTabKey(key.range) == key, composition == nil, !wrapLines, !rtl else {
                return nil
            }
            guard let grid = wideHanTabMetrics(width: width, script: script, actual: actual, ascii: ascii)
            else {
                continue
            }
            let worker = Task.detached(priority: .userInitiated) { () throws -> HanTabColumns? in
                switch script {
                case .han:
                    if let direct = try HanTabColumns(
                        text: snapshot.text,
                        range: key.range,
                        metrics: grid.metrics,
                        permitsFullWidthCharacters: grid.permitsFullWidth,
                        permitsExtendedLatinWithHan: true,
                        deadline: deadline
                    ) {
                        return direct
                    }
                    guard grid.permitsFullWidth else {
                        return nil
                    }
                    return try HanTabColumns.mixedCombining(
                        text: snapshot.text,
                        range: key.range,
                        metrics: grid.metrics,
                        deadline: deadline
                    )
                case .hangul:
                    return try HanTabColumns.hangul(
                        text: snapshot.text,
                        range: key.range,
                        metrics: grid.metrics,
                        deadline: deadline
                    )
                case .halfwidthKana, .fullwidthKana, .hanAndKana, .hangulAndKana:
                    // 独立假名的固定距只适用于原文的完整字形。制表停靠需要单独的原生证据。
                    return nil
                }
            }
            let index = try await withTaskCancellationHandler(
                operation: { try await worker.value },
                onCancel: { worker.cancel() }
            )
            try Task.checkCancellation()
            if let index {
                return index
            }
        }
        // 先前尝试返回后重新确认视图代次，只有真实字形和来源都仍一致才准备混合脚本索引。
        guard wideTabKey(key.range) == key, composition == nil, !wrapLines, !rtl,
            let grid = NativeHanProjection.separatedGrid(
                base: actual,
                ascii: ascii,
                width: width,
                appearance: effectiveAppearance
            )
        else {
            return nil
        }
        let metrics = grid.metrics
        let worker = Task.detached(priority: .userInitiated) {
            try HanTabColumns.separatedHanAndHangul(
                text: snapshot.text,
                range: key.range,
                metrics: metrics,
                deadline: deadline
            )
        }
        let separated = try await withTaskCancellationHandler(
            operation: { try await worker.value },
            onCancel: { worker.cancel() }
        )
        if let separated {
            return separated
        }
        try Task.checkCancellation()
        // 用户滚动、切换字形或开始组合输入后，旧测量不能再授予相邻文字段可见资格。
        guard wideTabKey(key.range) == key, composition == nil, !wrapLines, !rtl,
            let adjacent = NativeAdjacentHanGrid.resolve(
                base: actual,
                ascii: ascii,
                width: width,
                appearance: effectiveAppearance
            )
        else {
            return nil
        }
        let coverage = adjacent.coverage
        let adjacentWorker = Task.detached(priority: .userInitiated) {
            try HanTabColumns.adjacentHanAndHangul(
                text: snapshot.text,
                range: key.range,
                metrics: metrics,
                coverage: coverage,
                deadline: deadline
            )
        }
        return try await withTaskCancellationHandler(
            operation: { try await adjacentWorker.value },
            onCancel: { adjacentWorker.cancel() }
        )
    }

    /// 业务作用：为无法采用单一全角字体的长行确认原生段落行距、文字级联和真实断点。
    /// 参数说明:
    /// - snapshot: 来源视图的固定正文及修订。
    /// - key: 当前完整行、正文和布局代次。
    /// - columns: 当前基础字体已实测的实际容器列数。
    /// - tabWidth: 同一语言布局的真实制表列数。
    /// - deadline: 源扫描、制表与断点准备共用的截止。
    /// 返回：相互绑定的三种字距索引与视觉行范围；窗口或实际字体证据失效时为空。
    private func measureMixedScriptWrap(
        snapshot: DocumentSnapshot,
        key: EditorWideTabLayout.Key,
        columns: Int,
        tabWidth: Int,
        deadline: ContinuousClock.Instant
    ) async throws -> (HanTabColumns, ASCIIWordWrapIndex)? {
        let font = EditorThemePresentation.baseFont(
            font,
            theme: editorTheme?.definition,
            language: language?.id,
            adjustment: fontZoomAdjustment
        )
        let width = nativeBodyLayoutWidth
        let appearance = effectiveAppearance
        guard ContinuousClock.now < deadline,
            let geometry = WrappedASCIIWindow.referenceGeometry(
                font: font,
                width: width,
                appearance: appearance
            ),
            let ascii = NativeMonospaceGeometry.uniformAdvance(font, appearance: appearance),
            let grid = NativeHanProjection.separatedGrid(
                base: font,
                ascii: ascii,
                width: tabWidth,
                appearance: appearance
            ),
            let hangul = grid.metrics.hangulAdvance,
            NativeHanProjection.provesSeparatedWrapPitch(
                base: font,
                width: width,
                pitch: geometry.pitch,
                tabWidth: tabWidth,
                appearance: appearance
            ),
            let metrics = MixedHanWrapMetrics(
                width: width,
                asciiAdvance: ascii,
                hanAdvance: grid.metrics.hanAdvance,
                asciiHeight: geometry.pitch,
                hanHeight: geometry.pitch,
                hangulAdvance: hangul
            )
        else {
            return nil
        }
        let actualGrid = grid.metrics
        let worker = Task.detached(priority: .userInitiated) {
            () throws -> (HanTabColumns, ASCIIWordWrapIndex)? in
            guard
                let index = try HanTabColumns.separatedHanAndHangul(
                    text: snapshot.text,
                    range: key.range,
                    metrics: actualGrid,
                    deadline: deadline
                ),
                let rows = try ASCIIWordWrapIndex.withMixedHanTabs(
                    text: snapshot.text,
                    range: key.range,
                    columns: columns,
                    source: index,
                    metrics: metrics,
                    deadline: deadline
                )
            else {
                return nil
            }
            return (index, rows)
        }
        let separated = try await withTaskCancellationHandler(
            operation: { try await worker.value },
            onCancel: { worker.cancel() }
        )
        if let separated {
            return separated
        }
        try Task.checkCancellation()
        // 未确认的独立段不能直接当成相邻级联；视图与实际字体仍须相符才重新扫描原文。
        guard wideTabKey(key.range) == key, composition == nil, wrapLines, !rtl,
            let adjacent = NativeAdjacentHanGrid.resolve(
                base: font,
                ascii: ascii,
                width: tabWidth,
                appearance: appearance
            ), adjacent.metrics == actualGrid
        else {
            return nil
        }
        let coverage = adjacent.coverage
        let adjacentWorker = Task.detached(priority: .userInitiated) {
            () throws -> (HanTabColumns, ASCIIWordWrapIndex)? in
            guard
                let index = try HanTabColumns.adjacentHanAndHangul(
                    text: snapshot.text,
                    range: key.range,
                    metrics: actualGrid,
                    coverage: coverage,
                    deadline: deadline
                ),
                let rows = try ASCIIWordWrapIndex.withMixedHanTabs(
                    text: snapshot.text,
                    range: key.range,
                    columns: columns,
                    source: index,
                    metrics: metrics,
                    deadline: deadline
                )
            else {
                return nil
            }
            return (index, rows)
        }
        return try await withTaskCancellationHandler(
            operation: { try await adjacentWorker.value },
            onCancel: { adjacentWorker.cancel() }
        )
    }

    /// 业务作用：根据三字节原文的实际类别和段首测量原生软换行容量。
    /// 参数说明:
    /// - snapshot: 当前不可变的正文证据。
    /// - range: 当前完整逻辑行的原始范围。
    /// - font: 主题及缩放已经确定的基础字体。
    /// 返回：原生固定列数，或纯假名及混排的实际拟合条件。证据不足时保留普通段落边界。
    private func wideHanWrappingCapacity(
        snapshot: DocumentSnapshot,
        range: ByteRange,
        font: NSFont
    ) -> (Int?, FullwidthKanaWrapMetrics?, HanKanaWrapMetrics?) {
        guard let start = snapshot.text.utf16Offset(byte: range.lower),
            let end = snapshot.text.utf16Offset(byte: range.upper),
            (end - start) * 3 == range.count
        else {
            return (nil, nil, nil)
        }
        // 每种文字使用实际级联步距和行高，汉字容量不能解释纯韩文或半角假名。
        let script: NativeHanLineFont.Script
        if snapshot.text.containsOnlyHalfwidthKana(in: range)
            || snapshot.text.containsHalfwidthKanaMarks(in: range)
        {
            script = .halfwidthKana
        }
        else if snapshot.text.containsOnlyFullwidthKana(in: range)
            || snapshot.text.containsFullwidthKanaMarks(in: range)
        {
            let includesMarks = snapshot.text.containsFullwidthKanaMarks(in: range)
            let prefix = snapshot.text.text(in: ByteRange(range.lower, range.lower + 3))
            guard let first = prefix.utf16.first,
                let kana = NativeHanLineFont.fullwidthKana(from: font, first: first),
                let advances = includesMarks
                    ? NativeFullwidthKanaFont.markedMetrics(
                        from: font,
                        first: first,
                        appearance: effectiveAppearance,
                        validatesCascade: true
                    )
                    : kana.kanaMetrics
            else {
                return (nil, nil, nil)
            }
            if !advances.isUniform || includesMarks {
                let measured = WrappedASCIIWindow.measuredFullwidthKana(
                    font: font,
                    width: nativeBodyLayoutWidth,
                    appearance: effectiveAppearance,
                    kana: kana,
                    marked: includesMarks ? advances : nil
                )
                return (nil, measured?.metrics, nil)
            }
            let fixed = WrappedASCIIWindow.referenceGeometry(
                font: font,
                width: nativeBodyLayoutWidth,
                appearance: effectiveAppearance,
                hanFont: kana
            )?.columns
            return (fixed, nil, nil)
        }
        else if let companion = snapshot.text.kanaCompanion(in: range)
            ?? snapshot.text.kanaCompanion(in: range, requiringMarks: true)
        {
            let includesMarks = snapshot.text.kanaCompanion(in: range, requiringMarks: true) != nil
            let lead = snapshot.text.text(in: ByteRange(range.lower, range.lower + 3))
            guard let first = lead.utf16.first,
                let mix = NativeHanLineFont.mixedKana(from: font, first: first, companion: companion),
                let metrics = mix.hanKanaMetrics
            else {
                return (nil, nil, nil)
            }
            let marked =
                includesMarks
                ? NativeHanKanaFont.markedMetrics(
                    from: font,
                    first: first,
                    companion: companion,
                    appearance: effectiveAppearance
                )
                : nil
            // 混排附标必须具有完整原生字形和不同级联下的宽度，不能交给独立标量索引。
            guard !includesMarks || marked != nil else {
                return (nil, nil, nil)
            }
            // 只有固定步距且每个标量的字体独立时才能按列数断行，其他正文沿原文级联状态测量。
            if !metrics.isUniform || metrics.hasKanaContext || marked != nil {
                let measured = WrappedASCIIWindow.measuredHanKana(
                    font: font,
                    width: nativeBodyLayoutWidth,
                    appearance: effectiveAppearance,
                    hanKana: mix,
                    marked: marked
                )
                return (nil, nil, measured?.metrics)
            }
            let fixed = WrappedASCIIWindow.referenceGeometry(
                font: font,
                width: nativeBodyLayoutWidth,
                appearance: effectiveAppearance,
                hanFont: mix
            )?.columns
            return (fixed, nil, nil)
        }
        else {
            script = snapshot.text.containsOnlyHangulSyllables(in: range) ? .hangul : .han
        }
        guard let han = NativeHanLineFont.resolve(from: font, script: script)
        else {
            return (nil, nil, nil)
        }
        let fixed = WrappedASCIIWindow.referenceGeometry(
            font: font,
            width: nativeBodyLayoutWidth,
            appearance: effectiveAppearance,
            hanFont: han
        )?.columns
        return (fixed, nil, nil)
    }

    /// 业务作用：混排可能让同一逻辑行拥有两种原生视觉行高，后台必须使用各自真实高度。
    /// 参数说明:
    /// - snapshot: 当前不可变正文，用于限制仅可能包含两类宽度的完整物理行。
    /// - range: 当前逻辑行的完整原字节范围。
    /// - font: 已应用主题与缩放的字体。
    /// - ascii: 同一容器中已确认的基础字形网格。
    /// - script: 本次全角字形使用的实际文字类别。
    /// 返回：同一容器的两个实际字体度量；任何测量不完整时为空。
    private func wideMixedHanWrappingMetrics(
        snapshot: DocumentSnapshot,
        range: ByteRange,
        font: NSFont,
        ascii: WrappedASCIIGeometry,
        script: NativeHanLineFont.Script = .han
    ) -> MixedHanWrapMetrics? {
        let width = nativeBodyLayoutWidth
        guard let positions = snapshot.text.nsRange(range), positions.length < range.count,
            positions.length * 3 > range.count,
            let advance = NativeMonospaceGeometry.uniformAdvance(font, appearance: effectiveAppearance),
            let fullFont = NativeHanLineFont.resolve(from: font, script: script),
            let full = WrappedASCIIWindow.referenceGeometry(
                font: font,
                width: width,
                appearance: effectiveAppearance,
                hanFont: fullFont
            ),
            abs(ascii.firstTop) < 0.02, abs(full.firstTop) < 0.02,
            abs(ascii.firstBottom - ascii.pitch) < 0.02, abs(full.firstBottom - full.pitch) < 0.02
        else {
            return nil
        }
        return MixedHanWrapMetrics(
            width: width,
            asciiAdvance: advance,
            hanAdvance: fullFont.advance,
            asciiHeight: ascii.pitch,
            hanHeight: full.pitch,
            usesHangulFont: script == .hangul
        )
    }

    /// 业务作用：长行制表只能沿所属真实视图的主题字体、字号与实际制表规则建立像素证据。
    /// 参数说明:
    /// - width: 当前语言已经确认的制表列数。
    /// - script: 当前真实制表段落使用的全角文字类别。
    /// - actual: 主题、语言和缩放确定的真实基础字体。
    /// - ascii: 同一字体已确认的基础步距。
    /// 返回：具备实测步距与原生局部段落证明时提供度量，否则原段落保留明确暂停状态。
    private func wideHanTabMetrics(
        width: Int,
        script: NativeHanLineFont.Script,
        actual: NSFont,
        ascii: CGFloat
    ) -> (metrics: HanTabColumns.Metrics, permitsFullWidth: Bool)? {
        if let full = NativeHanProjection.tabGrid(
            base: actual,
            ascii: ascii,
            width: width,
            appearance: effectiveAppearance,
            script: script
        ) {
            return (full, true)
        }
        guard script == .han,
            NativeMonospaceGeometry.provesTabStops(
                actual,
                width: width,
                advance: ascii,
                appearance: effectiveAppearance
            ), let narrow = HanTabColumns.Metrics(asciiAdvance: ascii, hanAdvance: ascii, tabWidth: width)
        else {
            return nil
        }
        return (narrow, false)
    }

}
