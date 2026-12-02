import AppKit
import NateCore

extension LineLayout {
    /// 业务作用：以真实 TextKit 行逐一确认右到左断点、两类字形横距和纵向步距。
    /// 参数说明:
    /// - metrics: 同一原文窗口使用的真实容器和字体步距。
    /// - tabWidth: 当前原文含真实 Tab 时的完整语言制表宽度。
    /// - marked: 当前同源行已确认包含基字母与附标组合时为真。
    /// - doubleMarks: 当前同源行还包含基字母与两个附标的完整组合时为真。
    /// - mixed: 同一原文可以包含变化的行内方向，此时由原生矩形确认右缘。
    /// - indexedRows: 后台证明的每处完整原字节断点。
    /// - expected: 首个已发布窗口的纵向步距，为空时从第一条真实视觉行测量。
    /// 返回：供远端滚动和插入联动的原生行距；原始边界或实际排版不一致时为空。
    func hebrewWrapping(
        _ metrics: HebrewWrapMetrics,
        tabWidth: Int?,
        marked: Bool,
        doubleMarks: Bool = false,
        mixed: Bool = false,
        indexedRows: [ByteRange],
        expected: WrappedASCIIGeometry?
    ) -> WrappedASCIIGeometry? {
        guard unavailableReason == nil, orderedPositions, orderedHeights,
            let first = nativeLines.first, nativeLines.count == indexedRows.count
        else {
            return nil
        }
        let top = expected?.firstTop ?? first.bounds.minY
        let bottom = expected?.firstBottom ?? first.bounds.maxY
        let pitch = expected?.pitch ?? first.bounds.height
        guard pitch.isFinite, pitch > 0, bottom > top else {
            return nil
        }
        let right = CGFloat(metrics.width)
        let grid = tabWidth.flatMap {
            HanTabColumns.Metrics(
                asciiAdvance: metrics.spaceAdvance,
                hanAdvance: metrics.letterAdvance,
                tabWidth: $0
            )
        }
        guard tabWidth == nil || grid != nil else {
            return nil
        }
        for (index, row) in nativeLines.enumerated() {
            let bytes = indexedRows[index]
            guard let start = content.snapshot.text.utf16Offset(byte: bytes.lower),
                let end = content.snapshot.text.utf16Offset(byte: bytes.upper)
            else {
                return nil
            }
            let distance: CGFloat
            // 混排首字符可能在从左到右字串的左端，只有完整字形边界或实际制表起点可以证明物理右缘。
            var actualRight = mixed ? row.bounds.maxX : row.caret(at: row.lower).minX
            if let grid {
                let units = content.snapshot.text.text(in: bytes).utf16
                guard
                    let width = grid.hebrewVisualWidth(
                        of: units,
                        permitsSingleMarks: marked,
                        permitsDoubleMarks: doubleMarks,
                        permitsASCIIWords: mixed
                    )
                else {
                    return nil
                }
                distance = CGFloat(width)
                if mixed, let tab = units.firstIndex(of: 9) {
                    // TextKit 的文字矩形可能省略首个 Tab 前的空白，利用同一视觉行真实光标与制表距离确认右缘。
                    guard
                        let prefix = grid.hebrewVisualWidth(
                            of: units[..<tab],
                            permitsSingleMarks: marked,
                            permitsDoubleMarks: doubleMarks,
                            permitsASCIIWords: true
                        )
                    else {
                        return nil
                    }
                    let offset = units.distance(from: units.startIndex, to: tab)
                    actualRight = row.caret(at: row.lower + offset).minX + CGFloat(prefix)
                }
            }
            else if marked {
                // 附标随基字母占用一个字形步距，混排中的 ASCII 文字按已确认的空格步距计算。
                var letters = 0
                var narrow = 0
                for unit in content.snapshot.text.text(in: bytes).utf16 {
                    letters += (0x05D0...0x05EA).contains(unit) ? 1 : 0
                    narrow += unit == 32 || mixed && unit < 128 ? 1 : 0
                }
                distance = CGFloat(metrics.distance(letters: letters, spaces: narrow))
            }
            else {
                let characters = end - start
                let letters = bytes.count - characters
                distance = CGFloat(metrics.distance(letters: letters, spaces: characters - letters))
            }
            let originY = CGFloat(index) * pitch
            guard row.lower == start - originUTF16, row.upper == end - originUTF16,
                abs(row.bounds.minY - (top + originY)) < 0.04,
                abs(row.bounds.maxY - (bottom + originY)) < 0.04,
                abs(actualRight - right) < 0.05,
                abs(row.caret(at: row.upper).minX - (right - distance)) < 0.05
            else {
                return nil
            }
        }
        return WrappedASCIIGeometry(
            columns: metrics.columns,
            pitch: pitch,
            firstTop: top,
            firstBottom: bottom
        )
    }

