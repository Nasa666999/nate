import Foundation

extension ASCIIWordWrapIndex {
    struct Cursor {
        let text: PieceTree
        let range: ByteRange
        let script: Script
        private let koreanWidths: [UInt64]?
        private var punctuation: MonospaceLineBreaks.Cursor?
        private var pageStart = 0
        private var page: [UInt8] = []
        private(set) var kanaContext: EastAsianGlyphMetrics.KanaContext
        private static let cannotStartFullwidthKana = Set("ぁぃぅぇぉっゃゅょゎゕゖァィゥェォッャュョヮヵヶー".utf16)

        /// 业务作用：视觉行只从固定的原文树读取已确认范围，查找相邻字节不会整体复制逻辑行。
        /// 参数说明:
        /// - text: 当前固定正文。
        /// - range: 原逻辑行的合法原字节范围。
        /// - script: 原文范围已确认的字形类别。
        /// - punctuation: 可用的完整原生标点分页。
        /// - kanaContext: 当前位置前从已确认的断行锚点继承的假名级联。
        /// 返回：独立的有界读缓存。
        init(
            text: PieceTree,
            range: ByteRange,
            script: Script,
            punctuation: MonospaceLineBreaks?,
            kanaContext: EastAsianGlyphMetrics.KanaContext = .ordinary
        ) {
            self.text = text
            self.range = range
            self.script = script
            self.kanaContext = kanaContext
            if case .mixedHanTabs(_, _, _, _, _, let widths) = script {
                koreanWidths = widths
            }
            else {
                koreanWidths = nil
            }
            self.punctuation = punctuation.map { MonospaceLineBreaks.Cursor(source: $0, text: text) }
        }

        /// 业务作用：按实际等宽软换行规则分隔独立单词和尾随空格，过长单词按原字节边界分段。
        /// 参数说明:
        /// - start: 前一实际视觉行已确认的结束端点。
        /// - columns: 当前字体和容器的固定列数。
        /// 返回：下一处原始视觉行端点，缺少字符资格或单行预算时终止。
        mutating func nextRow(after start: Int, columns: Int) throws -> (end: Int, cells: Int) {
            guard start < range.upper else {
                throw Refusal.row
            }
            if script == .han {
                return try nextHanRow(after: start, columns: columns)
            }
            switch script {
            case .halfwidthKana:
                return nextHalfwidthKanaRow(after: start, capacity: min(range.upper, start + columns * 3))
            case .fullwidthKana, .mixedKana:
                return nextKanaRow(after: start, capacity: min(range.upper, start + columns * 3))
            default:
                break
            }
            if case .variableFullwidthKana(let metrics) = script {
                return nextVariableKanaRow(
                    after: start,
                    columns: metrics.columns,
                    glyphs: metrics.glyphs.glyphs,
                    fittingWidth: metrics.fittingWidth,
                    markedKana: metrics.includesMarks ? metrics.glyphs : nil
                )
            }
            if case .variableMixedKana(let metrics) = script {
                return nextVariableKanaRow(
                    after: start,
                    columns: metrics.columns,
                    glyphs: metrics.glyphs,
                    fittingWidth: metrics.fittingWidth,
                    markedKana: metrics.markedKana
                )
            }
            if case .mixedHan(let metrics) = script {
                try requireMixedHanRowStart(at: start)
                return try nextMixedHanRow(after: start, metrics: metrics)
            }
            if case .mixedHanTabs(let metrics, let grid, let contentEnd, _, let containsCombining, _) = script
            {
                try requireMixedHanRowStart(at: start)
                return try nextMixedHanTabbedRow(
                    after: start,
                    metrics: metrics,
                    grid: grid,
                    contentEnd: contentEnd,
                    containsCombining: containsCombining
                )
            }
            if case .tabbed(let width, let contentEnd, let narrowLetters) = script {
                return try nextTabbedRow(
                    after: start,
                    columns: columns,
                    tabWidth: width,
                    contentEnd: contentEnd,
                    narrowLetters: narrowLetters
                )
            }
            if case .combining(let width, let contentEnd) = script {
                return try nextTabbedRow(
                    after: start,
                    columns: columns,
                    tabWidth: width ?? 4,
                    contentEnd: contentEnd,
                    narrowLetters: true,
                    combinesMarks: true
                )
            }
            if case .hebrew(let metrics, let marks) = script {
                return try nextHebrewRow(after: start, metrics: metrics, markLimit: marks)
            }
            if case .mixedHebrew(let metrics, let marks) = script {
                return try nextHebrewRow(
                    after: start,
                    metrics: metrics,
                    markLimit: marks,
                    includesASCII: true
                )
            }
            if case .hebrewTabs(let metrics, let grid, let contentEnd, let marks, let includesASCII) = script
            {
                return try nextHebrewTabbedRow(
                    after: start,
                    metrics: metrics,
                    grid: grid,
                    contentEnd: contentEnd,
                    markLimit: marks,
                    includesASCII: includesASCII
                )
            }
            if punctuation != nil {
                return try nextPunctuationRow(after: start, columns: columns)
            }
            var position = start
            var cells = 0
            var lastSpace: (end: Int, cells: Int)?
            while position < range.upper, cells < columns {
                let scalar = byte(at: position)
                cells += 1
                if scalar == 32 {
                    position += 1
                    lastSpace = (position, cells)
                }
                else if PieceNode.isASCIIAlphanumeric(scalar) {
                    position += 1
                }
                else if script == .narrow, (194...223).contains(scalar) {
                    // 两字节独立窄字母已由同一原文的标量证据确认，不能在 UTF-8 内切开视觉行。
                    position += 2
                }
                else if script == .narrow, scalar == 0xE1 {
                    // 同源窄字母索引只允许三字节预组拉丁字母，不在字形内部产生断点。
                    position += 3
                }
                else {
                    throw Refusal.character
                }
            }
            guard position < range.upper else {
                return (position, cells)
            }
            guard byte(at: position) == 32 else {
                return lastSpace ?? (position, cells)
            }
            // 原生段落将断点后的连续空格视为前一视觉行的尾部，不能把这些原字节移到下一行。
            repeat {
                guard position - start < ASCIIWordWrapIndex.maximumRowBytes else {
                    throw Refusal.row
                }
                position += 1
                cells += 1
            } while position < range.upper && byte(at: position) == 32
            return (position, cells)
        }

