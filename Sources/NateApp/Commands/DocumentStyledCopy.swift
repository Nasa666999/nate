import AppKit
import NateCore

extension ApplicationController {
    /// 业务作用：仅从真实正文视图的一个普通选择复制语法样式，全部字符受同一来源保护。
    /// 参数说明: 无。
    /// 返回：有有效焦点和普通范围时可用，只读正文也可复制。
    var canCopyStyledDocument: Bool {
        canPrepareDocumentExport && quickFindContext()?.2.viewSelectionState?.singleStreamRange != nil
    }

    /// 业务作用：向系统剪贴板发布 HTML 或 RTF 样式及相同原文的普通文本，保留编辑历史和文件关联。
    /// 参数说明:
    /// - html: 为真时复制 HTML 样式，为假时复制 RTF 样式。
    /// 返回：在原视图和剪贴板仍有效时写入一个完整项目；范围、容量或来源失效时不提交。
    func copyStyledDocument(html: Bool) {
        guard canCopyStyledDocument, let (document, window, editor) = quickFindContext(),
            let selection = editor.viewSelectionState?.singleStreamRange
        else {
            mainWindow?.status.stringValue = "复制语法样式需要当前正文的单个普通光标或连续选区。"
            return
        }
        let buffer = document.buffer
        let snapshot = buffer.snapshot
        let range = selection.isEmpty ? ByteRange(0, snapshot.text.byteCount) : selection
        guard !range.isEmpty else {
            window.status.stringValue = "当前没有可以复制的正文。"
            return
        }
        let focus = editor.focusGeneration
        let viewSelection = editor.selectionGeneration
        let language = document.language
        let theme = editor.editorTheme?.identity
        let font = editor.font
        let rtl = editor.rtl
        let clipboardOperation = editor.clipboardOperationGeneration
        let board = NSPasteboard.general
        let clipboard = board.changeCount
        choosingDocumentExport = true
        defer {
            choosingDocumentExport = false
        }
        do {
            let styled = try styledSnapshot(document, snapshot: snapshot, range: range)
            let data = try serializeStyledText(styled, html: html)
            try Task.checkCancellation()
            guard data.count <= 64 * 1024 * 1024 else {
                throw NateError.message("剪贴板富文本超过 64 MiB，保留原剪贴板。")
            }
            let item = NSPasteboardItem()
            guard item.setData(data, forType: html ? .html : .rtf),
                item.setString(styled.string, forType: .string)
            else {
                throw NateError.message("未能准备完整的富文本和纯文本，保留原剪贴板。")
            }
            // 系统编码可能处理其它事件，只有原正文、选择、样式和剪贴板仍一致才允许发布。
            guard let (current, currentWindow, currentEditor) = quickFindContext(),
                current === document, currentWindow === window, currentEditor === editor,
                buffer.revision == snapshot.revision, editor.focusGeneration == focus,
                editor.selectionGeneration == viewSelection, document.language == language,
                editor.editorTheme?.identity == theme, editor.font == font, editor.rtl == rtl,
                editor.clipboardOperationGeneration == clipboardOperation, board.changeCount == clipboard
            else {
                throw NateError.message("正文、样式或剪贴板已改变，未发布旧内容。")
            }
            board.clearContents()
            guard board.writeObjects([item]) else {
                throw NateError.message("系统剪贴板未接受富文本。")
            }
            window.status.stringValue = html ? "已复制带语法样式的 HTML。" : "已复制带语法样式的 RTF。"
        }
        catch {
            window.status.stringValue = "复制语法样式未完成：" + error.localizedDescription
        }
    }
}
