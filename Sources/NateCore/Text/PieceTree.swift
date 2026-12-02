import Foundation

struct EastAsianLineContent: OptionSet, Sendable {
    let rawValue: UInt8
    static let han = Self(rawValue: 1)
    static let kana = Self(rawValue: 2)
    static let hangul = Self(rawValue: 4)
}

struct HalfwidthKanaContent: Sendable {
    let startsWithMark: Bool
    let endsWithMark: Bool
    let hasMarks: Bool
}

struct EastAsianLineEvidence: Sendable {
    let scripts: EastAsianLineContent
    let firstKana: UInt16?
    let lastKana: UInt16?
    let hasMarks: Bool

    /// 业务作用：对子树接缝和完整物理行识别仍需左侧基字的原附标。
    /// 参数说明: 无。
    /// 返回：子树由分解附标开始时返回其原标量，其它情况为空。
    var leadingMark: UInt16? {
        firstKana.flatMap { PlainHanLine.isFullwidthKanaMark($0) ? $0 : nil }
    }
}

/// 不可变节点允许快照和历史共享正文；仅修改路径上的节点需要重新建立。
final class PieceNode: Sendable {
    let identity = UUID()
    let left: PieceNode?
    let right: PieceNode?
    let bytes: [UInt8]
    let count: Int
    let utf16Count: Int
    let breaks: Int
    let height: Int
    let first: UInt8?
    let last: UInt8?
    let contentFingerprint: UInt64
    let fingerprintPower: UInt64
    let printableASCII: Bool
    let alphanumericASCII: Bool
    let unifiedIdeographs: Bool
    let extendedIdeographs: Bool
    let hangulSyllables: Bool
    let independentEmoticons: Bool
    let emoticonSkinTone: EmoticonSkinTone.Evidence?
    let printableASCIIAndEmoticons: Bool
    let printableASCIIEmoticonsAndTabs: Bool
    let independentHalfwidthKana: Bool
    let halfwidthKanaContent: HalfwidthKanaContent?
    let independentFullwidthKana: Bool
    let eastAsianLine: EastAsianLineEvidence?
    let horizontalASCIIWhitespace: Bool
    let onlyASCIITabs: Bool

