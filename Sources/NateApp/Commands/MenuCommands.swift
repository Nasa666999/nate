import AppKit
import NateCore
import NatePlatform
import NateStorage
import NateUI

extension ApplicationController: NSMenuItemValidation {
    /// 业务作用：建立共享命令菜单，键盘、工具栏和上下文调用同一业务入口。
    /// 参数说明: 无。
    /// 返回：适配 macOS 应用菜单并保持熟悉的编辑器功能分组。
    func buildMenus() {
        let bar = NSMenu()
        let namedShortcuts =
            macroLibrary.definitions.compactMap(\.shortcut)
            + runCommands.library.commands.compactMap(\.shortcut)
        let application = NSMenu(title: "Nate")
        add(application, "关于 Nate", "about")
        add(application, "设置…", "preferences", key: ",")
        add(application, "样式与主题…", "themePreferences")
        add(application, "补全与参数提示…", "assistancePreferences")
        add(application, "Tab 与缩进…", "tabPreferences")
        add(application, "自动缩进与退格…", "indentationPreferences")
        add(application, "括号与引号配对…", "pairPreferences")
        add(application, "词字符与边界…", "wordBoundaryPreferences")
        add(application, "分隔符选择…", "delimiterSelectionPreferences")
        add(application, "日期时间格式…", "dateTimePreferences")
        add(application, "文件与新建默认设置…", "fileOpeningPreferences")
        add(application, "性能与大文件…", "largeDocumentSettings")
        add(application, "搜索引擎…", "webSearchPreferences")
        add(application, "导入用户配置…", "importUserConfiguration")
        add(application, "导出用户配置…", "exportUserConfiguration")
        add(application, "取消配置读写", "cancelUserConfiguration")
        add(application, "保存时备份设置…", "saveBackupPreferences")
        add(application, "恢复存储设置…", "recoveryStoragePreferences")
        add(application, "快捷键映射器…", "keyboardMap")
        application.addItem(.separator())
        let services = NSApp.servicesMenu ?? NSMenu(title: "服务")
        // AppKit 持有首次注册的服务菜单，重建菜单栏时迁移同一对象才能更新当前可见的子菜单。
        if let previous = services.supermenu?.items.first(where: { $0.submenu === services }) {
            previous.submenu = nil
        }
        services.title = "服务"
        let servicesItem = NSMenuItem(title: "服务", action: nil, keyEquivalent: "")
        servicesItem.identifier = NSUserInterfaceItemIdentifier("nate.systemServices")
        servicesItem.submenu = services
        application.addItem(servicesItem)
        let hide = NSMenuItem(title: "隐藏 Nate", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        hide.target = NSApp
        application.addItem(hide)
        add(application, "退出 Nate", "quit", key: "q")
        attach(application, to: bar)
        let file = NSMenu(title: "文件")
        for (title, id, key) in [
            ("新建", "new", "n"), ("新建窗口", "newWindow", "N"),
            ("打开…", "open", "o"), ("立即保存", "save", "s"),
            ("另存为…", "saveAs", "S"), ("保存副本…", "saveCopy", ""), ("全部保存", "saveAll", ""),
            ("重新载入", "reload", ""), ("重命名…", "rename", ""), ("移到废纸篓…", "trash", ""),
            ("用默认应用打开", "openInDefaultApplication", ""), ("在终端打开所在目录", "openParentInTerminal", ""),
            ("关闭", "close", "w"), ("关闭全部", "closeAll", ""), ("关闭其他", "closeOthers", ""),
            ("关闭未修改文档", "closeClean", ""), ("关闭非固定文档", "closeUnpinned", ""),
            ("恢复最近关闭", "reopenClosed", "T"), ("保存会话…", "saveSession", ""), ("打开会话…", "openSession", ""),
            ("页面设置…", "pageSetup", ""), ("打印…", "print", "p"),
            ("打印选区…", "printSelection", ""), ("立即打印", "printImmediately", ""),
            ("打印设置…", "printSettings", ""),
        ] {
            add(file, title, id, key: key)
        }
        let recent = NSMenu(title: "最近文件")
        add(file, "恢复已关闭临时内容…", "recoveryArchive")
        add(file, "恢复先前保留工作区…", "pausedWorkspaces")
        add(file, "取消保留工作区导入", "cancelPausedWorkspaceImport")
        add(file, "打开保存前备份…", "savedBackups")
        for path in recentFiles {
            add(recent, path, "recent:" + path)
        }
        add(recent, "打开全部最近文件", "openAllRecent")
        add(recent, "清空历史", "clearRecent")
        attach(recent, to: file)
        attach(file, to: bar)
        let edit = NSMenu(title: "编辑")
        add(edit, "撤销", "undo", key: "z")
        add(edit, "搜索选区或当前词", "searchOnInternet")
        add(edit, "重做", "redo", key: "Z")
        add(edit, "撤销历史保留…", "historyRetention")
        add(edit, "取消历史动作准备", "cancelHistoryAction")
        for (title, selector, key) in [
            ("剪切", #selector(NSText.cut(_:)), "x"), ("复制", #selector(NSText.copy(_:)), "c"),
            ("粘贴", #selector(NSText.paste(_:)), "v"), ("全选", #selector(NSResponder.selectAll(_:)), "a"),
        ] {
            edit.addItem(NSMenuItem(title: title, action: selector, keyEquivalent: key))
        }
        add(edit, "剪贴板历史…", "clipboardHistory")
        add(edit, "清空剪贴板历史", "clearClipboardHistory")
        add(edit, "无选区复制与剪切整行", "clipboardCopyLine")
        add(edit, "粘贴换行适配当前文档", "clipboardAdaptEndings")
        add(edit, "粘贴为纯文本", "pasteAsPlainText", key: "V")
        let specialPaste = NSMenu(title: "特殊粘贴与二进制")
        for (title, id) in [
            ("复制语法样式为 HTML", "copyStyledHTML"), ("复制语法样式为 RTF", "copyStyledRTF"),
            ("粘贴 HTML 源码", "pasteHTMLSource"), ("粘贴 RTF 源码", "pasteRTFSource"),
            ("复制二进制内容", "copyBinary"), ("剪切二进制内容", "cutBinary"),
            ("粘贴二进制内容", "pasteBinary"),
        ] {
            add(specialPaste, title, id)
        }
        attach(specialPaste, to: edit)
        let locations = NSMenu(title: "文件名与路径")
        for command in DocumentLocationCopyCommand.allCases {
            add(locations, command.title, command.rawValue)
        }
        attach(locations, to: edit)
        add(edit, "取消剪贴板准备", "cancelClipboard")
        let cases = NSMenu(title: "大小写")
        for (title, command) in [
            ("大写", TextCommand.uppercase), ("小写", .lowercase), ("首字母大写", .titlecase),
            ("首字母大写（保留原大小写）", .titlecaseBlend), ("句首大写", .sentencecase),
            ("句首大写（保留原大小写）", .sentencecaseBlend),
            ("反转大小写", .invertCase), ("随机大小写", .randomCase),
            ("掩盖为块字符", .maskBlocks), ("掩盖为圆点", .maskDots),
        ] {
            add(cases, title, "edit:" + command.rawValue)
        }
        attach(cases, to: edit)
        let lines = NSMenu(title: "行操作与排序")
        for (title, command) in [
            ("复制行或选区", TextCommand.duplicate), ("删除行", .deleteLines), ("合并行", .joinLines),
            ("删除重复行", .uniqueLines), ("删除连续重复行", .uniqueAdjacent),
        ] {
            add(lines, title, "edit:" + command.rawValue)
        }
        let sorts = NSMenu(title: "排序整行")
        for (kind, title) in [
            (LineSortKind.lexicographic, "字符序"), (.ignoringCase, "忽略大小写"),
            (.locale, "区域规则（\(Locale.current.identifier)）"), (.integer, "带符号整数片段"),
            (.decimalComma, "逗号小数"), (.decimalDot, "点号小数"), (.length, "行长度"),
        ] {
            add(sorts, title + "升序", "sort:" + kind.rawValue + ":asc")
            add(sorts, title + "降序", "sort:" + kind.rawValue + ":desc")
        }
        add(sorts, "反转行序", "sort:reverse:asc")
        add(sorts, "随机行序", "sort:random:asc")
        add(sorts, "完整排序选项…", "lineSort")
        add(sorts, "取消排序准备", "cancelLineSort")
        attach(sorts, to: lines)
        for command in LineEditCommand.allCases {
            add(lines, command.title, command.rawValue)
        }
        attach(lines, to: edit)
        let whitespace = NSMenu(title: "空白与缩进")
        for (title, command) in [
            ("删除行首空白", TextCommand.trimLeading), ("删除行尾空白", .trimTrailing),
            ("两端裁剪", .trimBoth), ("换行转空格", .eolToSpaces),
            ("裁剪两端并将换行转空格", .trimAndEOLToSpaces),
            ("删除空行", .removeEmpty), ("删除仅含空白的行", .removeBlank),
            ("Tab 转空格", .tabsToSpaces), ("行首空格转 Tab", .leadingSpacesToTabs),
            ("全部空格转 Tab", .spacesToTabs), ("增加缩进", .indent),
            ("减少缩进", .outdent),
        ] {
            add(whitespace, title, "edit:" + command.rawValue)
        }
        attach(whitespace, to: edit)
        add(edit, CommentEditCommand.line.title, CommentEditCommand.line.rawValue, key: "/")
        add(edit, CommentEditCommand.block.title, CommentEditCommand.block.rawValue)
        add(edit, "列编辑器…", "columnEditor")
        add(edit, "取消列编辑计算", "cancelColumnEditor")
        let rectangle = NSMenu(title: "矩形扩展")
        for (title, id, code) in [
            ("向左", "rectangleLeft", NSLeftArrowFunctionKey),
            ("向右", "rectangleRight", NSRightArrowFunctionKey),
            ("向上", "rectangleUp", NSUpArrowFunctionKey),
            ("向下", "rectangleDown", NSDownArrowFunctionKey),
        ] {
            add(rectangle, title, id, key: UnicodeScalar(code).map(String.init) ?? "")
            rectangle.items.last?.keyEquivalentModifierMask = [.control, .option, .shift]
        }
        for (title, id, code) in [
            ("向上扩展一页", "rectanglePageUp", NSPageUpFunctionKey),
            ("向下扩展一页", "rectanglePageDown", NSPageDownFunctionKey),
        ] {
            let key = UnicodeScalar(code).map(String.init) ?? ""
            // 曾经显式配置的组合先保留，新分页只给仍空闲的 Option 与 Shift 组合提供默认入口。
            let shortcut = try? KeyboardShortcut(key: key, modifiers: 10)
            let occupied =
                shortcut.map { shortcut in
                    namedShortcuts.contains(shortcut)
                        || keyboardMap.configuration.overrides.contains {
                            $0.command != id && $0.shortcuts.contains(shortcut)
                        }
                } ?? true
            add(rectangle, title, id, key: occupied ? "" : key)
            rectangle.items.last?.keyEquivalentModifierMask = [.option, .shift]
        }
        attach(rectangle, to: edit)
        add(edit, "标记选区起点／完成选区", "beginEndSelection")
        add(edit, "标记矩形起点／完成矩形选区", "beginEndRectangleSelection")
        add(edit, "补全文档与语言", "complete")
        add(edit, "补全文档单词", "completeWords")
        add(edit, "补全语言关键字与函数", "completeLanguage")
        add(edit, "函数参数提示", "signature")
        add(edit, "手动补全路径", "completePath")
        add(edit, MatchSelectionCommand.all.title, MatchSelectionCommand.all.rawValue)
        add(edit, MatchSelectionCommand.next.title, MatchSelectionCommand.next.rawValue, key: "d")
        add(edit, MatchSelectionCommand.skip.title, MatchSelectionCommand.skip.rawValue)
        add(edit, MatchSelectionCommand.removeLast.title, MatchSelectionCommand.removeLast.rawValue, key: "d")
        edit.items.last?.keyEquivalentModifierMask = [.command, .shift]
        add(edit, "多选匹配区分大小写", "multipleSelectionCase")
        add(edit, "多选匹配仅全词", "multipleSelectionWord")
        add(edit, "取消多选匹配计算", "cancelMultipleSelection")
        add(edit, "插入短日期时间", "dateTimeShort")
        add(edit, "插入长日期时间", "dateTimeLong")
        add(edit, "插入自定义日期时间", "dateTime")
        add(edit, "插入 / 覆盖", "overwrite")
        attach(edit, to: bar)
        let search = NSMenu(title: "搜索")
        add(search, "增量查找", "incrementalSearch", key: "i")
        search.items.last?.keyEquivalentModifierMask = [.command, .option]
        add(search, "选中并查找下一处", "selectFindNext", key: "e")
        add(search, "选中并查找上一处", "selectFindPrevious", key: "e")
        search.items.last?.keyEquivalentModifierMask = [.command, .shift]
        add(search, "临时查找下一处", "volatileFindNext", key: "e")
        search.items.last?.keyEquivalentModifierMask = [.command, .option]
        add(search, "临时查找上一处", "volatileFindPrevious", key: "e")
        search.items.last?.keyEquivalentModifierMask = [.command, .option, .shift]
        add(search, "取消快捷查找", "cancelQuickFind")
        add(search, "跳转到匹配括号", "matchingBracket", key: "b")
        add(search, "选择整对括号", "selectBracketPair", key: "b")
        search.items.last?.keyEquivalentModifierMask = [.command, .option]
        add(search, "选择括号内部", "selectInsideBracket", key: "B")
        add(search, "选择配置分隔符内部", "selectConfiguredDelimiters")
        for (title, group, command, key, extend) in [
            ("上一段落", "paragraph", EditorCommand.paragraphPrevious, "[", false),
            ("下一段落", "paragraph", .paragraphNext, "]", false),
            ("向上选择到段落边界", "paragraph", .extendParagraphPrevious, "[", true),
            ("向下选择到段落边界", "paragraph", .extendParagraphNext, "]", true),
            ("前一个词段", "subword", .subwordLeft, "/", false),
            ("后一个词段", "subword", .subwordRight, "\\", false),
            ("向前选择到词段边界", "subword", .extendSubwordLeft, "/", true),
            ("向后选择到词段边界", "subword", .extendSubwordRight, "\\", true),
        ] {
            let id = group + ":" + command.rawValue
            // 新导航命令不能夺走旧宏、运行配置或显式绑定持有的 Control 组合。
            let shortcut = try? KeyboardShortcut(key: key, modifiers: extend ? 12 : 4)
            let occupied =
                shortcut.map { shortcut in
                    namedShortcuts.contains(shortcut)
                        || keyboardMap.configuration.overrides.contains {
                            $0.command != id && $0.shortcuts.contains(shortcut)
                        }
                } ?? true
            add(search, title, id, key: occupied ? "" : key)
            search.items.last?.keyEquivalentModifierMask = extend ? [.control, .shift] : [.control]
        }
        add(search, "向上移到页边或翻页", "pageEdge:pageEdgeUp")
        add(search, "向下移到页边或翻页", "pageEdge:pageEdgeDown")
        add(search, "向上扩展到页边或翻页", "pageEdge:extendPageEdgeUp")
        add(search, "向下扩展到页边或翻页", "pageEdge:extendPageEdgeDown")
        let visualNavigation = NSMenu(title: "视觉行导航")
        for (title, command) in [
            ("移到视觉行首", EditorCommand.visualLineStart),
            ("移到视觉行尾", .visualLineEnd),
            ("扩展到视觉行首", .extendVisualLineStart),
            ("扩展到视觉行尾", .extendVisualLineEnd),
            ("移到视觉行首或逻辑行首", .wrappedLineStart),
            ("移到视觉行尾或逻辑行尾", .wrappedLineEnd),
            ("扩展到视觉行首或逻辑行首", .extendWrappedLineStart),
            ("扩展到视觉行尾或逻辑行尾", .extendWrappedLineEnd),
        ] {
            add(visualNavigation, title, command.rawValue)
        }
        attach(visualNavigation, to: search)
        search.addItem(.separator())
        for (title, id, key) in [
            ("查找…", "find", "f"), ("替换…", "replace", "H"), ("文件中查找…", "findFiles", "F"),
            ("项目中查找…", "findProjects", ""),
            ("下一个匹配", "findNext", "g"), ("上一个匹配", "findPrevious", "G"), ("跳转行或位置…", "goto", "l"),
            ("上一处编辑位置", "previousEditLocation", ""), ("下一处编辑位置", "nextEditLocation", ""),
            ("切换书签", "bookmark", ""), ("下一个书签", "nextBookmark", ""), ("上一个书签", "previousBookmark", ""),
            ("清空书签", "clearBookmarks", ""), ("反转书签", "invertBookmarks", ""), ("复制书签行", "copyBookmarks", ""),
            ("删除书签行", "deleteBookmarks", ""), ("删除非书签行", "deleteUnbookmarked", ""),
            ("剪切书签行", "cutBookmarks", ""), ("用剪贴板替换书签行", "replaceBookmarks", ""),
            ("取消书签行操作", "cancelBookmarkAction", ""),
        ] {
            add(search, title, id, key: key)
        }
        addStyleMarkMenus(to: search)
        addSelectedTextHighlightMenus(to: search)
        attach(search, to: bar)
        let view = NSMenu(title: "视图")
        for (title, id) in [
            ("自动换行", "wrap"), ("显示符号", "symbols"), ("缩进参考线", "indentGuides"),
            ("长行参考线", "longLineGuide"), ("放大", "zoomIn"), ("缩小", "zoomOut"),
            ("修改历史边栏与指示", "modificationHistory"),
            ("上一处修改", "previousModification"), ("下一处修改", "nextModification"),
            ("重置缩放", "zoomReset"), ("浅色主题", "themeLight"), ("深色主题", "themeDark"), ("系统主题", "themeSystem"),
            ("左右分屏 / 克隆", "splitVertical"), ("上下分屏 / 克隆", "splitHorizontal"), ("关闭分屏", "unsplit"),
            ("移动文档到另一分屏", "moveDocumentToOtherPane"),
            ("显示工具栏", "workspaceToolbar"),
            ("专注显示", "workspaceFocusMode"),
            ("垂直同步滚动", "syncVerticalScroll"), ("水平同步滚动", "syncHorizontalScroll"),
            ("从右到左", "rtl"), ("固定标签", "pin"), ("编辑器只读", "readOnly"), ("监视文件", "monitor"),
            ("打开目录工作区…", "folder"), ("刷新目录工作区", "refreshFolder"), ("关闭目录工作区", "closeFolder"),
            ("自动监视目录变更", "directoryAutoMonitoring"),
            ("项目面板 1", "projectPanel:0"), ("项目面板 2", "projectPanel:1"), ("项目面板 3", "projectPanel:2"),
            ("搜索结果", "showSearchResults"), ("工具输出", "showToolOutput"), ("隐藏结果区域", "hideResults"),
            ("函数列表", "symbolsList"), ("文档地图", "documentMap"), ("文档统计", "statistics"), ("全屏", "fullscreen"),
        ] {
            add(view, title, id)
        }
        let hideShortcut = try? KeyboardShortcut(key: "h", modifiers: 2)
        let hideShortcutOccupied =
            hideShortcut.map { shortcut in
                namedShortcuts.contains(shortcut)
                    || keyboardMap.configuration.overrides.contains {
                        $0.command != "hideSelectedLines" && $0.shortcuts.contains(shortcut)
                    }
            } ?? true
        add(view, "隐藏所选行", "hideSelectedLines", key: hideShortcutOccupied ? "" : "h")
        view.items.last?.keyEquivalentModifierMask = [.option]
        add(view, "恢复全部手动隐藏行", "showManuallyHiddenLines")
        let focusKey = "\u{F70B}"
        // 既有快捷键、自定义宏和运行配置可持有 F8，新增默认入口只使用仍可用的组合。
        let retainsExistingF8 =
            namedShortcuts.contains { $0.key == focusKey && $0.modifiers == 0 }
            || keyboardMap.configuration.overrides.contains {
                $0.command != "focusOtherEditorPane"
                    && $0.shortcuts.contains { $0.key == focusKey && $0.modifiers == 0 }
            }
        add(view, "切换分屏焦点", "focusOtherEditorPane", key: retainsExistingF8 ? "" : focusKey)
        view.items.last?.keyEquivalentModifierMask = []
        addTabLayoutMenu(to: view)
        view.addItem(.separator())
        for (title, id, key, shifted) in [
            ("收起当前块", "foldCurrent", "[", false),
            ("展开当前块", "unfoldCurrent", "]", false),
            ("全部收起", "foldAll", "[", true),
            ("全部展开", "unfoldAll", "]", true),
        ] {
            add(view, title, id, key: key)
            view.items.last?.keyEquivalentModifierMask =
                shifted ? [.command, .option, .shift] : [.command, .option]
        }
        let levels = NSMenu(title: "按层级收起")
        let expandedLevels = NSMenu(title: "按层级展开")
        for level in DocumentFoldCommand.FoldLevel.allCases {
            let title = "第 \(level.rawValue) 层"
            add(levels, title, DocumentFoldCommand.level(level).rawValue)
            add(expandedLevels, title, DocumentFoldCommand.expandLevel(level).rawValue)
        }
        attach(levels, to: view)
        attach(expandedLevels, to: view)
        addWorkspacePanelMenus(to: view)
        attach(view, to: bar)
        let encoding = NSMenu(title: "编码")
        let convert = NSMenu(title: "转换为编码")
        let reinterpret = NSMenu(title: "以编码重新解释")
        let ansi = currentANSIEncoding()
        let ansiTitle = "ANSI · " + ansi.name
        // ANSI 绑定可变，固定代码页继续保有独立菜单和既有快捷键身份。
        add(convert, ansiTitle, ANSIEncodingMenuCommand.convert.routeID(for: ansi))
        add(reinterpret, ansiTitle, ANSIEncodingMenuCommand.reinterpret.routeID(for: ansi))
        for (index, item) in TextEncoding.available.enumerated() {
            add(convert, item.name, "encoding:\(index)")
            add(reinterpret, item.name, "reinterpret:\(index)")
        }
        attach(convert, to: encoding)
        attach(reinterpret, to: encoding)
        add(encoding, "转换换行为 LF", "edit:eolLF")
        add(encoding, "转换换行为 CRLF", "edit:eolCRLF")
        add(encoding, "转换换行为 CR", "edit:eolCR")
        attach(encoding, to: bar)
        let language = NSMenu(title: "语言")
        add(language, "新建 UDL…", "newUDL")
        add(language, "导入 UDL XML…", "importUDL")
        add(language, "编辑 / 重命名当前 UDL…", "editUDL")
        add(language, "复制当前 UDL…", "duplicateUDL")
        add(language, "导出当前 UDL…", "exportUDL")
        add(language, "删除当前自定义 UDL…", "deleteUDL")
        add(language, "编辑当前语言关键字…", "editLanguageKeywords")
        add(language, "查看语言能力…", "languageCapabilityReport")
        for (kind, title) in [
            (LanguageXMLOverrideStore.Kind.completion, "当前语言的补全 XML"),
            (.functionList, "当前语言的函数列表 XML"),
        ] {
            let resources = NSMenu(title: title)
            for action in LanguageXMLOverrideCommand.Action.allCases {
                let command = LanguageXMLOverrideCommand(kind: kind, action: action)
                add(resources, command.title, command.id)
            }
            attach(resources, to: language)
        }
        let associations = NSMenu(title: "函数列表关联")
        for command in FunctionListAssociationCommand.allCases {
            add(associations, command.title, command.rawValue)
        }
        attach(associations, to: language)
        language.addItem(.separator())
        add(language, "自动识别", "detectLanguage")
        for definition in registry?.languages ?? [] where definition.id != "searchResult" {
            add(language, definition.name, "language:" + definition.id)
        }
        attach(language, to: bar)
        let tools = NSMenu(title: "工具")
        let markdown = NSMenu(title: "Markdown 预览")
        for mode in MarkdownPreviewMode.allCases {
            add(markdown, mode.title, mode.command)
        }
        markdown.addItem(.separator())
        add(markdown, "同步滚动", "markdownScrollSynchronization")
        add(markdown, "在独立窗口打开快照", "markdownPreview")
        attach(markdown, to: tools)
        add(tools, "文件写入任务…", "fileTasks")
        add(tools, "重新保存当前侧栏恢复状态", "resetSidebarRecovery")
        add(tools, "取消文件读取", "cancelReads")
        add(tools, "取消外部命令", "cancelExternalCommand")
        add(tools, "上次外部命令结果", "lastExternalOutput")
        add(tools, "插件管理…", "nativePlugins")
        add(tools, "取消文本工具转换", "cancelTextTool")
        add(tools, "取消文件比较", "cancelDocumentComparison")
        for (title, id) in [
            ("JSON 格式化", "tool:json"), ("XML 格式化", "tool:xml"),
            ("ASCII / UTF-8 转 HEX", "tool:hexEncode"), ("HEX 转文本 / 原字节", "tool:hexDecode"),
            ("HEX 转换格式…", "hexConversionSettings"),
            ("导出 HTML…", "exportHTML"), ("导出 RTF…", "exportRTF"),
            ("CSV / TSV 表格预览…", "delimitedPreview"),
            ("文档比较…", "compare"), ("文件比较…", "compareFiles"), ("字符与进制转换…", "characterConverter"),
            ("文件夹比较…", "compareDirectories"),
        ] {
            add(tools, title, id)
        }
        for algorithm in DigestAlgorithm.allCases {
            let menu = NSMenu(title: algorithm.title + " 摘要")
            add(menu, "直接输入文本…", "digest:\(algorithm.rawValue):text")
            add(menu, "按行独立文本…", "digest:\(algorithm.rawValue):lines")
            add(menu, "多个磁盘文件…", "digest:\(algorithm.rawValue):files")
            add(menu, "当前选区到剪贴板", "digest:\(algorithm.rawValue):selection")
            add(menu, "当前选区或全文到剪贴板", "tool:\(algorithm.rawValue)")
            attach(menu, to: tools)
        }
        let mime = NSMenu(title: "MIME 编解码")
        for (title, id) in [
            ("Base64 编码（带填充）", "tool:base64Encode"),
            ("Base64 编码（无填充）", "tool:base64EncodeUnpadded"),
            ("Base64 编码（64 列 LF）", "tool:base64EncodeWrapped"),
            ("Base64 逐行编码", "tool:base64EncodeByLine"),
            ("Base64 严格解码", "tool:base64Decode"),
            ("Base64 分段解码（保留分隔符）", "tool:base64DecodeSegments"),
            ("Base64 逐行解码", "tool:base64DecodeByLine"),
            ("Quoted-Printable 编码", "tool:quotedPrintableEncode"),
            ("Quoted-Printable 解码", "tool:quotedPrintableDecode"),
            ("URL 编码（RFC 3986）", "tool:urlEncode"),
            ("URL 编码（RFC 1738）", "tool:urlEncodeRFC1738"),
            ("URL 编码（扩展）", "tool:urlEncodeExtended"),
            ("URL 编码（全部字节）", "tool:urlEncodeFull"),
            ("URL 逐行编码（RFC 1738）", "tool:urlEncodeRFC1738ByLine"),
            ("URL 逐行编码（扩展）", "tool:urlEncodeExtendedByLine"),
            ("URL 逐行编码（全部字节）", "tool:urlEncodeFullByLine"),
            ("URL 解码", "tool:urlDecode"),
            ("SAML 解码（URL / Base64 / DEFLATE）", "tool:samlDecode"),
        ] {
            add(mime, title, id)
        }
        attach(mime, to: tools)
        attach(tools, to: bar)
        let macro = NSMenu(title: "宏")
        for (title, id) in [
            ("开始 / 停止录制", "recordMacro"), ("播放一次", "playMacro"), ("重复执行…", "repeatMacro"),
            ("运行至文档末尾", "macroUntilEnd"),
            ("停止播放", "cancelMacro"),
            ("命名宏管理…", "macroLibrary"), ("保存当前录制为命名宏…", "saveNamedMacro"),
            ("查看已载入宏…", "previewMacro"),
            ("保存宏…", "saveMacro"), ("载入宏…", "loadMacro"),
        ] {
            add(macro, title, id)
        }
        attach(macro, to: bar)
        let run = NSMenu(title: "运行")
        add(run, "一次运行…", "run")
        add(run, "命名运行配置…", "runCommands")
        attach(run, to: bar)
        let windows = NSMenu(title: "窗口")
        for command in [TabNavigationCommand.next, .previous] {
            add(windows, command.title, command.rawValue)
        }
        let tabPositions = NSMenu(title: "按位置切换标签")
        for position in TabNavigationCommand.Position.allCases {
            let command = TabNavigationCommand.position(position)
            add(tabPositions, command.title, command.rawValue)
        }
        attach(tabPositions, to: windows)
        for command in ActiveTabMoveCommand.allCases {
            add(windows, command.title, command.rawValue)
        }
        let tabSwitching = NSMenu(title: "标签切换顺序")
        for order in WorkspaceTabSwitchOrder.allCases {
            add(tabSwitching, order.title, "tabSwitchOrder:" + order.rawValue)
        }
        attach(tabSwitching, to: windows)
        add(windows, "在新窗口克隆当前文档", "cloneToWindow")
        add(windows, "移动当前标签到另一窗口…", "moveTabToWindow")
        add(windows, "当前窗口置顶", "workspaceWindowOnTop")
        add(windows, "文档列表…", "documentList")
        add(windows, "搜索已打开文档…", "documentListSearch")
        windows.delegate = self
        populateWindowDocuments(in: windows)
        attach(windows, to: bar)
        NSApp.windowsMenu = windows
        let help = NSMenu(title: "帮助")
        add(help, "使用说明", "help")
        attach(help, to: bar)
        installKeyboardMap(in: bar)
        appendMacroLibraryMenu(to: macro, root: bar)
        appendRunCommandMenu(to: run, root: bar)
        NSApp.mainMenu = bar
        NSApp.servicesMenu = services
    }

    /// 业务作用：将独立功能组接到上层菜单。
    /// 参数说明:
    /// - menu: 功能组。
    /// - parent: 上层菜单。
    /// 返回：增加具名子菜单。
    func attach(_ menu: NSMenu, to parent: NSMenu) {
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        parent.addItem(item)
    }

    /// 业务作用：所有编辑器菜单动作携带稳定命令标识。
    /// 参数说明:
    /// - menu: 所属菜单。
    /// - title: 用户名称。
    /// - id: 共享动作标识。
    /// - key: macOS 快捷键，大小写大写表示 Shift。
    /// 返回：可由统一路由校验的菜单项。
    func add(_ menu: NSMenu, _ title: String, _ id: String, key: String = "") {
        let item = NSMenuItem(
            title: title,
            action: #selector(menuAction(_:)),
            keyEquivalent: key.lowercased()
        )
        item.keyEquivalentModifierMask = key != key.lowercased() ? [.command, .shift] : [.command]
        item.target = self
        item.representedObject = id
        menu.addItem(item)
    }

    /// 业务作用：菜单动作进入与工具栏一致的分发入口。
    /// 参数说明:
    /// - sender: 携带命令标识的菜单项。
    /// 返回：执行同一范围与状态合同。
    @objc func menuAction(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String {
            // 动态列表只拥有生成时的标签集合与布局，旧菜单不能先确认候选再发现目标已经改变。
            if (id.hasPrefix("activate:") || id.hasPrefix("documentListOrder:")
                || id == "documentListSearch"),
                !validateMenuItem(sender)
            {
                mainWindow?.status.stringValue = "文档列表已改变，请重新打开后选择。"
                return
            }
            if id.hasPrefix("documentListOrder:"),
                let order = DocumentListOrder(rawValue: String(id.dropFirst("documentListOrder:".count)))
            {
                // 排序只更新下次展开时的列表，当前候选、正文视图和标签顺序仍由原窗口持有。
                mainWindow?.documentListOrder = order
                return
            }
            route(id)
        }
    }

}
