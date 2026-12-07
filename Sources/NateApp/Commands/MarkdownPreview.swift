import AppKit
import NateCore
import WebKit

extension ApplicationController {
    /// 业务作用：以当前实际编辑视图的已提交正文建立离线预览，不因打开新窗口间接确认输入法候选。
    /// 参数说明: 无。
    /// 返回：容量允许时打开只读快照窗口；原文档、恢复和保存状态保持原状。
    func previewMarkdown() {
        // 新窗口会转移输入焦点。候选或编辑保护仍在生效时保持原窗口。
        guard !closing, let document = active, let owner = mainWindow,
            let native = owner.window, NSApp.keyWindow === native, owner.editor.document === document.buffer,
            !document.closing, !owner.hasMarkedEditorInput,
            owner.hasDocumentPreviewFocus || quickFindContext(allowingStaleRectangle: true) != nil
        else {
            return
        }
        let source = document.buffer.snapshot.text
        guard source.byteCount <= MarkdownPreviewPage.maximumSourceBytes,
            source.lineCount <= MarkdownPreviewPage.maximumLines
        else {
            owner.status.stringValue = MarkdownPreviewPage.capacityMessage
            return
        }
        for controller in retainedWindows where controller is MarkdownPreviewWindow {
            controller.close()
        }
        let preview = MarkdownPreviewWindow(source: source, title: document.name, location: document.url)
        preview.window?.appearance = owner.window?.effectiveAppearance
        preview.onClose = { [weak self, weak preview] in
            self?.retainedWindows.removeAll { $0 === preview }
        }
        retainedWindows.append(preview)
        preview.showWindow(nil)
    }
}

@MainActor
private final class MarkdownPreviewWindow: NSWindowController, NSWindowDelegate {
    var onClose: (() -> Void)?
    private let web: WKWebView
    private var worker: Task<Void, Never>?

    /// 业务作用：固定本次正文并将 HTML 计算移出界面线程，网页只接收应用生成的被动内容。
    /// 参数说明:
    /// - source: 用户打开预览时的不可变正文。
    /// - title: 来源文档的显示名称。
    /// - location: 截取正文时源文件的位置，用于已授权的相对图片。
    /// 返回：拥有独立渲染和关闭生命周期的只读原生窗口。
    init(source: PieceTree, title: String, location: URL?) {
        let frame = NSRect(x: 0, y: 0, width: 800, height: 650)
        web = WKWebView(frame: frame, configuration: MarkdownReadingScript.configuration())
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title + " · Markdown 预览"
        window.isReleasedWhenClosed = false
        window.contentView = web
        super.init(window: window)
        window.delegate = self
        window.center()
        web.loadHTMLString(MarkdownPreviewPage.document(body: "<p>正在准备正文快照…</p>"), baseURL: nil)
        worker = Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = Result { try MarkdownPreviewPage.render(source, location: location) }
            await self?.present(outcome)
        }
    }

    /// 业务作用：窗口只接收当前应用交付的正文快照，系统归档不能重建旧正文。
    /// 参数说明:
    /// - coder: 系统尝试解码窗口的归档来源。
    /// 返回：不支持从窗口归档初始化。
    required init?(coder: NSCoder) {
        return nil
    }

    /// 业务作用：只把所属窗口仍在等待的完整结果交给离线页面。
    /// 参数说明:
    /// - outcome: 正文快照的完整 HTML 或准备失败原因。
    /// 返回：窗口未关闭时替换等待页；已关闭则丢弃迟到内容。
    private func present(_ outcome: Result<String, any Error>) {
        // 关闭会先清除工作句柄。已退出的窗口不再触发 WebKit 遍历或新内容加载。
        guard worker != nil else {
            return
        }
        worker = nil
        switch outcome {
        case .success(let html):
            web.loadHTMLString(html, baseURL: nil)
        case .failure(let error):
            let body = "<p>" + MarkdownPreviewPage.escape(error.localizedDescription) + "</p>"
            web.loadHTMLString(MarkdownPreviewPage.document(body: body), baseURL: nil)
        }
    }

    /// 业务作用：关闭预览先撤销发布资格，再释放后台任务和页面，避免保留已关闭窗口的正文。
    /// 参数说明:
    /// - notification: AppKit 发送的窗口关闭通知。
    /// 返回：取消本窗口的计算和加载，工作区释放该窗口的保留记录。
    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === window else {
            return
        }
        // 取消令牌无法撤回已经完成的线程结果，须先清除发布资格。
        let pending = worker
        worker = nil
        pending?.cancel()
        web.stopLoading()
        onClose?()
    }
}
