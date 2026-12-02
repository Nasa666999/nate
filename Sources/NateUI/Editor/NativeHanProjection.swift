import AppKit
import NateCore

@MainActor
struct NativeHanProjection {
    private enum Source {
        case plain(PlainHanLine, CGFloat)
        case tabbed(HanTabColumns)
    }

    private struct Proof: Hashable {
        let font: NSFont
        let width: Int
        let script: NativeHanLineFont.Script
    }

    struct MixedGrid {
        let metrics: HanTabColumns.Metrics
        let lineHeight: CGFloat
    }

    private enum MixedProof {
        case accepted(MixedGrid)
        case rejected
    }

    private let source: Source
    let font: NativeHanLineFont?
    private(set) var lineHeightFloor: CGFloat = 0
    private let ascii: CGFloat
    private static var verified: [Proof: Bool] = [:]
    private static var verifiedMixed: [Proof: MixedProof] = [:]

    /// 业务作用：原文字体和制表步距与背景索引一致时，才向可见窗口交付完整几何。
    /// 参数说明:
    /// - plain: 已验证的无 Tab 原始正文。
    /// - tabbed: 已在实际原生字体及 Tab 设置上验证的混合正文。
    /// - base: 当前实际使用的基础字体。
    /// - ascii: 当前原生字体的已确认 ASCII 步距。
    /// - appearance: 当前真实原生外观，字体及制表证据沿同一视图取得。
    /// 返回：可用的独立原生窗口来源；字体或字体栏位变化时拒绝旧索引。
    init?(
        plain: PlainHanLine?,
        tabbed: HanTabColumns?,
        base: NSFont,
        ascii: CGFloat,
        appearance: NSAppearance
    ) {
        if let tabbed {
            guard plain == nil, tabbed.metrics.asciiAdvance == ascii else {
                return nil
            }
            // 混排索引的原文字形只有在本视图可复现已确认步距时才可用于光标和矩形编辑。
            if tabbed.usesEmoticons {
                // 表情保持系统彩色级联，确认同一基础字体和制表格后才能采用后台两类步距。
                let source: NativeEmoticonGeometry.Source =
                    tabbed.usesSkinToneEmoticons ? .mixedSkinTones : .independent
                guard
                    let face = NativeEmoticonGeometry.advance(
                        font: base,
                        appearance: appearance,
                        source: source
                    ),
                    face == tabbed.metrics.hanAdvance,
                    NativeEmoticonGeometry.provesPrintableASCIIMixture(
                        font: base,
                        appearance: appearance,
                        asciiAdvance: ascii,
                        emoticonAdvance: face,
                        source: source
                    ),
                    NativeMonospaceGeometry.provesTabStops(
                        base,
                        width: tabbed.metrics.tabWidth,
                        advance: ascii,
                        appearance: appearance
                    )
                else {
                    return nil
                }
                font = nil
            }
            else if let coverage = tabbed.adjacentScripts {
                guard
                    let grid = NativeAdjacentHanGrid.resolve(
                        base: base,
                        ascii: ascii,
                        width: tabbed.metrics.tabWidth,
                        appearance: appearance
                    ), grid.metrics == tabbed.metrics, grid.coverage == coverage
                else {
                    return nil
                }
                font = nil
                lineHeightFloor = grid.lineHeight
            }
            else if tabbed.metrics.hangulAdvance != nil {
                guard
                    let grid = Self.separatedGrid(
                        base: base,
                        ascii: ascii,
                        width: tabbed.metrics.tabWidth,
                        appearance: appearance
                    ), grid.metrics == tabbed.metrics,
                    let han = NativeHanLineFont.resolve(from: base, script: .han),
                    !tabbed.containsExtendedIdeographs || han.permitsExtensionA
                else {
                    return nil
                }
                // 已由 ASCII 分隔的两种文字保留原生级联，局部显式替换字体会改变某些基础字体的原生行高。
                font = nil
                lineHeightFloor = grid.lineHeight
            }
            else if tabbed.hasFullWidthCharacters {
                let script: NativeHanLineFont.Script = tabbed.usesHangulFont ? .hangul : .han
                guard let fullWidth = NativeHanLineFont.resolve(from: base, script: script),
                    tabbed.metrics.hanAdvance == fullWidth.advance,
                    !tabbed.containsExtendedIdeographs || fullWidth.permitsExtensionA,
                    (!tabbed.usesHangulFont && tabbed.combiningLine == nil) || !tabbed.containsTab
                        || Self.tabGrid(
                            base: base,
                            ascii: ascii,
                            width: tabbed.metrics.tabWidth,
                            appearance: appearance,
                            script: script
                        ) == tabbed.metrics
                else {
                    return nil
                }
                if let combining = tabbed.combiningLine,
                    !Self.provesCombining(
                        combining,
                        grid: tabbed.metrics,
                        font: base,
                        han: fullWidth,
                        appearance: appearance
                    )
                {
                    return nil
                }
                font = fullWidth
            }
            else {
                guard
                    NativeMonospaceGeometry.provesTabStops(
                        base,
                        width: tabbed.metrics.tabWidth,
                        advance: ascii,
                        appearance: appearance
                    )
                else {
                    return nil
                }
                font = nil
            }
            if !tabbed.narrowScalars.isEmpty,
                !NativeNarrowUnicodeFont.proves(
                    tabbed.narrowScalars,
                    font: base,
                    advance: ascii,
                    appearance: appearance
                )
            {
                return nil
            }
            source = .tabbed(tabbed)
        }
        else if let plain, let first = plain.firstMixedKanaScalar, let companion = plain.kanaCompanion {
            let marks =
                plain.containsFullwidthKanaMarks
                ? NativeHanKanaFont.markedMetrics(
                    from: base,
                    first: first,
                    companion: companion,
                    appearance: appearance
                )
                : nil
            // 背景步距及其所有字形分组必须对应当前段首和实际字体，旧配置不能换算远端位置。
            guard let measured = NativeHanLineFont.mixedKana(from: base, first: first, companion: companion),
                let metrics = measured.hanKanaMetrics,
                plain.containsFullwidthKanaMarks == (marks != nil), plain.mixedKanaMarks == marks,
                plain.mixedKanaMetrics
                    == (metrics.isUniform && !metrics.hasKanaContext && marks == nil ? nil : metrics)
            else {
                return nil
            }
            source = .plain(plain, measured.advance)
            font = marks == nil ? measured : measured.keepingFullwidthKanaClusters()
        }
        else if let plain, let first = plain.firstFullwidthKanaScalar {
            // 原文字宽索引绑定实际段首和字体证据，局部视口不能从自己的首字符推断级联。
            guard let kana = NativeHanLineFont.fullwidthKana(from: base, first: first),
                let metrics = plain.containsFullwidthKanaMarks
                    ? NativeFullwidthKanaFont.markedMetrics(from: base, first: first, appearance: appearance)
                    : kana.kanaMetrics,
                plain.fullwidthKanaMetrics
                    == (metrics.isUniform && !plain.containsFullwidthKanaMarks ? nil : metrics)
            else {
                return nil
            }
            source = .plain(plain, kana.advance)
            // 保留原始分解字符的字体级联，预组字形可能来自不同字体，不能用来绘制原组合。
            font = plain.containsFullwidthKanaMarks ? nil : kana
        }
        else if let plain {
            let script: NativeHanLineFont.Script
            if plain.containsOnlyHalfwidthKana || plain.containsHalfwidthKanaMarks {
                script = .halfwidthKana
            }
            else {
                script = plain.containsHangulSyllables ? .hangul : .han
            }
            guard let fullWidth = NativeHanLineFont.resolve(from: base, script: script),
                !plain.containsExtendedIdeographs || fullWidth.permitsExtensionA
            else {
                return nil
            }
            source = .plain(plain, fullWidth.advance)
            // 独立假名可显式采用已确认的字体，附标组合由原基础字体按完整原文取得级联。
            font = plain.containsHalfwidthKanaMarks ? nil : fullWidth
        }
        else {
            return nil
        }
        self.ascii = ascii
    }

