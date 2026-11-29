import AppKit
import NateCore

extension EditorView {
    /// 业务作用：原生键盘和宏使用相同编辑意图，只有完整成功后才记录，失败不能继续后续动作。
    /// 参数说明:
    /// - command: 已明确识别的导航、选择、删除、换行、Tab、标签或结构字符输入意图。
    /// 返回：正文或选择成功完成时为真，合法边界上的无变化也为真；保护、候选或准备失败为假。
    @discardableResult
    public func performEditorCommand(_ command: EditorCommand) -> Bool {
        guard !document.isEditingSuspended else {
            onStatus?("文档处于编辑保护，输入与选择保持原状。")
            return false
        }
        // 矩形依赖已发布的视觉轴，候选中的临时正文不能成为新矩形来源。
        guard !command.isRectangleExtension || canExtendRectangle else {
            onStatus?("矩形扩展需要单选择或现存矩形，并先结束候选与编辑保护。")
            return false
        }
        // 候选必须先真实确认，方向和删除均不能沿尚未提交的显示坐标继续。
        guard finishComposition() else {
            return false
        }
        let succeeded: Bool
        switch command {
        case .deleteBackward: succeeded = delete(forward: false)
        case .deleteForward: succeeded = delete(forward: true)
        case .insertTab: succeeded = insertConfiguredTab()
        case .backTab: succeeded = retreatConfiguredTab()
        case .insertNewline: succeeded = insertConfiguredNewline()
        case .insertMarkupTagEnd: succeeded = insertMarkupTagEnd()
        case .insertOpeningBrace, .insertClosingBrace, .insertOpeningBracket, .insertClosingBracket,
            .insertClosingParenthesis:
            succeeded = insertStructuralCharacter(command)
        case .moveLeft: succeeded = move(horizontal: -1)
        case .moveRight: succeeded = move(horizontal: 1)
        case .moveUp: succeeded = move(vertical: -1)
        case .moveDown: succeeded = move(vertical: 1)
        case .extendLeft: succeeded = move(horizontal: -1, extend: true)
        case .extendRight: succeeded = move(horizontal: 1, extend: true)
        case .extendUp: succeeded = move(vertical: -1, extend: true)
        case .extendDown: succeeded = move(vertical: 1, extend: true)
        case .lineStart: succeeded = move(edge: -1)
        case .lineEnd: succeeded = move(edge: 1)
        case .extendLineStart: succeeded = move(edge: -1, extend: true)
        case .extendLineEnd: succeeded = move(edge: 1, extend: true)
        case .wordLeft: succeeded = moveWord(forward: false)
        case .wordRight: succeeded = moveWord(forward: true)
        case .extendWordLeft: succeeded = moveWord(forward: false, extend: true)
        case .extendWordRight: succeeded = moveWord(forward: true, extend: true)
        case .paragraphPrevious, .paragraphNext, .extendParagraphPrevious, .extendParagraphNext:
            succeeded = moveParagraph(
                forward: command == .paragraphNext || command == .extendParagraphNext,
                extend: command == .extendParagraphPrevious || command == .extendParagraphNext
            )
        case .subwordLeft, .subwordRight, .extendSubwordLeft, .extendSubwordRight:
            succeeded = moveSubword(
                forward: command == .subwordRight || command == .extendSubwordRight,
                extend: command == .extendSubwordLeft || command == .extendSubwordRight
            )
        case .pageUp, .pageDown, .extendPageUp, .extendPageDown:
            succeeded = movePage(
                direction: command == .pageUp || command == .extendPageUp ? -1 : 1,
                extend: command == .extendPageUp || command == .extendPageDown
            )
        case .pageEdgeUp, .pageEdgeDown, .extendPageEdgeUp, .extendPageEdgeDown:
            succeeded = movePage(
                direction: command == .pageEdgeUp || command == .extendPageEdgeUp ? -1 : 1,
                extend: command == .extendPageEdgeUp || command == .extendPageEdgeDown,
                stoppingAtEdge: true
            )
        case .rectangleLeft: succeeded = extendRectangle(horizontal: -1)
        case .rectangleRight: succeeded = extendRectangle(horizontal: 1)
        case .rectangleUp: succeeded = extendRectangle(vertical: -1)
        case .rectangleDown: succeeded = extendRectangle(vertical: 1)
        case .rectanglePageUp: succeeded = extendRectangle(vertical: -1, byPage: true)
        case .rectanglePageDown: succeeded = extendRectangle(vertical: 1, byPage: true)
        case .visualLineStart, .visualLineEnd, .extendVisualLineStart, .extendVisualLineEnd,
            .wrappedLineStart, .wrappedLineEnd, .extendWrappedLineStart, .extendWrappedLineEnd:
            guard let edge = command.wrappedLineEdge else {
                return false
            }
            succeeded = moveWrappedLineEdge(
                atStart: edge.start,
                extend: edge.extend,
                continuesToLogicalEdge: edge.continuesToLogicalEdge
            )
        case .documentStart, .documentEnd, .extendDocumentStart, .extendDocumentEnd:
            let end = command == .documentEnd || command == .extendDocumentEnd
            let extend = command == .extendDocumentStart || command == .extendDocumentEnd
            let position = end ? document.text.byteCount : 0
            viewSelections = viewSelections.map {
                TextSelection(anchor: extend ? $0.anchor : position, head: position)
            }
            succeeded = true
        case .selectAll:
            viewSelections = [TextSelection(anchor: 0, head: document.text.byteCount)]
            succeeded = true
        case .collapseSelection:
            guard let primarySelection else {
                return false
            }
            viewSelections = [primarySelection]
            succeeded = true
        }
        guard succeeded else {
            return false
        }
        if !command.isRectangleExtension, command.structuralCharacter == nil,
            ![
                EditorCommand.deleteBackward, .deleteForward, .insertTab, .backTab, .insertNewline,
                .insertMarkupTagEnd,
            ]
            .contains(command)
        {
            clearRectangularSelection()
            needsDisplay = true
            revealSelection()
            onSelection?()
        }
        onEditorCommand?(command)
        return true
    }

