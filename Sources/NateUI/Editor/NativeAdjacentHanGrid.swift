import AppKit
import CoreText
import NateCore

@MainActor
struct NativeAdjacentHanGrid {
    private struct Key: Hashable {
        let font: NSFont
        let width: Int
    }

    private enum Entry {
        case approved(NativeAdjacentHanGrid)
        case rejected
    }

    let metrics: HanTabColumns.Metrics
    let coverage: HanTabColumns.AdjacentScriptCoverage
    let lineHeight: CGFloat
    private static var verified: [Key: Entry] = [:]

    /// 业务作用：以真实基础字体及制表宽度取得相邻汉字与韩文的原生级联和行高。
    /// 参数说明:
    /// - base: 当前实际主题与缩放后的基础字体。
    /// - ascii: 当前视图已确认的实际 ASCII 步距。
    /// - width: 当前语言真正使用的 Tab 列数。
    /// - appearance: 当前编辑器的实际外观。
    /// 返回：同源字体、制表和原生插入点都符合时提供完整尺度，否则为空。
    static func resolve(
        base: NSFont,
        ascii: CGFloat,
        width: Int,
        appearance: NSAppearance
    ) -> Self? {
        let key = Key(font: base, width: width)
        if let entry = verified[key] {
            switch entry {
            case .approved(let grid):
                return grid.metrics.asciiAdvance == ascii ? grid : nil
            case .rejected:
                return nil
            }
        }
        let proof = measure(base: base, ascii: ascii, width: width, appearance: appearance)
        if verified.count >= 32 {
            verified.removeAll()
        }
        verified[key] = proof.map(Entry.approved) ?? .rejected
        return proof
    }

    /// 业务作用：先核对实际字形覆盖，再用含两种首字的原生段落复验全部位置与分段重排。
    /// 参数说明:
    /// - base: 当前原生段落实际基础字体。
    /// - ascii: 当前已确认的基础字距。
    /// - width: 与原完整行共享的真实制表宽度。
    /// - appearance: 用于测量真实段落的编辑区域外观。
    /// 返回：相邻字体、相位、行高和实际插入点都成功时才提供网格。
    private static func measure(
        base: NSFont,
        ascii: CGFloat,
        width: Int,
        appearance: NSAppearance
    ) -> Self? {
        guard
            let independent = NativeHanProjection.separatedGrid(
                base: base,
                ascii: ascii,
                width: width,
                appearance: appearance
            ),
            let hangul = NativeHanLineFont.resolve(from: base, script: .hangul),
            let han = NativeHanLineFont.resolve(from: base, script: .han)
        else {
            return nil
        }
        let characters =
            Array(UInt16(0x4E00)...UInt16(0x9FFF))
            + (han.permitsExtensionA ? Array(UInt16(0x3400)...UInt16(0x4DBF)) : [])
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        _ = CTFontGetGlyphsForCharacters(hangul.font as CTFont, characters, &glyphs, characters.count)
        var owned: Set<UInt16> = []
        var glyphIDs: [CGGlyph] = []
        for (character, glyph) in zip(characters, glyphs) where glyph != 0 {
            owned.insert(character)
            glyphIDs.append(glyph)
        }
        var advances = [CGSize](repeating: .zero, count: glyphIDs.count)
        _ = CTFontGetAdvancesForGlyphs(
            hangul.font as CTFont,
            .horizontal,
            glyphIDs,
            &advances,
            glyphIDs.count
        )
        // 字体宣称具有字形仍需要同宽证明，否则不能把它纳入远处文本坐标。
        guard advances.allSatisfy({ abs($0.width - hangul.advance) < 0.000_001 && $0.height == 0 }) else {
            return nil
        }
        let coverage = HanTabColumns.AdjacentScriptCoverage(
            koreanIdeographs: owned,
            includesExtensionA: han.permitsExtensionA
        )
        let sample = PieceTree("가中文한글\t中한國글文 X한國가語")
        let range = ByteRange(0, sample.byteCount)
        let snapshot = DocumentSnapshot(id: UUID(), revision: 0, text: sample)
        guard
            let index = try? HanTabColumns.adjacentHanAndHangul(
                text: sample,
                range: range,
                metrics: independent.metrics,
                coverage: coverage,
                deadline: .now.advanced(by: .milliseconds(250))
            )
        else {
            return nil
        }
        var height = independent.lineHeight
        for proposed in [0, 1, 3, 5, 7, 10, 13] {
            let start = index.projectionStart(at: proposed)
            guard let byte = index.byte(at: start), let position = index.geometry(at: start) else {
                return nil
            }
            let layout = LineLayout(
                snapshot: snapshot,
                range: ByteRange(byte, range.upper),
                font: base,
                width: index.width - position.distance + position.phase + 64,
                tokens: [],
                rtl: false,
                appearance: appearance,
                nativeASCII: true,
                tabWidth: width,
                nativeTabPhase: position.phase
            )
            if start == 0 {
                height = layout.height
            }
            guard layout.height <= height + 0.01, layout.isSingleVisualLine,
                layout.characterCount == index.characterCount - start
            else {
                return nil
            }
            let first = layout.caret(at: 0)
            for point in start...index.characterCount {
                guard let expected = index.geometry(at: point) else {
                    return nil
                }
                let actual = layout.caret(at: point - start)
                guard abs(actual.minX + position.distance - position.phase - expected.distance) < 0.02,
                    abs(actual.minY - first.minY) < 0.01
                else {
                    return nil
                }
            }
        }
        return Self(metrics: independent.metrics, coverage: coverage, lineHeight: height)
    }
}
