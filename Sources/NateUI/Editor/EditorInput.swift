import AppKit
import NateCore

extension EditorView {
    /// 业务作用：按键先交给系统输入法，兼容快捷键仅在没有组合候选时分发。
    /// 参数说明:
    /// - event: 当前键盘事件。
    /// 返回：系统文本解释或统一命令分发，不重复插入键盘文字。
    public override func keyDown(with event: NSEvent) {
        if usesDefaultKeyboardRoutes, composition == nil,
            event.modifierFlags.intersection([.control, .option, .shift, .command]) == [
                .control, .option, .shift,
            ],
            [123, 124, 125, 126].contains(event.keyCode)
        {
            let command: EditorCommand
            switch event.keyCode {
            case 123:
                command = .rectangleLeft
            case 124:
                command = .rectangleRight
            case 125:
                command = .rectangleDown
            default:
                command = .rectangleUp
            }
            performEditorCommand(command)
            return
        }
        if composition == nil, completionPanel?.handle(event) == true {
            return
        }
        if usesDefaultKeyboardRoutes, composition == nil, let key = event.charactersIgnoringModifiers,
            let command = CompatibilityShortcut.command(
                key: key,
                modifiers: NativeKeyboardShortcut.modifierBits(event.modifierFlags)
            )
        {
            onCommand?(command)
            return
        }
        interpretKeyEvents([event])
    }

    /// 业务作用：系统编辑命令统一转换为内核事务或选区变更。
    /// 参数说明:
    /// - selector: 原生输入上下文解析出的动作。
    /// 返回：正文命令只使用唯一历史；输入法取消撤去覆盖层后通知临时呈现重新读取已提交正文。
    public override func doCommand(by selector: Selector) {
        let command = NSStringFromSelector(selector)
        if command != "cancelOperation:" || composition == nil,
            let semantic = Self.semanticCommand(command)
        {
            performEditorCommand(semantic)
            return
        }
        guard !document.isEditingSuspended || command == "cancelOperation:" && composition != nil else {
            onStatus?("文档处于编辑保护，输入与选择保持原状。")
            return
        }
        switch command {
        case "complete:": onCommand?("complete")
        case "cancelOperation:":
            if composition != nil {
                composition = nil
                inputContext?.discardMarkedText()
                refresh()
                // 覆盖层已撤去才允许重新匹配已提交正文，不能把候选或旧任务恢复为高亮来源。
                onCommand?("compositionEnded")
            }
            else if let first = primarySelection {
                // Esc 属于新的选择意图，必须通知工作区撤销等待读取，不能只重绘本视图。
                viewSelections = [first]
                needsDisplay = true
                onSelection?()
            }
        default:
            onCommand?("unrecordedEditorCommand")
            NSSound.beep()
        }
    }

    /// 业务作用：空光标逐字删除保持完整字形簇，开启缩进退格时普通前导空白退至原 Tab 停靠位。
    /// 参数说明:
    /// - forward: 是否删除光标后的字形。
    /// 返回：完整事务或合法边界上的无变化为真，候选、权限或边界准备失败为假；虚拟空白不写入正文。
    @discardableResult
    func delete(forward: Bool) -> Bool {
        // 候选尚未安全进入正文时，后续动作会丢失输入或沿旧坐标操作，确认失败必须原地停止。
        guard finishComposition() else {
            return false
        }
        if let state = viewSelectionState, case .rectangle(let shape) = state.shape, !shape.zeroWidth {
            // 正宽矩形即使实际字节范围为空也仍有列意图，删除不能退化为移除下一字形或整份 Tab。
            return commitTextInput(
                "",
                replacementRange: NSRange(location: NSNotFound, length: 0),
                recording: false
            )
        }
        if let state = viewSelectionState, case .rectangle = state.shape {
            do {
                guard synchronizeDocumentSelectionState() else {
                    return false
                }
                let changed = try document.commit(prepareRectangularDeletion(forward: forward))
                refresh(reveal: true)
                if changed {
                    onChange?()
                }
                else {
                    onSelection?()
                }
                return true
            }
            catch {
                onStatus?(error.localizedDescription)
                return false
            }
        }
        // 删除同样需要原完整选择和实际写入资格，拒绝期间不能先归并或重新安装元数据。
        guard !document.isReadOnly, !document.isEditingSuspended else {
            onStatus?("文档只读或处于编辑保护，原内容与完整状态保留。")
            return false
        }
        guard synchronizeDocumentSelectionState() else {
            return false
        }
        do {
            let plan = try PreparedTextDeletion(
                snapshot: document.snapshot,
                forward: forward,
                settings: tabSettings,
                backspaceUnindents: indentationSettings.backspaceUnindents
            )
            let changed = try document.commit(plan.transaction)
            // 正文与完整结果已原子发布，界面通知之前安装实际存活身份，纯虚拟删除也沿同一状态同步。
            if let state = document.selectionState {
                adoptViewSelectionState(state)
            }
            refresh(reveal: true)
            if changed {
                onChange?()
            }
            else {
                onSelection?()
            }
            return true
        }
        catch {
            onStatus?(error.localizedDescription)
            return false
        }
    }

