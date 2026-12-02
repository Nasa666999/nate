import AppKit
import NateCore
import NatePlatform

extension ApplicationController {
    /// 业务作用：统一文本菜单的事务入口和修改通知。
    /// 参数说明:
    /// - command: 完整转换命令。
    /// 返回：同步命令完整成功或后台准备已受理时为真，失败保留正文并显示原因。
    @discardableResult
    func edit(_ command: TextCommand) -> Bool {
        if let lineEdit = LineEditCommand(archiveName: command.rawValue) {
            return lineCommand(lineEdit)
        }
        if let options = command.lineSortOptions {
            return performLineSort(options) != nil
        }
        if command.requiresTextPreparation {
            return performTextConversion(command) != nil
        }
        // 掩盖只接受已经可见的正文选区，由焦点门禁拒绝尚未确认的候选。其它转换沿用正文确认入口。
        guard command.isSelectionMask || mainWindow?.editor.finishComposition() != false else {
            return false
        }
        guard let (active, _, editor) = quickFindContext() else {
            return false
        }
        do {
            let tabs = editor.tabSettings
            if command == .indent || command == .outdent {
                let plan = try PreparedLineIndentation(
                    snapshot: active.buffer.snapshot,
                    increasing: command == .indent,
                    settings: tabs
                )
                try active.buffer.commit(plan.transaction)
            }
            else if command.isSelectionMask {
                // 掩盖只记录实际写入当前选区的动作。空选区、相同内容或无权限时宏停止。
                guard try active.buffer.maskSelection(command) else {
                    if macroPlaying {
                        mainWindow?.status.stringValue = "宏已停止：当前选区没有可掩盖的正文。"
                    }
                    return false
                }
            }
            else {
                try active.buffer.perform(command, tabWidth: tabs.width, indentWithTabs: !tabs.useSpaces)
            }
            if macroRecording && !macroPlaying {
                appendRecordedMacroAction(.command(command.rawValue))
            }
            mainWindow?.editor.refresh(reveal: true)
            didEdit()
            return true
        }
        catch {
            if macroPlaying {
                mainWindow?.status.stringValue = "宏已停止：" + error.localizedDescription
            }
            else {
                SystemIntegration.alert("无法执行", error.localizedDescription)
            }
            return false
        }
    }

    /// 业务作用：将工具生成或用户指定文字作为普通输入事务。
    /// 参数说明:
    /// - text: 完整插入文字。
    /// 返回：输入或相同字节选择收束完整成功时为真，无编辑视图、容量不足或候选失败时为假。
    @discardableResult
    func insert(_ text: String) -> Bool {
        mainWindow?.editor.submitText(text) ?? false
    }

    /// 业务作用：按当前语言和实际选择切换行注释或添加块注释，菜单与宏使用同一正文入口。
    /// 参数说明:
    /// - command: 用户明确选择或宏归档中的注释意图。
    /// 返回：实际提交一次可撤销事务时为真；来源或规则无效时为假，宏停止后续动作。
    @discardableResult
    func comment(_ command: CommentEditCommand) -> Bool {
        // 候选尚未安全提交时，旧正文位置不能用于建立行或块注释的实际范围。
        guard mainWindow?.editor.finishComposition() != false,
            let (active, _, editor) = quickFindContext(),
            let selection = active.buffer.primarySelection
        else {
            return false
        }
        let tree = active.buffer.text
        do {
            guard let language = registry?.language(active.language) else {
                throw NateError.message("当前语言没有可用的注释规则。")
            }
            let changed: Bool
            if command == .block {
                guard !language.blockStart.isEmpty, !language.blockEnd.isEmpty else {
                    throw NateError.message("当前语言没有块注释规则。")
                }
                changed = try active.buffer.commit(
                    [
                        TextEdit(
                            selection.range,
                            language.blockStart + tree.text(in: selection.range) + language.blockEnd
                        )
                    ],
                    name: "块注释"
                )
            }
            else {
                guard !language.lineComment.isEmpty else {
                    throw NateError.message("当前语言没有行注释规则。")
                }
                let first = tree.lineNumber(at: selection.range.lower)
                let last = tree.lineNumber(at: max(selection.range.lower, selection.range.upper - 1))
                let ranges = (first...last).map {
                    tree.lineRange($0, includeEnding: false)
                }
                let remove = ranges.allSatisfy {
                    tree.text(in: $0).trimmingCharacters(in: .whitespaces).hasPrefix(language.lineComment)
                }
                let edits = ranges.map {
                    range -> TextEdit in
                    let text = tree.text(in: range)
                    let whitespace = String(
                        text.prefix {
                            $0 == " " || $0 == "\t"
                        }
                    )
                    let body = text.dropFirst(whitespace.count)
                    let value =
                        remove
                        ? whitespace + body.dropFirst(language.lineComment.count)
                        : whitespace + language.lineComment + body
                    return TextEdit(range, value)
                }
                changed = try active.buffer.commit(edits, name: "切换行注释")
            }
            // 只有实际正文变化成功提交后才录制注释动作并允许宏继续。
            guard changed else {
                return false
            }
            if macroRecording && !macroPlaying {
                appendRecordedMacroAction(.command(command.rawValue))
            }
            editor.refresh()
            didEdit()
            return true
        }
        catch {
            if macroPlaying {
                mainWindow?.status.stringValue = "宏已停止：" + error.localizedDescription
            }
            else {
                SystemIntegration.alert("注释", error.localizedDescription)
            }
            return false
        }
    }