        /// 业务作用：在同一右到左段落上用两种实测步距产生视觉行，普通尾随空格保持在实际前一行。
        /// 参数说明:
        /// - start: 前一已确认视觉行的末端或逻辑行首。
        /// - metrics: 当前真实容器宽度和两类字形步距。
        /// - markLimit: 同一来源已确认每个字形簇可含的最多附标。
        /// - includesASCII: 当前混排来源确认 ASCII 字母数字使用与空格相同的步距。
        /// 返回：包含实际尾随空格的原字节断点及字符数；不支持的字节或超长行整体拒绝。
        private mutating func nextHebrewRow(
            after start: Int,
            metrics: HebrewWrapMetrics,
            markLimit: Int,
            includesASCII: Bool = false
        ) throws -> (
            end: Int, cells: Int
        ) {
            var position = start
            var letters = 0
            var spaces = 0
            var lastSpace: (end: Int, cells: Int)?
            while position < range.upper {
                let first = byte(at: position)
                let isSpace = first == 32
                let narrow = isSpace || includesASCII && PieceNode.isASCIIAlphanumeric(first)
                let nextLetters = letters + (narrow ? 0 : 1)
                let nextSpaces = spaces + (narrow ? 1 : 0)
                if position > start
                    && metrics.distance(letters: nextLetters, spaces: nextSpaces) > metrics.width
                {
                    break
                }
                if isSpace {
                    position += 1
                    lastSpace = (position, nextLetters + nextSpaces)
                }
                else if narrow {
                    position += 1
                }
                else {
                    position += try hebrewClusterByteCount(
                        at: position,
                        first: first,
                        markLimit: markLimit
                    )
                }
                letters = nextLetters
                spaces = nextSpaces
            }
            if position < range.upper, byte(at: position) == 32 {
                repeat {
                    // 继续保留原生尾随空格，同时限制单个视觉行所需的窗口复制。
                    guard position - start < ASCIIWordWrapIndex.maximumRowBytes else {
                        throw Refusal.row
                    }
                    position += 1
                    spaces += 1
                } while position < range.upper && byte(at: position) == 32
            }
            else if position < range.upper, let lastSpace {
                return lastSpace
            }
            return (position, letters + spaces)
        }

        /// 业务作用：软换行只能在完整基字母和附标的原字节外分段，实际 Tab 位于独立字符范围。
        /// 参数说明:
        /// - position: 当前希伯来基字母的完整原字节起点。
        /// - first: 已从同一原文位置取得的首字节。
        /// - markLimit: 整行索引确认每个字形簇可含的最多附标。
        /// 返回：基字母与可选附标的完整长度。源字节不属于该范围时抛错。
        private mutating func hebrewClusterByteCount(at position: Int, first: UInt8, markLimit: Int) throws
            -> Int
        {
            guard position + 1 < range.upper,
                PlainHebrewLine.contains(first, following: byte(at: position + 1))
            else {
                throw Refusal.character
            }
            var size = 2
            for _ in 0..<markLimit {
                let next = position + size
                guard next + 1 < range.upper,
                    PlainHebrewLine.mark(byte(at: next), following: byte(at: next + 1)) != nil
                else {
                    break
                }
                size += 2
            }
            return size
        }

        /// 业务作用：真实 Tab 以当前视觉行右端为原点，超宽 Tab 可作为独立视觉行且保持原字节。
        /// 参数说明:
        /// - start: 已确认的当前视觉行首。
        /// - metrics: 当前实际容器的宽度及实测字形步距。
        /// - grid: 同一语言的像素制表栅格。
        /// - contentEnd: 整段最后一个非空白之后的原始端点。
        /// - markLimit: 同一来源已确认每个字形簇可含的最多附标。
        /// - includesASCII: 原文已确认混排的 ASCII 字母及数字使用与空格相同的步距时为真。
        /// 返回：真实视觉断点及字符数；出现未知字形或窗口容量不足时拒绝继续。
        private mutating func nextHebrewTabbedRow(
            after start: Int,
            metrics: HebrewWrapMetrics,
            grid: HanTabColumns.Metrics,
            contentEnd: Int,
            markLimit: Int,
            includesASCII: Bool
        ) throws -> (end: Int, cells: Int) {
            var point = HanTabColumns.Cursor()
            var lastBreak: (end: Int, cells: Int)?
            while start + point.byte < range.upper {
                let position = start + point.byte
                if start == range.lower, position >= contentEnd {
                    // 唯一视觉行的段落尾部保留实际制表与空格，但完整窗口必须在预算内。
                    guard range.upper - start <= ASCIIWordWrapIndex.maximumRowBytes else {
                        throw Refusal.row
                    }
                    return (range.upper, point.character + range.upper - position)
                }
                let scalar = byte(at: position)
                let byteCount =
                    scalar == 9 || scalar == 32 || includesASCII && PieceNode.isASCIIAlphanumeric(scalar)
                    ? 1
                    : try hebrewClusterByteCount(
                        at: position,
                        first: scalar,
                        markLimit: markLimit
                    )
                var next = point
                next.advance(scalar, using: grid, hebrew: true)
                if byteCount > 2 {
                    // 像素制表依赖完整字形步距，附标与基字母一同跨过且只扩展原字节和 UTF-16 端点。
                    for _ in 0..<((byteCount - 2) / 2) {
                        next.addCombiningMark()
                    }
                }
                if next.distance(using: grid) > metrics.width {
                    if scalar == 9 {
                        if position == start {
                            // 保留整枚超宽 Tab，不能在原字节内部制造视觉断点。
                            return try appendSpaces(
                                after: position + 1,
                                cells: next.character,
                                lineStart: start,
                                tabs: nil
                            )
                        }
                        return (position, point.character)
                    }
                    if position > start {
                        if scalar == 32 {
                            return try appendSpaces(
                                after: position,
                                cells: point.character,
                                lineStart: start,
                                tabs: nil
                            )
                        }
                        return lastBreak ?? (position, point.character)
                    }
                }
                point = next
                if scalar == 9 || scalar == 32 {
                    lastBreak = (start + point.byte, point.character)
                }
            }
            return (start + point.byte, point.character)
        }

