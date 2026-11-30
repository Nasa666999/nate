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
    private struct CodeFence {
        let delimiter: UInt8
        let length: Int
        let indentation: Int
    }

    private struct OpenList {
        let marker: UInt8
        let element: String
        var closing: String {
            "</" + element + ">\n"
        }
    }

    static let maximumSourceBytes = 4_194_304
    static let maximumLines = 50_000
    static let capacityMessage = "Markdown 预览最多读取 4 MiB 正文及五万个物理行。"
    private static let inlineSyntax = CharacterSet(charactersIn: "\\*_~`[<&")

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
        var openFence: CodeFence?
        var openList: OpenList?
        for line in lines {
            try Task.checkCancellation()
            guard .now < deadline else {
                throw NateError.message("Markdown 预览超过五秒，未显示部分正文。")
            }
            let value = line.body
            let bytes = value.utf8
            let indentation = bytes.prefix(4).prefix(while: { $0 == 32 }).count
            let unindented = bytes.dropFirst(indentation)
            let prefix = indentation < 4 ? fencePrefix(unindented, indentation: indentation) : nil
            let block: String
            if let fence = openFence {
                // 示例中的短围栏、另一种围栏和带说明文字的行仍属于代码正文。
                if let (candidate, suffix) = prefix, candidate.delimiter == fence.delimiter,
                    candidate.length >= fence.length, suffix.allSatisfy({ $0 == 32 || $0 == 9 })
                {
                    openFence = nil
                    block = "</code></pre>\n"
                }
                else {
                    let removed = min(indentation, fence.indentation)
                    block = escape(String(decoding: bytes.dropFirst(removed), as: UTF8.self)) + "\n"
                }
            }
            else if let (candidate, suffix) = prefix, candidate.delimiter == 126 || !suffix.contains(96) {
                openFence = candidate
                block = (openList?.closing ?? "") + "<pre><code>"
                openList = nil
            }
            else if indentation < 4, let (marker, ordinal, content) = listItem(unindented) {
                let item = try "<li>\(inline(content, deadline: deadline))</li>\n"
                if openList?.marker == marker {
                    block = item
                }
                else {
                    let previous = openList?.closing ?? ""
                    let element = ordinal == nil ? "ul" : "ol"
                    openList = OpenList(marker: marker, element: element)
                    var attributes = ""
                    if let ordinal, ordinal != 1 {
                        attributes = " start=\"\(ordinal)\""
                    }
                    block = previous + "<" + element + attributes + ">\n" + item
                }
            }
            else if openList != nil, bytes.allSatisfy({ $0 == 32 || $0 == 9 }) {
                block = ""
            }
            else {
                block = try (openList?.closing ?? "") + textBlock(value, deadline: deadline) + "\n"
                openList = nil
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
        let endOfBody = openFence == nil ? (openList?.closing ?? "") : "</code></pre>"
        guard bodyBytes + endOfBody.utf8.count <= maximumBodyBytes else {
            throw NateError.message("Markdown 预览的页面正文超过 16 MiB，未显示部分正文。")
        }
        return document(body: body + endOfBody)
    }

    /// 业务作用：识别代码围栏的原始 ASCII 字节，保留标记种类、长度与外层缩进供闭合时核对。
    /// 参数说明:
    /// - candidate: 已去除最多三个前导空格的物理行字节。
    /// - indentation: 实际去除的空格数。
    /// 返回：由至少三个同类型标记组成的合法前缀及其余原字节，否则返回空。
    private static func fencePrefix(
        _ candidate: String.UTF8View.SubSequence,
        indentation: Int
    ) -> (CodeFence, String.UTF8View.SubSequence)? {
        guard let marker = candidate.first, marker == 96 || marker == 126 else {
            return nil
        }
        let length = candidate.prefix(while: { $0 == marker }).count
        guard length >= 3 else {
            return nil
        }
        return (
            CodeFence(delimiter: marker, length: length, indentation: indentation),
            candidate.dropFirst(length)
        )
    }

    /// 业务作用：从物理行读取顶层列表标记，有序列表首项保留源编号，后续显示按项依次递增。
    /// 参数说明:
    /// - item: 已去除最多三个前导空格的物理行字节。
    /// 返回：标记、可选起始数字与项文字；小数、过长编号和无分隔空白的文字不构成列表。
    private static func listItem(_ item: String.UTF8View.SubSequence)
        -> (marker: UInt8, ordinal: Int?, content: String)?
    {
        let digits = item.prefix(10).prefix(while: { (48...57).contains($0) })
        guard digits.count <= 9, let marker = item.dropFirst(digits.count).first else {
            return nil
        }
        let ordinal: Int?
        if digits.isEmpty {
            guard marker == 42 || marker == 43 || marker == 45 else {
                return nil
            }
            ordinal = nil
        }
        else {
            guard marker == 46 || marker == 41 else {
                return nil
            }
            ordinal = Int(String(decoding: digits, as: UTF8.self))
        }
        let remainder = item.dropFirst(digits.count + 1)
        if let first = remainder.first, first != 32 && first != 9 {
            return nil
        }
        let content = remainder.drop(while: { $0 == 32 || $0 == 9 })
        return (marker, ordinal, String(decoding: content, as: UTF8.self))
    }

    /// 业务作用：按行首标记确定标题、引用或普通文字，块内内容沿用正文的行内语义。
    /// 参数说明:
    /// - value: 不含物理结束符的一行正文。
    /// - deadline: 本次完整页面准备的共同截止。
    /// 返回：当前行的安全 HTML 片段；取消或超时时整页停止准备。
    private static func textBlock(_ value: String, deadline: ContinuousClock.Instant) throws -> String {
        let hashes = value.prefix { $0 == "#" }.count
        if (1...6).contains(hashes) {
            let title = String(value.dropFirst(hashes)).trimmingCharacters(in: .whitespaces)
            return try "<h\(hashes)>\(inline(title, deadline: deadline))</h\(hashes)>"
        }
        if value.hasPrefix("> ") {
            return try "<blockquote>\(inline(String(value.dropFirst(2)), deadline: deadline))</blockquote>"
        }
        return try value.isEmpty ? "<br>" : "<p>\(inline(value, deadline: deadline))</p>"
    }

    /// 业务作用：只把 Foundation 提取的行内意图生成样式，原始 HTML 和外部地址不会变成活动元素。
    /// 参数说明:
    /// - value: 已确定块类型后的原始行内文字。
    /// - deadline: 整个 Markdown 页面共享的后台准备截止。
    /// 返回：可显示的安全片段；超长或无法解析的行仍完整显示原文，取消或超时停止整页。
    private static func inline(_ value: String, deadline: ContinuousClock.Instant) throws -> String {
        // 系统行内解析调用不可中途撤销，因此先限制单次输入。较长原文保留为可选择的文字。
        guard value.utf8.count <= 65_536, value.rangeOfCharacter(from: inlineSyntax) != nil else {
            return escape(value)
        }
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .throwError
        )
        guard let attributed = try? AttributedString(markdown: value, options: options) else {
            return escape(value)
        }
        var result = ""
        for run in attributed.runs {
            try Task.checkCancellation()
            guard .now < deadline else {
                throw NateError.message("Markdown 预览超过五秒，未显示部分正文。")
            }
            var text = escape(String(attributed[run.range].characters))
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) {
                text = "<code>" + text + "</code>"
            }
            if intent.contains(.emphasized) {
                text = "<em>" + text + "</em>"
            }
            if intent.contains(.stronglyEmphasized) {
                text = "<strong>" + text + "</strong>"
            }
            if intent.contains(.strikethrough) {
                text = "<del>" + text + "</del>"
            }
            // 地址只作为可阅读的提示文字。页面没有链接导航或图像节点，无需访问外部资源。
            if let target = run.imageURL ?? run.link {
                text =
                    "<span class=\"reference\" title=\"" + escape(target.absoluteString) + "\">" + text
                    + "</span>"
            }
            result += text
        }
        return result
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
        <style>body{font:16px -apple-system;padding:32px;line-height:1.6;color:#243247}pre{background:#edf2f7;padding:16px;overflow:auto}p,li,blockquote,h1,h2,h3,h4,h5,h6{white-space:pre-wrap;overflow-wrap:anywhere}code{background:#edf2f7}blockquote{border-left:3px solid #3689df;padding-left:16px;color:#637386}h1,h2{border-bottom:1px solid #dae2ec}.reference{text-decoration:underline dotted;text-underline-offset:.18em}</style>
        \(body)
        """
    }
}
