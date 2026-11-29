import AppKit
import CoreText

struct NativeArabicDirectionBand {
    let units: NSRange
    let left: CGFloat
    let right: CGFloat

    /// 业务作用：缓存真实方向字形所占的区间，视口读取无需逐次扫描所有插入点。
    /// 参数说明:
    /// - document: 与实际阿拉伯文屏幕片段对应的 TextKit 段落。
    /// - row: 当前片段中已经复验的单条原生视觉行。
    /// 返回：视觉位置与原始 UTF-16 的映射；字体、宽度或方向证据不符时为空。
    @MainActor
    static func measure(in document: LineLayout, row: NativeLineGeometry) -> [Self]? {
        let line = CTLineCreateWithAttributedString(document.content.rendered)
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        let trailing = CTLineGetTrailingWhitespaceWidth(line)
        guard abs(width - Double(row.bounds.width)) < 0.03,
            trailing.isFinite, trailing >= 0, trailing <= width,
            let runs = CTLineGetGlyphRuns(line) as? [CTRun]
        else {
            return nil
        }
        var bands: [Self] = []
        bands.reserveCapacity(CTLineGetGlyphCount(line))
        let origin = row.bounds.minX + CGFloat(trailing)
        var checkedRTL = false
        var checkedLTR = false
        for run in runs {
            let count = CTRunGetGlyphCount(run)
            let original = CTRunGetStringRange(run)
            guard count > 0, original.location >= row.lower, original.location < row.upper,
                original.length > 0, original.length <= row.upper - original.location
            else {
                return nil
            }
            let end = original.location + original.length
            var indices = [CFIndex](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            var advances = [CGSize](repeating: .zero, count: count)
            CTRunGetStringIndices(run, CFRange(), &indices)
            CTRunGetPositions(run, CFRange(), &positions)
            CTRunGetAdvances(run, CFRange(), &advances)
            let ordered = Set(indices).sorted()
            guard let first = ordered.first, let last = ordered.last, first >= original.location, last < end
            else {
                return nil
            }
            let limits = Dictionary(uniqueKeysWithValues: zip(ordered, ordered.dropFirst() + [end]))
            let rtl = CTRunGetStatus(run).contains(.rightToLeft)
            for offset in indices.indices where advances[offset].width > 0 {
                let index = indices[offset]
                guard let limit = limits[index] else {
                    return nil
                }
                let left = origin + positions[offset].x
                let right = left + advances[offset].width
                guard left.isFinite, right.isFinite else {
                    return nil
                }
                // 抽取每种实际方向的原生点核对坐标原点；远端窗口的大量字形复用 Core Text 的字串索引。
                if rtl ? !checkedRTL : !checkedLTR {
                    let hit = row.character(at: CGPoint(x: (left + right) / 2, y: row.bounds.midY))
                    guard (index...limit).contains(hit) else {
                        return nil
                    }
                    if rtl {
                        checkedRTL = true
                    }
                    else {
                        checkedLTR = true
                    }
                }
                bands.append(
                    Self(
                        units: NSRange(location: index, length: limit - index),
                        left: left,
                        right: right
                    )
                )
            }
        }
        return bands.isEmpty ? nil : bands
    }
}
