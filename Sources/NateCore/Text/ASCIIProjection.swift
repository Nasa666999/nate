import Foundation

extension PieceTree {
    /// 业务作用：通过不可变子树证据确认等宽原生视口是否只包含独立可打印 ASCII，不展开超长逻辑行。
    /// 参数说明:
    /// - range: 同一正文上的完整 UTF-8 原字节范围。
    /// 返回：范围合法且每字节均为 U+0020 至 U+007E 时为真；Tab、控制、非 ASCII 或非法端点均为假。
    public func isPrintableASCII(in range: ByteRange) -> Bool {
        containsOnly(in: range, cached: \.printableASCII) { bytes in
            bytes.allSatisfy { (32...126).contains($0) }
        }
    }

    /// 业务作用：用共享正文的不可变证据确认长行只含 ASCII 字母与数字，可按实际原生字符断行投影视口。
    /// 参数说明:
    /// - range: 同一正文上的完整原字节范围。
    /// 返回：范围合法且全部为独立 ASCII 字母或数字时为真。
    public func isAlphanumericASCII(in range: ByteRange) -> Bool {
        containsOnly(in: range, cached: \.alphanumericASCII) { bytes in
            bytes.allSatisfy(PieceNode.isASCIIAlphanumeric)
        }
    }

    /// 业务作用：为只有水平空白的尾部复用共享正文证据，不逐字读取不影响断行的超长后缀。
    /// 参数说明:
    /// - range: 同一不可变正文的完整 UTF-8 原字节范围。
    /// 返回：范围只包含 ASCII 空格或真实 Tab 时为真。
    func isHorizontalASCIIWhitespace(in range: ByteRange) -> Bool {
        containsOnly(in: range, cached: \.horizontalASCIIWhitespace) { bytes in
            bytes.allSatisfy { $0 == 9 || $0 == 32 }
        }
    }

    /// 业务作用：只含真实 Tab 的逻辑行按固定列宽定位，不分配逐块停靠记录。
    /// 参数说明:
    /// - range: 同一不可变正文中排除实际行尾的原字节范围。
    /// 返回：完整范围只包含真实 Tab 时为真。
    func containsOnlyASCIITabs(in range: ByteRange) -> Bool {
        containsOnly(in: range, cached: \.onlyASCIITabs) { bytes in
            bytes.allSatisfy { $0 == 9 }
        }
    }

    /// 业务作用：统一汉字的有界窗口可用已确认子树取得完整固定字节宽度。
    /// 参数说明:
    /// - range: 同一正文上落在完整 UTF-8 标量边缘的范围。
    /// 返回：所有原标量属于基本统一汉字或扩展 A 时为真。
    func containsOnlyUnifiedIdeographs(in range: ByteRange) -> Bool {
        containsOnly(in: range, cached: \.unifiedIdeographs, leafMatches: PieceNode.onlyUnifiedIdeographs)
    }

    /// 业务作用：复用共享子树验证纯预组韩文行，无需逐字读取已验证的长行前缀。
    /// 参数说明:
    /// - range: 当前正文上的完整原字节范围。
    /// 返回：范围合法且每个原标量均为预组韩文音节时为真。
    public func containsOnlyHangulSyllables(in range: ByteRange) -> Bool {
        containsOnly(in: range, cached: \.hangulSyllables, leafMatches: PieceNode.onlyHangulSyllables)
    }

    /// 业务作用：复用正文子树证明横向表情布局所需的完整独立标量，不展开超长前缀。
    /// 参数说明:
    /// - range: 当前正文上的非空 UTF-8 范围，两端必须是完整标量边界。
    /// 返回：区间中的每个原标量都属于 Unicode Emoticons 区块时为真。
    public func containsOnlyEmoticons(in range: ByteRange) -> Bool {
        !range.isEmpty
            && containsOnly(in: range, cached: \.independentEmoticons, leafMatches: PieceNode.onlyEmoticons)
    }

    /// 业务作用：由正文共享节点证明超长行只含具有完整基字和肤色配对的实际原始字形。
    /// 参数说明:
    /// - range: 当前正文排除物理行尾的完整原字节区间。
    /// 返回：开始于已支持的基字、结束于它所属的修饰符且各对完整时为真。
    public func containsOnlyEmoticonSkinTones(in range: ByteRange) -> Bool {
        guard range.lower >= 0, range.upper > range.lower, range.upper <= byteCount,
            range.count.isMultiple(of: 8), byte(at: range.lower) == 0xF0,
            let slice = try? slicing(range),
            let evidence = slice.root.emoticonSkinTone
        else {
            return false
        }
        return slice.utf16Count == range.count / 2
            && !evidence.startsWithModifier && evidence.baseCount == range.count / 8
    }