        /// 业务作用：按真实原生标点机会选择视觉行断点，保留实际可悬挂的空格及必要的强制分行。
        /// 参数说明:
        /// - start: 当前视觉行首的实际原字节偏移。
        /// - columns: 已由真实容器及等宽字体确认的普通列数。
        /// 返回：同一正文上的完整视觉行结束位置和宽度。
        private mutating func nextPunctuationRow(after start: Int, columns: Int) throws -> (
            end: Int, cells: Int
        ) {
            var limit = min(start + columns, range.upper)
            var width = limit - start
            if script == .narrow {
                // 混排字符各占一列，但可能有多个原字节，强制断行也必须走完整字符端点。
                guard let first = text.utf16Offset(byte: start),
                    let last = text.utf16Offset(byte: range.upper)
                else {
                    throw Refusal.row
                }
                width = min(columns, last - first)
                guard let bound = text.byteOffset(utf16: first + width) else {
                    throw Refusal.row
                }
                limit = bound
            }
            let trailing = try appendSpaces(after: limit, cells: width, lineStart: start, tabs: nil)
            if trailing.end == range.upper {
                return trailing
            }
            if try punctuation?.boundary(atOrBefore: trailing.end) == trailing.end {
                return trailing
            }
            let word = try punctuation?.boundary(atOrBefore: limit) ?? limit
            let end = word > start ? word : limit
            if script == .narrow {
                guard let first = text.utf16Offset(byte: start), let last = text.utf16Offset(byte: end) else {
                    throw Refusal.row
                }
                return (end, last - first)
            }
            return (end, end - start)
        }

        /// 业务作用：真实 Tab 以视觉行首为列原点，越过容器时只在实际字节边界断行。
        /// 参数说明:
        /// - start: 新视觉行的实际原字节起点。
        /// - columns: 当前容器在该字体下的普通列数。
        /// - tabWidth: 当前语言原制表宽度。
        /// - contentEnd: 完整段落最后一个非空白之后的端点。
        /// - narrowLetters: 原位置已经证明可包含独立窄字母时为真。
        /// - combinesMarks: 同一正文已验证基字母与附标共享一列时为真。
        /// 返回：视觉行原字节终点及从该行行首得出的实际像素列数。
        private mutating func nextTabbedRow(
            after start: Int,
            columns: Int,
            tabWidth: Int,
            contentEnd: Int,
            narrowLetters: Bool,
            combinesMarks: Bool = false
        ) throws -> (end: Int, cells: Int) {
            var position = start
            var cells = 0
            var lastBreak: (end: Int, cells: Int)?
            while position < range.upper {
                if start == range.lower, position >= contentEnd {
                    return try appendSpaces(after: position, cells: cells, lineStart: start, tabs: tabWidth)
                }
                let current = byte(at: position)
                if current == 9 {
                    let stop = cells + ASCIITabColumns.advance(for: current, from: cells, tabWidth: tabWidth)
                    if stop > columns {
                        if position == start {
                            // 制表比整行还宽时仍保留完整字节，下一视觉行重新从本行的原点排版。
                            let trailing = try appendSpaces(
                                after: position + 1,
                                cells: stop,
                                lineStart: start,
                                tabs: nil
                            )
                            return try acceptsSpaces(at: trailing.end) ? trailing : (position + 1, stop)
                        }
                        return (position, cells)
                    }
                    position += 1
                    cells = stop
                    if try acceptsBreak(at: position) {
                        lastBreak = (position, cells)
                    }
                }
                else if current == 32 {
                    if cells >= columns {
                        let trailing = try appendSpaces(
                            after: position,
                            cells: cells,
                            lineStart: start,
                            tabs: nil
                        )
                        return try acceptsSpaces(at: trailing.end) ? trailing : lastBreak ?? (position, cells)
                    }
                    position += 1
                    cells += 1
                    if try acceptsBreak(at: position) {
                        lastBreak = (position, cells)
                    }
                }
                else {
                    let byteCount =
                        narrowLetters && current == 0xE1
                        ? 3
                        : narrowLetters && (194...223).contains(current) ? 2 : 1
                    guard punctuation != nil || byteCount > 1 || PieceNode.isASCIIAlphanumeric(current) else {
                        throw Refusal.character
                    }
                    if cells >= columns {
                        return lastBreak ?? (position, cells)
                    }
                    // 同源索引已确认每个附标的完整两字节和归属，断点必须越过全部附标。
                    position += byteCount
                    while combinesMarks, position < range.upper,
                        PlainCombiningLine.isMarkLead(byte(at: position))
                    {
                        position += 2
                    }
                    cells += 1
                    if punctuation != nil, try acceptsBreak(at: position) {
                        lastBreak = (position, cells)
                    }
                }
            }
            return (position, cells)
        }

