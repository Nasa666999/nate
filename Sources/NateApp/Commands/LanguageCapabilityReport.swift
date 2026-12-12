import AppKit
import NateSyntax

extension ApplicationController {
    /// 业务作用：以当前实际语言、折叠和资源入口生成逐语言能力表。
    /// 参数说明: 无。
    /// 返回：每种语言各自的词法范围和资源可用情况，内部搜索结果不列入可切换语言。
    func languageCapabilityReport() -> String {
        let languages = registry?.languages ?? []
        let header = "语言\t高亮\t折叠\t补全资源\t函数列表规则\t可增加的关键字组"
        let rows = languages.filter { $0.id != "searchResult" }.map { language in
            let id = language.id
            let udl: UDLDefinition?
            if id == "markdown" {
                udl = userLanguages["udl:Markdown (preinstalled)"]
            }
            else {
                udl = userLanguages[id]
            }
            let coloring: String
            if udl != nil {
                coloring = "定义规则"
            }
            else if ["normal", "nfo"].contains(id) {
                coloring = "纯文本"
            }
            else if [
                "coffeescript", "d", "perl", "raku", "txt2tags", "php", "jsp", "asp", "fcST",
            ].contains(id) {
                coloring = "部分语言专用规则"
            }
            else if ["javascript", "javascript.js", "typescript"].contains(id) {
                coloring = "脚本规则"
            }
            else if language.usesSharedCLexer {
                coloring = "共享 C 系词法"
            }
            else {
                coloring = "按内置语法规则"
            }
            let completion =
                completionOverrides.entries[id]?.definition != nil
                || completionCatalog?.definition(for: id) != nil
            let functions =
                functionListOverrides.entries[id]?.definition != nil || mappedFunctionList(for: id) != nil
            return [
                language.name, coloring,
                FoldIndex.supports(language: language, udl: udl) ? "支持" : "无结构规则",
                completion ? "有补全定义" : language.keywords.isEmpty ? "文档词" : "关键字及文档词",
                functions ? "有规则" : "无规则",
                language.configurableKeywordGroups.isEmpty
                    ? "无内置可编辑组" : language.configurableKeywordGroups.joined(separator: "、"),
            ].joined(separator: "\t")
        }
        return ([header] + rows).joined(separator: "\n")
    }

    /// 业务作用：把当前生效的语言能力表交给原生可选择文本区域，供查看和复制。
    /// 参数说明: 无。
    /// 返回：显示独立的只读表格，正文和设置不变。
    func showLanguageCapabilityReport() {
        guard registry != nil, !closing else {
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 570),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "语言能力"
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: window.contentView?.bounds ?? .zero)
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        let text = NSTextView(frame: scroll.contentView.bounds)
        text.isEditable = false
        text.isRichText = false
        text.isAutomaticLinkDetectionEnabled = false
        text.isHorizontallyResizable = true
        text.isVerticallyResizable = true
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.textContainer?.widthTracksTextView = false
        text.textContainer?.containerSize = NSSize(width: 2000, height: CGFloat.greatestFiniteMagnitude)
        text.string = languageCapabilityReport()
        text.setAccessibilityLabel("语言高亮与资源覆盖表")
        scroll.documentView = text
        window.contentView = scroll
        let controller = NSWindowController(window: window)
        retainedWindows.append(controller)
        window.center()
        controller.showWindow(nil)
    }
}
