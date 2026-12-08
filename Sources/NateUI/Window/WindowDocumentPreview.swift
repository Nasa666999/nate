import AppKit

public enum MarkdownPreviewMode: String, CaseIterable {
    case source, split, reader

    /// 业务作用：在标签菜单与工具菜单使用同一组可读的预览模式名称。
    /// 参数说明: 无。
    /// 返回：当前模式的可见标题。
    public var title: String {
        switch self {
        case .source: return "仅源码"
        case .split: return "源码与预览"
        case .reader: return "仅预览"
        }
    }

    /// 业务作用：让菜单和标签使用同一条可验证的模式切换意图。
    /// 参数说明: 无。
    /// 返回：工作区可接收的稳定命令。
    public var command: String {
        "markdownMode:" + rawValue
    }

    /// 业务作用：限定预览控制可接收的三种命令，其他标签或菜单动作继续使用自身入口。
    /// 参数说明:
    /// - command: 当前菜单或标签发出的命令。
    /// 返回：合法的模式命令提供对应模式，其余为空。
    public init?(command: String) {
        guard command.hasPrefix("markdownMode:") else {
            return nil
        }
        self.init(rawValue: String(command.dropFirst("markdownMode:".count)))
    }
}

extension EditorWindow {
    /// 业务作用：切换本标签的源码及可调整预览视口，沿用原编辑器而保持其选区和视口。
    /// 参数说明:
    /// - preview: 当前标签有资格呈现的预览，空值恢复纯源码。
    /// - showsSource: 预览旁是否保留原源码编辑器。
    /// - reader: 仅预览时接收键盘阅读操作的实际视口。
    /// 返回：应用原生布局变化。并排时不转移源码焦点，仅预览时将原源码焦点移到阅读区。
    public func showDocumentPreview(_ preview: NSView?, showsSource: Bool, reader: NSView? = nil) {
        let hideSource = preview != nil && !showsSource
        let previous = documentPreview
        let responder = window?.firstResponder as? NSView
        let wasEditing = responder?.isDescendant(of: editorSplit) == true
        documentPreviewReader = reader ?? preview
        guard previous !== preview || hideSource != editorSplit.isHidden else {
            // 即使布局未变，隐藏源码也不能继续持有由其他界面动作设置的焦点。
            if hideSource, wasEditing {
                window?.makeFirstResponder(documentPreviewReader)
            }
            return
        }
        let wasReading = previous.map { responder === $0 || responder?.isDescendant(of: $0) == true } ?? false
        if hideSource, !editorSplit.isHidden {
            previewSourceViewports = visibleEditorViews.compactMap { view in
                view.viewportAnchor().map { (view.document.id, $0) }
            }
        }
        let restoreSource = editorSplit.isHidden && !hideSource
        preservingWorkspaceViewports {
            if previous !== preview {
                if let previous {
                    documentPreviewSplit.removeArrangedSubview(previous)
                    previous.removeFromSuperview()
                }
                if let preview {
                    documentPreviewSplit.addArrangedSubview(preview)
                }
                documentPreview = preview
            }
            editorSplit.isHidden = hideSource
            updateEditorPaneReservations()
            // 先让新加入或刚显现的视图取得当前窗口的布局，再设置分隔线，避免初次排版覆盖居中位置。
            window?.contentView?.layoutSubtreeIfNeeded()
            documentPreviewSplit.adjustSubviews()
            if preview != nil, !hideSource, documentPreviewSplit.bounds.width > 0,
                documentPreviewSplit.arrangedSubviews.count == 2
            {
                documentPreviewSplit.setPosition(documentPreviewSplit.bounds.width / 2, ofDividerAt: 0)
            }
        }
        if restoreSource {
            for (view, saved) in zip(visibleEditorViews, previewSourceViewports)
            where view.document.id == saved.0 {
                view.restoreViewportAnchor(saved.1)
            }
            previewSourceViewports.removeAll()
        }
        if hideSource, wasEditing || wasReading || window?.isKeyWindow == true {
            window?.makeFirstResponder(documentPreviewReader)
        }
        else if !hideSource, wasReading {
            window?.makeFirstResponder(editor)
        }
    }

    /// 业务作用：向同窗 Markdown 阅读区提供实际可见源码的顶行。
    /// 参数说明: 无。
    /// 返回：有效正文布局的零基行号，隐藏、布局过期或候选未确认时为空。
    public var previewSourceLine: Int? {
        guard !editorSplit.isHidden, !editor.hasComposition,
            editor.observedRevision == editor.document.revision
        else {
            return nil
        }
        return editor.viewportAnchor()?.line
    }

    /// 业务作用：让独立预览入口识别当前标签的真实阅读焦点。
    /// 参数说明: 无。
    /// 返回：首响应者属于当前阅读区时为真，浮动面板和隐藏视图不授予阅读动作。
    public var hasDocumentPreviewFocus: Bool {
        guard let documentPreview, let responder = window?.firstResponder as? NSView else {
            return false
        }
        return responder === documentPreview || responder.isDescendant(of: documentPreview)
    }

    /// 业务作用：将阅读区对应的源码行映射到原生布局，保留横向位置与编辑选择。
    /// 参数说明:
    /// - line: 当前预览段落的零基源码行。
    /// 返回：有效且可见的源码视口滚到对应行，候选和过期位置不影响原视口。
    public func scrollPreviewSource(to line: Int) {
        guard previewSourceLine != nil, let anchor = editor.viewportAnchor() else {
            return
        }
        editor.restoreViewportAnchor(
            EditorViewportAnchor(line: line, offset: 0, x: anchor.x),
            asNavigation: true
        )
    }
}