    /// 业务作用：当前可见段落之外的系统坐标使用实际原文 UTF-16 长度。
    /// 参数说明: 无。
    /// 返回：完整逻辑行的真实 UTF-16 单元数，包含制表符。
    var characterCount: Int {
        switch source {
        case .plain(let line, _): line.characterCount
        case .tabbed(let line): line.characterCount
        }
    }

    /// 业务作用：全行滚动宽度只读取实际末尾坐标或固定的后台测量结果。
    /// 参数说明: 无。
    /// 返回：当前完整逻辑行已证实的横向距离。
    var width: CGFloat {
        switch source {
        case .plain(let line, let advance):
            line.distance(through: line.characterCount, ascii: ascii, han: advance) ?? 0
        case .tabbed(let line): line.width
        }
    }

    /// 业务作用：只有真实 Tab 的汉字窗口需要恢复当前语言的制表间隔。
    /// 参数说明: 无。
    /// 返回：实际原生制表宽度；直接汉字窗口为空。
    var tabWidth: Int? {
        if case .tabbed(let line) = source {
            return line.containsTab ? line.metrics.tabWidth : nil
        }
        return nil
    }

    /// 业务作用：启用需要逐窗口复验的假名几何，完整段落曾经吻合不能授权任意裁剪。
    /// 参数说明: 无。
    /// 返回：含半角附标、纯全角假名或其与基本汉字、预组韩文混排时为真。
    var includesKana: Bool {
        if case .plain(let line, _) = source {
            return line.containsHalfwidthKanaMarks || line.containsOnlyFullwidthKana
                || line.containsFullwidthKanaMarks || line.kanaCompanion != nil
        }
        return false
    }

