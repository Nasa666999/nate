import AppKit
import NateCore

struct ArabicSoftWrapIndex: Sendable {
    struct Row: Sendable {
        let upper: Int
        let leading: CGFloat
        let trailing: CGFloat
    }

    let range: ByteRange
    let characterCount: Int
    let width: CGFloat
    let height: CGFloat
    let rowHeight: CGFloat
    let rows: [Row]
    let hasMixedDirection: Bool
    private let top: CGFloat
    private let pitch: CGFloat
    private let identity: UUID
    private static let maximumRows = 1_048_576

    /// 业务作用：从实际 TextKit 布局发布超长阿拉伯文的完整软换行索引，照顾连写、附标和尾随空格。
    /// 参数说明:
    /// - snapshot: 当前不可变正文及修订。
    /// - range: 原始物理行正文范围。
    /// - boundaries: 同一正文中经确认的原文空格边界。
    /// - hasMixedDirection: 原物理行包含经确认的拉丁字串和数字。
    /// - deadline: 原文确认、原生排版与接缝复验共用的截止。
    /// - layout: 使用当前字体、方向和容器排版有界窗口的实际 TextKit 调用。
    /// 返回：完整视觉行及原文定位；原文、时间及接缝证据不足时不交付部分索引。
    @MainActor
    static func measure(
        snapshot: DocumentSnapshot,
        range: ByteRange,
        boundaries: [ArabicLineIndex.Boundary],
        hasMixedDirection: Bool = false,
        deadline: ContinuousClock.Instant,
        layout: (ByteRange) -> LineLayout
    ) async throws -> Self? {
        guard boundaries.first?.byte == range.lower, let end = boundaries.last, end.byte == range.upper,
            let origin = snapshot.text.utf16Offset(byte: range.lower)
        else {
            return nil
        }
        var records: [Row] = []
        var width: CGFloat = 0
        var baseline: (top: CGFloat, pitch: CGFloat, height: CGFloat, bottom: CGFloat)?
        var before = 0
        var next = 1
        var overlap = 0
        var previous: LineLayout?
        var previousStart = 0
        while before < end.character {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw NateError.message("超长阿拉伯文原生软换行超过五秒预算。")
            }
            while next < boundaries.count - 1, boundaries[next].character - before < 2048 {
                next += 1
            }
            let cut = boundaries[next]
            guard cut.character - before <= EditorNativeLayoutPolicy.maximumWindowCharacters,
                let a = snapshot.text.byteOffset(utf16: origin + before), cut.byte > a,
                cut.byte - a <= EditorNativeLayoutPolicy.maximumParagraphBytes
            else {
                return nil
            }
            let native = autoreleasepool {
                layout(ByteRange(a, cut.byte))
            }
            guard native.unavailableReason == nil, let first = native.nativeLines.first,
                let last = native.nativeLines.last, first.lower == 0, last.upper == cut.character - before
            else {
                return nil
            }
            let terminal = cut.byte == range.upper
            // 片段末行可能还有后续整形或断点，原文未结束时留给下一块重排。
            let complete = native.nativeLines.count - (terminal ? 0 : 1)
            var nextStart = 0
            if !terminal {
                nextStart = max(0, complete - 2)
                // 容器过窄时一个连写词可能跨多条视觉行。下一片段从词前的真实断点恢复字形。
                while nextStart > 0,
                    !Self.hasStableStart(
                        in: snapshot.text,
                        at: origin + before + native.nativeLines[nextStart].lower,
                        mixed: hasMixedDirection
                    )
                {
                    nextStart -= 1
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
            var lower = 0
            for (index, row) in native.nativeLines.prefix(complete).enumerated() {
                let leading = row.caret(at: row.lower).minX
                let trailing = row.caret(at: row.upper).minX
                guard row.lower == lower, row.upper > row.lower, leading.isFinite, trailing.isFinite,
                    hasMixedDirection || leading >= trailing,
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
                        records[records.count - overlap + index].upper == before + row.upper
                    else {
                        return nil
                    }
                }
                else {
                    records.append(
                        Row(
                            upper: before + row.upper,
                            leading: leading,
                            trailing: trailing
                        )
                    )
                }
            }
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
            throw NateError.message("超长阿拉伯文原生软换行超过五秒预算。")
        }
        guard let baseline, records.last?.upper == end.character else {
            return nil
        }
        return Self(
            range: range,
            characterCount: end.character,
            width: width,
            height: max(
                20,
                baseline.top + CGFloat(records.count - 1) * baseline.pitch + baseline.height + baseline.bottom
            ),
            rowHeight: baseline.height,
            rows: records,
            hasMixedDirection: hasMixedDirection,
            top: baseline.top,
            pitch: baseline.pitch,
            identity: snapshot.text.sourceIdentity
        )
    }

    /// 业务作用：确定原生断点能否让后继窗口从完整连写词开始。
    /// 参数说明:
    /// - text: 同一物理行所属的原始正文。
    /// - character: 原文中实际的 UTF-16 断点。
    /// 返回：断点前紧接实际普通空格时为真。
    static func followsSpace(in text: PieceTree, at character: Int) -> Bool {
        guard let byte = text.byteOffset(utf16: character), byte > 0 else {
            return false
        }
        return text.byte(at: byte - 1) == 32
    }

    /// 业务作用：软换行裁剪从实际强字母开始，保留前置数字依赖的原文字母方向。
    /// 参数说明:
    /// - text: 当前完整物理行所属的原始正文。
    /// - character: 当前视觉行的真实 UTF-16 起点。
    /// - mixed: 原物理行是否有需要强方向上下文的拉丁字串或数字。
    /// 返回：此原文起点能够单独接续排版时为真。
    static func hasStableStart(in text: PieceTree, at character: Int, mixed: Bool) -> Bool {
        guard followsSpace(in: text, at: character) else {
            return false
        }
        guard mixed else {
            return true
        }
        // 数字与空格依赖此前的强方向，候选片段要保留它们原本的字母上下文。
        guard let byte = text.byteOffset(utf16: character), let first = text.byte(at: byte) else {
            return false
        }
        if (65...90).contains(first) || (97...122).contains(first) {
            return true
        }
        guard (216...217).contains(first), let second = text.byte(at: byte + 1) else {
            return false
        }
        let scalar = UInt16(first & 31) << 6 | UInt16(second & 63)
        return ArabicLineIndex.isStrongArabicLetter(scalar)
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
