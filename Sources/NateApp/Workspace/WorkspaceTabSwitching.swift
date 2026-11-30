import AppKit
import NateCore
import NateUI

enum WorkspaceTabSwitchOrder: String, CaseIterable {
    case tabOrder
    case recentlyUsed

    static let preferenceKey = "tabSwitchOrder"

    /// 业务作用：为窗口菜单显示每种切换顺序。
    /// 参数说明: 无。
    /// 返回：与实际遍历规则一致的用户可读名称。
    var title: String {
        switch self {
        case .tabOrder: return "标签顺序"
        case .recentlyUsed: return "最近使用顺序"
        }
    }
}

@MainActor
final class WorkspaceTabSwitching {
    struct Cycle {
        weak var window: EditorWindow?
        let generation: UUID
        let order: [UUID]
        var selected: UUID
    }

    var visits: [ObjectIdentifier: [UUID]] = [:]
    var cycle: Cycle?
    var preferenceGeneration = UUID()
}

extension ApplicationController {
    /// 业务作用：按实际配置解释标签切换方式，首次使用保留标签顺序。
    /// 参数说明: 无。
    /// 返回：当前方式，无法识别的值使用默认且保留原值。
    var workspaceTabSwitchOrder: WorkspaceTabSwitchOrder {
        guard
            let value = configurationDefaults().object(forKey: WorkspaceTabSwitchOrder.preferenceKey)
                as? String
        else {
            return .tabOrder
        }
        return WorkspaceTabSwitchOrder(rawValue: value) ?? .tabOrder
    }

    /// 业务作用：偏好从“窗口”菜单明确切换，与四空格 Tab 正文输入偏好各自独立。
    /// 参数说明:
    /// - id: 菜单命令和完整排序值。
    /// 返回：识别后使用新遍历顺序并持久保存；无效命令不更新偏好。
    func chooseWorkspaceTabSwitchOrder(_ id: String) {
        guard let order = WorkspaceTabSwitchOrder(rawValue: String(id.dropFirst("tabSwitchOrder:".count))),
            !closing, mainWindow != nil
        else {
            return
        }
        finishWorkspaceTabCycle()
        workspaceTabSwitching.preferenceGeneration = UUID()
        configurationDefaults().set(order.rawValue, forKey: WorkspaceTabSwitchOrder.preferenceKey)
    }

    /// 业务作用：将已成功显示的标签移到所属窗口的访问历史首位。
    /// 参数说明:
    /// - id: 刚显示或结束键盘遍历后保留的文档身份。
    /// - window: 实际持有标签的窗口。
    /// 返回：仅保留当前窗口现存标签的有界历史，其他窗口的克隆不共享访问顺序。
    func rememberWorkspaceTab(_ id: UUID, in window: EditorWindow) {
        let members = Set(workspaceTabIDs(in: window))
        guard members.contains(id) else {
            return
        }
        let key = ObjectIdentifier(window)
        let previous = workspaceTabSwitching.visits[key] ?? []
        workspaceTabSwitching.visits[key] = [id] + previous.filter { $0 != id && members.contains($0) }
    }

    /// 业务作用：结束本轮 Control 遍历后只把最终停留标签记为新访问。
    /// 参数说明: 无。
    /// 返回：旧窗口或已移除标签不能获得访问资格；中途浏览的标签保留原顺序。
    func finishWorkspaceTabCycle() {
        guard let cycle = workspaceTabSwitching.cycle else {
            return
        }
        // 先交回键盘遍历状态，旧窗口或中途已切换的标签不能成为后续遍历起点。
        workspaceTabSwitching.cycle = nil
        if let window = cycle.window, isWorkspaceWindowAvailable(window),
            window.editor.document.id == cycle.selected
        {
            rememberWorkspaceTab(cycle.selected, in: window)
        }
    }

    /// 业务作用：主菜单、快捷键和宏把相邻浏览及明确位置交给同一窗口的标签导航。
    /// 参数说明:
    /// - command: 用户选择的浏览方向或可见位置。
    /// - event: 实际按键事件，仅相邻浏览使用 Control 的持续状态。
    /// 返回：目标实际激活时为真；原位、保护或来源失效时为假。
    @discardableResult
    func navigateTab(_ command: TabNavigationCommand, event: NSEvent? = nil) -> Bool {
        switch command {
        case .next: return cycleTab(forward: true, event: event)
        case .previous: return cycleTab(forward: false, event: event)
        case .position(let position):
            return navigateTab(to: position)
        }
    }