    /// 业务作用：区分需要回到完整假名组合边缘的原文，避免系统命中返回组合内部。
    /// 参数说明: 无。
    /// 返回：原行采用已证实的单附标假名投影时为真。
    var hasKanaMarks: Bool {
        if case .plain(let line, _) = source {
            return line.containsHalfwidthKanaMarks || line.containsFullwidthKanaMarks
        }
        return false
    }

    /// 业务作用：表情混排窗口的命中及裁剪只允许在完整字形之间发生。
    /// 参数说明: 无。
    /// 返回：当前制表索引包含已验证的独立表情或肤色组合时为真。
    var containsEmoticons: Bool {
        if case .tabbed(let line) = source {
            return line.usesEmoticons
        }
        return false
    }

    /// 业务作用：使原生裁剪沿整条逻辑行的完整表情边缘重建真实 Tab 相位。
    /// 参数说明:
    /// - character: 当前完整逻辑行相对的 UTF-16 位置。
    /// - forward: 为真时沿组合后端收束。
    /// 返回：已取得制表证据的完整表情端点，其它排版来源为空。
    func emoticonBoundary(at character: Int, forward: Bool) -> Int? {
        if case .tabbed(let line) = source {
            return line.emoticonBoundary(at: character, forward: forward)
        }
        return nil
    }

    /// 业务作用：将假名组合内部位置收束到实际能够排版的字形端点。
    /// 参数说明:
    /// - character: 整行相对 UTF-16 位置。
    /// - forward: 沿后端收束时为真。
    /// 返回：所请求方向的完整字形边界；无需调整时沿用原端点。
    func kanaBoundary(at character: Int, forward: Bool) -> Int {
        guard case .plain(let line, _) = source,
            line.isInsideHalfwidthKanaCluster(at: character)
                || line.isInsideFullwidthKanaCluster(at: character)
        else {
            return character
        }
        return character + (forward ? 1 : -1)
    }

    /// 业务作用：原字节窗口从连续假名段中间开始时，沿逻辑行的检查点恢复原生字体选择。
    /// 参数说明:
    /// - character: 窗口首字符的相对原 UTF-16 位置。
    /// 返回：适合当前窗口起点的真实字体及级联状态。
    func font(at character: Int) -> NativeHanLineFont? {
        if case .plain(let plain, _) = source, plain.hanKanaMetrics?.hasKanaContext == true {
            return font?.startingKanaContext(plain.kanaContext(before: character))
        }
        return font
    }