    /// 业务作用：移动或拆分实际物理行及插入空行，菜单和宏共用当前正文和原生规则。
    /// 参数说明:
    /// - command: 用户明确选择或宏归档中的行命令。
    /// 返回：实际提交可撤销事务时为真并录制；没有可用目标、来源无效或失败时为假。
    @discardableResult
    func lineCommand(_ command: LineEditCommand) -> Bool {
        // 拆分行只接受可见的已提交选择。其它行命令仍须先确认候选并取得当前正文焦点。
        guard command == .splitPhysicalLines || mainWindow?.editor.finishComposition() != false,
            let (active, _, editor) = quickFindContext(), let selection = active.buffer.primarySelection
        else {
            return false
        }
        let tree = active.buffer.text
        do {
            let changed: Bool
            switch command {
            case .splitPhysicalLines:
                guard let transaction = try editor.preparePhysicalLineSplit() else {
                    mainWindow?.status.stringValue = "当前普通选区没有可拆分的原生视觉行。"
                    return false
                }
                // 原生断点完整验证后才一次提交真实换行，任何行失败都保持原正文。
                changed = try active.buffer.commit(transaction)
            case .blankAbove, .blankBelow:
                let first = tree.lineNumber(at: selection.range.lower)
                let last = tree.lineNumber(at: max(selection.range.lower, selection.range.upper - 1))
                let offset = command == .blankAbove ? tree.lineStart(first) : tree.lineRange(last).upper
                let transaction = try PreparedTransaction(
                    snapshot: active.buffer.snapshot,
                    edits: [TextEdit(ByteRange(offset, offset), editor.newline)],
                    name: "插入空行"
                )
                // 相邻 CR 与 LF 拼合只会改写已有行尾，不能发布为一条真实新增空行或推进宏。
                guard transaction.resultingText.lineCount == tree.lineCount + 1 else {
                    mainWindow?.status.stringValue = "当前行尾与相邻原行尾会合并，无法插入空行。"
                    return false
                }
                changed = try active.buffer.commit(transaction)
            case .moveLineUp, .moveLineDown:
                let buffer = active.buffer
                // 移动需要当前真实选区与邻行，不能用主项替代任意多光标或越过最后实际行。
                guard !buffer.isReadOnly,
                    let move = try PreparedPhysicalLineMove(
                        command,
                        snapshot: buffer.snapshot,
                        marks: buffer.markSnapshot,
                        bookmarks: buffer.bookmarkSnapshot
                    )
                else {
                    return false
                }
                // 发布前一起复验行序、原选择与标记代次，防止正文先移动而位置继续留在旧行。
                changed = try buffer.commit(move.transaction)
            }
            // 没有实际正文变化就没有可录制的行事务，不能给后续宏动作授予继续资格。
            guard changed else {
                return false
            }
            if macroRecording && !macroPlaying {
                appendRecordedMacroAction(.command(command.rawValue))
            }
            editor.refresh(reveal: true)
            didEdit()
            return true
        }
        catch {
            if macroPlaying {
                mainWindow?.status.stringValue = "宏已停止：" + error.localizedDescription
            }
            else {
                SystemIntegration.alert("行操作", error.localizedDescription)
            }
            return false
        }
    }

}