    /// 业务作用：缓存叶片的坐标与行索引，限制每次局部扫描的规模。
    /// 参数说明:
    /// - bytes: 合法 UTF-8 且不在内部拆分 CRLF 的片段。
    /// 返回：不可变叶片，可跨后台任务共享。
    init(bytes: [UInt8]) {
        self.bytes = bytes
        left = nil
        right = nil
        count = bytes.count
        utf16Count = String(decoding: bytes, as: UTF8.self).utf16.count
        breaks = Self.countBreaks(bytes)
        height = 1
        first = bytes.first
        last = bytes.last
        var fingerprint: UInt64 = 0
        var power: UInt64 = 1
        var printableASCII = true
        var alphanumericASCII = true
        for byte in bytes {
            fingerprint = fingerprint &* 1_099_511_628_211 &+ UInt64(byte) &+ 1
            power = power &* 1_099_511_628_211
            if byte < 32 || byte > 126 {
                printableASCII = false
            }
            if alphanumericASCII && !Self.isASCIIAlphanumeric(byte) {
                alphanumericASCII = false
            }
        }
        contentFingerprint = fingerprint
        fingerprintPower = power
        self.printableASCII = printableASCII
        self.alphanumericASCII = alphanumericASCII
        let mayHaveThreeByteStride = utf16Count == count / 3
        let ideographs = mayHaveThreeByteStride ? Self.unifiedIdeographContent(bytes[...]) : nil
        unifiedIdeographs = ideographs != nil
        extendedIdeographs = ideographs == true
        hangulSyllables = mayHaveThreeByteStride && ideographs == nil && Self.onlyHangulSyllables(bytes[...])
        let emoticonEvidence: EmoticonSkinTone.Evidence?
        if printableASCII && !bytes.isEmpty {
            emoticonEvidence = EmoticonSkinTone.Evidence(
                baseCount: 0,
                startsWithModifier: false,
                endsWithModifiableBase: false,
                containsTab: false
            )
        }
        else {
            emoticonEvidence = breaks == 0 ? EmoticonSkinTone.inspect(bytes) : nil
        }
        emoticonSkinTone = emoticonEvidence
        independentEmoticons = utf16Count == count / 2 && emoticonEvidence?.baseCount == count / 4
        printableASCIIAndEmoticons =
            printableASCII || independentEmoticons
            || (breaks == 0 && utf16Count < count && Self.onlyPrintableASCIIAndEmoticons(bytes[...]))
        printableASCIIEmoticonsAndTabs =
            printableASCIIAndEmoticons
            || (breaks == 0 && Self.onlyPrintableASCIIAndEmoticons(bytes[...], permitsTabs: true))
        halfwidthKanaContent =
            mayHaveThreeByteStride && bytes.first == 239 ? Self.inspectHalfwidthKana(bytes[...]) : nil
        independentHalfwidthKana = halfwidthKanaContent?.hasMarks == false
        let eastAsian: EastAsianLineEvidence?
        if !bytes.isEmpty, ideographs == false || hangulSyllables {
            eastAsian = EastAsianLineEvidence(
                scripts: hangulSyllables ? .hangul : .han,
                firstKana: nil,
                lastKana: nil,
                hasMarks: false
            )
        }
        else if mayHaveThreeByteStride, let first = bytes.first, (227...237).contains(first) {
            eastAsian = Self.inspectEastAsianLine(bytes[...])
        }
        else {
            eastAsian = nil
        }
        eastAsianLine = eastAsian
        independentFullwidthKana = eastAsian?.scripts == .kana && eastAsian?.hasMarks == false
        horizontalASCIIWhitespace = bytes.allSatisfy { $0 == 9 || $0 == 32 }
        onlyASCIITabs = horizontalASCIIWhitespace && bytes.allSatisfy { $0 == 9 }
    }

    /// 业务作用：聚合子树索引，跨节点 CRLF 只计一行。
    /// 参数说明:
    /// - left: 前段正文。
    /// - right: 后段正文。
    /// 返回：结构共享的父节点。
    init(left: PieceNode, right: PieceNode) {
        self.left = left
        self.right = right
        bytes = []
        count = left.count + right.count
        utf16Count = left.utf16Count + right.utf16Count
        breaks = left.breaks + right.breaks - (left.last == 13 && right.first == 10 ? 1 : 0)
        height = max(left.height, right.height) + 1
        first = left.first ?? right.first
        last = right.last ?? left.last
        contentFingerprint = left.contentFingerprint &* right.fingerprintPower &+ right.contentFingerprint
        fingerprintPower = left.fingerprintPower &* right.fingerprintPower
        printableASCII = left.printableASCII && right.printableASCII
        alphanumericASCII = left.alphanumericASCII && right.alphanumericASCII
        unifiedIdeographs = left.unifiedIdeographs && right.unifiedIdeographs
        extendedIdeographs = unifiedIdeographs && (left.extendedIdeographs || right.extendedIdeographs)
        hangulSyllables = left.hangulSyllables && right.hangulSyllables
        independentEmoticons = left.independentEmoticons && right.independentEmoticons
        // 下一节点的叶首修饰符只能依附紧邻的可用基字，跨接缝仍只计一个完整字形。
        if let before = left.emoticonSkinTone, let after = right.emoticonSkinTone,
            !after.startsWithModifier || before.endsWithModifiableBase
        {
            emoticonSkinTone = EmoticonSkinTone.Evidence(
                baseCount: before.baseCount + after.baseCount,
                startsWithModifier: before.startsWithModifier,
                endsWithModifiableBase: after.endsWithModifiableBase,
                containsTab: before.containsTab || after.containsTab
            )
        }
        else {
            emoticonSkinTone = nil
        }
        printableASCIIAndEmoticons = left.printableASCIIAndEmoticons && right.printableASCIIAndEmoticons
        printableASCIIEmoticonsAndTabs =
            left.printableASCIIEmoticonsAndTabs && right.printableASCIIEmoticonsAndTabs
        independentHalfwidthKana = left.independentHalfwidthKana && right.independentHalfwidthKana
        if let before = left.halfwidthKanaContent, let after = right.halfwidthKanaContent,
            !before.endsWithMark || !after.startsWithMark
        {
            halfwidthKanaContent = HalfwidthKanaContent(
                startsWithMark: before.startsWithMark,
                endsWithMark: after.endsWithMark,
                hasMarks: before.hasMarks || after.hasMarks
            )
        }
        else {
            halfwidthKanaContent = nil
        }
        independentFullwidthKana = left.independentFullwidthKana && right.independentFullwidthKana
        // 肯定跨叶片的附标前必须证明紧邻的实际基字，汉字和韩文都不能接收假名附标。
        if let before = left.eastAsianLine, let after = right.eastAsianLine,
            after.leadingMark.map({ PlainHanLine.permitsFullwidthKanaMark($0, after: before.lastKana ?? 0) })
                != false
        {
            eastAsianLine = EastAsianLineEvidence(
                scripts: before.scripts.union(after.scripts),
                firstKana: before.firstKana,
                lastKana: after.lastKana,
                hasMarks: before.hasMarks || after.hasMarks
            )
        }
        else {
            eastAsianLine = nil
        }
        horizontalASCIIWhitespace = left.horizontalASCIIWhitespace && right.horizontalASCIIWhitespace
        onlyASCIITabs = left.onlyASCIITabs && right.onlyASCIITabs
    }