    /// 业务作用：复验假名裁剪的完整原生插入点，段末相同不能代替各字形的真实位置。
    /// 参数说明:
    /// - layout: 已从同一原文裁剪的实际 TextKit 段落。
    /// - character: 片段在完整逻辑行中的相对 UTF-16 起点。
    /// 返回：所有需取证的完整插入点一致，当前正文没有额外测量要求时也为真。
    func provesKanaCarets(in layout: LineLayout, startingAt character: Int) -> Bool {
        guard case .plain(let plain, let advance) = source else {
            return true
        }
        if plain.containsHalfwidthKanaMarks {
            let units = Array(layout.content.rendered.string.utf16)
            guard let row = layout.nativeLines.first, row.lower == 0 else {
                return false
            }
            return row.provesHalfwidthKanaCarets(in: units[...], advance: advance)
        }
        if plain.containsFullwidthKanaMarks {
            guard let row = layout.nativeLines.first, row.lower == 0,
                let metrics = plain.mixedKanaMarks ?? plain.fullwidthKanaMetrics
            else {
                return false
            }
            return row.fullwidthKanaWidth(
                in: layout.content.rendered.string.utf16,
                metrics: metrics,
                startingAt: plain.kanaContext(before: character)
            ) != nil
        }
        guard let metrics = plain.hanKanaMetrics else {
            return true
        }
        let context = plain.kanaContext(before: character)
        guard let row = layout.nativeLines.first, row.lower == 0,
            let positions = metrics.caretPositions(
                in: layout.content.rendered.string.utf16,
                startingAt: context
            ),
            positions.count == row.upper + 1
        else {
            return false
        }
        let origin = row.caret(at: 0).minX
        return positions.enumerated().allSatisfy { offset, position in
            abs(row.caret(at: offset).minX - origin - position) < 0.04
        }
    }

    /// 业务作用：裁剪进入相邻文字段时保留实际级联锚点，避免韩文或汉字的级联随视口发生变化。
    /// 参数说明: 无。
    /// 返回：当前原文必须为旧段前缀预留的最大独立 UTF-16 单元数。
    var adjacentContextCapacity: Int {
        if case .tabbed(let line) = source, line.adjacentScripts != nil {
            return HanTabColumns.maximumAdjacentScriptContext
        }
        return hasKanaMarks ? 2 : 0
    }

    /// 业务作用：使有界原生段落从能复现首字级联的实际原字开始，原正文是唯一坐标来源。
    /// 参数说明:
    /// - character: 布局建议的完整行相对 UTF-16 起点。
    /// 返回：如有必要回到已确认文字段的真实锚点，其它情况下沿用建议位置。
    func projectionStart(at character: Int) -> Int {
        if case .tabbed(let line) = source, line.adjacentScripts != nil {
            return line.projectionStart(at: character)
        }
        // 从已存在的前一个组合起排，裁剪首字不需要把附标当作独立段首。
        if hasKanaMarks {
            return kanaBoundary(at: max(0, character - 1), forward: false)
        }
        return character
    }

    /// 业务作用：把当前真实 UTF-16 端点映射回已确认原文，字节切片从不截断标量。
    /// 参数说明:
    /// - character: 位于完整逻辑行的相对字符端点。
    /// 返回：存在时为正文绝对原字节端点。
    func byte(at character: Int) -> Int? {
        switch source {
        case .plain(let line, _): line.byte(at: character)
        case .tabbed(let line): line.byte(at: character)
        }
    }

    /// 业务作用：当前位置的横向距离用于绘制，只有真实 Tab 需要额外保留原段落制表网格偏量。
    /// 参数说明:
    /// - character: 完整逻辑行内的相对 UTF-16 端点。
    /// 返回：同一完整行坐标中的横向距离及局部首行缩进，位置无效时为空。
    func geometry(at character: Int) -> (distance: CGFloat, phase: CGFloat)? {
        switch source {
        case .plain(let line, let advance):
            return line.distance(through: character, ascii: ascii, han: advance).map {
                ($0, 0)
            }
        case .tabbed(let line):
            return line.geometry(at: character).map {
                ($0.distance, line.containsTab ? $0.phase : 0)
            }
        }
    }