    /// 业务作用：相邻文字的每一可访问端点必须复现完整段落的实际字体级联和制表位置。
    /// 参数说明:
    /// - index: 同一正文、容器和真实字形宽度的完整索引。
    /// - indexedRows: 含原始上下文在内的真实视觉行范围。
    /// - confirmedRows: 本次开放访问的原生段落局部视觉行号。
    /// - expected: 同一容器中基础字体的原生列数与真实行距。
    /// 返回：全部可见断点、行高和插入点一致时返回布局证据，任何不一致暂停当前投影。
    func adjacentHanWrapping(
        using index: ASCIIWordWrapIndex,
        indexedRows: [ByteRange],
        confirmedRows: Range<Int>,
        expected: WrappedASCIIGeometry
    ) -> WrappedASCIIGeometry? {
        guard unavailableReason == nil, orderedPositions, orderedHeights, !confirmedRows.isEmpty,
            confirmedRows.lowerBound >= 0,
            confirmedRows.upperBound <= min(nativeLines.count, indexedRows.count)
        else {
            return nil
        }
        for number in confirmedRows {
            let row = nativeLines[number]
            let source = indexedRows[number]
            let y = CGFloat(number) * expected.pitch
            // 仅外侧原文可作为上下文存在；交付前，真实字节端点必须落在同一可见视觉行及纵向位置。
            guard let start = content.snapshot.text.utf16Offset(byte: source.lower),
                let end = content.snapshot.text.utf16Offset(byte: source.upper),
                row.lower == start - originUTF16, row.upper == end - originUTF16,
                abs(row.bounds.minY - (expected.firstTop + y)) < 0.04,
                abs(row.bounds.maxY - (expected.firstBottom + y)) < 0.04,
                let carets = index.adjacentCaretPositions(in: source),
                carets.count == row.upper - row.lower + 1
            else {
                return nil
            }
            for (position, x) in carets.enumerated() {
                // 行宽相等仍可能掩盖两种全角字宽互换，必须核对实际原字到光标的逐项关系。
                guard abs(row.caret(at: row.lower + position).minX - x) < 0.04 else {
                    return nil
                }
            }
        }
        return expected
    }

    /// 业务作用：以完整表情的实际原生列数复验混排软换行，字形宽度相同时仍保留两个原文跨度。
    /// 参数说明:
    /// - advance: 两类表情均已复验的完整字形步距。
    /// - expected: 先前已确认的每行字形数及真实行距，初次测量为空。
    /// 返回：每条原生视觉行及整簇插入点均符合时提供网格，任何拆簇或行高差异均为空。
    func emoticonClusterWrapping(advance: CGFloat, expected: WrappedASCIIGeometry?) -> WrappedASCIIGeometry? {
        guard unavailableReason == nil, orderedPositions, orderedHeights, let first = nativeLines.first,
            advance.isFinite, advance > 0
        else {
            return nil
        }
        let top = expected?.firstTop ?? first.bounds.minY
        let bottom = expected?.firstBottom ?? first.bounds.maxY
        let pitch = expected?.pitch ?? ((nativeLines.dropFirst().first?.bounds.minY ?? 0) - top)
        guard pitch.isFinite, pitch > 0, bottom > top else {
            return nil
        }
        var clusters = content.rendered.string.makeIterator()
        var offset = 0
        var columns = expected?.columns
        for (index, row) in nativeLines.enumerated() {
            let y = CGFloat(index) * pitch
            guard row.lower == offset, row.upper > offset,
                abs(row.bounds.minY - top - y) < 0.04, abs(row.bounds.maxY - bottom - y) < 0.04
            else {
                return nil
            }
            var cells = 0
            while offset < row.upper {
                // 原生行的 UTF-16 边界可能落在肤色内部，只有逐个完整簇到达真实行尾才接受该视觉断点。
                guard let cluster = clusters.next() else {
                    return nil
                }
                let units = cluster.utf16.count
                guard units == 2 || units == 4, offset + units <= row.upper,
                    abs(row.caret(at: offset).minX - CGFloat(cells) * advance) < 0.04
                else {
                    return nil
                }
                cells += 1
                offset += units
            }
            let rowColumns = columns ?? cells
            guard abs(row.caret(at: offset).minX - CGFloat(cells) * advance) < 0.04,
                cells == rowColumns || (index == nativeLines.count - 1 && cells < rowColumns)
            else {
                return nil
            }
            columns = rowColumns
        }
        guard let columns, columns > 0, offset == characterCount, clusters.next() == nil else {
            return nil
        }
        return WrappedASCIIGeometry(columns: columns, pitch: pitch, firstTop: top, firstBottom: bottom)
    }