    /// 业务作用：为共享正文节点确认可按固定三字节宽度投影的基本统一汉字及扩展 A。
    /// 参数说明:
    /// - bytes: 已经验证为完整 UTF-8 的一个有界叶片范围。
    /// 返回：包含的每个原标量均为受支持统一汉字时为真。
    static func onlyUnifiedIdeographs(_ bytes: ArraySlice<UInt8>) -> Bool {
        unifiedIdeographContent(bytes) != nil
    }

    /// 业务作用：确认独立表情的固定原字节及 UTF-16 宽度，带变体或连接的原文仍需完整字形布局。
    /// 参数说明:
    /// - bytes: 同一叶片上完整标量之间的原字节。
    /// 返回：全部原标量均在 Unicode Emoticons 区块 U+1F600 至 U+1F64F 时为真。
    static func onlyEmoticons(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard !bytes.isEmpty, bytes.count.isMultiple(of: 4) else {
            return false
        }
        for position in stride(from: bytes.startIndex, to: bytes.endIndex, by: 4) {
            guard isEmoticon(in: bytes, at: position) else {
                return false
            }
        }
        return true
    }

    /// 业务作用：确认可分别度量的独立表情及可打印 ASCII，共用同一原文范围的两类步距证据。
    /// 参数说明:
    /// - bytes: 当前叶片上未经改写的完整 UTF-8 范围。
    /// - permitsTabs: 是否允许真实 Tab 进入单独验证的制表布局。
    /// 返回：仅允许指定的实际标量组成当前原字节时为真。
    static func onlyPrintableASCIIAndEmoticons(
        _ bytes: ArraySlice<UInt8>,
        permitsTabs: Bool = false
    ) -> Bool {
        var position = bytes.startIndex
        while position < bytes.endIndex {
            if (32...126).contains(bytes[position]) || permitsTabs && bytes[position] == 9 {
                position += 1
            }
            else if isEmoticon(in: bytes, at: position) {
                position += 4
            }
            else {
                return false
            }
        }
        return true
    }

