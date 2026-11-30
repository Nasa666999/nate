import AppKit
import NateCore

extension ApplicationController {
    /// 业务作用：窗口菜单根据实际活动标签与同窗邻项显示可用方向。
    /// 参数说明:
    /// - command: 当前标签向左或向右移动。
    /// 返回：当前窗口仍拥有该活动标签且存在目标邻项时为真。
    func canMoveActiveTab(_ command: ActiveTabMoveCommand) -> Bool {
        activeTabMoveSource(command) != nil
    }

    /// 业务作用：主菜单和宏移动同一真实窗口的活动标签，移动期间保留焦点与输入候选。
    /// 参数说明:
    /// - command: 依据当前顺序重新求值的相邻方向。
    /// 返回：实际重排成功才允许录制及宏继续；窗口失效、关闭或无邻项时保持原状。
    @discardableResult
    func moveActiveTab(_ command: ActiveTabMoveCommand) -> Bool {
        // 当前窗口或活动身份已改变时，不让旧指令根据其它窗口的顺序移动标签。
        guard let id = activeTabMoveSource(command), moveTab(id, action: command.rawValue) else {
            if macroPlaying {
                mainWindow?.status.stringValue = "宏已停止：当前标签没有可移动的邻项或窗口已改变。"
            }
            return false
        }
        // 只登记实际已发布的相对移动，回放时按目标窗口重新求邻项。
        if macroRecording, !macroPlaying {
            appendRecordedMacroAction(.command(command.rawValue))
        }
        return true
    }

    /// 业务作用：固定当前有资格移动的活动标签，同时让未提交的候选留在各自编辑视图中。
    /// 参数说明:
    /// - command: 待验证的相邻方向。
    /// 返回：真实工作区窗口内存在可移目标时提供活动文档身份，否则为空。
    private func activeTabMoveSource(_ command: ActiveTabMoveCommand) -> UUID? {
        // 关闭保护固定恢复索引，非活动窗口也没有当前主菜单的重排权。
        guard !closing, let window = mainWindow, window.window?.isKeyWindow == true,
            isWorkspaceWindowAvailable(window), let active, window.editor.document === active.buffer,
            !documents.contains(where: { $0.closing })
        else {
            return nil
        }
        let order = workspaceTabIDs(in: window)
        let id = active.buffer.id
        guard let index = order.firstIndex(of: id),
            command == .left ? index > 0 : index + 1 < order.count
        else {
            return nil
        }
        return id
    }

    /// 业务作用：只在原标签集合和顺序仍一致时发布元数据重排，活动正文和候选输入不被切换或确认。
    /// 参数说明:
    /// - move: 用户明确手势或上下文菜单产生的完整原顺序计划。
    /// 返回：完整接受或顺序原本未变时为真；退出、关闭中或旧来源时保留全部原顺序。
    @discardableResult
    func reorderTabs(_ move: DocumentOrderMove) -> Bool {
        // 退出或关闭已经固定文档保护范围，旧手势不能在其间重写工作区索引来源。
        guard !closing,
            !documents.contains(where: {
                $0.closing
            }),
            let sourceGeneration = move.sourceGeneration, let window = mainWindow,
            sourceGeneration == window.tabOrderIdentity,
            workspaceTabIDs(in: window) == move.original
        else {
            mainWindow?.status.stringValue = "标签集合或原顺序已改变，旧移动未执行。"
            return false
        }
        guard move.result != move.original else {
            return true
        }
        let key = ObjectIdentifier(window)
        if windowTabGroups[key] != nil {
            // 分组内重排只更新这扇窗口，其他窗口曾建立的独立顺序继续有效。
            windowTabGroups[key] = move.result
            refreshUI()
            return true
        }
        let byID = Dictionary(
            uniqueKeysWithValues: documents.map {
                ($0.buffer.id, $0)
            }
        )
        let reordered = move.result.compactMap {
            byID[$0]
        }
        guard reordered.count == documents.count else {
            return false
        }
        // 只发布相同对象的新排列，原文件写入者、克隆、完整选择和活动身份仍由原实例持有。
        documents = reordered
        refreshUI()
        scheduleRecovery()
        return true
    }

    /// 业务作用：按明确标签身份在当前窗口重排，不先切换正文或确认候选。
    /// 参数说明:
    /// - documentID: 原菜单或当前活动文档确认的标签身份。
    /// - action: 左移、右移、首位或末位的明确指令。
    /// 返回：实际变化并发布后为真，边界无变化、旧身份或失权时为假。
    @discardableResult
    func moveTab(_ documentID: UUID, action: String) -> Bool {
        let order = workspaceTabIDs(in: mainWindow)
        guard let index = order.firstIndex(of: documentID) else {
            return false
        }
        let before: UUID?
        switch action {
        case "moveTabLeft":
            before = index > 0 ? order[index - 1] : documentID
        case "moveTabRight":
            before = index + 2 < order.count ? order[index + 2] : nil
        case "moveTabFirst":
            before = order.first
        case "moveTabLast":
            before = nil
        default:
            return false
        }
        do {
            let move = try DocumentOrderMove(
                original: order,
                documentID: documentID,
                before: before,
                sourceGeneration: mainWindow?.tabOrderIdentity
            )
            return move.result != move.original && reorderTabs(move)
        }
        catch {
            mainWindow?.status.stringValue = error.localizedDescription
            return false
        }
    }
}