        /// 业务作用：标点存在时由原生断行确认当前候选，简单字母数字和空白可直接使用已知规则。
        /// 参数说明:
        /// - offset: 完整原制表或普通字节之后的实际位置。
        /// 返回：能在当前原始边界结束视觉行为真。
        private mutating func acceptsBreak(at offset: Int) throws -> Bool {
            (try punctuation?.boundary(atOrBefore: offset) ?? offset) == offset
        }

        /// 业务作用：溢出空格只留在原生允许的行尾；后续真实 Tab 自己重新计算停靠。
        /// 参数说明:
        /// - end: 紧邻空格后的原始端点。
        /// 返回：空白确实应归于当前视觉行时为真。
        private mutating func acceptsSpaces(at end: Int) throws -> Bool {
            if end == range.upper || byte(at: end) == 9 {
                return true
            }
            return try acceptsBreak(at: end)
        }

        /// 业务作用：尾随空格及整段末尾符合条件的制表留在实际视觉行中，原字节容量保持有界。
        /// 参数说明:
        /// - position: 当前尚未消费的实际原字节。
        /// - cells: 视觉行当前已占用的普通列数。
        /// - lineStart: 该视觉行用来确认字节容量的真实起点。
        /// - tabs: 允许追加制表时的完整原宽度；仅允许普通空格时为空。
        /// 返回：可追加的原字节及真实列数，容量不足时拒绝发布。
        private mutating func appendSpaces(
            after position: Int,
            cells: Int,
            lineStart: Int,
            tabs: Int?
        ) throws -> (end: Int, cells: Int) {
            var end = position
            var width = cells
            while end < range.upper {
                let value = byte(at: end)
                if value != 32, value != 9 || tabs == nil {
                    break
                }
                guard end - lineStart < ASCIIWordWrapIndex.maximumRowBytes else {
                    throw Refusal.row
                }
                width += ASCIITabColumns.advance(for: value, from: width, tabWidth: tabs ?? 1)
                end += 1
            }
            return (end, width)
        }

        private static let opens = Set("〈《「『【〔（［｛([{".utf16)
        private static let cannotStart = Set("、。〉》」』】〕！），：；？］｝　".utf16)
        private static let asciiNumericSeparators = Set(".,:;".utf8)
        private static let asciiContextPrefixes = Set("$%+\\".utf8)

        /// 业务作用：保留依赖上一视觉行语境的连字符和数字间斜杠。
        /// 参数说明:
        /// - start: 下一视觉行拟使用的原字节起点。
        /// 返回：可以独立定位时继续；行首标点的归属依赖完整段落时终止索引。
        private mutating func requireMixedHanRowStart(at start: Int) throws {
            let first = byte(at: start)
            // 连字符之后是否允许断行取决于同一原生段落；从它开始的局部窗口可能改变下一处断点。
            if first == 45 {
                throw Refusal.character
            }
            // TextKit 可能让承前的斜杠占一整行；从斜杠重新分词会遗漏原段落的数字语境。
            if first == 47, start > range.lower, start + 1 < range.upper,
                (48...57).contains(byte(at: start - 1)), (48...57).contains(byte(at: start + 1))
            {
                throw Refusal.character
            }
        }

        /// 业务作用：窄词和全角正文共享真实容器，按已有原生分词证据处理标点并保护完整长行坐标。
        /// 参数说明:
        /// - start: 当前视觉行起点的完整原字节边界。
        /// - metrics: 当前已确认的两类字体步距及实际宽度。
        /// 返回：原始断点与可覆盖已测宽度的横向列数。
        private mutating func nextMixedHanRow(after start: Int, metrics: MixedHanWrapMetrics) throws -> (
            end: Int, cells: Int
        ) {
            var hard = start
            var ascii = 0
            var han = 0
            while hard < range.upper {
                let glyph = try mixedHanGlyph(at: hard)
                let narrow = glyph.wide ? ascii : ascii + 1
                let wide = glyph.wide ? han + 1 : han
                if hard > start, metrics.distance(ascii: narrow, han: wide) > metrics.width {
                    break
                }
                ascii = narrow
                han = wide
                hard += glyph.wide ? 3 : 1
            }
            var end = hard
            // 原生视觉行可以保留容器之外的水平空白，仍需保持完整字形及单行容量。
            while end < range.upper {
                let glyph = try mixedHanGlyph(at: end)
                guard glyph.blank else {
                    break
                }
                let size = glyph.wide ? 3 : 1
                guard end - start <= ASCIIWordWrapIndex.maximumRowBytes - size else {
                    throw Refusal.row
                }
                end += size
            }
            if end < range.upper, punctuation != nil {
                end = try mixedHanPunctuationEnd(after: start, hard: hard, trailing: end)
            }
            else if end < range.upper, try allowsMixedHanBreak(at: end) == false {
                while end > start {
                    end -= byte(at: end - 1) < 128 ? 1 : 3
                    if end > start, try allowsMixedHanBreak(at: end) {
                        break
                    }
                }
                if end == start {
                    end = hard
                }
            }
            let span = ByteRange(start, end)
            guard let native = text.nsRange(span) else {
                throw Refusal.row
            }
            let fullCount = (span.count - native.length) / 2
            let pixels = metrics.distance(ascii: native.length - fullCount, han: fullCount)
            return (end, Int((pixels / metrics.asciiAdvance).rounded(.up)))
        }

