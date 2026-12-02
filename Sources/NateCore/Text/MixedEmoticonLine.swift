public struct MixedEmoticonLine: Sendable {
    private let text: PieceTree
    private let origin: Int
    private let asciiAdvance: Double
    private let emoticonAdvance: Double
    private let containsSkinTones: Bool
    public let characterCount: Int
    public let width: Double

    /// 业务作用：固定具有可打印 ASCII 与完整表情的逻辑行，以两类实际字距共享原字节坐标。
    /// 参数说明:
    /// - text: 当前不可变正文。
    /// - range: 排除物理行结束符的完整正文范围。
    /// - asciiAdvance: 调用方已确认的 ASCII 单字形步距。
    /// - emoticonAdvance: 调用方已确认的完整彩色表情步距。
    /// - permitsSkinTones: 实际字体已验证完整肤色字形时允许该类原文。
    /// 返回：两类字形均出现且只含已确认原文时提供索引，无效步距或未确认修饰符返回空。
    public init?(
        text: PieceTree,
        range: ByteRange,
        asciiAdvance: Double,
        emoticonAdvance: Double,
        permitsSkinTones: Bool = false
    ) {
        guard asciiAdvance.isFinite, asciiAdvance > 0, emoticonAdvance.isFinite, emoticonAdvance > 0,
            !range.isEmpty, let body = try? text.slicing(range),
            let evidence = body.root.emoticonSkinTone, !evidence.startsWithModifier
        else {
            return nil
        }
        let ascii = body.utf16Count * 2 - body.byteCount
        let faces = evidence.baseCount
        let containsSkinTones = faces < (body.byteCount - ascii) / 4
        // 只有原始组合覆盖当前实际字体的证明时，才把额外修饰符计为同一显示字形。
        guard ascii > 0, faces > 0, permitsSkinTones || !containsSkinTones else {
            return nil
        }
        let width = Double(ascii) * asciiAdvance + Double(faces) * emoticonAdvance
        guard width.isFinite else {
            return nil
        }
        self.text = body
        origin = range.lower
        self.asciiAdvance = asciiAdvance
        self.emoticonAdvance = emoticonAdvance
        self.containsSkinTones = containsSkinTones
        characterCount = body.utf16Count
        self.width = width
    }

    /// 业务作用：在同一不可变正文把排版端点变回 UTF-8 原字节，避免远处窗口切开修饰符。
    /// 参数说明:
    /// - character: 逻辑行首起算的原 UTF-16 位置。
    /// 返回：完整字形之间的绝对字节端点，代理项内、修饰符开始处或行外位置为空。
    public func byte(at character: Int) -> Int? {
        guard let local = text.byteOffset(utf16: character), !isModifier(at: local) else {
            return nil
        }
        return origin + local
    }

    /// 业务作用：混排裁剪使用完整字形两端，ASCII 保持自身字节位置，肤色内部只收束至基字或簇尾。
    /// 参数说明:
    /// - character: 逻辑行首起算的原 UTF-16 位置。
    /// - forward: 为真时收束到完整字形之后。
    /// 返回：本行有效字形端点，越界位置收束到行首尾。
    public func boundary(at character: Int, forward: Bool) -> Int {
        let offset = min(characterCount, max(0, character))
        if let local = text.byteOffset(utf16: offset) {
            return isModifier(at: local) ? (forward ? offset + 2 : offset - 2) : offset
        }
        // 代理项内的唯一可达位置位于同一个四字节标量的两半之间。
        guard let scalar = text.byteOffset(utf16: offset - 1) else {
            return offset
        }
        if isModifier(at: scalar) {
            return forward ? offset + 1 : offset - 3
        }
        if !forward {
            return offset - 1
        }
        return isModifier(at: scalar + 4) ? offset + 3 : offset + 1
    }

    /// 业务作用：为裁剪及横向平移读取完整字形之前的真实混排宽度。
    /// 参数说明:
    /// - character: 逻辑行首起算的合法 UTF-16 端点。
    /// 返回：从真实行首到该字形端点的距离，簇内或越界位置为空。
    public func distance(to character: Int) -> Double? {
        guard let end = byte(at: character) else {
            return nil
        }
        let byte = end - origin
        let ascii = character * 2 - byte
        let faces = containsSkinTones ? baseCount(before: byte) : (byte - ascii) / 4
        return Double(ascii) * asciiAdvance + Double(faces) * emoticonAdvance
    }

    /// 业务作用：沿已确认节点查找远端真实字形，只展开最终有界叶片。
    /// 参数说明:
    /// - x: 相对逻辑行起点的实际横向距离。
    /// 返回：不越过该像素位置的合法原 UTF-16 端点，非有限坐标为空。
    public func character(atOrBefore x: Double) -> Int? {
        guard x.isFinite else {
            return nil
        }
        if x >= width {
            return characterCount
        }
        var remaining = max(0, x)
        var prefix = 0
        var node = text.root
        while let left = node.left, let right = node.right {
            let leftWidth = distance(in: left)
            // 两侧同一宽度可能相接在肤色内部，等距时必须进入后半并跳过该修饰符。
            if remaining < leftWidth {
                node = left
            }
            else {
                remaining -= leftWidth
                prefix += left.utf16Count
                node = right
            }
        }
        var cursor = 0
        while cursor < node.count {
            let face = node.bytes[cursor] == 0xF0
            let modifier = face && node.bytes[cursor + 2] == EmoticonSkinTone.modifierThirdByte
            let step = face ? (modifier ? 0 : emoticonAdvance) : asciiAdvance
            if remaining < step {
                break
            }
            remaining -= step
            cursor += face ? 4 : 1
            prefix += face ? 2 : 1
        }
        return prefix
    }

    /// 业务作用：用已验证节点上的基字数及原坐标长度消费完整前缀的像素宽度。
    /// 参数说明:
    /// - node: 当前混排证据树的共享节点。
    /// 返回：包含 ASCII 和完整表情的实际宽度，跨节点修饰符不额外增加宽度。
    private func distance(in node: PieceNode) -> Double {
        let ascii = node.utf16Count * 2 - node.count
        return Double(ascii) * asciiAdvance + Double(node.emoticonSkinTone?.baseCount ?? 0) * emoticonAdvance
    }

    /// 业务作用：取得尚未显示的正文前缀包含的完整表情数量，按聚合证据跳过之前的节点。
    /// 参数说明:
    /// - end: 当前索引内一个完整字形之前的相对字节端点。
    /// 返回：从行首至该端点的表情数，ASCII 与肤色修饰符不计入。
    private func baseCount(before end: Int) -> Int {
        var remaining = end
        var count = 0
        var node = text.root
        while let left = node.left, let right = node.right {
            if remaining < left.count {
                node = left
            }
            else {
                remaining -= left.count
                count += left.emoticonSkinTone?.baseCount ?? 0
                node = right
            }
        }
        if remaining == node.count {
            return count + (node.emoticonSkinTone?.baseCount ?? 0)
        }
        var cursor = 0
        while cursor < remaining {
            if node.bytes[cursor] == 0xF0 {
                if node.bytes[cursor + 2] != EmoticonSkinTone.modifierThirdByte {
                    count += 1
                }
                cursor += 4
            }
            else {
                cursor += 1
            }
        }
        return count
    }

    /// 业务作用：从已确认原文识别仍属于前一完整字形的肤色修饰符。
    /// 参数说明:
    /// - byte: 当前逻辑行内的相对标量字节或行尾。
    /// 返回：当前位置需要向所属整簇收束时为真。
    private func isModifier(at byte: Int) -> Bool {
        containsSkinTones && text.byte(at: byte) == 0xF0
            && text.byte(at: byte + 2) == EmoticonSkinTone.modifierThirdByte
    }
}
