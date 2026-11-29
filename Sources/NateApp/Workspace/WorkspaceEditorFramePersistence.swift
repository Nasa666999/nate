import AppKit
import NateCore
import NateUI

@MainActor
final class WorkspaceEditorFramePersistence {
    static let preferenceKey = "lastEditorWindowFrame"
    var pending: Task<Void, Never>?
}

private struct EditorFrameArchive: Codable {
    let format: Int
    let frame: WindowSessionFrame
    let display: WindowSessionFrame?
}

extension ApplicationController {
    /// 业务作用：恢复单窗口启动的独立位置，不依赖工作区和正文的恢复结果。
    /// 参数说明:
    /// - window: 尚未向用户显示的实际编辑窗口。
    /// 返回：有效归档或已有 AppKit 位置生效，损坏记录保留且沿用原生默认窗口。
    func restorePreferredEditorFrame(in window: EditorWindow) {
        let defaults = userConfiguration.defaults ?? .standard
        if let stored = preferredEditorFrame() {
            window.restoreEditorFrame(stored.frame, previousDisplay: stored.display)
        }
        else if defaults === UserDefaults.standard,
            defaults.object(forKey: WorkspaceEditorFramePersistence.preferenceKey) == nil,
            window.window?.setFrameUsingName("Nate.MainWindow") == true,
            let legacy = window.currentEditorFrame()
        {
            // 旧版只从原生归档迁移读取。任意新窗不能再以同一个名字覆盖别的窗口。
            window.restoreEditorFrame(legacy.frame)
        }
    }

    /// 业务作用：在完整会话的活动窗口几何与偏好一致时复用原显示器证据。
    /// 参数说明:
    /// - frame: 已验证的会话窗口原始边界。
    /// 返回：同一窗口、同一几何的原显示器可见范围，偏好不能覆盖不同会话的窗口。
    func previousEditorDisplay(matching frame: WindowSessionFrame) -> WindowSessionFrame? {
        guard let stored = preferredEditorFrame(), stored.frame == frame else {
            return nil
        }
        return stored.display
    }

    /// 业务作用：合并用户连续的移动或缩放，只让最后活动窗口发布稳定几何。
    /// 参数说明:
    /// - window: 发出真实移动或缩放通知的编辑窗口。
    /// 返回：安排短暂延迟保存，已有程序关闭或活动窗口改变时放弃旧任务。
    func schedulePreferredEditorFrame(from window: EditorWindow) {
        guard !closing, mainWindow === window else {
            return
        }
        let runtime = editorFramePersistence
        runtime.pending?.cancel()
        runtime.pending = Task { [weak self, weak window] in
            do {
                try await Task.sleep(for: .milliseconds(500))
            }
            catch {
                return
            }
            guard !Task.isCancelled else {
                return
            }
            runtime.pending = nil
            guard let self, let window, !closing, mainWindow === window else {
                return
            }
            writePreferredEditorFrame(from: window)
        }
    }

    /// 业务作用：正常关闭或终止前覆盖未完成的几何计时，取得最后的真实窗口边界。
    /// 参数说明:
    /// - window: 结束操作对应的编辑窗口，为空时没有可保存来源。
    /// 返回：活动窗口的合法普通几何与显示环境一次存入用户偏好。
    func flushPreferredEditorFrame(from window: EditorWindow?) {
        guard let window, mainWindow === window else {
            return
        }
        // 先撤销延迟记录，再捕获关闭瞬间，旧任务不能把较早的坐标写回。
        editorFramePersistence.pending?.cancel()
        editorFramePersistence.pending = nil
        writePreferredEditorFrame(from: window)
    }

    /// 业务作用：读取已知格式的普通窗口大小、位置和显示环境。
    /// 参数说明: 无。
    /// 返回：符合几何边界的独立记录，旧值未知或损坏时为空。
    private func preferredEditorFrame() -> EditorFrameArchive? {
        let defaults = userConfiguration.defaults ?? .standard
        guard let data = defaults.object(forKey: WorkspaceEditorFramePersistence.preferenceKey) as? Data,
            data.count <= 2048, let archive = try? JSONDecoder().decode(EditorFrameArchive.self, from: data),
            archive.format == 1, archive.frame.isValid, archive.display?.isValid != false
        else {
            return nil
        }
        return archive
    }

    /// 业务作用：把普通窗口的不变快照写入当前偏好域，避免全屏和最小化覆盖之前的窗口形态。
    /// 参数说明:
    /// - window: 已具备活动窗口发布资格的当前窗口。
    /// 返回：合法且发生变化时保存几何，编码失败时保留上一次记录。
    private func writePreferredEditorFrame(from window: EditorWindow) {
        guard let snapshot = window.currentEditorFrame() else {
            return
        }
        let prior = preferredEditorFrame()
        guard prior?.frame != snapshot.frame || prior?.display != snapshot.display else {
            return
        }
        let archive = EditorFrameArchive(format: 1, frame: snapshot.frame, display: snapshot.display)
        if let data = try? JSONEncoder().encode(archive) {
            (userConfiguration.defaults ?? .standard).set(
                data,
                forKey: WorkspaceEditorFramePersistence.preferenceKey
            )
        }
    }
}