        /// 业务作用：窄字和全角字形保留各自的实测距离，视觉行同时保留完整附标和实际 Tab。
        /// 参数说明:
        /// - start: 当前视觉行实际原字节起点。
        /// - metrics: 当前容器宽度及两种字体实测步距。
        /// - grid: 该语言采用的原生制表网格。
        /// - contentEnd: 完整逻辑行最后一个非空白的原字节端点。
        /// - containsCombining: 当前原文具有完整窄组合字形时为真。
        /// 返回：视觉行的完整原字节终点及能覆盖实际宽度的列数。
        private mutating func nextMixedHanTabbedRow(
            after start: Int,
            metrics: MixedHanWrapMetrics,
            grid: HanTabColumns.Metrics,
            contentEnd: Int,
            containsCombining: Bool
        ) throws -> (end: Int, cells: Int) {
            var cursor = HanTabColumns.Cursor()
            var lastBreak: HanTabColumns.Cursor?
            while start + cursor.byte < range.upper {
                let position = start + cursor.byte
                if start == range.lower, position >= contentEnd {
                    try appendMixedHanWhitespace(to: &cursor, lineStart: start, grid: grid, allowsTabs: true)
                    break
                }
                let leading = byte(at: position)
                let glyph = leading == 9 ? (wide: false, blank: true) : try mixedHanGlyph(at: position)
                var following = cursor
                advanceMixedHanGlyph(
                    after: start,
                    in: &following,
                    grid: grid,
                    containsCombining: containsCombining
                )
                if following.distance(using: grid) > metrics.width {
                    if leading == 9 {
                        if position == start {
                            // 容器窄于一次制表停靠时，首个 Tab 仍占真实距离，后续视觉行重新起算。
                            cursor = try mixedHanTabWhitespace(
                                after: start,
                                fitted: following,
                                grid: grid,
                                containsCombining: containsCombining
                            )
                        }
                        break
                    }
                    if position > start {
                        if glyph.blank || punctuation != nil {
                            cursor = try mixedHanTabWhitespace(
                                after: start,
                                fitted: cursor,
                                grid: grid,
                                containsCombining: containsCombining
                            )
                        }
                        else if let lastBreak {
                            cursor = lastBreak
                        }
                        break
                    }
                }
                cursor = following
                let offset = start + cursor.byte
                if punctuation == nil, offset < range.upper, byte(at: offset) != 9 {
                    let next = try mixedHanGlyph(at: offset)
                    if !next.blank, glyph.blank || glyph.wide || next.wide {
                        lastBreak = cursor
                    }
                }
            }
            let columns = (cursor.distance(using: grid) / metrics.asciiAdvance).rounded(.up)
            return (start + cursor.byte, Int(columns))
        }

        /// 业务作用：可悬挂的空白仍服从原生标点断点，重新测量时按该视觉行实际的制表起点恢复宽度。
        /// 参数说明:
        /// - start: 当前真实视觉行首。
        /// - fitted: 容器已接纳的字形；首个 Tab 大于容器时也包含其实际宽度。
        /// - grid: 该视觉行采用的实际制表停靠距离。
        /// - containsCombining: 原文具有已验证的完整窄组合字形时为真。
        /// 返回：原生断点及同一段落上的完整像素前缀，缺少可靠断点时终止整行投影。
        private mutating func mixedHanTabWhitespace(
            after start: Int,
            fitted: HanTabColumns.Cursor,
            grid: HanTabColumns.Metrics,
            containsCombining: Bool
        ) throws -> HanTabColumns.Cursor {
            var trailing = fitted
            try appendMixedHanWhitespace(to: &trailing, lineStart: start, grid: grid)
            let end = start + trailing.byte
            guard punctuation != nil, end < range.upper, byte(at: end) != 9 else {
                return trailing
            }
            let hard = start + fitted.byte
            let boundary = try mixedHanPunctuationEnd(after: start, hard: hard, trailing: end)
            if boundary == end {
                return trailing
            }
            // 回退到词间断点时，不能沿用其后的真实制表距离；从本行原点重放到最后已确认端点。
            var result = boundary < hard ? HanTabColumns.Cursor() : fitted
            while start + result.byte < boundary {
                advanceMixedHanGlyph(
                    after: start,
                    in: &result,
                    grid: grid,
                    containsCombining: containsCombining
                )
            }
            // 原生分词回退必须落在同一个确认的字形端点，任何不完整端点均不得加入视觉行索引。
            guard start + result.byte == boundary else {
                throw Refusal.character
            }
            return result
        }

