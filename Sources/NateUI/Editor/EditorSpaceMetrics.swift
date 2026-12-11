import AppKit
import NateCore
import NateSyntax

extension EditorView {
    /// 业务作用：为窄分栏中的行号、书签和折叠控件保留共同的最小宽度。
    /// 参数说明: 无。
    /// 返回：使用紧凑数字字号时的行号区宽度，包含附加标记空间。
    var compactGutterWidth: CGFloat {
        Self.gutterControlsWidth + comparisonGutterReservation + CGFloat(gutterDigitCount) * 6
    }

    /// 业务作用：按并排视口实际分配的宽度收紧行号区，为放大的正文留出可点选的字形。
    /// 参数说明:
    /// - viewportWidth: 扣除常显滚动条后正文滚动容器的宽度。
    /// 返回：通常采用完整边栏。在窄分栏中保留控件及最小字号的完整行号，剩余宽度留给正文。
    func effectiveGutterWidth(forViewport viewportWidth: CGFloat) -> CGFloat {
        guard splitPaneMinimumWidth != nil, viewportWidth > 0 else {
            return preferredGutterWidth
        }
        let textWidth = max(20, ceil(font.pointSize * 0.65))
        return min(preferredGutterWidth, max(compactGutterWidth, floor(viewportWidth - textWidth)))
    }

    /// 业务作用：行号按有效边栏绘制，避免盖住正文或侵入书签与折叠控件的范围。
    /// 参数说明: 无。
    /// 返回：正常时采用随正文缩放的字号，收紧时用仍可容纳完整行号的等宽数字字号。
    var lineNumberFont: NSFont {
        let preferredSize = max(9, font.pointSize - 2)
        let available = gutterWidth - Self.gutterControlsWidth - comparisonGutterReservation
        let size =
            gutterWidth >= preferredGutterWidth
            ? preferredSize : max(9, min(preferredSize, available / (CGFloat(gutterDigitCount) * 0.65)))
        return NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
    }

    /// 业务作用：纯视口宽度变化也需要同步行号和正文坐标，原生绘制、鼠标和辅助功能共用同一几何。
    /// 参数说明: 无。
    /// 返回：边栏宽度变化时重新建立布局，同时保留逻辑顶行和横向位置。
    func refreshPaneGutter() {
        guard let viewport = enclosingScrollView,
            gutterWidth != effectiveGutterWidth(forViewport: viewport.contentSize.width)
        else {
            return
        }
        let anchor = viewportAnchor()
        refresh()
        restoreViewportAnchor(anchor)
    }

    /// 业务作用：临时几何视图沿来源的真实换行容器宽度，不能因没有滚动容器而使用另一种软换行。
    /// 参数说明: 无。
    /// 返回：来源已确认的宽度或当前真实视口宽度；不换行时采用固定有界容器。
    var nativeBodyLayoutWidth: CGFloat {
        wrapLines ? nativeBodyViewportWidth : 1_000_000
    }

    /// 业务作用：软换行及右到左段落采用同一个真实正文视口，独立几何视图可以继续使用来源宽度。
    /// 参数说明: 无。
    /// 返回：扣除行号栏和右侧余量的有效正文宽度。
    var nativeBodyViewportWidth: CGFloat {
        if let width = geometryLayoutWidth, width.isFinite, (80...1_000_000).contains(width) {
            return width
        }
        return max(80, (enclosingScrollView?.contentSize.width ?? 900) - gutterWidth - 16)
    }

    /// 业务作用：没有正文或结束符的文件末行仍采用当前用户语言默认字体，不能退回无关的基础字号。
    /// 参数说明: 无。
    /// 返回：与默认语法样式及当前视图缩放一致的原生字体。
    var defaultVirtualSpaceFont: NSFont {
        let style = userLanguage?.styles["DEFAULT"]
        let token = SyntaxToken(
            range: ByteRange(0, 0),
            kind: .text,
            foreground: style?.foreground,
            background: style?.background,
            fontStyle: style?.fontStyle ?? 0,
            fontName: style?.fontName,
            fontSize: style?.fontSize,
            lexicalStyle: userLanguage == nil ? "default:0" : "udl:DEFAULT"
        )
        return SyntaxPresentation.attributes(
            token: token,
            font: font,
            appearance: effectiveAppearance,
            fontZoomAdjustment: fontZoomAdjustment,
            theme: editorTheme?.definition,
            language: language?.id
        )[.font] as? NSFont ?? font
    }

    /// 业务作用：各真实行独立解释虚拟列，字体不同的多光标不能共用主行的空格宽度。
    /// 参数说明:
    /// - offset: 本行中的合法原字节位置。
    /// 返回：所属真实行的行末样式空格宽度；只读取原生布局，不改变选择或正文。
    func rectangleColumnWidth(at offset: Int) -> Double {
        layoutLine(document.text.lineNumber(at: offset)).virtualColumnWidth
    }
}