    /// 业务作用：按当前窗口的可见顺序确定位置，超出组内数量时选择该组末标签。
    /// 参数说明:
    /// - position: 一至九的明确可见位置。
    /// 返回：目标所在的真实窗口与稳定身份；原位、关闭、空组或后台窗口为空。
    func positionalTabDestination(_ position: TabNavigationCommand.Position) -> (EditorWindow, UUID)? {
        // 按位置只使用当前实际窗口，失去焦点不能把位置交给另一个工作区。
        guard !closing, let window = mainWindow, window.window?.isKeyWindow == true,
            isWorkspaceWindowAvailable(window), let activeID, window.editor.document.id == activeID
        else {
            return nil
        }
        let tabs = workspaceTabIDs(in: window)
        guard !tabs.isEmpty else {
            return nil
        }
        let target = tabs[min(position.rawValue, tabs.count) - 1]
        guard target != activeID, canActivateTabDuringNavigation(target) else {
            return nil
        }
        return (window, target)
    }

    /// 业务作用：位置切换按同一窗口的可见标签发布，候选确认仍由原激活入口控制。
    /// 参数说明:
    /// - position: 用户当前选定的可见位置。
    /// 返回：实际激活后才记录宏收尾；保护或原输入未确认时保留现有文档。
    private func navigateTab(to position: TabNavigationCommand.Position) -> Bool {
        guard let (window, target) = positionalTabDestination(position) else {
            return false
        }
        let recording = macroRecording && !macroPlaying ? macroRecordingGeneration : nil
        finishWorkspaceTabCycle()
        guard activate(target, in: window) else {
            return false
        }
        recordTerminalTabNavigation(.position(position), recording: recording)
        return true
    }

    /// 业务作用：按当前选择的顺序在所属窗口循环浏览标签。
    /// 参数说明:
    /// - forward: 正向切换，反向使用同一顺序。
    /// - event: 真实键盘事件，菜单单击时为空。
    /// 返回：实际切换时为真，在原标签录制时将切换登记为最后一步。
    @discardableResult
    func cycleTab(forward: Bool, event: NSEvent? = nil) -> Bool {
        guard let window = mainWindow, let activeID, !closing else {
            return false
        }
        let tabs = workspaceTabIDs(in: window)
        guard tabs.count > 1, tabs.contains(activeID) else {
            finishWorkspaceTabCycle()
            return false
        }
        let usingRecent = workspaceTabSwitchOrder == .recentlyUsed
        let holdingControl =
            usingRecent && event?.type == .keyDown && event?.modifierFlags.contains(.control) == true
            && event?.windowNumber == window.window?.windowNumber
        var cycle: WorkspaceTabSwitching.Cycle?
        if holdingControl, let pending = workspaceTabSwitching.cycle, pending.window === window,
            pending.selected == activeID, pending.generation == window.tabOrderIdentity
        {
            cycle = pending
        }
        else {
            finishWorkspaceTabCycle()
        }
        let order: [UUID]
        if let cycle {
            order = cycle.order
        }
        else if usingRecent {
            let members = Set(tabs)
            var found: Set<UUID> = []
            let history = workspaceTabSwitching.visits[ObjectIdentifier(window)] ?? []
            order = ([activeID] + history + tabs).filter {
                members.contains($0) && found.insert($0).inserted
            }
        }
        else {
            order = tabs
        }
        guard let index = order.firstIndex(of: activeID) else {
            return false
        }
        let next = order[(index + (forward ? 1 : order.count - 1)) % order.count]
        let recording = macroRecording && !macroPlaying ? macroRecordingGeneration : nil
        // 正在关闭的标签已失去交互资格；先核对目标，再交给会确认原候选的切换入口。
        guard canActivateTabDuringNavigation(next),
            activate(next, in: window, recordTabVisit: !holdingControl)
        else {
            finishWorkspaceTabCycle()
            return false
        }
        if holdingControl {
            // 中途只更新本轮光标，直到 Control 释放才把最终标签发布到最近使用顺序。
            workspaceTabSwitching.cycle = WorkspaceTabSwitching.Cycle(
                window: window,
                generation: window.tabOrderIdentity,
                order: order,
                selected: next
            )
        }
        let command: TabNavigationCommand = forward ? .next : .previous
        recordTerminalTabNavigation(command, recording: recording)
        return true
    }

    /// 业务作用：标签切换先确认目标仍参与窗口交互，再允许激活入口处理原候选。
    /// 参数说明:
    /// - target: 当前窗口顺序确认的目标文档身份。
    /// 返回：目标仍存在且未开始关闭时为真。
    private func canActivateTabDuringNavigation(_ target: UUID) -> Bool {
        documents.contains {
            $0.buffer.id == target && !$0.closing
        }
    }

    /// 业务作用：成功的原生相邻或位置切换使用同一宏收尾合同。
    /// 参数说明:
    /// - command: 刚刚成功激活目标的语义命令。
    /// - recording: 切换前固定的录制代次。
    /// 返回：同一录制内成功追加后收回其后续输入权；未录制时保持原状态。
    private func recordTerminalTabNavigation(_ command: TabNavigationCommand, recording: UUID?) {
        if let recording, macroRecordingGeneration == recording,
            appendRecordedMacroAction(.command(command.rawValue))
        {
            // 原正文已交回焦点，后续在新标签的输入不能进入旧录制。
            macroRecording = false
            refreshUI()
            refreshMacroLibraryPresentation()
        }
    }
}