    /// 业务作用：每个原生视口都确认同一软换行步距和完整顺序，只有证明一致才可沿纵向平移。
    /// 参数说明:
    /// - advance: 当前字体已确认的单字形横向间距。
    /// - expected: 首个原生段落固定的列数、纵向步距及行底。
    /// - indexedRows: 已独立确认的实际断行，连续单词可采用已确认的列数。
    /// - tabWidth: 原生制表视觉行从自己的起点计算停靠的实际列宽。
    /// - narrowLetters: 同一原文及字体已确认的独立窄字母需要按标量定位宽度时为真。
    /// - combiningLetters: 已确认受支持的组合簇与单字母等宽，按完整字形而非 UTF-16 单元计列时为真。
    /// - halfwidthKanaMarks: 半角假名可能包含已确认的单附标组合，每条视觉行复验完整字形端点。
    /// - fullwidthKanaMarks: 全角分解假名的完整原生字形度量，其它原文为空。
    /// - mixedHan: 同一容器中原生验证的两类字形步距与视觉行高度。
    /// - kanaGlyphs: 物理段首选定的假名与混排实际步距，用于逐个视觉行核对字形插入点。
    /// - kanaContext: 片段开始前的真实连续假名级联。
    /// - emoticonUnits: 需要复验固定步距表情时提供完整字形的 UTF-16 单元数。
    /// 返回：真实等宽软换行证据；存在未解释换行或坐标差异时为空。
    func uniformWrapping(
        advance: CGFloat,
        expected: WrappedASCIIGeometry? = nil,
        indexedRows: [ByteRange]? = nil,
        tabWidth: Int? = nil,
        narrowLetters: Bool = false,
        combiningLetters: Bool = false,
        halfwidthKanaMarks: Bool = false,
        fullwidthKanaMarks: FullwidthKanaMetrics? = nil,
        mixedHan: MixedHanWrapMetrics? = nil,
        kanaGlyphs: EastAsianGlyphMetrics? = nil,
        kanaContext: EastAsianGlyphMetrics.KanaContext = .ordinary,
        emoticonUnits: Int? = nil
    ) -> WrappedASCIIGeometry? {
        guard unavailableReason == nil, orderedPositions, orderedHeights, let first = nativeLines.first,
            (mixedHan == nil && kanaGlyphs == nil && fullwidthKanaMarks == nil) || indexedRows != nil
        else {
            return nil
        }
        let columns = expected?.columns ?? first.upper
        let pitch = expected?.pitch ?? ((nativeLines.dropFirst().first?.bounds.minY ?? 0) - first.bounds.minY)
        let top = expected?.firstTop ?? first.bounds.minY
        let bottom = expected?.firstBottom ?? first.bounds.maxY
        guard columns > 0, pitch.isFinite, pitch > 0, bottom > top, characterCount > 0,
            nativeLines.count == (indexedRows?.count ?? (characterCount - 1) / columns + 1)
        else {
            return nil
        }
        let mixedGrid: HanTabColumns.Metrics?
        if let mixedHan, tabWidth != nil || narrowLetters || combiningLetters || mixedHan.hangulAdvance != nil
        {
            // 保留窄字形、可用附标和已确认的全角字距，真实 Tab 从本视觉行原点计量。
            guard
                let grid = HanTabColumns.Metrics(
                    asciiAdvance: mixedHan.asciiAdvance,
                    hanAdvance: mixedHan.hanAdvance,
                    tabWidth: tabWidth ?? 4,
                    hangulAdvance: mixedHan.hangulAdvance
                )
            else {
                return nil
            }
            mixedGrid = grid
        }
        else {
            mixedGrid = nil
        }
        var variableTop: CGFloat = 0
        var glyphContext = kanaContext
        let kanaUnits = halfwidthKanaMarks ? Array(content.rendered.string.utf16) : []
        for (index, row) in nativeLines.enumerated() {
            let indexed = indexedRows?[index]
            let lower: Int
            let count: Int
            if let indexed {
                guard let start = content.snapshot.text.utf16Offset(byte: indexed.lower),
                    let end = content.snapshot.text.utf16Offset(byte: indexed.upper)
                else {
                    return nil
                }
                lower = start - originUTF16
                count = end - start
            }
            else {
                lower = index * columns
                count = min(columns, characterCount - lower)
            }
            let cells: Int
            if let indexed, combiningLetters {
                let stride = tabWidth ?? 4
                cells = content.snapshot.text.text(in: indexed).reduce(0) { current, character in
                    character == "\t" ? current + stride - current % stride : current + 1
                }
            }
            else if let indexed, let tabWidth, mixedHan == nil {
                guard (1...32).contains(tabWidth) else {
                    return nil
                }
                if narrowLetters {
                    // 已证窄字形各占一个 UTF-16 单元，Tab 从每个实际视觉行首重新计列。
                    cells = content.snapshot.text.text(in: indexed).utf16.reduce(0) { current, unit in
                        unit == 9 ? current + tabWidth - current % tabWidth : current + 1
                    }
                }
                else {
                    guard
                        let measured = ASCIITabColumns.visualColumnCount(
                            in: content.snapshot.text.bytes(in: indexed),
                            tabWidth: tabWidth
                        )
                    else {
                        return nil
                    }
                    cells = measured
                }
            }
            else {
                cells = count
            }
            let originY: CGFloat
            let rowBottom: CGFloat
            let rowWidth: CGFloat
            if let mixedHan, let indexed {
                let hasHan: Bool
                originY = variableTop
                if let mixedGrid {
                    let units = content.snapshot.text.text(in: indexed).utf16
                    guard tabWidth != nil || !units.contains(9),
                        let distance = mixedGrid.visualWidth(
                            of: units,
                            usesHangulFont: mixedHan.usesHangulFont,
                            containsCombining: combiningLetters
                        )
                    else {
                        return nil
                    }
                    hasHan =
                        narrowLetters || combiningLetters
                        ? units.contains(where: PlainHanLine.usesHanFont) : indexed.count != count
                    rowWidth = CGFloat(distance)
                }
                else {
                    let han = (indexed.count - count) / 2
                    hasHan = han != 0
                    rowWidth = CGFloat(count - han) * advance + CGFloat(han) * CGFloat(mixedHan.hanAdvance)
                }
                variableTop += CGFloat(hasHan ? mixedHan.hanHeight : mixedHan.asciiHeight)
                rowBottom = variableTop
            }
            else {
                originY = CGFloat(index) * pitch
                rowBottom = bottom + originY
                if let fullwidthKanaMarks, let indexed {
                    let units = content.snapshot.text.text(in: indexed).utf16
                    // 软换行只能公布原生行与完整原文一致的组合端点及宽度。
                    guard
                        let measured = row.fullwidthKanaWidth(
                            in: units,
                            metrics: fullwidthKanaMarks,
                            advancingContext: &glyphContext
                        )
                    else {
                        return nil
                    }
                    rowWidth = measured
                }
                else if let kanaGlyphs, let indexed {
                    let units = content.snapshot.text.text(in: indexed).utf16
                    guard
                        let positions = kanaGlyphs.caretPositions(in: units, advancingContext: &glyphContext),
                        positions.count == count + 1, let last = positions.last
                    else {
                        return nil
                    }
                    for (offset, position) in positions.enumerated() {
                        // 行末同宽不足以证明单字符顺序，必须按同一原文逐个复验原生插入位置。
                        guard abs(row.caret(at: lower + offset).minX - position) < 0.04 else {
                            return nil
                        }
                    }
                    rowWidth = last
                }
                else {
                    rowWidth = CGFloat(cells) * advance
                }
            }
            guard row.lower == lower, row.upper == lower + count,
                abs(row.bounds.minY - (top + originY)) < 0.04,
                abs(row.bounds.maxY - rowBottom) < 0.04,
                abs(row.caret(at: lower).minX) < 0.02,
                abs(row.caret(at: row.upper).minX - rowWidth) < 0.04
            else {
                return nil
            }
            // 窄容器可容纳一个溢出组合，只有其前后插入点真实匹配才允许交付。
            if halfwidthKanaMarks,
                !row.provesHalfwidthKanaCarets(in: kanaUnits[row.lower..<row.upper], advance: advance)
            {
                return nil
            }
            if let emoticonUnits {
                // 仅行宽一致仍可能隐藏字体拆开的肤色组合，当前窗口须复验同一行内完整字形的每个合法端点。
                guard lower.isMultiple(of: emoticonUnits), count.isMultiple(of: emoticonUnits),
                    stride(from: 0, to: count, by: emoticonUnits).allSatisfy({ offset in
                        abs(row.caret(at: lower + offset).minX - CGFloat(offset) * advance) < 0.04
                    })
                else {
                    return nil
                }
            }
        }
        return WrappedASCIIGeometry(columns: columns, pitch: pitch, firstTop: top, firstBottom: bottom)
    }
}
