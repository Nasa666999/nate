import AppKit
import NateUI

extension ApplicationController {
    /// 业务作用：拖出标签并有效释放后进入独立编辑窗口，正文始终留在共享工作区。
    /// 参数说明:
    /// - id: 拖动起点对应的实际文档身份。
    /// - generation: 源栏取得手势时的原顺序代次。
    /// - point: 本次释放的真实屏幕位置。
    /// - source: 仍持有标签的原编辑窗口。
    /// 返回：窗口和标签已在同一次操作中移动时为真，来源失效或无法建立独立窗时保留原窗口。
    func detachWorkspaceTab(_ id: UUID, generation: UUID, at point: NSPoint, from source: EditorWindow)
        -> Bool
    {
        let members = workspaceTabIDs(in: source)
        // 拆分不创建空白正文。先复验原代次、登记与实际显示区，再建立临时接收窗口。
        guard !closing, isWorkspaceWindowAvailable(source), source.tabOrderIdentity == generation,
            members.contains(id),
            let document = documents.first(where: { $0.buffer.id == id && !$0.closing }),
            let origin = source.window,
            let display = NSScreen.screens.first(where: { $0.visibleFrame.contains(point) })?.visibleFrame,
            !origin.styleMask.contains(.fullScreen), !origin.isMiniaturized
        else {
            return false
        }
        let width = min(origin.frame.width, display.width)
        let height = min(origin.frame.height, display.height)
        let frame = NSRect(
            x: max(display.minX, min(point.x - 36, display.maxX - width)),
            y: max(display.minY, min(point.y + 12, display.maxY) - height),
            width: width,
            height: height
        )
        if members.count == 1 {
            // 单标签已经拥有独立窗口，移动现有窗口能完整保留原分屏与正在输入的候选。
            origin.setFrame(frame, display: true)
            selectWorkspaceWindow(source)
            origin.makeKeyAndOrderFront(nil)
            return true
        }
        guard editorWindows.count < 32 else {
            return false
        }

        let existing = editorWindows
        let priorGroups = windowTabGroups
        let target = EditorWindow(document: document.buffer)
        target.window?.setFrame(frame, display: false)
        applyDisplaySettings(currentDisplaySettings(), to: target)
        target.setEditorTheme(themePreferences.compiled)

        // 接收窗暂不显示，先开放给同一移动流程复验；成功后才把窗口交给用户。
        beginWorkspaceTabGroups()
        workspaceWindows = existing + [target]
        windowTabGroups[ObjectIdentifier(target)] = []
        connect(target)
        let transfer = WindowTabTransfer(
            documentID: id,
            sourceGeneration: generation,
            destinationGeneration: target.tabOrderIdentity,
            before: nil
        )
        guard transferWorkspaceTab(transfer, from: source, to: target, focusDestination: true) else {
            // 接收失败时撤回仅供本次移动使用的窗口和分组，未登记的视图不能取得焦点。
            windowTabGroups = priorGroups
            workspaceWindows = existing
            target.window?.close()
            refreshUI()
            return false
        }
        target.window?.makeFirstResponder(target.editor)
        scheduleRecovery()
        return true
    }
}
