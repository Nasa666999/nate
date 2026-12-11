import Foundation

public enum MacroAction: Codable, Sendable {
    case input(String)
    case command(String)
    case lineSort(LineSortOptions)
    case clipboard(ClipboardPayload, adaptLineEndings: Bool)
    case editor(EditorCommand)
    case search(MacroSearchAction)
    case clipboardCopy(cutting: Bool, copyLineWithoutSelection: Bool)
    case pairInput(PairInputCommand)
    case completion(CompletionInputCommand)
    case jump(DocumentJump)
    case columnInsertion(ColumnInsertionValue)

    /// 业务作用：临时录制和命名宏统一估计原文及片段索引占用，空片段也必须计入保留容量。
    /// 参数说明: 无。
    /// 返回：包含动作值、完整文字及载荷索引的字节估计，不包括另行持有的编码归档。
    public func retainedByteEstimate() -> Int {
        var bytes = MemoryLayout<MacroAction>.stride
        switch self {
        case .columnInsertion(.text(let text)): bytes += text.utf8.count
        case .columnInsertion(.numbers): break
        case .completion(let command): bytes += command.prefix.utf8.count + command.replacement.utf8.count
        case .pairInput(let command):
            bytes +=
                command.pair.opening.utf8.count + command.pair.closing.utf8.count + command.input.utf8.count
        case .input(let text), .command(let text): bytes += text.utf8.count
        case .editor, .clipboardCopy, .jump: break
        case .search(let action):
            bytes += action.options.query.utf8.count + action.options.replacement.utf8.count
            if let scope = action.fileScope {
                bytes += (scope.directory?.utf8.count ?? 0) + scope.filters.utf8.count
                for project in scope.projects {
                    bytes +=
                        MemoryLayout<MacroFileSearchScope.Project>.stride
                        + (project.path?.utf8.count ?? 0)
                }
            }
        case .lineSort(let options): bytes += options.localeIdentifier.utf8.count
        case .clipboard(let payload, _):
            bytes +=
                payload.fragments.count * (MemoryLayout<ClipboardFragment>.stride + MemoryLayout<Int>.stride)
            bytes += payload.fragments.reduce(0) {
                $0 + $1.text.utf8.count
            }
        }
        return bytes
    }

    /// 业务作用：导入和播放前确认每个动作具有当前支持的明确语义，不能跳过未知动作后继续修改。
    /// 参数说明:
    /// - isFinalAction: 该动作是否处于列表末尾，只有末尾才能在交回原正文的操作权前切换标签。
    /// 返回：动作名称、输入容量和区域参数合法时继续，未知命令或超量内容时拒绝整份动作列表。
    public func validateSupport(isFinalAction: Bool = true) throws {
        switch self {
        case .columnInsertion(let value):
            try value.validate()
        case .search(let action):
            try action.validateSupport()
        case .jump(let destination):
            try destination.validate()
        case .input(let text):
            guard text.utf8.count <= 64 * 1024 * 1024 else {
                throw NateError.message("宏输入超过单次 64 MiB 预算。")
            }
        case .command(let name):
            if TabNavigationCommand(rawValue: name) != nil {
                // 切换后正文权限已经结束，必须在任何编辑前拒绝还有后续动作的列表。
                guard isFinalAction else {
                    throw NateError.message("宏的标签切换必须是最后一步。")
                }
                return
            }
            guard
                TextCommand(rawValue: name) != nil || BookmarkAction(rawValue: name)?.macroTitle != nil
                    || BracketNavigation(rawValue: name) != nil || QuickFindAction(rawValue: name) != nil
                    || ModificationNavigation(rawValue: name) != nil
                    || EditLocationDirection(rawValue: name) != nil
                    || LineEditCommand(archiveName: name) != nil || CommentEditCommand(rawValue: name) != nil
                    || MatchSelectionCommand(rawValue: name) != nil
                    || DocumentMarkCopyCommand(rawValue: name) != nil
                    || DocumentMarkClearCommand(rawValue: name) != nil
                    || DocumentMarkNavigationCommand(rawValue: name) != nil
                    || DocumentStyleMarkCommand(rawValue: name) != nil
                    || DocumentFoldCommand(rawValue: name) != nil
                    || DocumentLocationCopyCommand(rawValue: name) != nil
                    || WritingDirectionCommand(rawValue: name) != nil
                    || SoftWrappingCommand(rawValue: name) != nil
                    || RangeSelectionCommand(rawValue: name) != nil
                    || ScrollSynchronizationCommand(rawValue: name) != nil
                    || ActiveTabMoveCommand(rawValue: name) != nil
            else {
                let label = name.unicodeScalars.prefix(128).map {
                    $0.value < 32 ? "�" : String($0)
                }.joined()
                throw NateError.message("无法识别的编辑动作“" + label + "”。")
            }
        case .lineSort(let options):
            guard options.localeIdentifier.utf8.count <= 256,
                !options.localeIdentifier.utf8.contains(0),
                options.kind != .locale || !options.localeIdentifier.isEmpty
            else {
                throw NateError.message("宏排序的语言地区标识为空、包含 NUL 或超过 256 字节。")
            }
        case .clipboard, .editor, .clipboardCopy, .pairInput, .completion:
            break
        }
    }
}
