import Foundation

public enum EditorCommand: String, CaseIterable, Codable, Sendable {
    case deleteBackward, deleteForward
    case insertTab, backTab
    case insertNewline
    case insertMarkupTagEnd
    case insertOpeningBrace, insertClosingBrace, insertOpeningBracket, insertClosingBracket
    case insertClosingParenthesis
    case moveLeft, moveRight, moveUp, moveDown
    case extendLeft, extendRight, extendUp, extendDown
    case lineStart, lineEnd, extendLineStart, extendLineEnd
    case documentStart, documentEnd, extendDocumentStart, extendDocumentEnd
    case wordLeft, wordRight, extendWordLeft, extendWordRight
    case paragraphPrevious, paragraphNext, extendParagraphPrevious, extendParagraphNext
    case subwordLeft, subwordRight, extendSubwordLeft, extendSubwordRight
    case pageUp, pageDown, extendPageUp, extendPageDown
    case pageEdgeUp, pageEdgeDown, extendPageEdgeUp, extendPageEdgeDown
    case rectangleLeft, rectangleRight, rectangleUp, rectangleDown, rectanglePageUp, rectanglePageDown
    case visualLineStart, visualLineEnd, extendVisualLineStart, extendVisualLineEnd
    case wrappedLineStart, wrappedLineEnd, extendWrappedLineStart, extendWrappedLineEnd
    case selectAll, collapseSelection

    /// 业务作用：保留软换行边缘的录制语义，播放根据当前视图决定活动端。
    /// 参数说明: 无。
    /// 返回：视觉边缘的方向、扩选及继续到逻辑行的规则，其他动作为空。
    public var wrappedLineEdge: (start: Bool, extend: Bool, continuesToLogicalEdge: Bool)? {
        switch self {
        case .visualLineStart: return (true, false, false)
        case .visualLineEnd: return (false, false, false)
        case .extendVisualLineStart: return (true, true, false)
        case .extendVisualLineEnd: return (false, true, false)
        case .wrappedLineStart: return (true, false, true)
        case .wrappedLineEnd: return (false, false, true)
        case .extendWrappedLineStart: return (true, true, true)
        case .extendWrappedLineEnd: return (false, true, true)
        default: return nil
        }
    }

    /// 业务作用：确定保留矩形轴和逐行几何的原生语义，播放后继续使用完整矩形状态。
    /// 参数说明: 无。
    /// 返回：矩形逐字、逐行或逐页扩展动作时为真。
    public var isRectangleExtension: Bool {
        switch self {
        case .rectangleLeft, .rectangleRight, .rectangleUp, .rectangleDown, .rectanglePageUp,
            .rectanglePageDown:
            return true
        default:
            return false
        }
    }

    /// 业务作用：独立结构字符的宏保存输入意图，播放时采用目标正文当前语言的缩进规则。
    /// 参数说明: 无。
    /// 返回：受支持的字面界定符，其它编辑动作没有结构字符载荷。
    public var structuralCharacter: String? {
        switch self {
        case .insertOpeningBrace: return "{"
        case .insertClosingBrace: return "}"
        case .insertOpeningBracket: return "["
        case .insertClosingBracket: return "]"
        case .insertClosingParenthesis: return ")"
        default: return nil
        }
    }
}
