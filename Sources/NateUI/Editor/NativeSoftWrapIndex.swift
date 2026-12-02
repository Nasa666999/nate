import AppKit
import NateCore

struct NativeSoftWrapIndex: Sendable {
    struct Row: Sendable {
        let upper: Int
        let leading: CGFloat
        let trailing: CGFloat
        let openScopeAfter: Bool
    }

    struct MeasuredSegment: Sendable {
        let rows: ClosedRange<Int>
        let bytes: ByteRange
    }

    enum EmoticonClusters: Sendable {
        case withoutTabs(MixedEmoticonLine)
        case withTabs(HanTabColumns)

        /// 业务作用：验证原生断点在同一原文的完整表情之间，含 Tab 时复用编辑列的来源。
        /// 参数说明:
        /// - character: 完整逻辑行相对的原 UTF-16 位置。
        /// 返回：完整表情边缘的绝对原字节，不能定位时为空。
        func byte(at character: Int) -> Int? {
            switch self {
            case .withoutTabs(let line): line.byte(at: character)
            case .withTabs(let line): line.byte(at: character)
            }
        }

        /// 业务作用：在真实命中位置的两侧取得完整肤色字形边界，视觉裁剪不改写实际 Tab。
        /// 参数说明:
        /// - character: 完整逻辑行相对的原 UTF-16 位置。
        /// - forward: 向完整字形后端收束时为真。
        /// 返回：有效的完整字形端点，索引来源不合格时为空。
        func boundary(at character: Int, forward: Bool) -> Int? {
            switch self {
            case .withoutTabs(let line): line.boundary(at: character, forward: forward)
            case .withTabs(let line): line.emoticonBoundary(at: character, forward: forward)
            }
        }
    }

    let range: ByteRange
    let characterCount: Int
    let rightToLeft: Bool
    let containerWidth: CGFloat
    let tabWidth: Int?
    let width: CGFloat
    let height: CGFloat
    let rowHeight: CGFloat
    let rows: [Row]
    let hasMixedDirection: Bool
    let emoticonClusters: EmoticonClusters?
    private let measuredSegments: [MeasuredSegment]
    private let top: CGFloat
    private let pitch: CGFloat
    private let identity: UUID
    private static let maximumRows = 1_048_576

    private struct DirectionalDepth {
        private(set) var value = 0
        private var isolates: [Int] = []

        /// 业务作用：沿已确认的原文方向范围恢复每个实际断点仍需保留的外部上下文。
        /// 参数说明:
        /// - unit: 同一范围的一个原始 UTF-16 单元。
        /// 返回：更新当前层级，PDI 结束其隔离及该隔离内尚未关闭的嵌入。
        mutating func advance(_ unit: UInt16) {
            switch ArabicLineIndex.directionalIsolateDepthChange(unit) {
            case 1:
                isolates.append(value)
                value += 1
            case -1:
                // 回到对应隔离前的层级，外层嵌入仍限制断点可以从哪里续排。
                if let parent = isolates.popLast() {
                    value = parent
                }
            default:
                value += ArabicLineIndex.directionalEmbeddingDepthChange(unit)
            }
        }
    }