        /// 业务作用：计算候选字形占位时一次消费全部附标，使宽度断点和真实制表不切开原字形。
        /// 参数说明:
        /// - start: 当前视觉行原字节起点。
        /// - cursor: 本行迄今确认的像素、字符和原字节前缀。
        /// - grid: 本行确认的字形步距及该语言实际制表宽度。
        /// - containsCombining: 当前原文已确认附标归属时为真。
        /// 返回：推进一个完整字形，附标只增加字符和原字节端点。
        private mutating func advanceMixedHanGlyph(
            after start: Int,
            in cursor: inout HanTabColumns.Cursor,
            grid: HanTabColumns.Metrics,
            containsCombining: Bool
        ) {
            let offset = start + cursor.byte
            let leading = byte(at: offset)
            if let koreanWidths, (224...239).contains(leading) {
                let slot = (offset - range.lower) / 3
                cursor.addHan(measuredAsHangul: (koreanWidths[slot / 64] & (1 << (slot % 64))) != 0)
            }
            else if grid.hangulAdvance != nil, (234...237).contains(leading),
                PlainHanLine.isHangulSyllable(hanScalar(at: offset))
            {
                cursor.addHan(measuredAsHangul: true)
            }
            else {
                cursor.advance(leading, using: grid)
            }
            if containsCombining {
                while start + cursor.byte < range.upper,
                    PlainCombiningLine.isMarkLead(byte(at: start + cursor.byte))
                {
                    cursor.addCombiningMark()
                }
            }
        }

        /// 业务作用：限定可见行按完整段落实际分配的字体宽度生成各插入点，保留真实制表相位。
        /// 参数说明:
        /// - row: 左右端点都已确认的当前视觉行。
        /// - grid: 与完整断点索引一致的原生制表及字形步距。
        /// 返回：从零开始的原文端点坐标，直到当前视觉行末。
        mutating func adjacentCaretPositions(in row: ByteRange, grid: HanTabColumns.Metrics) -> [Double] {
            var cursor = HanTabColumns.Cursor()
            var positions = [0.0]
            while row.lower + cursor.byte < row.upper {
                advanceMixedHanGlyph(after: row.lower, in: &cursor, grid: grid, containsCombining: false)
                positions.append(cursor.distance(using: grid))
            }
            return positions
        }

        /// 业务作用：将可留在视觉行末的空白计入实际横向距离并保留原字节容量门禁。
        /// 参数说明:
        /// - cursor: 当前视觉行的已确认像素前缀。
        /// - lineStart: 本行实际原字节起点。
        /// - grid: 同一容器采用的语言制表网格。
        /// - allowsTabs: 原生首行可保留段落尾随制表时为真。
        /// 返回：将允许的空白加入同一视觉行，超出容量时终止整个索引。
        private mutating func appendMixedHanWhitespace(
            to cursor: inout HanTabColumns.Cursor,
            lineStart: Int,
            grid: HanTabColumns.Metrics,
            allowsTabs: Bool = false
        ) throws {
            while lineStart + cursor.byte < range.upper {
                let position = lineStart + cursor.byte
                let leading = byte(at: position)
                let wideSpace = leading == 227 && hanScalar(at: position) == 0x3000
                guard leading == 32 || leading == 9 && allowsTabs || wideSpace else {
                    break
                }
                guard cursor.byte <= ASCIIWordWrapIndex.maximumRowBytes - (wideSpace ? 3 : 1) else {
                    throw Refusal.row
                }
                cursor.advance(leading, using: grid)
            }
        }

        /// 业务作用：只接纳已确认的两类字形度量；ASCII 或全角标点还需要同一原文的分词证据。
        /// 参数说明:
        /// - offset: 当前完整 UTF-8 标量的准确起点。
        /// 返回：字形宽度类别与空白身份；其它字符终止混排准备。
        private mutating func mixedHanGlyph(at offset: Int) throws -> (wide: Bool, blank: Bool) {
            let first = byte(at: offset)
            if first == 32 || PieceNode.isASCIIAlphanumeric(first) {
                return (false, first == 32)
            }
            if (33...126).contains(first) {
                guard punctuation != nil else {
                    throw Refusal.punctuation
                }
                return (false, false)
            }
            let metrics: MixedHanWrapMetrics?
            switch script {
            case .mixedHan(let value), .mixedHanTabs(let value, _, _, _, _, _):
                metrics = value
            default:
                metrics = nil
            }
            if (metrics?.usesHangulFont == true || metrics?.hangulAdvance != nil),
                (234...237).contains(first), PlainHanLine.isHangulSyllable(hanScalar(at: offset))
            {
                return (true, false)
            }
            if metrics?.usesHangulFont == true {
                throw Refusal.character
            }
            if (194...223).contains(first) || first == 0xE1, case .mixedHanTabs = script {
                // 制表索引已确认这类多字节字母属于窄字体，宽度与原字节长度分别推进。
                return (false, false)
            }
            guard first >= 227 else {
                throw Refusal.character
            }
            let scalar = hanScalar(at: offset)
            if scalar == 0x3000 || PlainHanLine.isUnifiedIdeograph(scalar) {
                return (true, scalar == 0x3000)
            }
            guard PlainHanLine.usesHanFont(scalar) else {
                throw Refusal.character
            }
            guard punctuation != nil else {
                throw Refusal.punctuation
            }
            return (true, false)
        }

