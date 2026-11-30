import AppKit
import NateCore
import WebKit

extension ApplicationController {
    /// 业务作用：以当前实际编辑视图的已提交正文建立离线预览，不因打开新窗口间接确认输入法候选。
    /// 参数说明: 无。
    /// 返回：容量允许时打开只读快照窗口；原文档、恢复和保存状态保持原状。
    func previewMarkdown() {
        // 新窗口会转移输入焦点。候选或编辑保护仍在生效时保持原窗口。
        guard let (document, owner, _) = quickFindContext(allowingStaleRectangle: true) else {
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
        let preview = MarkdownPreviewWindow(source: source, title: document.name)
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
    /// 返回：拥有独立渲染和关闭生命周期的只读原生窗口。
    init(source: PieceTree, title: String) {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()
        let frame = NSRect(x: 0, y: 0, width: 800, height: 650)
        web = WKWebView(frame: frame, configuration: configuration)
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
            let outcome = Result { try MarkdownPreviewPage.render(source) }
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

private enum MarkdownPreviewPage {
    static let maximumSourceBytes = 4_194_304
    static let maximumLines = 50_000
    static let capacityMessage = "Markdown 预览最多读取 4 MiB 正文及五万个物理行。"

    /// 业务作用：把已固定的 Markdown 行转为受限的被动页面，保留代码原文，禁止部分预览冒充完整内容。
    /// 参数说明:
    /// - source: 由用户打开预览时选择的完整正文快照。
    /// 返回：完整的离线 HTML；取消、行数、字节、输出或计算超限时抛错。
    static func render(_ source: PieceTree) throws -> String {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        guard source.byteCount <= maximumSourceBytes, source.lineCount <= maximumLines else {
            throw NateError.message(capacityMessage)
        }
        try Task.checkCancellation()
        let lines = TextTransforms.lines(source.text())
        let maximumBodyBytes = 16_777_216
        var body = ""
        var bodyBytes = 0
        var code = false
        for line in lines {
            try Task.checkCancellation()
            guard .now < deadline else {
                throw NateError.message("Markdown 预览超过五秒，未显示部分正文。")
            }
            let value = line.body
            let block: String
            if value.hasPrefix("```") {
                code.toggle()
                block = code ? "<pre><code>" : "</code></pre>\n"
            }
            else if code {
                block = escape(value) + "\n"
            }
            else {
                block = textBlock(value) + "\n"
            }
            let blockBytes = block.utf8.count
            guard blockBytes <= maximumBodyBytes - bodyBytes else {
                throw NateError.message("Markdown 预览的页面正文超过 16 MiB，未显示部分正文。")
            }
            body += block
            bodyBytes += blockBytes
        }
        try Task.checkCancellation()
        guard .now < deadline else {
            throw NateError.message("Markdown 预览超过五秒，未显示部分正文。")
        }
        guard !code || bodyBytes + "</code></pre>".utf8.count <= maximumBodyBytes else {
            throw NateError.message("Markdown 预览的页面正文超过 16 MiB，未显示部分正文。")
        }
        return document(body: body + (code ? "</code></pre>" : ""))
    }

    /// 业务作用：按明确的行首标记产生标题、条目、引用或正文，标记以外的部分始终作为文字。
    /// 参数说明:
    /// - value: 不含物理结束符的一行正文。
    /// 返回：当前行的安全 HTML 片段。
    private static func textBlock(_ value: String) -> String {
        let hashes = value.prefix { $0 == "#" }.count
        if (1...6).contains(hashes) {
            let title = String(value.dropFirst(hashes)).trimmingCharacters(in: .whitespaces)
            return "<h\(hashes)>\(escape(title))</h\(hashes)>"
        }
        if value.hasPrefix("- ") || value.hasPrefix("* ") {
            return "<p>• \(escape(String(value.dropFirst(2))))</p>"
        }
        if value.hasPrefix("> ") {
            return "<blockquote>\(escape(String(value.dropFirst(2))))</blockquote>"
        }
        return value.isEmpty ? "<br>" : "<p>\(escape(value))</p>"
    }

    /// 业务作用：将来源文字保留在 HTML 文字位置，链接、标签及脚本外观不能成为活动页面内容。
    /// 参数说明:
    /// - text: 需要显示的原文或失败原因。
    /// 返回：经 HTML 转义的完整文字。
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// 业务作用：为生成内容施加独立的离线策略，只开放内联排版样式。
    /// 参数说明:
    /// - body: 应用已经转义和验证的 HTML 正文。
    /// 返回：WebKit 可直接读取的独立离线页面。
    static func document(body: String) -> String {
        """
        <!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
        <style>body{font:16px -apple-system;padding:32px;line-height:1.6;color:#243247}pre{background:#edf2f7;padding:16px;overflow:auto}blockquote{border-left:3px solid #3689df;padding-left:16px;color:#637386}h1,h2{border-bottom:1px solid #dae2ec}</style>
        \(body)
        """
    }
}