    /// 业务作用：在两种布局来源中复用完全相同的 Unicode 区块边界。
    /// 参数说明:
    /// - bytes: 待确认的叶片片段。
    /// - position: 片段内待确认的标量起点。
    /// 返回：四个原字节完整组成已许可的独立表情时为真。
    private static func isEmoticon(in bytes: ArraySlice<UInt8>, at position: Int) -> Bool {
        guard bytes.endIndex - position >= 4, bytes[position] == 0xF0, bytes[position + 1] == 0x9F else {
            return false
        }
        let third = bytes[position + 2]
        let last = bytes[position + 3]
        return (0x80...0xBF).contains(last) && (third == 0x98 || third == 0x99 && last <= 0x8F)
    }

    /// 业务作用：确认可独立排版的预组韩文音节，避免将会参与合成的字母或相邻区块并入固定步距。
    /// 参数说明:
    /// - bytes: 同一叶片内端点已经通过 UTF-8 校验的原文。
    /// 返回：每个原标量均位于 U+AC00 至 U+D7A3 时为真。
    static func onlyHangulSyllables(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard bytes.count.isMultiple(of: 3) else {
            return false
        }
        for position in stride(from: bytes.startIndex, to: bytes.endIndex, by: 3) {
            let first = bytes[position]
            let second = bytes[position + 1]
            switch first {
            case 234 where second >= 176, 235, 236,
                237 where second < 158:
                continue
            case 237 where second == 158 && bytes[position + 2] <= 163:
                continue
            default:
                return false
            }
        }
        return true
    }

    /// 业务作用：从共享正文缓存能以单独字形排版的半角假名，浊音与半浊音组合须另行确认。
    /// 参数说明:
    /// - bytes: 在 UTF-8 标量边界截取的合法叶片原文。
    /// 返回：每个标量都在 U+FF66 至 U+FF9D 的独立字形范围时为真。
    static func onlyHalfwidthKana(_ bytes: ArraySlice<UInt8>) -> Bool {
        inspectHalfwidthKana(bytes)?.hasMarks == false
    }

    /// 业务作用：在共享叶片保留假名和单个附标的组合边界，为跨叶处复验留下原始顺序。
    /// 参数说明:
    /// - bytes: 同一叶片内的完整 UTF-8 标量范围。
    /// 返回：全为半角假名且无连续附标时返回边缘证据；起始附标仍须由外层证明其基字。
    static func inspectHalfwidthKana(_ bytes: ArraySlice<UInt8>) -> HalfwidthKanaContent? {
        guard !bytes.isEmpty, bytes.count.isMultiple(of: 3) else {
            return nil
        }
        var previousWasMark = false
        var hasMarks = false
        var startsWithMark = false
        for position in stride(from: bytes.startIndex, to: bytes.endIndex, by: 3) {
            let second = bytes[position + 1]
            let third = bytes[position + 2]
            guard bytes[position] == 239, second == 189 && third >= 166 || second == 190 && third <= 159
            else {
                return nil
            }
            let isMark = second == 190 && third >= 158
            // 两个连续附标可能形成更长字形簇，已确认的单附标步距不能给它取得快速布局资格。
            guard !isMark || !previousWasMark else {
                return nil
            }
            if isMark {
                hasMarks = true
                startsWithMark = startsWithMark || position == bytes.startIndex
            }
            previousWasMark = isMark
        }
        return HalfwidthKanaContent(
            startsWithMark: startsWithMark,
            endsWithMark: previousWasMark,
            hasMarks: hasMarks
        )
    }

    /// 业务作用：为纯平假名和片假名缓存原字节资格，附标、异体选择符与其它文字需要另行确认排版。
    /// 参数说明:
    /// - bytes: 端点已经通过 UTF-8 校验的完整叶片范围。
    /// 返回：非空且每个原标量都属于固定步距可能支持的全角假名集合时为真。
    static func onlyFullwidthKana(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard bytes.first == 227, let evidence = inspectEastAsianLine(bytes) else {
            return false
        }
        return evidence.scripts == .kana && !evidence.hasMarks
    }