        /// 业务作用：按原生分词确定标点断点，并保留 ASCII 空格与全角空格间的实际字形边界。
        /// 参数说明:
        /// - start: 当前真实视觉行首。
        /// - hard: 该行能够完整容纳的最后一个原字节端点。
        /// - trailing: 该端点后的连续空白结束位置。
        /// 返回：可确认的原断点；需要完整段落语境才能判断时拒绝整行投影。
        private mutating func mixedHanPunctuationEnd(after start: Int, hard: Int, trailing: Int) throws -> Int
        {
            guard let boundary = try punctuation?.boundary(atOrBefore: trailing) else {
                throw Refusal.character
            }
            // 符号后紧接开括号时，原生排版可能选择分词器未保留的宽度断点。
            if boundary < hard,
                (hard > start && hasSymbolBeforeOpener(at: hard - 1))
                    || (boundary > start && hasSymbolBeforeOpener(at: boundary))
            {
                throw Refusal.character
            }
            // 缺少词间断点时，这些符号附近的紧急断行需要完整段落的标点语境。
            if boundary <= start,
                (start..<hard).contains(where: { Self.asciiContextPrefixes.contains(byte(at: $0)) })
            {
                throw Refusal.character
            }
            // 空格后的窄数字分隔符可能在完整段落中与前文连排。切片能接受该断点时也不能据此发布坐标。
            if boundary > start, boundary + 1 < range.upper, byte(at: boundary - 1) == 32,
                Self.asciiNumericSeparators.contains(byte(at: boundary)),
                (48...57).contains(byte(at: boundary + 1))
            {
                throw Refusal.character
            }
            if boundary > hard {
                return boundary
            }
            // 段落切片可能改变无可用断点的行首空白归属。缺少同一原生断点时不能发布远端坐标。
            guard boundary > start || byte(at: start) != 32 else {
                throw Refusal.character
            }
            let fallback = boundary > start ? boundary : hard
            var asciiTail = hard
            while asciiTail < trailing, byte(at: asciiTail) == 32 {
                asciiTail += 1
            }
            if asciiTail > hard, asciiTail < trailing {
                var previous = hard
                while previous > start {
                    // 窄字母只能结束空白回查。从它前面误读全角标点会改变同一原生断点的空白归属。
                    if previous - start >= 2, byte(at: previous - 1) >= 128,
                        (194...223).contains(byte(at: previous - 2))
                            || previous - start >= 3 && byte(at: previous - 3) == 0xE1
                    {
                        return asciiTail
                    }
                    let wide = byte(at: previous - 1) >= 128
                    previous -= wide ? 3 : 1
                    let scalar = wide ? hanScalar(at: previous) : UInt16(byte(at: previous))
                    if scalar != 32, scalar != 0x3000 {
                        return Self.opens.contains(scalar) ? fallback : asciiTail
                    }
                }
            }
            return fallback
        }

        /// 业务作用：识别会把后继开括号纳入同一段落断行语境的窄符号。
        /// 参数说明:
        /// - offset: 拟探查的原字节位置，下一字节仍属于当前逻辑行。
        /// 返回：指定符号紧邻已支持的开括号时为真。
        private mutating func hasSymbolBeforeOpener(at offset: Int) -> Bool {
            guard Self.asciiContextPrefixes.contains(byte(at: offset)) else {
                return false
            }
            let next = byte(at: offset + 1)
            return next < 128 && Self.opens.contains(UInt16(next))
                || next >= 227 && Self.opens.contains(hanScalar(at: offset + 1))
        }

        /// 业务作用：原生允许在基本汉字或完整空白段后断行，ASCII 词保持连续。
        /// 参数说明:
        /// - offset: 当前行内非首尾的完整字符端点。
        /// 返回：两侧的实际字形类别保留合法的断行机会时为真。
        private mutating func allowsMixedHanBreak(at offset: Int) throws -> Bool {
            let next = try mixedHanGlyph(at: offset)
            let previousSize = byte(at: offset - 1) < 128 ? 1 : 3
            let previous = try mixedHanGlyph(at: offset - previousSize)
            return !next.blank && (previous.blank || previous.wide || next.wide)
        }

        /// 业务作用：保留全角行首和行尾标点约束，容器不足时按实际完整字形强制断行。
        /// 参数说明:
        /// - start: 上一视觉行已确认的实际原字节边界。
        /// - columns: 已确认的全角字体单行容量。
        /// 返回：下一视觉行真实端点及前一行占用的 UTF-16 单元数。
        private mutating func nextHanRow(after start: Int, columns: Int) throws -> (end: Int, cells: Int) {
            let hard = min(range.upper, start + columns * 3)
            guard hard < range.upper else {
                return (hard, (hard - start) / 3)
            }
            var previous = hanScalar(at: start)
            var valid: Int?
            for boundary in stride(from: start + 3, through: hard, by: 3) {
                let following = hanScalar(at: boundary)
                if !Self.opens.contains(previous), !Self.cannotStart.contains(following) {
                    valid = boundary
                }
                previous = following
            }
            if previous == 0x3000 {
                // 真实 TextKit 只在空白后的下一个字符允许行首时，把溢出的全角空白归到前一行。
                var end = hard
                while end < range.upper, hanScalar(at: end) == 0x3000 {
                    guard end - start <= ASCIIWordWrapIndex.maximumRowBytes - 3 else {
                        throw Refusal.row
                    }
                    end += 3
                }
                if end == range.upper || !Self.cannotStart.contains(hanScalar(at: end)) {
                    return (end, (end - start) / 3)
                }
            }
            let end = valid ?? hard
            return (end, (end - start) / 3)
        }

        /// 业务作用：将半角步距量得的容量收束到实际完整字形，极窄容器仍必须包含整个首字形。
        /// 参数说明:
        /// - start: 上一视觉行确认的原字节结束端点。
        /// - maximum: 按实际半角步距推算的最远原字节端点。
        /// 返回：独立假名或含单附标的完整断点及实际半角步距数。
        private mutating func nextHalfwidthKanaRow(after start: Int, capacity maximum: Int) -> (
            end: Int, cells: Int
        ) {
            guard maximum < range.upper, (0xFF9E...0xFF9F).contains(hanScalar(at: maximum)) else {
                return nextKanaRow(after: start, capacity: maximum)
            }
            // 半个组合不能作为可见临时行；首字形超过容量时遵循原生紧急断行。
            let beforeCluster = maximum - 3
            if beforeCluster == start {
                return (maximum + 3, 2)
            }
            return nextKanaRow(after: start, capacity: beforeCluster)
        }