    /// 业务作用：从实际 TextKit 布局取得完整的超长行软换行索引，保留源字形与尾随空格。
    /// 参数说明:
    /// - snapshot: 当前不可变正文及修订。
    /// - range: 原始物理行正文范围。
    /// - boundaries: 同一正文中经过来源确认的有界原文分段端点。
    /// - containerWidth: 生成断点时使用的实际正文容器宽度。
    /// - rightToLeft: 当前段落是否按从右到左的原生基方向排版。
    /// - tabWidth: 采用真实制表时实际生效的语言列宽，其它段落可省略。
    /// - hasMixedDirection: 原物理行包含经确认的拉丁字串和数字。
    /// - protectsPairedPunctuation: 原文含完整括号对，裁剪不能拆开原配对的作用域。
    /// - protectsDirectionalIsolates: 原文允许完整 Unicode 隔离范围，原生切片不能从内部接续。
    /// - protectsDirectionalEmbeddings: 原文允许完整嵌入与覆盖，切片要保留 PDF 或 PDI 所闭合的范围。
    /// - skinToneMetrics: 同一左到右混排原文已确认的两类字体步距，含肤色组合时提供。
    /// - skinToneTabs: 含真实 Tab 的肤色混排行采用同一正文与语言设置的整行原字节及逻辑列索引。
    /// - deadline: 原文确认、原生排版与接缝复验共用的截止。
    /// - layout: 使用当前字体、方向和容器排版有界窗口的实际 TextKit 调用。
    /// 返回：完整视觉行及原文定位；原文、时间及接缝证据不足时不交付部分索引。
    @MainActor
    static func measure(
        snapshot: DocumentSnapshot,
        range: ByteRange,
        boundaries: [(character: Int, byte: Int)],
        containerWidth: CGFloat,
        rightToLeft: Bool = true,
        tabWidth: Int? = nil,
        hasMixedDirection: Bool = false,
        protectsPairedPunctuation: Bool = false,
        protectsDirectionalIsolates: Bool = false,
        protectsDirectionalEmbeddings: Bool = false,
        skinToneMetrics: (ascii: Double, emoticon: Double)? = nil,
        skinToneTabs: HanTabColumns? = nil,
        deadline: ContinuousClock.Instant,
        layout: (ByteRange) -> LineLayout
    ) async throws -> Self? {
        guard containerWidth.isFinite, containerWidth > 0, boundaries.count >= 2,
            tabWidth.map({ (1...32).contains($0) }) != false,
            boundaries.first?.byte == range.lower, let end = boundaries.last, end.byte == range.upper,
            let origin = snapshot.text.utf16Offset(byte: range.lower)
        else {
            return nil
        }
        let emoticonClusters: EmoticonClusters?
        if let skinToneTabs {
            // 视觉行每次重新停靠，原字节边界和编辑逻辑列只能来自同一快照和同一制表宽度。
            guard !rightToLeft, let tabWidth, skinToneMetrics == nil,
                skinToneTabs.usesSkinToneEmoticons, skinToneTabs.range == range,
                skinToneTabs.characterCount == end.character,
                skinToneTabs.matches(snapshot.text, tabWidth: tabWidth)
            else {
                return nil
            }
            emoticonClusters = .withTabs(skinToneTabs)
        }
        else if let skinToneMetrics {
            // 视口、切片和字体步距须绑定当前同一棵不可变正文，失去整簇证明时不发布断点。
            guard !rightToLeft, tabWidth == nil,
                snapshot.text.containsPrintableASCIIAndSkinToneEmoticons(in: range),
                let line = MixedEmoticonLine(
                    text: snapshot.text,
                    range: range,
                    asciiAdvance: skinToneMetrics.ascii,
                    emoticonAdvance: skinToneMetrics.emoticon,
                    permitsSkinTones: true
                ), line.characterCount == end.character
            else {
                return nil
            }
            emoticonClusters = .withoutTabs(line)
        }
        else {
            emoticonClusters = nil
        }
        var records: [Row] = []
        var measuredSegments: [MeasuredSegment] = []
        var width: CGFloat = 0
        var baseline: (top: CGFloat, pitch: CGFloat, height: CGFloat, bottom: CGFloat)?
        var before = 0
        var next = 1
        var overlap = 0
        var previous: LineLayout?
        var previousStart = 0
        var measurements: [Data: (layout: LineLayout, preservesWords: Bool, openScopes: [Bool])] = [:]
        var continuationStarts: [Data: Int] = [:]
        var cachedCharacters = 0
        while before < end.character {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw NateError.message("超长行原生软换行超过五秒预算。")
            }
            while next < boundaries.count - 1, boundaries[next].character - before < 2048 {
                next += 1
            }
            let cut = boundaries[next]
            // 调用者给出的末端也要与本次正文整簇索引一致，不能把后续肤色留在另一个原生段落。
            guard cut.character - before <= EditorNativeLayoutPolicy.maximumWindowCharacters,
                emoticonClusters.map({ $0.byte(at: cut.character) == cut.byte }) != false,
                let a = snapshot.text.byteOffset(utf16: origin + before), cut.byte > a,
                cut.byte - a <= EditorNativeLayoutPolicy.maximumParagraphBytes
            else {
                return nil
            }
            let source = ByteRange(a, cut.byte)
            let measurement: (layout: LineLayout, preservesWords: Bool, openScopes: [Bool])
            let key = Data(snapshot.text.text(in: source).utf8)
            if let cached = measurements[key] {
                measurement = cached
            }
            else {
                let native = autoreleasepool {
                    layout(source)
                }
                let text = native.content.rendered.string
                let hasScope =
                    protectsPairedPunctuation
                    || (protectsDirectionalIsolates || protectsDirectionalEmbeddings)
                        && text.utf16.contains(where: {
                            ArabicLineIndex.directionalIsolateDepthChange($0) != 0
                                || ArabicLineIndex.directionalEmbeddingDepthChange($0) != 0
                        })
                measurement = (
                    native,
                    !hasMixedDirection || Self.preservesNumericWords(native),
                    hasScope
                        ? Self.openScopes(after: native.nativeLines, text: text)
                        : Array(repeating: false, count: native.nativeLines.count)
                )
                let length = cut.character - before
                if cachedCharacters + length > EditorNativeLayoutPolicy.maximumWindowCharacters
                    || measurements.count >= 24
                {
                    measurements.removeAll(keepingCapacity: true)
                    continuationStarts.removeAll(keepingCapacity: true)
                    cachedCharacters = 0
                }
                // 复用相同原字节的原生段内度量。发布的行与字节范围仍取本次实际物理位置。
                measurements[key] = measurement
                cachedCharacters += length
            }
            let native = measurement.layout
            guard native.unavailableReason == nil, let first = native.nativeLines.first,
                let last = native.nativeLines.last, first.lower == 0, last.upper == cut.character - before
            else {
                return nil
            }
            let terminal = cut.byte == range.upper
            // 片段末行可能还有后续整形或断点，原文未结束时留给下一块重排。
            let complete = native.nativeLines.count - (terminal ? 0 : 1)
            if !measurement.preservesWords {
                // 标点词分到多行时，TextKit 可随段落前后文产生不同断点。只有整词留在实际视觉行才能发布。
                throw NateError.message("数字标点所在的词跨过实际软换行，当前呈现已暂停；完整原文和选择保持不变。")
            }
            var nextStart = 0
            if !terminal {
                nextStart = max(0, complete - 2)
                // 连写词和显式方向范围可以跨多条视觉行。只从原文方向明确且全部作用域已闭合的断点续排。
                if rightToLeft {
                    while nextStart > 0,
                        measurement.openScopes[nextStart - 1]
                            || !Self.hasStableStart(
                                in: snapshot.text,
                                at: origin + before + native.nativeLines[nextStart].lower,
                                mixed: hasMixedDirection
                            )
                    {
                        nextStart -= 1
                    }
                }
                if nextStart == 0, hasMixedDirection, complete > 2 {
                    if let confirmed = continuationStarts[key] {
                        nextStart = confirmed
                    }
                    else {
                        nextStart = try Self.confirmBeginning(
                            native,
                            count: complete,
                            openScopes: measurement.openScopes,
                            cut: cut.byte,
                            text: snapshot.text,
                            origin: origin + before,
                            deadline: deadline,
                            layout: layout
                        )
                        continuationStarts[key] = nextStart
                    }
                }
                if complete <= overlap || nextStart == 0 {
                    next += 1
                    await Task.yield()
                    continue
                }
            }
            guard complete >= overlap,
                records.count - overlap + complete <= Self.maximumRows
            else {
                return nil
            }
            if native.nativeLines.count > 1 {
                let candidate = (
                    top: first.bounds.minY,
                    pitch: native.nativeLines[1].bounds.minY - first.bounds.minY,
                    height: first.bounds.height,
                    bottom: native.height - last.bounds.maxY
                )
                guard candidate.pitch > 0, candidate.height > 0,
                    baseline.map({
                        abs($0.top - candidate.top) < 0.03 && abs($0.pitch - candidate.pitch) < 0.03
                            && abs($0.height - candidate.height) < 0.03
                            && abs($0.bottom - candidate.bottom) < 0.03
                    }) != false
                else {
                    return nil
                }
                if baseline == nil {
                    baseline = candidate
                }
            }
            guard let baseline else {
                return nil
            }
            let firstRow = records.count - overlap
            let rendered = native.content.rendered.string as NSString
            var lower = 0
            for (index, row) in native.nativeLines.prefix(complete).enumerated() {
                let leading = row.caret(at: row.lower).minX
                let trailing = row.caret(at: row.upper).minX
                guard row.lower == lower, row.upper > row.lower, leading.isFinite, trailing.isFinite,
                    hasMixedDirection || (rightToLeft ? leading >= trailing : trailing >= leading),
                    rightToLeft || row.upper == rendered.length
                        || !(0xDC00...0xDFFF).contains(rendered.character(at: row.upper)),
                    emoticonClusters == nil || row.upper + 1 >= rendered.length
                        || rendered.character(at: row.upper) != 0xD83C
                        || !(0xDFFB...0xDFFF).contains(rendered.character(at: row.upper + 1)),
                    abs(row.bounds.minY - baseline.top - CGFloat(index) * baseline.pitch) < 0.03,
                    abs(row.bounds.height - baseline.height) < 0.03
                else {
                    return nil
                }
                lower = row.upper
                if index < overlap {
                    // 重叠视觉行逐个复验插入点；字体改变连写或切片改变断点时，整段不可交给光标导航。
                    guard let previous, previous.nativeLines.indices.contains(previousStart + index),
                        Self.sameInsertions(previous.nativeLines[previousStart + index], row),
                        records[records.count - overlap + index].upper == before + row.upper,
                        records[records.count - overlap + index].openScopeAfter
                            == measurement.openScopes[index]
                    else {
                        return nil
                    }
                }
                else {
                    records.append(
                        Row(
                            upper: before + row.upper,
                            leading: leading,
                            trailing: trailing,
                            openScopeAfter: measurement.openScopes[index]
                        )
                    )
                }
            }
            // 保存本次取得原生断点的完整原文，弱方向的视口可以沿同一前后上下文重新排版。
            measuredSegments.append(
                MeasuredSegment(
                    rows: firstRow...(records.count - 1),
                    bytes: source
                )
            )
            width = max(width, native.width)
            if terminal {
                before = end.character
            }
            else {
                overlap = complete - nextStart
                previousStart = nextStart
                before += native.nativeLines[previousStart].lower
                previous = native
                // 逐块交还主线程，后继编辑、字体和容器变更可及时取消旧布局。
                await Task.yield()
            }
        }
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else {
            throw NateError.message("超长行原生软换行超过五秒预算。")
        }
        guard let baseline, records.last?.upper == end.character else {
            return nil
        }
        return Self(
            range: range,
            characterCount: end.character,
            rightToLeft: rightToLeft,
            containerWidth: containerWidth,
            tabWidth: tabWidth,
            width: width,
            height: max(
                20,
                baseline.top + CGFloat(records.count - 1) * baseline.pitch + baseline.height + baseline.bottom
            ),
            rowHeight: baseline.height,
            rows: records,
            hasMixedDirection: hasMixedDirection,
            emoticonClusters: emoticonClusters,
            measuredSegments: measuredSegments,
            top: baseline.top,
            pitch: baseline.pitch,
            identity: snapshot.text.sourceIdentity
        )
    }

    /// 业务作用：为经原字节确认的左到右混排行准备有界 TextKit 分段端点。
    /// 参数说明:
    /// - text: 请求对应的完整不可变正文。
    /// - range: 不含物理结束符的实际逻辑行范围。
    /// - includesTabs: 当前请求采用含真实 Tab 的完整来源证明时为真。
    /// - includesSkinTones: 当前请求保留可打印 ASCII 和完整肤色组合时为真。
    /// - deadline: 分段与原生测量共用的截止。
    /// 返回：覆盖整行的有效 UTF-8 与 UTF-16 端点；取消或字符不匹配时不交付索引。
    static func emoticonBoundaries(
        in text: PieceTree,
        range: ByteRange,
        includesTabs: Bool = false,
        includesSkinTones: Bool = false,
        deadline: ContinuousClock.Instant
    ) throws -> [(character: Int, byte: Int)]? {
        let eligible: Bool
        if includesSkinTones {
            eligible =
                includesTabs
                ? text.containsTabbedSkinToneEmoticons(in: range)
                : text.containsPrintableASCIIAndSkinToneEmoticons(in: range)
        }
        else {
            eligible =
                includesTabs
                ? text.containsOnlyTabbedEmoticonText(in: range)
                : text.containsOnlyPrintableASCIIAndEmoticons(in: range)
                    && !text.isPrintableASCII(in: range) && !text.containsOnlyEmoticons(in: range)
        }
        guard eligible, let first = text.utf16Offset(byte: range.lower)
        else {
            return nil
        }
        var anchors = [(character: 0, byte: range.lower)]
        var byte = range.lower
        while byte < range.upper {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw NateError.message("超长行原生软换行超过五秒预算。")
            }
            byte = min(range.upper, byte + 3072)
            // 原生测量可使用末行作上下文，分段端点绝不能停在多字节标量内部。
            while !text.isBoundary(byte) {
                byte += 1
            }
            // 基字已进入片段时必须保留其紧邻肤色，避免 TextKit 用两个不完整片段测量接缝。
            if includesSkinTones, byte < range.upper, EmoticonSkinTone.beginsModifier(in: text, at: byte) {
                byte += 4
            }
            guard let units = text.utf16Offset(byte: byte) else {
                return nil
            }
            anchors.append((units - first, byte))
        }
        return anchors
    }

    /// 业务作用：保存每个真实软换行位置尚未退出的括号、方向隔离、嵌入或覆盖证据。
    /// 参数说明:
    /// - rows: 同一有界原文的 TextKit 视觉行。
    /// - text: 已确认从全部方向作用域之外开始的实际原文。
    /// 返回：对应各视觉行末端的作用域状态，供原生窗口恢复完整方向。
    @MainActor
    private static func openScopes(after rows: [NativeLineGeometry], text: String) -> [Bool] {
        var source = text.utf16.makeIterator()
        var position = 0
        var brackets = 0
        var direction = DirectionalDepth()
        return rows.map { row in
            while position < row.upper, let unit = source.next() {
                brackets += ArabicLineIndex.pairedPunctuationDepthChange(unit)
                direction.advance(unit)
                position += 1
            }
            return brackets != 0 || direction.value != 0
        }
    }

    /// 业务作用：原生视行全从数字或标点开始时，用已排版的重叠范围验证可复用的替代段首。
    /// 参数说明:
    /// - native: 当前已知原文的真实 TextKit 布局。
    /// - count: 当前可比较的完整视觉行数。
    /// - openScopes: 每个原生断点仍需保留的方向作用域状态。
    /// - cut: 当前已排列片段的实际字节终点。
    /// - text: 所有原始文字所属的不可变正文。
    /// - origin: 当前片段原文的绝对 UTF-16 起点。
    /// - deadline: 本次布局任务的共同截止。
    /// - layout: 在同字体和容器中排版实际原文的调用。
    /// 返回：共享区域全部插入点一致且包含实际强字母的段首；无法验证时返回零以保留更早原文。
    @MainActor
    private static func confirmBeginning(
        _ native: LineLayout,
        count: Int,
        openScopes: [Bool],
        cut: Int,
        text: PieceTree,
        origin: Int,
        deadline: ContinuousClock.Instant,
        layout: (ByteRange) -> LineLayout
    ) throws -> Int {
        let units = Array(native.content.rendered.string.utf16)
        for first in stride(from: count - 2, through: 1, by: -1) {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw NateError.message("超长阿拉伯文原生软换行超过五秒预算。")
            }
            let start = native.nativeLines[first].lower
            let end = native.nativeLines[count - 1].upper
            // 开括号或显式方向起点落在候选片段之外时，片段坐标不能证明作用域内的原始方向。
            guard !openScopes[first - 1], start > 0, start < end, end <= units.count,
                units[start - 1] == 32 || units[start - 1] == 9,
                Self.hasStrongLetterOutsideScopes(units[start..<end]),
                let byte = text.byteOffset(utf16: origin + start)
            else {
                continue
            }
            let candidate = layout(ByteRange(byte, cut))
            let overlap = native.nativeLines[first..<count]
            // 只把经过实际重叠比对的原字节交给后继；弱数字的默认方向不同便尝试保留更多前文。
            if candidate.unavailableReason == nil, candidate.nativeLines.count >= overlap.count,
                zip(overlap, candidate.nativeLines).allSatisfy({
                    $0.lower == start + $1.lower && Self.sameInsertions($0, $1)
                })
            {
                return first
            }
        }
        return 0
    }

    /// 业务作用：弱起点只有得到原作用域之外的实际强字母后，才可继续验证外部数字和标点方向。
    /// 参数说明:
    /// - units: 开始于完整方向范围之外的实际 UTF-16 字串。
    /// 返回：有可见外部强方向证据时为真。
    private static func hasStrongLetterOutsideScopes(_ units: ArraySlice<UInt16>) -> Bool {
        var direction = DirectionalDepth()
        for unit in units {
            direction.advance(unit)
            if direction.value == 0,
                ArabicLineIndex.isStrongLatinLetter(unit)
                    || ArabicLineIndex.isStrongArabicLetter(unit)
                    || ArabicLineIndex.isStrongHebrewLetter(unit)
            {
                return true
            }
        }
        return false
    }

    /// 业务作用：确认含数字标点的原文词仍完整落在同一实际视觉行。
    /// 参数说明:
    /// - native: 当前从原文空格处分隔的实际 TextKit 段落。
    /// 返回：每个含数字标点的词均保留完整视觉方向上下文时为真。
    @MainActor
    private static func preservesNumericWords(_ native: LineLayout) -> Bool {
        let rows = native.nativeLines.count
        var source = native.content.rendered.string.utf16.makeIterator()
        var position = 0
        var start = 0
        var containsPunctuation = false
        var nextRow = 0
        repeat {
            let unit = source.next()
            if unit == nil || unit == 32 || unit == 9 {
                if containsPunctuation {
                    while nextRow < rows, native.nativeLines[nextRow].upper <= start {
                        nextRow += 1
                    }
                    if nextRow < rows, native.nativeLines[nextRow].upper < position {
                        return false
                    }
                }
                if unit == nil {
                    return true
                }
                start = position + 1
                containsPunctuation = false
            }
            else if let unit {
                containsPunctuation = containsPunctuation || ArabicLineIndex.isNumericPunctuation(unit)
            }
            position += 1
        } while true
    }

    /// 业务作用：确定原生断点能否让后继窗口从完整连写词开始。
    /// 参数说明:
    /// - text: 同一物理行所属的原始正文。
    /// - character: 原文中实际的 UTF-16 断点。
    /// 返回：断点前紧接实际普通空格或制表符时为真。
    static func followsWordSeparator(in text: PieceTree, at character: Int) -> Bool {
        guard let byte = text.byteOffset(utf16: character), byte > 0,
            let previous = text.byte(at: byte - 1)
        else {
            return false
        }
        return previous == 32 || previous == 9
    }

    /// 业务作用：软换行裁剪从实际强字母开始，保留前置数字依赖的原文字母方向。
    /// 参数说明:
    /// - text: 当前完整物理行所属的原始正文。
    /// - character: 当前视觉行的真实 UTF-16 起点。
    /// - mixed: 原物理行是否有需要强方向上下文的拉丁字串或数字。
    /// 返回：此原文起点能够单独接续排版时为真。
    static func hasStableStart(in text: PieceTree, at character: Int, mixed: Bool) -> Bool {
        guard followsWordSeparator(in: text, at: character) else {
            return false
        }
        guard mixed else {
            return true
        }
        // 数字与空格依赖此前的强方向，候选片段要保留它们原本的字母上下文。
        guard let byte = text.byteOffset(utf16: character), let first = text.byte(at: byte) else {
            return false
        }
        if first < 128 {
            return ArabicLineIndex.isStrongLatinLetter(UInt16(first))
        }
        guard let second = text.byte(at: byte + 1) else {
            return false
        }
        if first == 0xE1, let third = text.byte(at: byte + 2) {
            let scalar = UInt16(first & 15) << 12 | UInt16(second & 63) << 6 | UInt16(third & 63)
            return ArabicLineIndex.isStrongLatinLetter(scalar)
        }
        guard (0xC3...0xC9).contains(first) || (0xD7...0xDB).contains(first) else {
            return false
        }
        let scalar = UInt16(first & 31) << 6 | UInt16(second & 63)
        return ArabicLineIndex.isStrongLatinLetter(scalar) || ArabicLineIndex.isStrongArabicLetter(scalar)
            || ArabicLineIndex.isStrongHebrewLetter(scalar)
    }

    /// 业务作用：仅用建立断点时的不可变正文解释视口。
    /// 参数说明:
    /// - text: 当前原始正文树。
    /// 返回：与索引保留的正文来源完全一致时为真。
    func matches(_ text: PieceTree) -> Bool {
        identity == text.sourceIdentity
    }

    /// 业务作用：把纵坐标映射至原生视觉行，末行之外使用同一物理行的最末视觉行。
    /// 参数说明:
    /// - y: 相对物理行起点的实际纵坐标。
    /// 返回：已索引的视觉行位置。
    func row(at y: CGFloat) -> Int {
        guard y.isFinite else {
            return 0
        }
        let candidate = floor((y - top - rowHeight) / pitch) + 1
        return Int(min(CGFloat(rows.count - 1), max(0, candidate)))
    }

    /// 业务作用：把共享的原文断点映射到指定上下游的实际视觉行。
    /// 参数说明:
    /// - character: 整个物理行内的 UTF-16 源码位置。
    /// - downstream: 位于断点时，是否采用后继视觉行。
    /// 返回：对应插入点的实际视觉行位置。
    func row(containing character: Int, downstream: Bool) -> Int {
        var low = 0
        var high = rows.count - 1
        while low < high {
            let middle = low + (high - low) / 2
            if rows[middle].upper < character || downstream && rows[middle].upper == character {
                low = middle + 1
            }
            else {
                high = middle
            }
        }
        return low
    }

    /// 业务作用：恢复已验证的视觉行纵坐标，无需重新排版前面的原文。
    /// 参数说明:
    /// - row: 当前请求的真实视觉行位置。
    /// 返回：相对完整物理行的原生上边缘。
    func y(of row: Int) -> CGFloat {
        top + CGFloat(row) * pitch
    }

    /// 业务作用：从完整断点索引得到原地需要交给 TextKit 的 UTF-16 范围。
    /// 参数说明:
    /// - window: 按完整行排列的连续视觉范围。
    /// 返回：完整正文内的相对 UTF-16 位置，包含实际端点。
    func units(for window: ClosedRange<Int>) -> Range<Int> {
        let first = window.lowerBound == 0 ? 0 : rows[window.lowerBound - 1].upper
        return first..<rows[window.upperBound].upper
    }

    /// 业务作用：局部裁剪不能保留方向时，恢复整行索引测过的完整前后原文。
    /// 参数说明:
    /// - rows: 需要覆盖的真实视觉行。
    /// 返回：已确认行以及用于得到这些行的实际原字节。
    func measuredContext(for rows: ClosedRange<Int>) -> MeasuredSegment {
        var lower = 0
        var upper = measuredSegments.count
        while upper - lower > 1 {
            let middle = lower + (upper - lower) / 2
            if measuredSegments[middle].rows.lowerBound <= rows.lowerBound {
                lower = middle
            }
            else {
                upper = middle
            }
        }
        let first = measuredSegments[lower]
        let end =
            measuredSegments[lower...].first {
                $0.rows.upperBound >= rows.upperBound
            } ?? first
        return MeasuredSegment(
            rows: first.rows.lowerBound...end.rows.upperBound,
            bytes: ByteRange(first.bytes.lower, end.bytes.upper)
        )
    }

    /// 业务作用：接缝两侧采用同一真实连写、附标与尾随空格位置。
    /// 参数说明:
    /// - previous: 前一片段已交给断点索引的原生视觉行。
    /// - current: 当前片段对应的真实原生视觉行。
    /// 返回：两个窗口的实际逻辑长度及全部插入点一致时为真。
    @MainActor
    private static func sameInsertions(_ previous: NativeLineGeometry, _ current: NativeLineGeometry) -> Bool
    {
        let count = previous.upper - previous.lower
        guard count == current.upper - current.lower else {
            return false
        }
        return (0...count).allSatisfy { unit in
            abs(previous.caret(at: previous.lower + unit).minX - current.caret(at: current.lower + unit).minX)
                < 0.03
        }
    }
}