    /// 业务作用：直接从不可变正文的三个实际字节取得假名原标量，避免文本重编码改变字形索引。
    /// 参数说明:
    /// - second: 首字节为 UTF-8 0xE3 的完整标量的第二个字节。
    /// - third: 同一原标量的第三个字节。
    /// 返回：已确认首字节为 0xE3 的原标量。
    static func fullwidthKanaScalar(second: UInt8, third: UInt8) -> UInt16 {
        UInt16(0x3000) | (UInt16(second & 63) << 6) | UInt16(third & 63)
    }

    /// 业务作用：缓存基本汉字、预组韩文及全角假名的实际原字节资格和附标接缝。
    /// 参数说明:
    /// - bytes: 合法 UTF-8 中完整的叶片标量。
    /// 返回：原文出现的文字类别及附标证据，分块开端的附标仍需要左侧子树复验。
    private static func inspectEastAsianLine(_ bytes: ArraySlice<UInt8>) -> EastAsianLineEvidence? {
        guard !bytes.isEmpty, bytes.count.isMultiple(of: 3) else {
            return nil
        }
        var content: EastAsianLineContent = []
        var firstKana: UInt16?
        var previousKana: UInt16?
        var hasMarks = false
        for index in stride(from: bytes.startIndex, to: bytes.endIndex, by: 3) {
            let first = bytes[index]
            let second = bytes[index + 1]
            let third = bytes[index + 2]
            if ideographContent(first: first, second: second) == false {
                content.insert(.han)
                previousKana = nil
            }
            else if first == 227 {
                let scalar = fullwidthKanaScalar(second: second, third: third)
                if PlainHanLine.isFullwidthKanaMark(scalar) {
                    // 分块内部必须有实际相邻的适配基字，孤立附标与连续附标均不交付。
                    guard
                        index == bytes.startIndex
                            || PlainHanLine.permitsFullwidthKanaMark(scalar, after: previousKana ?? 0)
                    else {
                        return nil
                    }
                    hasMarks = true
                }
                else if !PlainHanLine.usesFullwidthKana(scalar) {
                    return nil
                }
                content.insert(.kana)
                if index == bytes.startIndex {
                    firstKana = scalar
                }
                previousKana = scalar
            }
            else if (234...237).contains(first),
                PlainHanLine.isHangulSyllable(
                    UInt16(first & 15) << 12 | UInt16(second & 63) << 6 | UInt16(third & 63)
                )
            {
                content.insert(.hangul)
                previousKana = nil
            }
            else {
                return nil
            }
        }
        return EastAsianLineEvidence(
            scripts: content,
            firstKana: firstKana,
            lastKana: previousKana,
            hasMarks: hasMarks
        )
    }

    /// 业务作用：在不可变叶片缓存全汉字行的字体资格，跨节点共享时仍能确认扩展字形要求。
    /// 参数说明:
    /// - bytes: 由正文树确认完整且连续的 UTF-8 范围。
    /// 返回：非全汉字时为空，纯基本字形为假，包含扩展 A 时为真。
    private static func unifiedIdeographContent(_ bytes: ArraySlice<UInt8>) -> Bool? {
        guard bytes.count.isMultiple(of: 3) else {
            return nil
        }
        var needsExtendedFont = false
        for position in stride(from: bytes.startIndex, to: bytes.endIndex, by: 3) {
            guard let extended = ideographContent(first: bytes[position], second: bytes[position + 1]) else {
                return nil
            }
            needsExtendedFont = needsExtendedFont || extended
        }
        return needsExtendedFont
    }

    /// 业务作用：以原 UTF-8 前缀严格区分基本统一汉字、扩展 A 及夹在两者之间的其它字符。
    /// 参数说明:
    /// - first: 当前完整标量的首字节。
    /// - second: 该标量的第二字节。
    /// 返回：基本统一汉字为假，扩展 A 为真，其余为空。
    static func ideographContent(first: UInt8, second: UInt8) -> Bool? {
        if (229...233).contains(first) || (first == 228 && second >= 184) {
            return false
        }
        if (first == 227 && second >= 144) || (first == 228 && second <= 182) {
            return true
        }
        return nil
    }