    /// 业务作用：保持原生字形坐标的行列移动和带方向选区。
    /// 参数说明:
    /// - horizontal: 逐字方向。
    /// - vertical: 可见行方向，跨过已收起的正文。
    /// - edge: 当前行首或行尾。
    /// - extend: 是否保留固定端。
    /// 返回：全部选区移动或合法边界上的无变化为真；候选、边界或预算失败为假且保留当前状态。
    @discardableResult
    func move(horizontal: Int = 0, vertical: Int = 0, edge: Int = 0, extend: Bool = false) -> Bool {
        // 候选尚未安全进入正文时，后续动作会丢失输入或沿旧坐标操作，确认失败必须原地停止。
        guard finishComposition() else {
            return false
        }
        if wrapLines, horizontal == 0, edge == 0, vertical != 0 {
            return moveWrappedVertical(direction: vertical, extend: extend)
        }
        wrappedCaretRun = nil
        do {
            var navigation = try GraphemeNavigation(text: document.text)
            let after = try viewSelections.map {
                selection in
                var head = selection.head
                let row = document.text.lineNumber(at: head)
                if horizontal != 0 {
                    if !extend && !selection.range.isEmpty {
                        head = horizontal < 0 ? selection.range.lower : selection.range.upper
                    }
                    else {
                        head = try navigation.boundary(from: head, forward: horizontal > 0)
                    }
                }
                else if edge != 0 {
                    let range = document.text.lineRange(row, includeEnding: false)
                    head = edge < 0 ? range.lower : range.upper
                }
                else {
                    let target = projection.adjacentLine(to: row, direction: vertical)
                    let units = document.text.utf16Offset(byte: head) ?? 0
                    let layout = layoutLine(row)
                    // 上下移动依赖两行实际字形，任一行缺少证据时不能发布近似光标或部分目标。
                    if let reason = layout.unavailableReason ?? layoutLine(target).unavailableReason {
                        throw NateError.message(reason)
                    }
                    let p = layout.caret(at: units - layout.originUTF16)
                    if let reason = layout.unavailableReason {
                        throw NateError.message(reason)
                    }
                    guard
                        let next = laidOutBytePosition(
                            at: NSPoint(x: gutterWidth + p.minX, y: projection.y(of: target) + 9)
                        )
                    else {
                        throw NateError.message(layoutLine(target).unavailableReason ?? "目标行缺少真实光标位置。")
                    }
                    head = next
                }
                return TextSelection(anchor: extend ? selection.anchor : head, head: head)
            }
            // 全部光标的原始边界均已取得才发布，失败不能留下只有部分光标移动的状态。
            viewSelections = after
            needsDisplay = true
            revealSelection()
            onSelection?()
            return true
        }
        catch {
            onStatus?(error.localizedDescription)
            return false
        }
    }

    /// 业务作用：按 Unicode 词字符边界跳转，不把字节位置当字符下标。
    /// 参数说明:
    /// - forward: 跳转方向。
    /// - extend: 保留每项原固定端以扩展选择。
    /// 返回：全部目标的词和字形边界完整时移动；一项超限则全部保持原状，不截取部分长词。
    @discardableResult
    func moveWord(forward: Bool, extend: Bool = false) -> Bool {
        // 候选尚未安全进入正文时，后续动作会丢失输入或沿旧坐标操作，确认失败必须原地停止。
        guard finishComposition() else {
            return false
        }
        let tree = document.text
        do {
            var navigation = try GraphemeNavigation(text: tree)
            var remaining = 100_000
            let after = try viewSelections.map {
                selection in
                var position = selection.head
                var enteredWord = false
                while true {
                    guard remaining > 0 else {
                        throw NateError.message("按词导航超过十万字形共享预算，原选择保持不变。")
                    }
                    remaining -= 1
                    let next = try navigation.boundary(from: position, forward: forward)
                    if next == position {
                        break
                    }
                    let cluster = tree.text(in: ByteRange(min(position, next), max(position, next)))
                    let isWord = cluster.unicodeScalars.contains {
                        wordBoundaries.contains($0.value)
                    }
                    if enteredWord && !isWord {
                        break
                    }
                    enteredWord = enteredWord || isWord
                    position = next
                }
                return TextSelection(anchor: extend ? selection.anchor : position, head: position)
            }
            // 多光标共用预算且全部完成后才发布，不能因后一个长词失败而留下部分移动。
            viewSelections = after
            needsDisplay = true
            revealSelection()
            onSelection?()
            return true
        }
        catch {
            onStatus?(error.localizedDescription)
            return false
        }
    }

    /// 业务作用：统一主动导航后的焦点与选区通知。
    /// 参数说明:
    /// - position: 已验证字节位置。
    /// 返回：没有候选和编辑保护且字节合法时定位；否则保留当前选择，不替用户丢弃候选。
    public func setCaret(_ position: Int) {
        guard composition == nil, !document.isEditingSuspended else {
            onStatus?("请先确认或取消候选并解除编辑保护，再定位正文。")
            return
        }
        guard document.text.isBoundary(position) else {
            return
        }
        wrappedCaretRun = nil
        viewSelections = [TextSelection(anchor: position, head: position)]
        needsDisplay = true
        revealSelection()
        onSelection?()
    }
}
