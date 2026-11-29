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
    case selectAll, collapseSelection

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
