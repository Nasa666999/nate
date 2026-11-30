import AppKit
import CoreText
import NateCore

struct NativeArabicDirectionBand {
    let units: NSRange
    let left: CGFloat
    let right: CGFloat
    let rightToLeft: Bool

    /// 业务作用：缓存真实方向字形所占的区间，视口读取无需逐次扫描所有插入点。
    /// 参数说明:
    /// - document: 与实际阿拉伯文屏幕片段对应的 TextKit 段落。
    /// - row: 当前片段中已经复验的单条原生视觉行。
    /// - retainsDirectionalControls: 片段可能包含显式方向控制字符及其零宽停靠位置。
    /// 返回：视觉位置与原始 UTF-16 的映射；字体、宽度或方向证据不符时为空。
    @MainActor
    static func measure(
        in document: LineLayout,
        row: NativeLineGeometry,
        retainsDirectionalControls: Bool = false
    ) -> [Self]? {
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
        let source = retainsDirectionalControls ? Array(document.content.rendered.string.utf16) : []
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
                    var agrees = (index...limit).contains(hit)
                    if !agrees {
                        // 控制符旁的真实鼠标命中可能落到零宽边界。改用当前字形内部的其它点，或以同方向后续字形验证。
                        guard
                            [index - 1, index, limit, end, hit - 1, hit].contains(where: {
                                source.indices.contains($0)
                                    && (ArabicLineIndex.directionalIsolateDepthChange(source[$0]) != 0
                                        || ArabicLineIndex.directionalEmbeddingDepthChange(source[$0]) != 0
                                        || ArabicLineIndex.isDirectionalMark(source[$0]))
                            })
                        else {
                            return nil
                        }
                        agrees = [0.25, 0.75].contains { fraction in
                            let point = CGPoint(x: left + (right - left) * fraction, y: row.bounds.midY)
                            return (index...limit).contains(row.character(at: point))
                        }
                    }
                    if agrees {
                        if rtl {
                            checkedRTL = true
                        }
                        else {
                            checkedLTR = true
                        }
                    }
                }
                bands.append(
                    Self(
                        units: NSRange(location: index, length: limit - index),
                        left: left,
                        right: right,
                        rightToLeft: rtl
                    )
                )
            }
        }
        // 零宽控制符可以让个别位置含有两个停靠；仍须为每个实际绘制方向取得一个普通原生匹配。
        guard !bands.isEmpty, bands.allSatisfy({ $0.rightToLeft ? checkedRTL : checkedLTR }) else {
            return nil
        }
        return bands
    }

    /// 业务作用：沿实际绘制字形取得尾随 Tab 段落的选区，避免原生段落边界将选区移到相邻字形。
    /// 参数说明:
    /// - selection: 当前真实原文所选的连续 UTF-16 范围。
    /// - bands: 与本次原生绘制核准的字形范围。
    /// - row: 同一片段的真实单行插入点和垂直度量。
    /// 返回：与实际绘制和命中一致的可见选区矩形。
    @MainActor
    static func selectionRects(
        _ selection: Range<Int>,
        bands: [Self],
        row: NativeLineGeometry
    ) -> [NSRect] {
        var selected: [NSRect] = []
        var direction: Bool?
        var sharesDirection = true
        for band in bands {
            let end = NSMaxRange(band.units)
            let lower = max(selection.lowerBound, band.units.location)
            let upper = min(selection.upperBound, end)
            guard lower < upper else {
                continue
            }
            var left = band.left
            var right = band.right
            // 连写和附标的字形步距可以越过整个字形簇的原生插入点。选区只在实际选中边缘收至同一字形内的停靠点。
            if lower == selection.lowerBound {
                let caret = row.caret(at: lower).minX
                if lower > band.units.location || left < caret && caret < right {
                    let edge = min(right, max(left, caret))
                    if band.rightToLeft {
                        right = edge
                    }
                    else {
                        left = edge
                    }
                }
            }
            if upper == selection.upperBound {
                let caret = row.caret(at: upper).minX
                if upper < end || left < caret && caret < right {
                    let edge = min(right, max(left, caret))
                    if band.rightToLeft {
                        left = edge
                    }
                    else {
                        right = edge
                    }
                }
            }
            guard right > left else {
                continue
            }
            sharesDirection = sharesDirection && (direction == nil || direction == band.rightToLeft)
            direction = band.rightToLeft
            selected.append(
                NSRect(x: left, y: row.bounds.minY, width: right - left, height: row.bounds.height)
            )
        }
        var rects: [NSRect] = []
        for rect in selected.sorted(by: { $0.minX < $1.minX }) {
            if let previous = rects.last, rect.minX <= previous.maxX + 0.03 {
                rects[rects.count - 1] = previous.union(rect)
            }
            else {
                rects.append(rect)
            }
        }
        if sharesDirection, rects.count == 1 {
            // 单向字形簇可由多个级联字形组成。两侧插入点都落在已确认范围时，原生停靠决定整组实际选区边缘。
            let rect = rects[0]
            let a = row.caret(at: selection.lowerBound).minX
            let b = row.caret(at: selection.upperBound).minX
            let left = min(a, b)
            let right = max(a, b)
            if right > left, left >= rect.minX - 0.03, right <= rect.maxX + 0.03 {
                return [NSRect(x: left, y: rect.minY, width: right - left, height: rect.height)]
            }
        }
        return rects
    }
}