    /// 业务作用：系统文字选择器只映射明确支持的语义，不将未知选择器存入可执行宏。
    /// 参数说明:
    /// - name: AppKit 输入上下文解析出的选择器名称。
    /// 返回：对应的方向、段落、删除、选择、换行或 Tab 输入意图，非本组命令为空。
    static func semanticCommand(_ name: String) -> EditorCommand? {
        switch name {
        case "deleteBackward:": return .deleteBackward
        case "deleteForward:": return .deleteForward
        case "insertTab:": return .insertTab
        case "insertBacktab:": return .backTab
        case "insertNewline:", "insertNewlineIgnoringFieldEditor:", "insertLineBreak:": return .insertNewline
        case "moveLeft:", "moveBackward:": return .moveLeft
        case "moveRight:", "moveForward:": return .moveRight
        case "moveUp:": return .moveUp
        case "moveDown:": return .moveDown
        case "moveLeftAndModifySelection:", "moveBackwardAndModifySelection:": return .extendLeft
        case "moveRightAndModifySelection:", "moveForwardAndModifySelection:": return .extendRight
        case "moveUpAndModifySelection:": return .extendUp
        case "moveDownAndModifySelection:": return .extendDown
        case "moveToBeginningOfLine:", "moveToBeginningOfParagraph:", "moveToLeftEndOfLine:":
            return .lineStart
        case "moveToEndOfLine:", "moveToEndOfParagraph:", "moveToRightEndOfLine:": return .lineEnd
        case "moveToBeginningOfLineAndModifySelection:", "moveToLeftEndOfLineAndModifySelection:",
            "moveToBeginningOfParagraphAndModifySelection:":
            return .extendLineStart
        case "moveToEndOfLineAndModifySelection:", "moveToRightEndOfLineAndModifySelection:",
            "moveToEndOfParagraphAndModifySelection:":
            return .extendLineEnd
        case "moveToBeginningOfDocument:": return .documentStart
        case "moveToEndOfDocument:": return .documentEnd
        case "moveToBeginningOfDocumentAndModifySelection:": return .extendDocumentStart
        case "moveToEndOfDocumentAndModifySelection:": return .extendDocumentEnd
        case "moveWordLeft:", "moveWordBackward:": return .wordLeft
        case "moveWordRight:", "moveWordForward:": return .wordRight
        case "moveWordLeftAndModifySelection:", "moveWordBackwardAndModifySelection:": return .extendWordLeft
        case "moveWordRightAndModifySelection:", "moveWordForwardAndModifySelection:": return .extendWordRight
        case "moveParagraphBackwardAndModifySelection:": return .extendParagraphPrevious
        case "moveParagraphForwardAndModifySelection:": return .extendParagraphNext
        case "pageUp:", "scrollPageUp:": return .pageUp
        case "pageDown:", "scrollPageDown:": return .pageDown
        case "pageUpAndModifySelection:": return .extendPageUp
        case "pageDownAndModifySelection:": return .extendPageDown
        case "selectAll:": return .selectAll
        case "cancelOperation:": return .collapseSelection
        default: return nil
        }
    }

