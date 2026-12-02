import Foundation

public struct TextComparisonInlineRanges: Sendable {
    public let original: [ByteRange]
    public let revised: [ByteRange]
    public let includesEveryPairedLine: Bool
}

extension TextComparison {
    /// 业务作用：只在逐行差异的对应行内计算最短原字节字形增删，用于比整行背景更精确的强调。
    /// 参数说明:
    /// - original: 建立本次逐行差异的原左侧不变正文。
    /// - revised: 建立本次逐行差异的原右侧不变正文。
    /// - deadline: 行内强调完整工作的共同截止。
    /// - permit: 当前比较请求仍持有的计算权限。
    /// 返回：准确而不拆字形簇的当前高亮范围。超量行保留逐行差异并报告其行内强调受限。
    public func inlineRanges(
        original: PieceTree,
        revised: PieceTree,
        deadline: ContinuousClock.Instant,
        permit: @Sendable () -> Bool = { true }
    ) throws -> TextComparisonInlineRanges {
        var old: [ByteRange] = []
        var new: [ByteRange] = []
        var remaining = 2_000_000
        var coversEveryPair = true
        for hunk in hunks {
            guard hunk.originalLines.upperBound <= original.lineCount,
                hunk.revisedLines.upperBound <= revised.lineCount
            else {
                throw NateError.message("行内差异缺少原物理行范围。")
            }
            for (a, b) in zip(hunk.originalLines, hunk.revisedLines) {
                guard permit() else {
                    throw CancellationError()
                }
                // 行级结果已经独立成立，行内强化耗尽时保留可用范围，而不把未分析行误标为精确。
                guard .now < deadline, remaining > 0, old.count <= 98_976, new.count <= 98_976 else {
                    return TextComparisonInlineRanges(
                        original: old,
                        revised: new,
                        includesEveryPairedLine: false
                    )
                }
                guard let left = Self.comparisonGlyphs(in: original, row: a),
                    let right = Self.comparisonGlyphs(in: revised, row: b)
                else {
                    coversEveryPair = false
                    continue
                }
                let work = (left.count + 1) * (right.count + 1)
                guard work <= remaining else {
                    coversEveryPair = false
                    continue
                }
                remaining -= work
                let edits = right.difference(from: left, by: { $0.bytes == $1.bytes })
                for edit in edits {
                    switch edit {
                    case .remove(_, let glyph, _):
                        old.append(glyph.range)
                    case .insert(_, let glyph, _):
                        new.append(glyph.range)
                    }
                }
            }
        }
        guard permit() else {
            throw CancellationError()
        }
        return TextComparisonInlineRanges(
            original: old,
            revised: new,
            includesEveryPairedLine: coversEveryPair
        )
    }

    /// 业务作用：对有限物理行用实际 UTF-8 字节构造完整扩展字形簇，规范等价的视觉内容仍可区分。
    /// 参数说明:
    /// - text: 当前固定的原正文。
    /// - row: 参与本次比较的一个物理行。
    /// 返回：完整字形及其绝对原范围；超过行内预算时为空。
    private static func comparisonGlyphs(in text: PieceTree, row: Int) -> [ComparisonGlyph]? {
        let range = text.lineRange(row, includeEnding: true)
        guard range.count <= 16_384 else {
            return nil
        }
        let source = text.text(in: range)
        var glyphs: [ComparisonGlyph] = []
        var byte = range.lower
        for start in source.indices {
            guard glyphs.count < 512 else {
                return nil
            }
            let end = source.index(after: start)
            let data = Data(source[start..<end].utf8)
            glyphs.append(ComparisonGlyph(bytes: data, range: ByteRange(byte, byte + data.count)))
            byte += data.count
        }
        return byte == range.upper ? glyphs : nil
    }
}

private struct ComparisonGlyph {
    let bytes: Data
    let range: ByteRange
}