    /// 业务作用：在线路由选择前确认可打印 ASCII 与完整肤色表情的原文范围可共享两类字距。
    /// 参数说明:
    /// - range: 排除物理换行符的完整逻辑行原字节。
    /// 返回：两类字形均出现、至少一个真实肤色组合且不存在未确认原文时为真。
    public func containsPrintableASCIIAndSkinToneEmoticons(in range: ByteRange) -> Bool {
        guard !range.isEmpty, let slice = try? slicing(range),
            let evidence = slice.root.emoticonSkinTone, !evidence.startsWithModifier, !evidence.containsTab
        else {
            return false
        }
        // 一字节的 ASCII 与四字节表情可由原 UTF-16 总数直接分开，修饰符占字节但不增加字形列。
        let asciiCount = slice.utf16Count * 2 - slice.byteCount
        let unicodeScalars = (slice.byteCount - asciiCount) / 4
        return asciiCount > 0 && evidence.baseCount < unicodeScalars
    }

    /// 业务作用：真实 Tab 与完整肤色组合同行时，在选择字体和稀疏制表索引前确认完整原文资格。
    /// 参数说明:
    /// - range: 不含实际物理换行符的非空原文范围。
    /// 返回：只含可打印 ASCII、真实 Tab 与已允许表情，且确实含 Tab 和完整肤色组合时为真。
    public func containsTabbedSkinToneEmoticons(in range: ByteRange) -> Bool {
        guard !range.isEmpty, let slice = try? slicing(range),
            let evidence = slice.root.emoticonSkinTone, !evidence.startsWithModifier, evidence.containsTab
        else {
            return false
        }
        let singleBytes = slice.utf16Count * 2 - slice.byteCount
        return evidence.baseCount < (slice.byteCount - singleBytes) / 4
    }

    /// 业务作用：以共享正文节点证明混排长行只包含两种已知原始宽度的标量。
    /// 参数说明:
    /// - range: 当前正文的非空 UTF-8 范围，两端必须是完整标量边界。
    /// 返回：完整范围仅包含可打印 ASCII 与 U+1F600 至 U+1F64F 时为真。
    public func containsOnlyPrintableASCIIAndEmoticons(in range: ByteRange) -> Bool {
        !range.isEmpty
            && containsOnly(
                in: range,
                cached: \.printableASCIIAndEmoticons,
                leafMatches: { PieceNode.onlyPrintableASCIIAndEmoticons($0) }
            )
    }

    /// 业务作用：为真实制表混排确认整条原文，只有包含表情与 Tab 的合格行才进入后台测量。
    /// 参数说明:
    /// - range: 当前快照中的完整逻辑行原字节。
    /// 返回：实际含表情和 Tab，且其它原文仅包含可打印 ASCII 时为真。
    public func containsOnlyTabbedEmoticonText(in range: ByteRange) -> Bool {
        guard !range.isEmpty, let start = utf16Offset(byte: range.lower),
            let end = utf16Offset(byte: range.upper),
            end >= start, range.count > end - start
        else {
            return false
        }
        return containsOnly(in: range, cached: \.printableASCIIEmoticonsAndTabs) {
            PieceNode.onlyPrintableASCIIAndEmoticons($0, permitsTabs: true)
        } && !containsOnlyPrintableASCIIAndEmoticons(in: range)
    }

    /// 业务作用：复用共享子树验证完整范围内的独立半角假名，为当前字体选择正确的原生步距。
    /// 参数说明:
    /// - range: 当前正文上两个原标量之间的完整范围。
    /// 返回：范围非空且全部为 U+FF66 至 U+FF9D 时为真。
    public func containsOnlyHalfwidthKana(in range: ByteRange) -> Bool {
        !range.isEmpty && containsOnly(in: range, cached: \.independentHalfwidthKana,
                                       leafMatches: PieceNode.onlyHalfwidthKana)
    }

    /// 业务作用：从共享正文判断半角假名单附标是否能沿真实基字成组，供布局选择实际字体和容器。
    /// 参数说明:
    /// - range: 排除物理行尾的完整原字节范围。
    /// 返回：只包含半角假名及与基字配对的单附标，且确实含附标时为真。
    public func containsHalfwidthKanaMarks(in range: ByteRange) -> Bool {
        guard let slice = try? slicing(range), let evidence = slice.root.halfwidthKanaContent else {
            return false
        }
        return evidence.hasMarks && !evidence.startsWithMark
    }