    /// 业务作用：从真实单行的有序横向位置选择附近窗口，具体字符命中仍由局部原生插入点确认。
    /// 参数说明:
    /// - x: 已限制在完整逻辑行内的有限像素位置。
    /// 返回：使用真实可见前缀取得的相邻字符端点。
    func character(atOrBefore x: CGFloat) -> Int? {
        switch source {
        case .plain(let line, let advance): line.character(atOrBefore: x, ascii: ascii, han: advance)
        case .tabbed(let line): line.character(atOrBefore: x)
        }
    }

    /// 业务作用：混排前缀只能沿真实字体的字形、附标插入点和制表相位复用。
    /// 参数说明:
    /// - source: 当前整行原文验证得到的全部单附标和双附标组合。
    /// - grid: 当前真实两种字距与制表列宽。
    /// - font: 正文实际基础字体。
    /// - han: 当前使用的真实汉字级联字体。
    /// - appearance: 当前原生窗口外观。
    /// 返回：所有混排及独立邻接样本的原生插入点吻合时为真。
    private static func provesCombining(
        _ source: PlainCombiningLine,
        grid: HanTabColumns.Metrics,
        font: NSFont,
        han: NativeHanLineFont,
        appearance: NSAppearance
    ) -> Bool {
        guard
            NativeNarrowUnicodeFont.provesCombining(
                source.combiningPairs,
                triples: source.combiningTriples,
                font: font,
                advance: grid.asciiAdvance,
                appearance: appearance,
                tabWidth: source.tabWidth
            )
        else {
            return false
        }
        let single = source.combiningPairs.map { [UInt16($0 >> 16), UInt16(truncatingIfNeeded: $0)] }
        let double = source.combiningTriples.map {
            [UInt16($0 >> 32), UInt16(truncatingIfNeeded: $0 >> 16), UInt16(truncatingIfNeeded: $0)]
        }
        let groups = single + double
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        for start in stride(from: 0, to: groups.count, by: 24) {
            var units: [UInt16] = []
            for group in groups[start..<min(start + 24, groups.count)] {
                units += [0x4E2D] + group + [0x6587, 65] + group + [0xFF01]
                if source.tabWidth != nil {
                    units += [9, 0x6F22] + group + [9]
                }
            }
            let text = PieceTree(String(decoding: units, as: UTF16.self))
            let range = ByteRange(0, text.byteCount)
            guard
                let index = try? HanTabColumns.mixedCombining(
                    text: text,
                    range: range,
                    metrics: grid,
                    deadline: deadline
                )
            else {
                return false
            }
            let layout = LineLayout(
                snapshot: DocumentSnapshot(
                    id: UUID(),
                    revision: 0,
                    text: text
                ),
                range: range,
                font: font,
                width: index.width + 64,
                tokens: [],
                rtl: false,
                appearance: appearance,
                nativeASCII: true,
                nativeHanFont: han,
                tabWidth: grid.tabWidth
            )
            let origin = layout.caret(at: 0)
            // 样本包含两种字体的前后交界；任何簇内坐标或相位改变都会拒绝整行远端投影。
            guard layout.isSingleVisualLine, layout.characterCount == units.count,
                (0...units.count).allSatisfy({ character in
                    guard let expected = index.geometry(at: character) else {
                        return false
                    }
                    let point = layout.caret(at: character)
                    return abs(point.minX - origin.minX - expected.distance) < 0.02
                        && abs(point.minY - origin.minY) < 0.01
                }), ContinuousClock.now < deadline
            else {
                return false
            }
        }
        return true
    }

