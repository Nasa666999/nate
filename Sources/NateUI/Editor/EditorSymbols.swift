import AppKit
import NateCore

enum EditorDisplaySymbol: String {
    case space = "·"
    case tab = "→"
    case unicodeSpace = "⍽"
    case zeroWidth = "◦"
    case lf = "LF"
    case cr = "CR"
    case crlf = "CRLF"

    /// 业务作用：从完整原字形识别需要附加提示的空白和独立格式控制字符。
    /// 参数说明:
    /// - character: 视口中来自原正文的完整字形簇。
    /// 返回：普通空格、真实 Tab、Unicode 空白或独立零宽符号的提示；其它字形为空。
    static func inline(_ character: Character) -> EditorDisplaySymbol? {
        if character == " " {
            return .space
        }
        if character == "\t" {
            return .tab
        }
        // 附着在正常文字或 Emoji 中的控制符属于完整字形，不能覆盖组合结果。
        guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first else {
            return nil
        }
        if scalar.properties.generalCategory == .spaceSeparator {
            return .unicodeSpace
        }
        switch scalar.value {
        case 0x00ad, 0x061c, 0x200b...0x200f, 0x202a...0x202e, 0x2060, 0x2066...0x2069, 0xfeff:
            return .zeroWidth
        default:
            return nil
        }
    }

    /// 业务作用：从原始 CR、LF 或 CRLF 字节识别真实物理行尾。
    /// 参数说明:
    /// - text: 当前视口布局对应的原正文树。
    /// - line: 当前零起始物理行号。
    /// - bodyEnd: 布局实际覆盖的物理行正文终点。
    /// 返回：实际原行尾标签；未终止末行和局部窗口的伪终点为空。
    static func ending(in text: PieceTree, line: Int, bodyEnd: Int) -> EditorDisplaySymbol? {
        let whole = text.lineRange(line)
        guard bodyEnd == text.lineRange(line, includeEnding: false).upper, bodyEnd < whole.upper else {
            return nil
        }
        switch text.byte(at: bodyEnd) {
        case 10: return .lf
        case 13: return whole.upper - bodyEnd == 2 ? .crlf : .cr
        default: return nil
        }
    }
}

extension EditorView {
    /// 业务作用：不可见字符只读取实际原生投影，软换行标记跟随字形位置，显示开关不改写正文。
    /// 参数说明:
    /// - layout: 当前行的完整原生段落或有界窗口。
    /// - line: 与布局同源的真实物理行号。
    /// - y: 当前真实行的视图纵坐标。
    /// 返回：绘制实际可见的空白、零宽及物理行尾提示；窗口边界不生成终止符。
    func drawSymbols(layout: LineLayout, line: Int, y: CGFloat) {
        let tree = displayTree
        let color = themeColor(.whitespace, fallback: .tertiaryLabelColor)
        let viewport = visibleRect.offsetBy(dx: -gutterWidth, dy: -y)
            .insetBy(dx: -max(1, font.maximumAdvancement.width), dy: 0)
        for displayed in layout.visibleByteRanges(in: viewport) {
            let text = tree.text(in: displayed)
            var offset =
                (tree.utf16Offset(byte: displayed.lower) ?? layout.originUTF16) - layout.originUTF16
            for ch in text {
                if let symbol = EditorDisplaySymbol.inline(ch) {
                    let position = layout.caret(at: offset, downstream: true)
                    let marker = NSRect(
                        x: gutterWidth + position.minX,
                        y: y + position.minY,
                        width: max(1, font.maximumAdvancement.width),
                        height: max(lineHeight, position.height)
                    )
                    if visibleRect.intersects(marker) {
                        NSAttributedString(
                            string: symbol.rawValue,
                            attributes: [
                                .font: font,
                                .foregroundColor: color,
                            ]
                        ).draw(at: marker.origin)
                    }
                }
                offset += ch.utf16.count
            }
        }
        // 只有原正文的真实结束符才有标记，原生折行和有界窗口退出点仍只是视图几何。
        guard layout.renderedRange.upper == layout.range.upper,
            let symbol = EditorDisplaySymbol.ending(in: tree, line: line, bodyEnd: layout.range.upper)
        else {
            return
        }
        let end = layout.caret(at: layout.characterCount)
        let label = NSAttributedString(
            string: symbol.rawValue,
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: max(7, font.pointSize * 0.75), weight: .regular),
                .foregroundColor: color,
            ]
        )
        let size = label.size()
        let x = gutterWidth + end.minX - (rtl ? size.width : 0)
        let origin = NSPoint(x: x, y: y + end.minY)
        if visibleRect.intersects(NSRect(origin: origin, size: size)) {
            label.draw(at: origin)
        }
    }
}
