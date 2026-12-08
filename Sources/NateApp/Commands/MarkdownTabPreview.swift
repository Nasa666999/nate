import AppKit
import NateCore
import NateUI
import WebKit

extension WorkspaceDocument {
    /// 业务作用：让命名的 Markdown 文件和明确以 Markdown 编辑的未命名文档共享同一预览入口。
    /// 参数说明: 无。
    /// 返回：当前视图可用预览时为真，不读取磁盘内容。
    var supportsMarkdownPreview: Bool {
        let suffix = ((url?.lastPathComponent ?? name) as NSString).pathExtension.lowercased()
        return suffix == "md" || suffix == "markdown" || language == "markdown"
            || language.hasPrefix("udl:Markdown (preinstalled")
    }
}

extension ApplicationController {
    /// 业务作用：对实际注册的标签切换 Markdown 模式，不隐式确认仍在组合的正文。
    /// 参数说明:
    /// - mode: 用户通过原生入口选择的预览方式。
    /// - document: 此动作对应的工作区正文。
    /// - window: 此标签所在的已注册窗口。
    /// 返回：模式和阅读区同步呈现。输入受保护、关闭或标签资格失效时保留原状态。
    func setMarkdownPreviewMode(
        _ mode: MarkdownPreviewMode,
        for document: WorkspaceDocument,
        in window: EditorWindow
    ) {
        guard !closing, !document.closing, document.supportsMarkdownPreview,
            isWorkspaceWindowAvailable(window), workspaceTabIDs(in: window).contains(document.buffer.id)
        else {
            return
        }
        // 模式由共享文档持有，隐藏任一窗口的源码前都必须保留该窗口的原生候选。
        guard markdownModePreservesInput(mode, for: document, in: window) else {
            window.status.stringValue = "请先确认或取消相关窗口中的输入法候选。"
            return
        }
        if window.editor.document !== document.buffer, !activate(document.buffer.id, in: window) {
            return
        }
        document.markdownPreviewMode = mode
        refreshUI()
    }

    /// 业务作用：判断共享预览模式是否会转移仍持有候选的源码焦点。
    /// 参数说明:
    /// - mode: 用户请求的预览方式。
    /// - document: 被操作标签的共享正文。
    /// - window: 发起菜单动作的窗口。
    /// 返回：发起窗口可以操作，且没有会被隐藏的窗口持有组合文本时为真。
    func markdownModePreservesInput(
        _ mode: MarkdownPreviewMode,
        for document: WorkspaceDocument,
        in window: EditorWindow
    ) -> Bool {
        guard !window.hasMarkedEditorInput else {
            return false
        }
        return mode != .reader
            || !editorWindows.contains {
                $0.editor.document === document.buffer && $0.hasMarkedEditorInput
            }
    }

    /// 业务作用：使每扇窗口只持有活动标签的预览，并在共享正文变更后刷新实际阅读区。
    /// 参数说明:
    /// - window: 当前具备编辑视图的原生窗口。
    /// - document: 当前属于该窗口的真实活动正文。
    /// 返回：根据标签模式显示或移除预览，切换来源时取消旧后台工作。
    func refreshMarkdownTabPreview(in window: EditorWindow, document: WorkspaceDocument?) {
        let key = ObjectIdentifier(window)
        guard let document, window.editor.document === document.buffer, !document.closing,
            document.supportsMarkdownPreview, document.markdownPreviewMode != .source
        else {
            markdownTabPreviews.removeValue(forKey: key)?.stop()
            window.showDocumentPreview(nil, showsSource: true)
            return
        }
        let pane: MarkdownTabPreview
        if let existing = markdownTabPreviews[key], existing.document === document, existing.owner === window
        {
            pane = existing
        }
        else {
            // 先撤销离开标签的页面资格，再安装新的阅读区，已载入正文不能借同一个 WebKit 实例显示到别处。
            markdownTabPreviews.removeValue(forKey: key)?.stop()
            pane = MarkdownTabPreview(owner: window, document: document)
            markdownTabPreviews[key] = pane
        }
        window.showDocumentPreview(
            pane,
            showsSource: document.markdownPreviewMode == .split,
            reader: pane.web
        )
        pane.refresh()
    }
}

@MainActor
final class MarkdownTabPreview: NSView {
    private struct ReadingPage {
        let id: String
        let revision: UInt64
        let text: PieceTree
    }

