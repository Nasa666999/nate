import AppKit
import NateCore

@MainActor
public final class DelimitedPreviewWindow: NSWindowController, NSWindowDelegate, NSTableViewDataSource,
    NSTableViewDelegate
{
    public var onClose: (() -> Void)?

    private let source: PieceTree
    private let table = NSTableView()
    private let detail = NSTextView(usingTextLayoutManager: true)
    private let formatPicker = NSPopUpButton()
    private let fieldPicker = NSPopUpButton()
    private let status = NSTextField(labelWithString: "")
    private let fieldStatus = NSTextField(labelWithString: "")
    private let recordIdentifier = NSUserInterfaceItemIdentifier("record")
    private var worker: Task<Void, Never>?
    private var request: UUID?
    private var preview: DelimitedTextPreview?

    /// 业务作用：打开一份明确绑定正文快照的表格，分隔方式可以切换，文档继续由原编辑器管理。
    /// 参数说明:
    /// - source: 用户打开预览时的不可变正文。
    /// - title: 来源文档的显示名称。
    /// - dialect: 根据原文档名称建议的分隔方式。
    /// 返回：可调整大小、独立于原文档的只读表格和字段详情窗口。
    public init(source: PieceTree, title: String, dialect: DelimitedTextPreview.Dialect) {
        self.source = source
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 580),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title + " · 表格预览（正文快照）"
        window.minSize = NSSize(width: 560, height: 420)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.contentView = makeContent()

        switch dialect {
        case .csv:
            formatPicker.selectItem(at: 0)
        case .tsv:
            formatPicker.selectItem(at: 1)
        case .quotedTSV:
            formatPicker.selectItem(at: 2)
        }
        window.center()
        refreshPreview()
    }

    /// 业务作用：只从当前应用的明确文档快照建立预览，系统窗口归档不能自行读取正文。
    /// 参数说明:
    /// - coder: 系统尝试使用的窗口解码器。
    /// 返回：归档初始化不可用。
    required init?(coder: NSCoder) {
        return nil
    }

    /// 业务作用：配置原生表格与可复制的字段详情，所有控件共享同一个只读解释结果。
    /// 参数说明: 无。
    /// 返回：包含分隔方式、记录计数和完整字段的窗口内容。
    private func makeContent() -> NSView {
        let root = NSView()
        let formatLabel = NSTextField(labelWithString: "分隔方式")
        formatPicker.addItems(withTitles: ["CSV（逗号）", "TSV（制表符）", "TSV（含引号字段）"])
        formatPicker.setAccessibilityLabel("分隔方式")
        formatPicker.target = self
        formatPicker.action = #selector(refreshPreview)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        table.delegate = self
        table.dataSource = self
        table.target = self
        table.action = #selector(selectClickedField)
        table.rowHeight = 25
        table.usesAlternatingRowBackgroundColors = true
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.setAccessibilityLabel("正文表格")
        let grid = NSScrollView()
        grid.documentView = table
        grid.hasHorizontalScroller = true
        grid.hasVerticalScroller = true
        grid.borderType = .bezelBorder

        fieldStatus.textColor = .secondaryLabelColor
        fieldPicker.setAccessibilityLabel("字段列")
        fieldPicker.target = self
        fieldPicker.action = #selector(showSelectedField)
        fieldPicker.isEnabled = false
        detail.isEditable = false
        detail.isSelectable = true
        detail.isRichText = false
        detail.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        detail.textContainerInset = NSSize(width: 8, height: 8)
        detail.isVerticallyResizable = true
        detail.isHorizontallyResizable = false
        detail.autoresizingMask = [.width]
        detail.textContainer?.widthTracksTextView = true
        detail.setAccessibilityLabel("字段原值")
        let inspector = NSScrollView()
        inspector.documentView = detail
        inspector.hasVerticalScroller = true
        inspector.borderType = .bezelBorder

        let top = NSStackView(views: [formatLabel, formatPicker, status])
        top.spacing = 10
        let header = NSStackView(views: [NSTextField(labelWithString: "字段原值"), fieldPicker, fieldStatus])
        header.spacing = 10
        let content = NSStackView(views: [top, grid, header, inspector])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 10
        content.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            content.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            top.widthAnchor.constraint(equalTo: content.widthAnchor),
            grid.widthAnchor.constraint(equalTo: content.widthAnchor),
            grid.heightAnchor.constraint(greaterThanOrEqualToConstant: 170),
            inspector.widthAnchor.constraint(equalTo: content.widthAnchor),
            inspector.heightAnchor.constraint(equalToConstant: 116),
        ])
        return root
    }

    /// 业务作用：切换分隔方式后立即撤销旧表格，后台成功解析当前方式才发布新结果。
    /// 参数说明: 无。
    /// 返回：分隔选择后开始新的有界计算，窗口保持响应。
    @objc private func refreshPreview() {
        let next = UUID()
        // 先更换发布身份再取消旧计算，旧字段不能覆盖这次明确选择的分隔方式。
        request = next
        worker?.cancel()
        replacePreview(nil)
        status.stringValue = "正在解析正文快照…"
        status.toolTip = nil
        let dialect: DelimitedTextPreview.Dialect = [.csv, .tsv, .quotedTSV][formatPicker.indexOfSelectedItem]
        let source = self.source
        worker = Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = Result {
                try DelimitedTextPreview(
                    source: source,
                    dialect: dialect,
                    deadline: .now + .seconds(5),
                    permit: { !Task.isCancelled }
                )
            }
            await self?.publish(outcome, for: next)
        }
    }

    /// 业务作用：确认窗口和分隔方式仍拥有发布资格，防止关闭或切换后显示旧表格。
    /// 参数说明:
    /// - outcome: 当前方式的完整表格或失败原因。
    /// - identity: 解析开始时固定的请求身份。
    /// 返回：有效结果一次性更新表格和计数，失败说明留在当前窗内。
    private func publish(_ outcome: Result<DelimitedTextPreview, Error>, for identity: UUID) {
        guard request == identity else {
            return
        }
        worker = nil
        switch outcome {
        case .success(let result):
            replacePreview(result)
            status.stringValue = "\(result.rowCount) 行，最多 \(result.columnCount) 列"
        case .failure(let error):
            status.stringValue = error.localizedDescription
            status.toolTip = error.localizedDescription
        }
    }

    /// 业务作用：整体重建表头和字段身份，前一表格选择不能指向新解析中的另一字段。
    /// 参数说明:
    /// - value: 完整表格，或重新解析时的空状态。
    /// 返回：原生表头、记录和字段列表保持同一解析来源。
    private func replacePreview(_ value: DelimitedTextPreview?) {
        table.deselectAll(nil)
        preview = value
        for column in table.tableColumns {
            table.removeTableColumn(column)
        }
        fieldPicker.removeAllItems()
        if let value, value.columnCount > 0 {
            let record = NSTableColumn(identifier: recordIdentifier)
            record.title = "行"
            record.width = 58
            table.addTableColumn(record)
            var fieldTitles: [String] = []
            for index in 0..<value.columnCount {
                let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(index)))
                column.title = "列 \(index + 1)"
                column.width = 155
                column.minWidth = 70
                table.addTableColumn(column)
                fieldTitles.append(column.title)
            }
            fieldPicker.addItems(withTitles: fieldTitles)
        }
        table.reloadData()
        showSelectedField()
    }

    /// 业务作用：表格只枚举已完整解析的记录。
    /// 参数说明:
    /// - tableView: 请求当前记录数量的原生表格。
    /// 返回：实际逻辑记录数量，引号内部换行不增行。
    public func numberOfRows(in tableView: NSTableView) -> Int {
        preview?.rowCount ?? 0
    }

    /// 业务作用：表格按需重用可见单元，长文和控制字符可在字段详情中完整查看。
    /// 参数说明:
    /// - tableView: 请求原生单元的表格。
    /// - tableColumn: 请求的列身份。
    /// - row: 当前逻辑记录位置。
    /// 返回：记录编号、字段摘要或缺列时的空白格。
    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView?
    {
        guard let column = tableColumn else {
            return nil
        }
        let identifier = NSUserInterfaceItemIdentifier("previewCell")
        let label: NSTextField
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTextField {
            label = reused
        }
        else {
            label = NSTextField(labelWithString: "")
            label.identifier = identifier
            label.lineBreakMode = .byTruncatingTail
            label.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        }
        if column.identifier == recordIdentifier {
            label.stringValue = String(row + 1)
            label.textColor = .secondaryLabelColor
        }
        else if let index = Int(column.identifier.rawValue) {
            label.stringValue = preview?.value(row: row, column: index).map(Self.summary) ?? ""
            label.textColor = .labelColor
        }
        return label
    }

    /// 业务作用：限制可见单元的排版开销，同时用明确符号表示字段内的换行、Tab 和 NUL。
    /// 参数说明:
    /// - value: 一个完整字段的原值。
    /// 返回：仅供表格呈现使用的有界单行摘要。
    private static func summary(_ value: String) -> String {
        var display = ""
        for (index, scalar) in value.unicodeScalars.enumerated() {
            if index == 120 {
                display.append("…")
                break
            }
            switch scalar.value {
            case 0:
                display.append("␀")
            case 9:
                display.append("⇥")
            case 10:
                display.append("␊")
            case 13:
                display.append("␍")
            default:
                display.unicodeScalars.append(scalar)
            }
        }
        return display
    }

    /// 业务作用：键盘改变记录后沿用当前列，详情始终从当前只读表格取值。
    /// 参数说明:
    /// - notification: 原生表格的选区变化通知。
    /// 返回：详情与实际选中的记录同步。
    public func tableViewSelectionDidChange(_ notification: Notification) {
        showSelectedField()
    }

    /// 业务作用：鼠标点击一格时，联动到该行该列的可复制字段详情。
    /// 参数说明: 无。
    /// 返回：数据列取得列选择，第一个记录编号列仅移动当前行。
    @objc private func selectClickedField() {
        guard table.clickedRow >= 0, table.clickedColumn > 0 else {
            return
        }
        fieldPicker.selectItem(at: table.clickedColumn - 1)
        showSelectedField()
    }

    /// 业务作用：详情使用完整字段，区别实际空字段和缺列，支持原值选择与复制。
    /// 参数说明: 无。
    /// 返回：详情不触发源正文编辑或写入。
    @objc private func showSelectedField() {
        let row = table.selectedRow
        let column = fieldPicker.indexOfSelectedItem
        fieldPicker.isEnabled = row >= 0
        let field = preview?.value(row: row, column: column)
        detail.string = field ?? ""
        if row < 0 || column < 0 {
            fieldStatus.stringValue = "请选择一行"
        }
        else {
            fieldStatus.stringValue = field == nil ? "第 \(row + 1) 行缺少此列" : "第 \(row + 1) 行"
        }
    }

    /// 业务作用：关闭窗口时立即撤销后台解析资格和应用持有权。
    /// 参数说明:
    /// - notification: 当前原生窗口即将关闭的通知。
    /// 返回：晚到结果不再呈现，释放当前表格和正文快照。
    public func windowWillClose(_ notification: Notification) {
        request = nil
        worker?.cancel()
        worker = nil
        onClose?()
    }
}
