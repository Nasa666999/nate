import AppKit
import Foundation
import NateCore
import NateUI

extension ApplicationController {
    /// 业务作用：将当前真实编辑视图的正文作为独立表格快照，保留原文件和输入状态。
    /// 参数说明: 无。
    /// 返回：显式打开单个只读预览，关闭旧预览后释放其解析任务与正文快照。
    func previewDelimitedText() {
        // 进入独立窗口会移动焦点。候选或工作区保护未解除时，不让预览间接确认输入。
        guard let (document, owner, _) = quickFindContext(allowingStaleRectangle: true) else {
            return
        }
        let source = document.buffer.snapshot.text
        guard source.byteCount <= DelimitedTextPreview.maximumSourceBytes else {
            owner.status.stringValue = "表格预览最多读取 16 MiB 正文。"
            return
        }
        let name = document.url?.lastPathComponent ?? document.name
        let dialect: DelimitedTextPreview.Dialect =
            (name as NSString).pathExtension.lowercased() == "tsv" ? .tsv : .csv
        for controller in retainedWindows where controller is DelimitedPreviewWindow {
            controller.close()
        }
        let controller = DelimitedPreviewWindow(source: source, title: name, dialect: dialect)
        controller.window?.appearance = owner.window?.effectiveAppearance
        controller.onClose = { [weak self, weak controller] in
            self?.retainedWindows.removeAll { $0 === controller }
        }
        retainedWindows.append(controller)
        controller.showWindow(nil)
    }
}