    /// 业务作用：在不可变正文中固定能够复用等宽软换行证据的字母与数字范围。
    /// 参数说明:
    /// - byte: 当前正文的一个原字节。
    /// 返回：仅 ASCII 数字及大小写字母为真。
    static func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }

    /// 业务作用：以文件真实换行统计逻辑行，CRLF 不重复计算。
    /// 参数说明:
    /// - bytes: 叶片原始字节。
    /// 返回：LF、CR 与 CRLF 的总换行数。
    static func countBreaks(_ bytes: [UInt8]) -> Int {
        var result = 0
        var previous: UInt8 = 0
        for value in bytes {
            if value == 13 || (value == 10 && previous != 13) {
                result += 1
            }
            previous = value
        }
        return result
    }
}

public struct PieceTree: Sendable {
    let root: PieceNode
    public var byteCount: Int {
        root.count
    }
    public var utf16Count: Int {
        root.utf16Count
    }
    public var lineCount: Int {
        root.breaks + 1
    }

    /// 业务作用：将初始正文分块，避免后续输入复制整篇文本。
    /// 参数说明:
    /// - text: 保留原始 Unicode 标量与混合换行的正文。
    /// 返回：可廉价复制的不可变正文快照。
    public init(_ text: String = "") {
        let bytes = Array(text.utf8)
        var nodes: [PieceNode] = []
        var start = 0
        while start < bytes.count {
            var end = min(start + 4096, bytes.count)
            while end < bytes.count && (bytes[end] & 0xC0) == 0x80 {
                end -= 1
            }
            if end < bytes.count && end > start && bytes[end - 1] == 13 && bytes[end] == 10 {
                end -= 1
            }
            nodes.append(PieceNode(bytes: Array(bytes[start..<end])))
            start = end
        }
        if nodes.isEmpty {
            nodes = [PieceNode(bytes: [])]
        }
        while nodes.count > 1 {
            var level: [PieceNode] = []
            for i in stride(from: 0, to: nodes.count, by: 2) {
                level.append(i + 1 < nodes.count ? PieceNode(left: nodes[i], right: nodes[i + 1]) : nodes[i])
            }
            nodes = level
        }
        root = nodes[0]
    }

    /// 业务作用：包装已完成结构共享的根节点。
    /// 参数说明:
    /// - root: 新快照的不可变根。
    /// 返回：正文快照，不产生复制。
    init(root: PieceNode) {
        self.root = root
    }

    /// 业务作用：只提取指定快照范围，供行排版、编码与搜索读取。
    /// 参数说明:
    /// - range: 有界 UTF-8 范围；省略时读取全文。
    /// 返回：原字节序列，不执行 Unicode 归一化。
    public func bytes(in range: ByteRange? = nil) -> [UInt8] {
        let range = range ?? ByteRange(0, byteCount)
        guard range.lower >= 0, range.upper <= byteCount, range.lower <= range.upper else {
            return []
        }
        var result: [UInt8] = []
        result.reserveCapacity(range.count)
        Self.collect(root, offset: 0, range: range, into: &result)
        return result
    }

    /// 业务作用：向文本服务提供指定范围的只读文字。
    /// 参数说明:
    /// - range: 已验证的 UTF-8 范围。
    /// 返回：正文副本，仅在显式读取范围时建立。
    public func text(in range: ByteRange? = nil) -> String {
        String(decoding: bytes(in: range), as: UTF8.self)
    }

    /// 业务作用：阻止系统坐标切开 UTF-8 多字节序列。
    /// 参数说明:
    /// - offset: 待校验的字节位置。
    /// 返回：仅合法标量边界为真。
    public func isBoundary(_ offset: Int) -> Bool {
        guard offset >= 0 && offset <= byteCount else {
            return false
        }
        return offset == byteCount
            || byte(at: offset).map {
                ($0 & 0xC0) != 0x80
            } == true
    }

