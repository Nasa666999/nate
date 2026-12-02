import AppKit
import NateStorage

@MainActor
public final class DirectoryComparisonWindow: NSWindowController, NSWindowDelegate, NSTableViewDataSource,
    NSTableViewDelegate, NSSearchFieldDelegate
{
    public var onOpen: ((DirectoryComparisonRow) -> Void)?
    public var onRefresh: (() -> Void)?
    public var onCancel: (() -> Void)?
    public var onClose: (() -> Void)?
    public private(set) var selectionGeneration = UUID()
    let table = DirectoryComparisonTable()
    let filter = NSSearchField()
    let matching = NSButton(checkboxWithTitle: "显示相同项", target: nil, action: nil)
    let open = NSButton()
    let cancel = NSButton()
    let refresh = NSButton()
    let summary = NSTextField(labelWithString: "")
    let message = NSTextField(labelWithString: "")
    private var result: DirectoryComparison?
    private var visible: [DirectoryComparisonRow] = []
    private var rememberedPath: Data?
    private var updatingRows = false

    /// 业务作用：按两侧明确根目录建立可筛选的原生结果表，键盘和鼠标共用文件差异入口。
    /// 参数说明:
    /// - original: 用户选定的左侧目录。
    /// - revised: 用户选定的右侧目录。
    /// 返回：初始尚无任何可发布目录证据的独立窗口。
    public init(original: URL, revised: URL) {
        let native = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 990, height: 650),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init(window: native)
        native.title = "文件夹比较"
        native.minSize = NSSize(width: 660, height: 410)
        native.delegate = self
        let roots = [Self.label("左侧 · " + original.path), Self.label("右侧 · " + revised.path)]
        for (name, title, width) in [
            ("path", "相对路径", 455.0), ("original", "左侧", 130.0), ("revised", "右侧", 130.0),
            ("status", "状态", 145.0),
        ] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(name))
            column.title = title
            column.width = width
            column.minWidth = 70
            table.addTableColumn(column)
        }
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openSelected)
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.rowHeight = 24
        table.setAccessibilityLabel("文件夹差异与对应路径")
        let pane = NSScrollView()
        pane.documentView = table
        pane.hasVerticalScroller = true
        pane.hasHorizontalScroller = true
        pane.autohidesScrollers = true
        filter.placeholderString = "筛选文件名或相对路径"
        filter.setAccessibilityLabel("筛选文件夹比较路径")
        filter.delegate = self
        filter.widthAnchor.constraint(greaterThanOrEqualToConstant: 185).isActive = true
        matching.target = self
        matching.action = #selector(toggleIdentical)
        for (button, title, action) in [
            (open, "打开文件差异", #selector(openSelected)),
            (cancel, "取消比较", #selector(cancelComparison)),
            (refresh, "重新比较", #selector(refreshComparison)),
        ] {
            button.title = title
            button.target = self
            button.action = action
            button.bezelStyle = .rounded
        }
        let controls = NSStackView(views: [filter, matching, open, refresh, cancel])
        controls.spacing = 10
        let content = NSStackView(views: roots + [controls, summary, pane, message])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 10
        content.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        content.translatesAutoresizingMaskIntoConstraints = false
        summary.setAccessibilityLabel("两侧完整比较与当前筛选计数")
        message.setAccessibilityLabel("文件夹比较执行状态")
        message.lineBreakMode = .byTruncatingMiddle
        if let root = native.contentView {
            root.addSubview(content)
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                content.topAnchor.constraint(equalTo: root.topAnchor),
                content.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            ])
            for view in roots + [pane, summary, message] {
                view.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -32).isActive = true
            }
        }
        open.isEnabled = false
        cancel.isEnabled = false
        native.initialFirstResponder = filter
        native.center()
    }

    /// 业务作用：结果只能从明确的两侧选择建立，不从控件归档恢复读取资格。
    /// 参数说明:
    /// - coder: 系统归档原始入口。
    /// 返回：无根目录证据时拒绝归档恢复。
    public required init?(coder: NSCoder) {
        nil
    }

    /// 业务作用：开始新扫描时先撤销旧结果的打开权，再展示后台进度。
    /// 参数说明: 无。
    /// 返回：旧结果不再能交付文件打开，允许用户取消本次扫描。
    public func beginScanning() {
        if let row = selected {
            rememberedPath = Data(row.relativePath.utf8)
        }
        result = nil
        cancel.isEnabled = true
        refresh.isEnabled = false
        rebuildRows()
        setMessage("正在读取两个目录并对照原始字节…")
    }

    /// 业务作用：接受完整目录比较或明确失败，保存选中位置以便重新比较后找回。
    /// 参数说明:
    /// - value: 完整且可复验的扫描结果，失败或取消时为空。
    /// - status: 已完成、取消或失败的实际说明。
    /// 返回：恢复可用按钮和对应的准确列表，失败时不会残留可打开的旧结果。
    public func finishScanning(_ value: DirectoryComparison?, status: String) {
        result = value
        cancel.isEnabled = false
        refresh.isEnabled = true
        rebuildRows()
        setMessage(status)
    }

    /// 业务作用：显示本次打开、失败或磁盘快照需要更新的状态。
    /// 参数说明:
    /// - text: 当前真实原因或结果。
    /// 返回：状态标签与悬停信息显示同一完整说明。
    public func setMessage(_ text: String) {
        message.stringValue = text
        message.toolTip = text
    }

    /// 业务作用：结果表只提供当前筛选下的有效行数。
    /// 参数说明:
    /// - tableView: 实际显示扫描结果的原生表格。
    /// 返回：当前可浏览的行总数。
    public func numberOfRows(in tableView: NSTableView) -> Int {
        visible.count
    }

    /// 业务作用：每行区分路径、两侧类型和实际状态，二进制及无法读取的状态同样可导航。
    /// 参数说明:
    /// - tableView: 当前实际结果表。
    /// - tableColumn: 路径、来源类型或状态列的身份。
    /// - row: 当前筛选结果内的位置。
    /// 返回：带可见文本与必要提示的真实 AppKit 单元。
    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView?
    {
        guard visible.indices.contains(row) else {
            return nil
        }
        let record = visible[row]
        let text =
            switch tableColumn?.identifier.rawValue {
            case "path": record.relativePath
            case "original": Self.kindTitle(record.originalKind)
            case "revised": Self.kindTitle(record.revisedKind)
            default: Self.statusTitle(record.status)
            }
        let field = Self.label(text)
        field.toolTip = record.detail ?? text
        return field
    }

    /// 业务作用：旧行退出实际选择后撤销等待中的比较详情，空侧不能打开成另一个文件。
    /// 参数说明:
    /// - notification: 原表的实际选择变化。
    /// 返回：导航入口同步当前两侧普通文件和精确行身份。
    public func tableViewSelectionDidChange(_ notification: Notification) {
        if !updatingRows {
            selectionGeneration = UUID()
            rememberedPath = selected.map { Data($0.relativePath.utf8) }
            updateOpenButton()
        }
    }

    /// 业务作用：路径搜索只改变列表的当前展示，不重新解释两侧精确原路径匹配规则。
    /// 参数说明:
    /// - notification: 当前搜索字段的变动。
    /// 返回：按文件名或相对路径更新可见结果，原磁盘快照保持。
    public func controlTextDidChange(_ notification: Notification) {
        rebuildRows()
    }

    /// 业务作用：关闭窗口时撤销原扫描、导航等所有待发布动作。
    /// 参数说明:
    /// - notification: 当前原生窗口关闭事件。
    /// 返回：应用释放当前目录比较会话。
    public func windowWillClose(_ notification: Notification) {
        selectionGeneration = UUID()
        onClose?()
    }

    /// 业务作用：按钮、Return 和双击只打开当前结果确立的普通文件对。
    /// 参数说明: 无。
    /// 返回：缺少任一侧或扫描正在进行时保持当前列表。
    @objc func openSelected() {
        if let selected, selected.originalFile != nil, selected.revisedFile != nil {
            onOpen?(selected)
        }
    }

    /// 业务作用：明确请求重新读取当前两侧目录。
    /// 参数说明: 无。
    /// 返回：重新比较目前的原路径，最新发布权由应用判断。
    @objc func refreshComparison() {
        onRefresh?()
    }

    /// 业务作用：明确结束当前进行中的只读扫描。
    /// 参数说明: 无。
    /// 返回：当前请求失效，可在同一结果窗口重新开始。
    @objc func cancelComparison() {
        onCancel?()
    }

    /// 业务作用：在同一结果内切换相同项可见性，无须再次访问磁盘。
    /// 参数说明: 无。
    /// 返回：重建当前筛选列表和计数。
    @objc func toggleIdentical() {
        rebuildRows()
    }

    /// 业务作用：依据实际选择提供当前完整目录结论。
    /// 参数说明: 无。
    /// 返回：有效行索引对应的原始记录，否则为空。
    private var selected: DirectoryComparisonRow? {
        visible.indices.contains(table.selectedRow) ? visible[table.selectedRow] : nil
    }

    /// 业务作用：筛选只创建视图中的路径集合，恢复原精确路径的选择而非旧表格索引。
    /// 参数说明: 无。
    /// 返回：路径、完成数及筛选后总数对应同一份原结果。
    private func rebuildRows() {
        selectionGeneration = UUID()
        let query = filter.stringValue
        let showsMatches = matching.state == .on
        let rows = result?.rows ?? []
        let same = rows.lazy.filter { $0.status == .identical }.count
        let unknown = rows.lazy.filter { $0.status == .unconfirmed }.count
        visible = rows.filter { row in
            (showsMatches || row.status != .identical)
                && (query.isEmpty || row.relativePath.localizedCaseInsensitiveContains(query))
        }
        updatingRows = true
        table.deselectAll(nil)
        table.reloadData()
        if let rememberedPath,
            let index = visible.firstIndex(where: { $0.relativePath.utf8.elementsEqual(rememberedPath) })
        {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            table.scrollRowToVisible(index)
        }
        updatingRows = false
        summary.stringValue =
            result == nil
            ? "等待比较结果"
            : "\(rows.count) 项 · 相同 \(same) · 有差异 \(rows.count - same - unknown) · 未确认 \(unknown) · 显示 \(visible.count)"
        updateOpenButton()
    }

    /// 业务作用：单侧或特殊条目不能误触发两份原文档的编辑动作。
    /// 参数说明: 无。
    /// 返回：可复验的双侧普通文件存在时启用打开按钮。
    private func updateOpenButton() {
        open.isEnabled = selected?.originalFile != nil && selected?.revisedFile != nil
    }

    /// 业务作用：长路径可缩略显示，原文仍可通过悬停或辅助功能读取。
    /// 参数说明:
    /// - title: 当前完整显示文字。
    /// 返回：具有有限宽度的原生标签。
    private static func label(_ title: String) -> NSTextField {
        let field = NSTextField(labelWithString: title)
        field.lineBreakMode = .byTruncatingMiddle
        field.toolTip = title
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    /// 业务作用：向用户展示各侧真实文件类型，不把路径缺席显示为零字节文件。
    /// 参数说明:
    /// - kind: 已观测文件类型；不存在对应条目时为空。
    /// 返回：当前类型说明。
    private static func kindTitle(_ kind: DirectoryComparisonKind?) -> String {
        switch kind {
        case .file: "文件"
        case .directory: "目录"
        case .symbolicLink: "符号链接"
        case .special: "特殊文件"
        case .unknown: "未知"
        case nil: "—"
        }
    }

    /// 业务作用：结果状态用符号和文字同时表达，颜色或辅助读取条件不会掩盖区别。
    /// 参数说明:
    /// - status: 本项已经确立的比较结论。
    /// 返回：可浏览和可读出的具体结果文字。
    private static func statusTitle(_ status: DirectoryComparisonStatus) -> String {
        switch status {
        case .identical: "= 相同"
        case .contentChanged: "≠ 内容不同"
        case .onlyOriginal: "− 仅左侧"
        case .onlyRevised: "+ 仅右侧"
        case .typeChanged: "↔ 类型不同"
        case .unconfirmed: "? 未确认"
        }
    }
}

@MainActor
final class DirectoryComparisonTable: NSTableView {
    /// 业务作用：列表键盘确认与鼠标双击走同一确切行入口，方向键保持原生浏览。
    /// 参数说明:
    /// - event: 当前原生按下事件。
    /// 返回：有实际选中行的 Return 或数字键盘 Enter 打开比较；其它按键由原表处理。
    override func keyDown(with event: NSEvent) {
        if (event.keyCode == 36 || event.keyCode == 76), selectedRow >= 0, let doubleAction {
            NSApp.sendAction(doubleAction, to: target, from: self)
            return
        }
        super.keyDown(with: event)
    }
}