    weak var owner: EditorWindow?
    weak var document: WorkspaceDocument?
    let web: WKWebView
    let feedback = NSTextField(wrappingLabelWithString: "")
    private var pending: Task<Void, Never>?
    private var imageDownload: Task<Void, Never>?
    private var request = UUID()
    private var requestedRevision: UInt64?
    private var requestedLocation: URL?
    private(set) var renderedRevision: UInt64?
    private var renderedPage: String?
    private var readingPage: ReadingPage?
    private var waitingBody: (String, UInt64, UUID)?
    private var ready = false
    private var active = true
    private var scrollingSource = false
    private var synchronizedLine: Int?
    private var pendingSourceScroll: (anchor: TextSelection, revision: UInt64)?
    private var observedSourceBounds: NSRect?
    private weak var observedClip: NSClipView?

    /// 业务作用：为当前标签建立独立离线阅读区，保留可复制的网页文本及原生错误反馈。
    /// 参数说明:
    /// - owner: 持有本阅读区的窗口。
    /// - document: 本阅读区唯一允许呈现的正文来源。
    /// 返回：内嵌的 WebKit 视口，不请求原文中的网络地址。
    init(owner: EditorWindow, document: WorkspaceDocument) {
        self.owner = owner
        self.document = document
        let configuration = MarkdownReadingScript.configuration()
        let messages = MarkdownReadingMessages()
        configuration.userContentController.add(
            messages,
            contentWorld: MarkdownReadingScript.world,
            name: MarkdownReadingScript.channel
        )
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: MarkdownReadingScript.source,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true,
                in: MarkdownReadingScript.world
            )
        )
        web = WKWebView(frame: .zero, configuration: configuration)
        super.init(frame: .zero)
        messages.owner = self
        feedback.isHidden = true
        feedback.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [feedback, web])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        // 两个源码克隆也可能同时可见，阅读区需要独立的文字空间，避免只剩网页边距。
        let minimumWidth = widthAnchor.constraint(greaterThanOrEqualToConstant: 64)
        minimumWidth.priority = NSLayoutConstraint.Priority(499.5)
        // 空间恢复时先展开到可连续阅读的宽度，窄窗下仍优先保留各源码栏的可点击文字。
        let readingWidth = widthAnchor.constraint(greaterThanOrEqualToConstant: 128)
        readingWidth.priority = NSLayoutConstraint.Priority(498)
        NSLayoutConstraint.activate([
            minimumWidth,
            readingWidth,
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            web.widthAnchor.constraint(equalTo: stack.widthAnchor),
            feedback.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16),
        ])
        web.loadHTMLString(
            MarkdownPreviewPage.document(
                body: "<main><p>正在准备 Markdown 预览…</p></main>"
            ),
            baseURL: nil
        )
    }

    /// 业务作用：预览只能由活动正文建立，系统归档不能恢复已取消的旧阅读区。
    /// 参数说明:
    /// - coder: 系统尝试解码的归档。
    /// 返回：没有可复验正文身份时拒绝归档恢复。
    required init?(coder: NSCoder) {
        nil
    }

    /// 业务作用：合并连续正文提交，并将完整渲染移到后台，避免阻塞键盘与候选。
    /// 参数说明: 无。
    /// 返回：仅对当前新修订排队；相同正文的菜单、焦点或保存状态刷新不重复解析。
    func refresh() {
        observeSourceScroll()
        if document?.markdownPreviewMode != .split || document?.markdownScrollSynchronization != true {
            pendingSourceScroll = nil
        }
        guard let document, !document.closing,
            requestedRevision != document.buffer.revision || requestedLocation != document.url
        else {
            return
        }
        let snapshot = document.buffer.snapshot
        let location = document.url
        requestedRevision = snapshot.revision
        requestedLocation = location
        let token = UUID()
        // 先撤销旧发布资格，已经开始的旧解析即使在取消后返回也不能替换当前阅读区。
        request = token
        pending?.cancel()
        waitingBody = nil
        if let page = renderedPage {
            renderedPage = nil
            imageDownload?.cancel()
            imageDownload = nil
            web.callAsyncJavaScript(
                "nateMarkdown.pauseImageActions(page)",
                arguments: ["page": page],
                in: nil,
                in: MarkdownReadingScript.world,
                completionHandler: nil
            )
        }
        pending = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(120))
                let html = try MarkdownPreviewPage.renderBody(
                    snapshot.text,
                    location: location,
                    allowsRemoteImages: true
                )
                try Task.checkCancellation()
                await self?.publish(.success(html), revision: snapshot.revision, token: token)
            }
            catch is CancellationError {
                return
            }
            catch {
                await self?.publish(.failure(error), revision: snapshot.revision, token: token)
            }
        }
    }

    /// 业务作用：离开标签时同时撤销后台任务与网页导航资格。
    /// 参数说明: 无。
    /// 返回：停止旧页面加载，已结束任务无法再次发布。
    func stop() {
        active = false
        request = UUID()
        pending?.cancel()
        pending = nil
        waitingBody = nil
        pendingSourceScroll = nil
        readingPage = nil
        imageDownload?.cancel()
        imageDownload = nil
        NotificationCenter.default.removeObserver(self)
        web.stopLoading()
    }

    /// 业务作用：只发布仍属于当前标签和修订的完整离线页面。
    /// 参数说明:
    /// - outcome: 完整页面或具体生成失败原因。
    /// - revision: 本页面渲染所固定的正文修订。
    /// - token: 对应同一渲染请求的唯一身份。
    /// 返回：成功替换页面；失败保留可用的上一版本并显示原因。
    private func publish(_ outcome: Result<String, any Error>, revision: UInt64, token: UUID) {
        // 文档身份与修订必须仍相同。标签切换或后台重载后的旧结果没有页面写入权限。
        guard request == token, current(revision)
        else {
            return
        }
        pending = nil
        switch outcome {
        case .success(let html):
            if ready {
                replacePage(html, revision: revision, token: token)
            }
            else {
                waitingBody = (html, revision, token)
            }
        case .failure(let error):
            showFailure(error)
        }
    }

    /// 业务作用：复验当前标签正文和文件位置对阅读区的发布资格。
    /// 参数说明:
    /// - revision: 对应待发布页面或联动动作的正文修订。
    /// 返回：原窗口、正文、修订和资源基准仍有效时为真。
    private func current(_ revision: UInt64) -> Bool {
        guard active, let document, !document.closing, document.buffer.revision == revision,
            owner?.editor.document === document.buffer, document.url == requestedLocation
        else {
            return false
        }
        return true
    }

    /// 业务作用：在同一被动页面替换完整正文，保留用户正在阅读的源段落。
    /// 参数说明:
    /// - body: 应用生成的完整被动正文。
    /// - revision: 该页面的正文修订。
    /// - token: 本轮渲染请求的唯一身份。
    /// 返回：只接受仍有效的页面完成状态，旧图片请求不能更新新页面。
    private func replacePage(_ body: String, revision: UInt64, token: UUID) {
        guard let document else {
            return
        }
        let page = ReadingPage(id: token.uuidString, revision: revision, text: document.buffer.text)
        guard let previous = readingPage, previous.revision != revision else {
            installPage(body, page: page, token: token, anchor: [:])
            return
        }
        web.callAsyncJavaScript(
            "return nateMarkdown.readingAnchor()",
            arguments: [:],
            in: nil,
            in: MarkdownReadingScript.world
        ) { [weak self] result in
            // 等待网页报告实际可见的块时可能已换标签或编辑，过期查询不能安装整页。
            guard let self, self.request == token, self.current(revision) else {
                return
            }
            let evidence = (try? result.get()) as? [String: Any]
            let anchor = self.mappedReadingAnchor(evidence, from: previous)
            self.installPage(body, page: page, token: token, anchor: anchor)
        }
    }

    /// 业务作用：沿实际编辑修订将旧阅读块映射到新正文，即使其他块拥有相同文字也能保持原位置。
    /// 参数说明:
    /// - evidence: 从当前隔离网页取得的原页面身份及源行。
    /// - previous: 原页面固定的正文和修订。
    /// 返回：换页时使用的原行和目标行，位置证据丢失或整行被删时回退到内容匹配。
    private func mappedReadingAnchor(_ evidence: [String: Any]?, from previous: ReadingPage) -> [String: Any]
    {
        guard let buffer = document?.buffer, evidence?["page"] as? String == previous.id,
            let line = evidence?["line"] as? Int, (0..<previous.text.lineCount).contains(line)
        else {
            return [:]
        }
        let start = previous.text.lineStart(line)
        let end = previous.text.lineStart(line + 1)
        let original = TextSelection(anchor: start, head: end)
        guard let mapped = buffer.mapSelections([original], from: previous.revision)?.first,
            mapped.anchor < mapped.head
        else {
            return [:]
        }
        return ["page": previous.id, "oldLine": line, "newLine": buffer.text.lineNumber(at: mapped.anchor)]
    }

    /// 业务作用：一次交付完整页面，并在可复验时用映射位置恢复阅读。
    /// 参数说明:
    /// - body: 应用生成的经过转义的完整正文。
    /// - page: 本次页面的身份、正文和修订。
    /// - token: 控制本轮结果是否仍可发布的请求。
    /// - anchor: 仍属于实际旧页的阅读位置证据。
    /// 返回：登记真正交给 WebKit 的正文，当前请求仍有效时启用新页的动作。
    private func installPage(_ body: String, page: ReadingPage, token: UUID, anchor: [String: Any]) {
        let firstPage = renderedRevision == nil
        synchronizedLine = nil
        web.callAsyncJavaScript(
            "nateMarkdown.replace(body, page, anchor)",
            arguments: ["body": body, "page": page.id, "anchor": anchor],
            in: nil,
            in: MarkdownReadingScript.world
        ) { [weak self] result in
            guard let self, self.active else {
                return
            }
            // 后续修订可能已开始计算，但屏幕既已显示本页，下次仍需用这份快照解释网页报告的源行。
            if case .success = result {
                self.readingPage = page
            }
            guard self.request == token, self.current(page.revision) else {
                return
            }
            switch result {
            case .success:
                self.feedback.isHidden = true
                self.renderedPage = page.id
                self.renderedRevision = page.revision
                // 只有首次呈现或等待期间的真实滚动才以源码顶行为准，纯正文更新继续保留阅读段落。
                if firstPage || self.pendingSourceScroll != nil {
                    self.sourceScrolled(afterPublication: true)
                }
            case .failure(let error):
                self.showFailure(error)
            }
        }
    }

    /// 业务作用：在保留可读完整页面的同时说明当前修订准备失败。
    /// 参数说明:
    /// - error: 当前页面准备失败的具体原因。
    /// 返回：显示原生反馈，已有正文和原编辑状态保持。
    private func showFailure(_ error: Error) {
        feedback.stringValue =
            renderedRevision == nil
            ? error.localizedDescription : "正在显示上一版本 · " + error.localizedDescription
        feedback.isHidden = false
        if renderedRevision == nil, ready {
            web.callAsyncJavaScript(
                "nateMarkdown.replace('', '')",
                arguments: [:],
                in: nil,
                in: MarkdownReadingScript.world,
                completionHandler: nil
            )
        }
    }

    /// 业务作用：仅观察当前负责显示源码的原生滚动容器，分屏变换撤销旧视口的联动。
    /// 参数说明: 无。
    /// 返回：实际容器变更后重新订阅，原容器后续动作不影响页面。
    private func observeSourceScroll() {
        let clip = owner?.editor.enclosingScrollView?.contentView
        guard observedClip !== clip else {
            return
        }
        NotificationCenter.default.removeObserver(self)
        observedClip = clip
        observedSourceBounds = clip?.bounds
        pendingSourceScroll = nil
        synchronizedLine = nil
        guard let clip else {
            return
        }
        clip.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sourceBoundsChanged(_:)),
            name: NSView.boundsDidChangeNotification,
            object: clip
        )
    }

    /// 业务作用：转发有效源码纵向滚动，编辑后显示光标和重新布局的自动位移只更新观察基线。
    /// 参数说明:
    /// - notification: 当前原生滚动容器的边界变化通知。
    /// 返回：来源相符时尝试向阅读区同步。
    @objc private func sourceBoundsChanged(_ notification: Notification) {
        guard let clip = notification.object as? NSClipView, clip === observedClip else {
            return
        }
        let previous = observedSourceBounds
        observedSourceBounds = clip.bounds
        guard previous?.minY != clip.bounds.minY, previous?.size == clip.bounds.size,
            !clip.inLiveResize, owner?.editor.isAdjustingViewportAutomatically == false
        else {
            return
        }
        sourceScrolled()
    }

    /// 业务作用：按当前源码顶行同步阅读区，等待新页时只记录仍有效的对齐意图。
    /// 参数说明:
    /// - force: 明确重新开启联动时允许对齐当前行，即使源码行号未变。
    /// - afterPublication: 新页面已就绪，优先执行等待期间记录的明确定位。
    /// 返回：就绪时移动阅读区，页面未就绪时记录可按修订映射的源码位置。
    func sourceScrolled(force: Bool = false, afterPublication: Bool = false) {
        guard !scrollingSource else {
            return
        }
        guard active, let document, !document.closing, document.markdownScrollSynchronization,
            document.markdownPreviewMode == .split, let owner, owner.editor.document === document.buffer,
            let clip = observedClip, owner.editor.enclosingScrollView?.contentView === clip,
            let currentLine = owner.previewSourceLine
        else {
            pendingSourceScroll = nil
            return
        }
        // 旧页面没有解释当前行号的权限，也不能用后续自动露出的光标位置覆盖这次明确滚动。
        guard let revision = renderedRevision, current(revision), let page = renderedPage else {
            let offset = document.buffer.text.lineStart(currentLine)
            pendingSourceScroll = (
                TextSelection(anchor: offset, head: offset),
                document.buffer.revision
            )
            return
        }
        let pending = pendingSourceScroll
        pendingSourceScroll = nil
        var line = currentLine
        if afterPublication, let pending {
            // 新正文可能在等待期间再次编辑，只有能映射原锚点的修订链才授予对齐资格。
            guard let mapped = document.buffer.mapSelections([pending.anchor], from: pending.revision)?.first
            else {
                return
            }
            line = document.buffer.text.lineNumber(at: mapped.head)
        }
        guard force || line != synchronizedLine else {
            return
        }
        synchronizedLine = line
        web.callAsyncJavaScript(
            "nateMarkdown.goToLine(line, page)",
            arguments: ["line": line, "page": page],
            in: nil,
            in: MarkdownReadingScript.world,
            completionHandler: nil
        )
    }

    /// 业务作用：接收隔离阅读域的真实滚动或用户明确触发的图片动作。
    /// 参数说明:
    /// - message: 由当前 WebKit 页面主框架发出的应用消息。
    /// 返回：等待页就绪后发布正文，页面身份失效时忽略动作。
    func receive(_ message: WKScriptMessage) {
        guard active, message.frameInfo.isMainFrame, message.webView === web,
            let fields = message.body as? [String: Any], let action = fields["action"] as? String
        else {
            return
        }
        if action == "ready" {
            ready = true
            if let (body, revision, token) = waitingBody {
                waitingBody = nil
                publish(.success(body), revision: revision, token: token)
            }
            else if renderedRevision == nil, !feedback.isHidden {
                web.callAsyncJavaScript(
                    "nateMarkdown.replace('', '')",
                    arguments: [:],
                    in: nil,
                    in: MarkdownReadingScript.world,
                    completionHandler: nil
                )
            }
            return
        }
        // 页面身份和修订同时匹配才允许移动源码或联网，迟到的页面消息没有后续动作权限。
        guard let page = fields["page"] as? String, page == renderedPage,
            let revision = renderedRevision, current(revision)
        else {
            return
        }
        if action == "scroll", document?.markdownScrollSynchronization == true,
            document?.markdownPreviewMode == .split, let line = fields["line"] as? Int
        {
            scrollingSource = true
            owner?.scrollPreviewSource(to: line)
            synchronizedLine = owner?.previewSourceLine
            scrollingSource = false
        }
        else if action == "image", let id = fields["id"] as? Int,
            let address = fields["url"] as? String, let url = URL(string: address)
        {
            loadImage(url, id: id, page: page, revision: revision)
        }
    }

    /// 业务作用：在原页面为本次选择单独取得远程位图，换页和关窗会撤销写入权。
    /// 参数说明:
    /// - url: 用户明确请求的图片地址。
    /// - id: 该页对应的图片按钮请求。
    /// - page: 持有原按钮的页面。
    /// - revision: 图片按钮所在正文的修订。
    /// 返回：读取完成后原位置显示完整图片，失败仍可继续阅读或重试。
    private func loadImage(_ url: URL, id: Int, page: String, revision: UInt64) {
        guard imageDownload == nil else {
            return
        }
        imageDownload = Task { [weak self] in
            let image = try? await MarkdownPreviewImage.download(url)
            guard let self, !Task.isCancelled, self.renderedPage == page else {
                return
            }
            self.imageDownload = nil
            guard self.current(revision) else {
                return
            }
            self.web.callAsyncJavaScript(
                "nateMarkdown.finishImage(page, id, source, width, height)",
                arguments: [
                    "page": page, "id": id, "source": image?.source ?? "",
                    "width": image?.width ?? 0, "height": image?.height ?? 0,
                ],
                in: nil,
                in: MarkdownReadingScript.world,
                completionHandler: nil
            )
        }
    }
}

@MainActor
private final class MarkdownReadingMessages: NSObject, WKScriptMessageHandler {
    weak var owner: MarkdownTabPreview?

    /// 业务作用：转交隔离阅读域的消息，网页持有的回调不能让已经关闭的阅读区继续存活。
    /// 参数说明:
    /// - userContentController: 本阅读区的 WebKit 消息控制器。
    /// - message: 当前页面发来的应用内部动作。
    /// 返回：阅读区仍存在时交由该区复验，关闭后自动丢弃消息。
    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        owner?.receive(message)
    }
}