    /// 业务作用：通过树索引访问单字节，不展开全文。
    /// 参数说明:
    /// - offset: 文档内字节位置。
    /// 返回：越界时为空。
    public func byte(at offset: Int) -> UInt8? {
        guard offset >= 0 && offset < byteCount else {
            return nil
        }
        var node = root
        var index = offset
        while let left = node.left, let right = node.right {
            if index < left.count {
                node = left
            }
            else {
                index -= left.count
                node = right
            }
        }
        return node.bytes[index]
    }

    /// 业务作用：在编辑前快照上替换一段正文，保留未修改子树。
    /// 参数说明:
    /// - range: 被替换的合法标量范围。
    /// - text: 要插入的合法文本。
    /// 返回：新正文；非法范围不改变旧快照。
    public func replacing(_ range: ByteRange, with text: String) throws -> PieceTree {
        guard range.lower <= range.upper, isBoundary(range.lower), isBoundary(range.upper) else {
            throw NateError.invalidRange
        }
        let (before, tail) = Self.split(root, at: range.lower)
        let (_, after) = Self.split(tail, at: range.count)
        return PieceTree(root: Self.join(Self.join(before, PieceTree(text).root), after))
    }

    /// 业务作用：从原快照共享完整子树，只构造保留的边界字节，不为被丢弃正文重建节点。
    /// 参数说明:
    /// - range: 原快照中的完整 UTF-8 标量范围。
    /// 返回：只切分边界叶片的新树；非法范围拒绝，原快照保持不变。
    public func slicing(_ range: ByteRange) throws -> PieceTree {
        // 只有完整标量范围才能进入共享树，非法字节边界不能污染后续坐标及保存内容。
        guard range.lower <= range.upper, isBoundary(range.lower), isBoundary(range.upper) else {
            throw NateError.invalidRange
        }
        return PieceTree(root: Self.selectedNode(root, range: range))
    }

    /// 业务作用：大段重排逐块验证真实字节，摘要相同不能代替完整复验，取消可在读取边界停止。
    /// 参数说明:
    /// - other: 需要比较的不可变正文片段。
    /// - permit: 当前仍有时间和权限继续验证的资格。
    /// 返回：全部字节相同时为真，不同则为假；取消或失权不返回未经完成的相等结论。
    public func byteEqual(to other: PieceTree, permit: @Sendable () -> Bool) throws -> Bool {
        try Task.checkCancellation()
        guard permit() else {
            throw CancellationError()
        }
        if root === other.root {
            return true
        }
        guard byteCount == other.byteCount, root.contentFingerprint == other.root.contentFingerprint else {
            return false
        }
        for start in stride(from: 0, to: byteCount, by: 8192) {
            try Task.checkCancellation()
            guard permit() else {
                throw CancellationError()
            }
            let range = ByteRange(start, min(byteCount, start + 8192))
            guard bytes(in: range) == other.bytes(in: range) else {
                return false
            }
        }
        return true
    }

    /// 业务作用：准确判断磁盘保存点，避免 Swift 规范等价比较掩盖字节变化。
    /// 参数说明:
    /// - other: 要比较的已持久化快照。
    /// 返回：长度与每个字节相等，或共享同一根时为真。
    public func byteEqual(to other: PieceTree) -> Bool {
        if root === other.root {
            return true
        }
        // 不同指纹可立即证明有变化；相同指纹仍逐字节复验，碰撞不能清除待保存状态。
        guard byteCount == other.byteCount, root.contentFingerprint == other.root.contentFingerprint else {
            return false
        }
        for start in stride(from: 0, to: byteCount, by: 8192) {
            let range = ByteRange(start, min(start + 8192, byteCount))
            if bytes(in: range) != other.bytes(in: range) {
                return false
            }
        }
        return true
    }

