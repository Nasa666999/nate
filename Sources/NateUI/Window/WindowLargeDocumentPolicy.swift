import AppKit

extension EditorWindow {
    /// 业务作用：偏好同步覆盖真实分屏，各侧按照其正文大小独立暂停高成本能力。
    /// 参数说明:
    /// - policy: 当前统一配置的阈值和暂停集合。
    /// 返回：配置变化时重新安排各个真实视口，文件和工作区保存状态保持。
    public func applyLargeDocumentPolicy(_ policy: LargeDocumentPresentationPolicy) {
        let changed = visibleEditorViews.filter { $0.largeDocumentPolicy != policy }
        guard !changed.isEmpty else {
            return
        }
        preservingWorkspaceViewports {
            for view in changed {
                view.applyLargeDocumentPolicy(policy)
            }
        }
    }
}
