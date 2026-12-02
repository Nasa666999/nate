import AppKit
import Foundation
import NateCore
import NatePlatform
import NateStorage
import NateSyntax
import NateUI

extension ApplicationController {
    /// 业务作用：打印使用独立正文与样式快照，不触碰活动编辑器的布局和历史。
    /// 参数说明:
    /// - selectionOnly: 是否仅打印当前一个明确连续选区。
    /// - immediately: 是否按当前系统打印机和纸张设置，立即输出本次已准备的全部页面。
    /// 返回：完整样式可用时交给系统处理分页和输出；失败显示原因，不启动打印。
    func printDocument(selectionOnly: Bool = false, immediately: Bool = false) {
        guard !closing, !printing.busy else {
            return
        }
        // 打开模态面板本身也会转移输入焦点；候选期间先在原窗口反馈，不让错误弹窗间接确认候选。
        guard mainWindow?.hasMarkedEditorInput == false else {
            mainWindow?.status.stringValue = "请先确认或取消输入法候选，再发起打印。"
            return
        }
        printing.busy = true
        defer {
            printing.busy = false
        }
        do {
            let job = try prepareCurrentPrintJob(selectionOnly: selectionOnly)
            if immediately {
                // 立即打印没有确认页码的面板。沿用历史范围会让本次已准备的正文静默漏页，只重置独立作业的范围与目标。
                job.info.jobDisposition = .spool
                let attributes = job.info.dictionary()
                attributes[NSPrintInfo.AttributeKey.allPages] = NSNumber(value: true)
                attributes.removeObject(forKey: NSPrintInfo.AttributeKey.firstPage)
                attributes.removeObject(forKey: NSPrintInfo.AttributeKey.lastPage)
                attributes[NSPrintInfo.AttributeKey.selectionOnly] = NSNumber(value: false)
                attributes.removeObject(forKey: NSPrintInfo.AttributeKey.jobSavingURL)
            }
            let operation = NSPrintOperation(
                view: job.view,
                printInfo: job.info
            )
            operation.jobTitle = job.title
            operation.showsPrintPanel = !immediately
            operation.showsProgressPanel = true
            operation.printPanel.options.formUnion([
                .showsPageRange, .showsCopies, .showsPaperSize, .showsOrientation, .showsScaling,
                .showsPreview,
            ])
            let success = operation.run()
            if let failure = job.view.failure {
                throw NateError.message(failure)
            }
            mainWindow?.status.stringValue = success ? "打印作业已交由系统完成。" : "打印已取消，正文和保存状态保持原状。"
        }
        catch {
            SystemIntegration.alert("无法生成打印内容", error.localizedDescription)
        }
    }

    /// 业务作用：为打印、富文本导出和复制建立独立的固定样式，不修改原文件。
    /// 参数说明:
    /// - document: 要读取的文档。
    /// - snapshot: 本次输出已固定的正文；为空时读取该文档当前快照。
    /// - range: 实际原字节选区；为空时输出全文。
    /// 返回：按来源外观固定语法前景、背景和字体的只读快照；词法预算失效时拒绝部分输出。
    func styledSnapshot(
        _ document: WorkspaceDocument,
        snapshot: DocumentSnapshot? = nil,
        range: ByteRange? = nil
    ) throws -> NSAttributedString {
        let font = mainWindow?.editor.font ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let appearance = mainWindow?.editor.effectiveAppearance ?? NSApp.effectiveAppearance
        let source = snapshot ?? document.buffer.snapshot
        return try styledPrintSnapshot(
            snapshot: source,
            range: range ?? ByteRange(0, source.text.byteCount),
            language: document.language,
            udl: outputUserLanguage(document, appearance: appearance),
            font: font,
            fontZoomAdjustment: mainWindow?.editor.fontZoomAdjustment ?? 0,
            theme: mainWindow?.editor.editorTheme,
            appearance: appearance,
            rtl: mainWindow?.editor.rtl ?? false,
            color: .document
        )
    }

}