    /// 业务作用：沿真实段落跳过折叠正文，为各选择保留同一原文和原方向。
    /// 参数说明:
    /// - forward: 是否朝文档末端移动。
    /// - extend: 是否保留每个选择的固定端。
    /// 返回：全部目标通过原文与可见性检查后发布；缺少选择、边界或预算时保留原状态。
    private func moveParagraph(forward: Bool, extend: Bool) -> Bool {
        // 编辑和折叠来自当前视图修订，旧选区不能被复用于另一个段落地址。
        guard let state = viewSelectionState, selectionStateRevision == document.revision else {
            return false
        }
        let text = document.text
        var navigation = ParagraphNavigation(text: text)
        do {
            let targets = try state.selections.map { selection in
                var previous = selection.head
                var target = try navigation.destination(from: previous, forward: forward)
                while projection.hidden.contains(text.lineNumber(at: target)) {
                    // 文档末端也可能落在折叠内；收束到原行边缘或保留选区，避免展开未请求的正文。
                    guard target != previous, target > 0, target < text.byteCount else {
                        target =
                            forward && !extend
                            ? text.lineRange(text.lineNumber(at: selection.head), includeEnding: false).upper
                            : selection.head
                        break
                    }
                    previous = target
                    target = try navigation.destination(from: previous, forward: forward)
                }
                return TextSelection(anchor: extend ? selection.anchor : target, head: target)
            }
            // 先证明所有目标与稳定选择都可发布，任何一个长分隔段失败都不会移动其余光标。
            try setSelectionState(state.acceptingGeometries(targets))
            return true
        }
        catch {
            onStatus?(error.localizedDescription)
            return false
        }
    }

    /// 业务作用：按词内边界移动或扩展当前视图的原始选择，跳过已折叠的逻辑行。
    /// 参数说明:
    /// - forward: 朝正文后续字节移动时为真。
    /// - extend: 真时保留各选择的原固定端。
    /// 返回：合法的全部目标一次发布，源证据或扫描容量不足时保留全部原选择。
    private func moveSubword(forward: Bool, extend: Bool) -> Bool {
        // 只有属于当前正文修订的稳定选择才能参与词内导航。
        guard let state = viewSelectionState, selectionStateRevision == document.revision else {
            return false
        }
        let text = document.text
        do {
            var navigation = try SubwordNavigation(text: text, settings: wordBoundaries)
            let targets = try state.selections.map { selection in
                var target = try navigation.destination(from: selection.head, forward: forward)
                let line = text.lineNumber(at: target)
                if projection.hidden.contains(line) {
                    let visible = projection.adjacentLine(to: line, direction: forward ? 1 : -1)
                    if projection.hidden.contains(visible) {
                        target = selection.head
                    }
                    else {
                        let range = text.lineRange(visible, includeEnding: false)
                        target = forward ? range.lower : range.upper
                    }
                }
                return TextSelection(anchor: extend ? selection.anchor : target, head: target)
            }
            // 统一完成所有光标后再更新选择，后到的无效字形不能留下部分导航结果。
            try setSelectionState(state.acceptingGeometries(targets))
            return true
        }
        catch {
            onStatus?(error.localizedDescription)
            return false
        }
    }
}