    /// 业务作用：在选择原生行宽和断点模型前复用纯全角假名的不可变正文证据。
    /// 参数说明:
    /// - range: 排除物理行尾的完整原字节范围。
    /// 返回：完整非空范围内的标量均属于受支持的平假名、片假名和长音符时为真。
    public func containsOnlyFullwidthKana(in range: ByteRange) -> Bool {
        !range.isEmpty
            && containsOnly(in: range, cached: \.independentFullwidthKana, leafMatches: PieceNode.onlyFullwidthKana)
    }

    /// 业务作用：复用共享正文的全角分解组合证据，供原生软换行测量选择正确的步距。
    /// 参数说明:
    /// - range: 排除物理行尾的完整原字节范围。
    /// 返回：整个范围满足全角假名布局且含有效单附标时为真。
    public func containsFullwidthKanaMarks(in range: ByteRange) -> Bool {
        guard let slice = try? slicing(range), let evidence = slice.root.eastAsianLine else {
            return false
        }
        return evidence.scripts == .kana && evidence.hasMarks && evidence.leadingMark == nil
    }

    /// 业务作用：在选择混排字体前读取共享正文的实际汉字和假名资格。
    /// 参数说明:
    /// - range: 排除真实结束符的完整物理行范围。
    /// 返回：仅包含基本汉字与全角假名且两者均出现时为真。只需重新确认切片的边界叶片。
    public func containsHanAndKana(in range: ByteRange) -> Bool {
        kanaCompanion(in: range) == .han
    }

    /// 业务作用：从共享正文验证全角假名混排的文字组合，无需读取完整超长行。
    /// 参数说明:
    /// - range: 排除原物理结束符的完整正文范围。
    /// - requiringMarks: 为真时要求至少一个已确认的完整分解假名，为假时要求全部假名独立。
    /// 返回：与全角假名共同出现的唯一文字；范围或分解组合证据不足时为空。
    public func kanaCompanion(in range: ByteRange, requiringMarks: Bool = false) -> PlainHanLine
        .KanaCompanion?
    {
        guard range.lower >= 0, range.lower < range.upper, range.upper <= byteCount,
            let slice = try? slicing(range), let evidence = slice.root.eastAsianLine,
            evidence.hasMarks == requiringMarks, evidence.leadingMark == nil
        else {
            return nil
        }
        if evidence.scripts == [.han, .kana] {
            return .han
        }
        if evidence.scripts == [.hangul, .kana] {
            return .hangul
        }
        return nil
    }

    /// 业务作用：验证查询只访问真实标量之间的原字节范围。
    /// 参数说明:
    /// - range: 调用方提供的绝对原字节范围。
    /// - cached: 当前字符类别在共享节点中的完整证据。
    /// - leafMatches: 部分覆盖时用于复验原标量类别的有界叶片查询。
    /// 返回：范围及全部包含标量属于该类别时为真。
    private func containsOnly(
        in range: ByteRange,
        cached: KeyPath<PieceNode, Bool>,
        leafMatches: (ArraySlice<UInt8>) -> Bool
    ) -> Bool {
        guard range.lower >= 0, range.upper >= range.lower, range.upper <= byteCount,
            isBoundary(range.lower), isBoundary(range.upper)
        else {
            return false
        }
        return Self.matches(
            root,
            lower: range.lower,
            upper: range.upper,
            cached: cached,
            leafMatches: leafMatches
        )
    }

    /// 业务作用：完整子树复用既有字符证据，仅在范围边缘扫描有界叶片，局部编辑不会触发全行重扫。
    /// 参数说明:
    /// - node: 当前不可变子树。
    /// - lower: 已验证的子树内起点。
    /// - upper: 已验证的子树内终点。
    /// - cached: 当前字符类别在共享节点中已经完整检查的结果。
    /// - leafMatches: 部分覆盖时用于复验原标量类别的有界叶片查询。
    /// 返回：所有实际覆盖的原标量满足类别时为真，不读取无关正文。
    private static func matches(
        _ node: PieceNode,
        lower: Int,
        upper: Int,
        cached: KeyPath<PieceNode, Bool>,
        leafMatches: (ArraySlice<UInt8>) -> Bool
    ) -> Bool {
        if lower == upper || node[keyPath: cached] {
            return true
        }
        if lower == 0 && upper == node.count {
            return false
        }
        if let left = node.left, let right = node.right {
            let before =
                lower >= left.count
                || matches(
                    left,
                    lower: lower,
                    upper: min(upper, left.count),
                    cached: cached,
                    leafMatches: leafMatches
                )
            guard before else {
                return false
            }
            return upper <= left.count
                || matches(
                    right,
                    lower: max(0, lower - left.count),
                    upper: upper - left.count,
                    cached: cached,
                    leafMatches: leafMatches
                )
        }
        return leafMatches(node.bytes[lower..<upper])
    }
}