    /// 业务作用：先使用两种真实字体及有偏移的独立 TextKit 2 段落复验制表网格，后续后台索引沿同一真实字形公开。
    /// 参数说明:
    /// - base: 当前编辑器实际应用的基础字体。
    /// - ascii: 已确认的实际 ASCII 步距。
    /// - width: 当前语言真实 Tab 停靠列数。
    /// - appearance: 当前视图的原生外观。
    /// - script: 当前全角正文采用的已确认文字类别。
    /// 返回：完整段落及裁剪后远处片段在真实制表位置一致时提供度量。
    static func tabGrid(
        base: NSFont,
        ascii: CGFloat,
        width: Int,
        appearance: NSAppearance,
        script: NativeHanLineFont.Script = .han
    ) -> HanTabColumns.Metrics? {
        // 半角假名尚无制表的原生停靠证据，不能沿其它文字的样本发布坐标。
        guard script == .han || script == .hangul,
            let han = NativeHanLineFont.resolve(from: base, script: script),
            let metrics = HanTabColumns.Metrics(asciiAdvance: ascii, hanAdvance: han.advance, tabWidth: width)
        else {
            return nil
        }
        let key = Proof(font: base, width: width, script: script)
        if let result = verified[key] {
            return result ? metrics : nil
        }
        let value = script == .han ? "abc中X\t文！Z\t漢，字\t  終\tE" : "abc가X\t한!?Z\t힣넓글\t  끝\tE"
        let text = PieceTree(value)
        let snapshot = DocumentSnapshot(id: UUID(), revision: 0, text: text)
        let range = ByteRange(0, text.byteCount)
        let qualified =
            script == .han
            ? try? HanTabColumns(text: text, range: range, metrics: metrics)
            : try? HanTabColumns.hangul(text: text, range: range, metrics: metrics)
        guard let index = qualified else {
            return nil
        }
        let valid = [0, 3, 4, 7].allSatisfy { beginning in
            guard let byte = index.byte(at: beginning), let position = index.geometry(at: beginning) else {
                return false
            }
            let sample = LineLayout(
                snapshot: snapshot,
                range: ByteRange(byte, text.byteCount),
                font: base,
                width: index.width - position.distance + position.phase + 64,
                tokens: [],
                rtl: false,
                appearance: appearance,
                nativeASCII: true,
                nativeHanFont: han,
                tabWidth: width,
                nativeTabPhase: position.phase
            )
            guard sample.isSingleVisualLine else {
                return false
            }
            let origin = sample.caret(at: 0)
            return (beginning...index.characterCount).allSatisfy { character in
                guard let expected = index.geometry(at: character) else {
                    return false
                }
                let caret = sample.caret(at: character - beginning)
                let translated = caret.minX + position.distance - position.phase
                return abs(translated - expected.distance) < 0.02 && abs(caret.minY - origin.minY) < 0.01
            }
        }
        if verified.count >= 32 {
            verified.removeAll()
        }
        verified[key] = valid
        return valid ? metrics : nil
    }

    /// 业务作用：核对由 ASCII 或真实 Tab 分隔的汉字与韩文是否保持完整原生字体和局部坐标。
    /// 参数说明:
    /// - base: 当前主题、语言和缩放实际使用的基础字体。
    /// - ascii: 同一基础字体已经确认的 ASCII 步距。
    /// - width: 当前实际制表列数。
    /// - appearance: 源视图实际外观。
    /// 返回：三种实测宽度和原生完整行高。完整原文或任何裁剪段不能重现时为空。
    static func separatedGrid(
        base: NSFont,
        ascii: CGFloat,
        width: Int,
        appearance: NSAppearance
    ) -> MixedGrid? {
        let key = Proof(font: base, width: width, script: .han)
        if let cached = verifiedMixed[key] {
            switch cached {
            case .accepted(let value):
                return value.metrics.asciiAdvance == ascii ? value : nil
            case .rejected:
                return nil
            }
        }
        let grid = measureSeparatedGrid(base: base, ascii: ascii, width: width, appearance: appearance)
        if verifiedMixed.count >= 32 {
            verifiedMixed.removeAll()
        }
        verifiedMixed[key] = grid.map(MixedProof.accepted) ?? .rejected
        return grid
    }