        /// 业务作用：在完整字形容量以内尽量避免让小假名和长音符成为下一视觉行的首字形。
        /// 参数说明:
        /// - start: 上一视觉行已经确认的原字节端点。
        /// - capacity: 由实际步距或列数确认的最远完整字形边界。
        /// 返回：最近可靠断点及字符数。没有允许的内部断点时保留原生紧急断行的完整字形端点。
        private mutating func nextKanaRow(after start: Int, capacity maximum: Int) -> (end: Int, cells: Int) {
            guard maximum < range.upper else {
                return (maximum, (maximum - start) / 3)
            }
            var end = maximum
            while end > start {
                let scalar = hanScalar(at: end)
                let forbidden =
                    script == .halfwidthKana
                    ? (0xFF67...0xFF70).contains(scalar)
                    : Self.cannotStartFullwidthKana.contains(scalar)
                guard forbidden else {
                    break
                }
                end -= 3
                if script == .halfwidthKana, end > start, (0xFF9E...0xFF9F).contains(hanScalar(at: end)) {
                    end -= 3
                }
            }
            // 连续禁入字形可能填满整个视口，此时必须仍能按完整字形向前推进。
            let boundary = end > start ? end : maximum
            return (boundary, (boundary - start) / 3)
        }

        /// 业务作用：按每个实际字形的步距推进，在真正的日文断点保留原文级联状态。
        /// 参数说明:
        /// - start: 上一视觉行确认的完整原字节边界。
        /// - columns: 当前容器按最窄原生字形可达到的最大个数。
        /// - glyphs: 已按物理段首和连续假名段确认的各个实际字宽。
        /// - fittingWidth: 当前容器已确认的原生拟合上界。
        /// - markedKana: 当前字体下的完整分解假名度量，独立字形行为空。
        /// 返回：下一视觉行的完整原字节终点及该行原始 UTF-16 单元数。
        private mutating func nextVariableKanaRow(
            after start: Int,
            columns: Int,
            glyphs: EastAsianGlyphMetrics,
            fittingWidth: Double,
            markedKana: FullwidthKanaMetrics? = nil
        ) -> (end: Int, cells: Int) {
            var end = start
            var count = 0
            var counts = EastAsianGlyphMetrics.Counts()
            var correction = KanaWidthCorrection()
            var context = kanaContext
            var acceptedBreak = (byte: start, context: context)
            while end < range.upper, count < columns {
                let scalar = hanScalar(at: end)
                if !Self.cannotStartFullwidthKana.contains(scalar) {
                    acceptedBreak = (end, context)
                }
                var following = context
                counts.add(glyphs.group(of: scalar, context: &following))
                var boundary = end + 3
                if let markedKana, boundary < range.upper {
                    let mark = hanScalar(at: boundary)
                    if PlainHanLine.isFullwidthKanaMark(mark) {
                        // 宽度、禁则与紧急断行都将原附标和真实基字作为同一原生字形。
                        correction.add(markedKana.correction(for: scalar, mark: mark, context: following))
                        boundary += 3
                    }
                }
                count += 1
                if end > start,
                    glyphs.distance(total: count, counts: counts) + correction.width > fittingWidth
                {
                    break
                }
                end = boundary
                context = following
            }
            // 行首禁则可能回到较早的原端点，下一行只继承实际已被消费的字形状态。
            if end < range.upper, Self.cannotStartFullwidthKana.contains(hanScalar(at: end)),
                acceptedBreak.byte > start
            {
                kanaContext = acceptedBreak.context
                return (acceptedBreak.byte, (acceptedBreak.byte - start) / 3)
            }
            kanaContext = context
            return (end, (end - start) / 3)
        }

        /// 业务作用：从已验证索引锚点恢复裁剪起点的连续假名级联。
        /// 参数说明:
        /// - span: 锚点到目标的已验证固定三字节范围。
        /// - glyphs: 当前段落已确认的混排步距和连续假名规则。
        /// 返回：游标状态只推进到实际裁剪起点。
        mutating func advanceKanaContext(in span: ByteRange, glyphs: EastAsianGlyphMetrics) {
            for byte in stride(from: span.lower, to: span.upper, by: 3) {
                let scalar = hanScalar(at: byte)
                _ = glyphs.usesAlternateKana(scalar, context: &kanaContext)
            }
        }

        /// 业务作用：直接在同源 UTF-8 中取得已证明的完整三字节东亚文字标量。
        /// 参数说明:
        /// - offset: 完整原标量的起点。
        /// 返回：可完整参与标点约束的单个 BMP 标量。
        private mutating func hanScalar(at offset: Int) -> UInt16 {
            let first = UInt16(byte(at: offset) & 15)
            let second = UInt16(byte(at: offset + 1) & 63)
            let third = UInt16(byte(at: offset + 2) & 63)
            return (first << 12) | (second << 6) | third
        }

        /// 业务作用：读取同源的原字节，独立窄字母可能跨越局部读取缓存。
        /// 参数说明:
        /// - offset: 当前逻辑行内的真实原字节偏移。
        /// 返回：同一固定正文在指定有效位置的原字节。
        private mutating func byte(at offset: Int) -> UInt8 {
            if offset < pageStart || offset - pageStart >= page.count {
                pageStart = offset - (offset - range.lower) % 8192
                let end = min(range.upper, pageStart + 8192)
                page = text.bytes(in: ByteRange(pageStart, end))
            }
            return page[offset - pageStart]
        }
    }
}