    /// 业务作用：只访问与读取范围相交的叶片。
    /// 参数说明:
    /// - node: 当前子树。
    /// - offset: 子树在全文中的起点。
    /// - range: 读取范围。
    /// - result: 汇集的原字节。
    /// 返回：向目标追加范围内字节。
    private static func collect(_ node: PieceNode, offset: Int, range: ByteRange, into result: inout [UInt8])
    {
        guard offset < range.upper, offset + node.count > range.lower else {
            return
        }
        if let left = node.left, let right = node.right {
            collect(left, offset: offset, range: range, into: &result)
            collect(right, offset: offset + left.count, range: range, into: &result)
        }
        else {
            result.append(
                contentsOf: node.bytes[max(0, range.lower - offset)..<min(node.count, range.upper - offset)]
            )
        }
    }

    /// 业务作用：通过路径复制拆分正文，历史仍持有原节点。
    /// 参数说明:
    /// - node: 待拆分子树。
    /// - at: 子树内合法字节边界。
    /// 返回：前后两棵不可变子树。
    private static func split(_ node: PieceNode, at: Int) -> (PieceNode, PieceNode) {
        if at <= 0 {
            return (PieceNode(bytes: []), node)
        }
        if at >= node.count {
            return (node, PieceNode(bytes: []))
        }
        guard let left = node.left, let right = node.right else {
            return (PieceNode(bytes: Array(node.bytes[..<at])), PieceNode(bytes: Array(node.bytes[at...])))
        }
        if at < left.count {
            let (a, b) = split(left, at: at)
            return (a, join(b, right))
        }
        let (a, b) = split(right, at: at - left.count)
        return (join(left, a), b)
    }

    /// 业务作用：维持树高平衡，使局部输入和坐标查询不退化为线性遍历。
    /// 参数说明:
    /// - left: 前段子树。
    /// - right: 后段子树。
    /// 返回：保持正文顺序的平衡树。
    static func join(_ left: PieceNode, _ right: PieceNode) -> PieceNode {
        if left.count == 0 {
            return right
        }
        if right.count == 0 {
            return left
        }
        if left.height > right.height + 1, let a = left.left, let b = left.right {
            if a.height >= b.height {
                return PieceNode(left: a, right: join(b, right))
            }
            if let c = b.left, let d = b.right {
                return PieceNode(left: join(a, c), right: join(d, right))
            }
        }
        if right.height > left.height + 1, let a = right.left, let b = right.right {
            if b.height >= a.height {
                return PieceNode(left: join(left, a), right: b)
            }
            if let c = a.left, let d = a.right {
                return PieceNode(left: join(left, c), right: join(d, b))
            }
        }
        return PieceNode(left: left, right: right)
    }
}

extension PieceTree {
    /// 业务作用：完整子树直接共享，只构造保留范围的边界片段，避免为被丢弃的正文计算节点元数据。
    /// 参数说明:
    /// - node: 当前固定原文中的完整子树。
    /// - range: 已确认位于子树内的 UTF-8 标量范围。
    /// 返回：保留完整原字节、索引和树高约束的子树；空范围只建立空叶片。
    private static func selectedNode(_ node: PieceNode, range: ByteRange) -> PieceNode {
        if range.isEmpty {
            return PieceNode(bytes: [])
        }
        if range.lower == 0, range.upper == node.count {
            return node
        }
        guard let left = node.left, let right = node.right else {
            return PieceNode(bytes: Array(node.bytes[range.lower..<range.upper]))
        }
        if range.upper <= left.count {
            return selectedNode(left, range: range)
        }
        if range.lower >= left.count {
            return selectedNode(
                right,
                range: ByteRange(range.lower - left.count, range.upper - left.count)
            )
        }
        return join(
            selectedNode(left, range: ByteRange(range.lower, left.count)),
            selectedNode(right, range: ByteRange(0, range.upper - left.count))
        )
    }
}