    /// 业务作用：先用真实完整段落检验级联及行高，再复验采用同一停靠点的远处切片。
    /// 参数说明:
    /// - base: 当前实际基础字体。
    /// - ascii: 与原生测试共同使用的基础步距。
    /// - width: 源语言实际制表宽度。
    /// - appearance: 当前编辑视图的真实外观。
    /// 返回：只交回完整通过的真实字体网格及行高，不交回坐标部分一致的候选。
    private static func measureSeparatedGrid(
        base: NSFont,
        ascii: CGFloat,
        width: Int,
        appearance: NSAppearance
    ) -> MixedGrid? {
        guard let han = NativeHanLineFont.resolve(from: base, script: .han),
            let hangul = NativeHanLineFont.resolve(from: base, script: .hangul),
            let metrics = HanTabColumns.Metrics(
                asciiAdvance: ascii,
                hanAdvance: han.advance,
                tabWidth: width,
                hangulAdvance: hangul.advance
            )
        else {
            return nil
        }
        let text = PieceTree("가나 X中\t한글\t国文!?Z\t힣넓글 漢\tE")
        let snapshot = DocumentSnapshot(id: UUID(), revision: 0, text: text)
        let range = ByteRange(0, text.byteCount)
        guard
            let index = try? HanTabColumns.separatedHanAndHangul(
                text: text,
                range: range,
                metrics: metrics,
                deadline: .now.advanced(by: .milliseconds(250))
            )
        else {
            return nil
        }
        var fullHeight: CGFloat = 0
        for beginning in [0, 1, 4, 7, 10, 16] {
            guard let byte = index.byte(at: beginning), let point = index.geometry(at: beginning) else {
                return nil
            }
            let line = LineLayout(
                snapshot: snapshot,
                range: ByteRange(byte, range.upper),
                font: base,
                width: index.width - point.distance + point.phase + 64,
                tokens: [],
                rtl: false,
                appearance: appearance,
                nativeASCII: true,
                tabWidth: width,
                nativeTabPhase: point.phase
            )
            if beginning == 0 {
                fullHeight = line.height
            }
            guard line.isSingleVisualLine, line.height <= fullHeight + 0.01,
                line.characterCount == index.characterCount - beginning
            else {
                return nil
            }
            let origin = line.caret(at: 0)
            // 同一原字节在完整段落和实际裁剪里的真实插入点都必须落在一套坐标上。
            for character in beginning...index.characterCount {
                guard let expected = index.geometry(at: character) else {
                    return nil
                }
                let caret = line.caret(at: character - beginning)
                let translated = caret.minX + point.distance - point.phase
                guard abs(translated - expected.distance) < 0.02, abs(caret.minY - origin.minY) < 0.01 else {
                    return nil
                }
            }
        }
        return MixedGrid(metrics: metrics, lineHeight: fullHeight)
    }

    /// 业务作用：验证当前基础字体的各个文字组合在原生软换行中都使用相同的真实纵向步距。
    /// 参数说明:
    /// - base: 来源编辑器实际使用的基础字体。
    /// - width: 来源编辑器容器宽度，探查只读取有限大小的原生段落。
    /// - pitch: 已测得的真实 ASCII 视觉行间距。
    /// - tabWidth: 同一来源语言的实际制表列数。
    /// - appearance: 来源视图当前外观。
    /// 返回：单独文字与混排都与完整段落的实际纵坐标一致时为真。
    static func provesSeparatedWrapPitch(
        base: NSFont,
        width: CGFloat,
        pitch: CGFloat,
        tabWidth: Int,
        appearance: NSAppearance
    ) -> Bool {
        for sample in ["中 字 文章 ", "가 한 문장 ", "中 한글 A9 文\t가 B 中 "] {
            let text = PieceTree(String(repeating: sample, count: 48))
            let line = LineLayout(
                snapshot: DocumentSnapshot(id: UUID(), revision: 0, text: text),
                range: ByteRange(0, text.byteCount),
                font: base,
                width: min(width, 240),
                tokens: [],
                rtl: false,
                appearance: appearance,
                nativeASCII: true,
                tabWidth: tabWidth
            )
            guard line.nativeLines.count > 1,
                line.nativeLines.enumerated().allSatisfy({
                    abs($0.element.bounds.minY - CGFloat($0.offset) * pitch) <= 0.01
                })
            else {
                return false
            }
        }
        return true
    }
}
