import AppKit
import NateCore

@MainActor
public final class LiveComparisonSidebar: NSView, NSTableViewDataSource, NSTableViewDelegate {
    public var onChangeSelected: ((Int) -> Void)?
    let changes = NSTableView()
    let original = NSTextField(labelWithString: "")
    let revised = NSTextField(labelWithString: "")
    let status = NSTextField(wrappingLabelWithString: "")
    let previous = NSButton()
    let next = NSButton()
    private(set) var comparison: TextComparison?
    private var replacingRows = false

    /// 业务作用：组装文件比较的常驻来源、差异导航和两侧状态，正文输入继续由原编辑视图负责。
    /// 参数说明: 无。
    /// 返回：初始等待完整差异的原生比较导航栏。
    public init() {
        super.init(frame: .zero)
        let columns = [("removed", "左侧移除"), ("added", "右侧新增")]
        for (id, title) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.minWidth = 95
            changes.addTableColumn(column)
        }
        changes.dataSource = self
        changes.delegate = self
        changes.allowsMultipleSelection = false
        changes.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        changes.setAccessibilityLabel("可编辑文件比较的变更列表")
        changes.rowHeight = 24
        let scroll = NSScrollView()
        scroll.documentView = changes
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        original.setAccessibilityLabel("比较左侧文件及编辑权限")
        revised.setAccessibilityLabel("比较右侧文件及编辑权限")
        status.setAccessibilityLabel("文件比较状态")
        status.maximumNumberOfLines = 3
        for label in [original, revised] {
            label.lineBreakMode = .byTruncatingMiddle
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        for (button, title, action) in [
            (previous, "上一处", #selector(previousChange)),
            (next, "下一处", #selector(nextChange)),
        ] {
            button.title = title
            button.target = self
            button.action = action
            button.bezelStyle = .rounded
            button.isEnabled = false
        }
        let navigation = NSStackView(views: [previous, next])
        let stack = NSStackView(views: [original, revised, navigation, status, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 10, bottom: 10, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -20),
            status.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            original.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            revised.widthAnchor.constraint(equalTo: scroll.widthAnchor),
        ])
    }

    /// 业务作用：比较侧栏只从当前两份工作区正文建立，控件归档不能自行重新绑定文件。
    /// 参数说明:
    /// - coder: 原生归档入口。
    /// 返回：拒绝独立归档恢复。
    public required init?(coder: NSCoder) {
        nil
    }

    /// 业务作用：各侧显示明确源位置和实际编辑权限，截断路径可通过辅助读取和悬停查阅。
    /// 参数说明:
    /// - left: 左侧的完整文件与权限说明。
    /// - right: 右侧的完整文件与权限说明。
    /// 返回：两侧标签和提示同步更新。
    public func setSources(left: String, right: String) {
        original.stringValue = "左侧 · " + left
        revised.stringValue = "右侧 · " + right
        original.toolTip = original.stringValue
        revised.toolTip = revised.stringValue
    }

    /// 业务作用：等待或失败时先撤下旧差异导航，完成后一次换入新修订的完整变更列表。
    /// 参数说明:
    /// - result: 完整可用的差异，空值表示当前没有导航证据。
    /// - message: 两侧一致性、进度、取消或失败的当前说明。
    /// 返回：按钮与列表可用性和同一份结果一致。
    public func display(_ result: TextComparison?, message: String) {
        comparison = result
        status.stringValue = message
        status.toolTip = message
        previous.isEnabled = result?.hunks.isEmpty == false
        next.isEnabled = previous.isEnabled
        replacingRows = true
        changes.deselectAll(nil)
        changes.reloadData()
        replacingRows = false
    }

    /// 业务作用：表格仅展示完整且属于当前修订的有序差异。
    /// 参数说明:
    /// - tableView: 当前窗口的差异表。
    /// 返回：当前可用差异行数；未计算完成时为零。
    public func numberOfRows(in tableView: NSTableView) -> Int {
        comparison?.hunks.count ?? 0
    }

    /// 业务作用：位置列在没有颜色时仍通过加减号及行号区分变化或空侧锚点。
    /// 参数说明:
    /// - tableView: 当前窗口的差异表。
    /// - tableColumn: 明确左右方向的当前列。
    /// - row: 当前有效比较中的变更位置。
    /// 返回：包含原物理行号的单元，不存在的行不产生控件。
    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView?
    {
        guard let comparison, comparison.hunks.indices.contains(row) else {
            return nil
        }
        let removed = tableColumn?.identifier.rawValue == "removed"
        let hunk = comparison.hunks[row]
        let lines = removed ? hunk.originalLines : hunk.revisedLines
        let first = lines.lowerBound + 1
        let position = lines.count > 1 ? "\(first)–\(lines.upperBound)" : "\(first)"
        let symbol = lines.isEmpty ? "·" : removed ? "−" : "+"
        let cell = NSTextField(labelWithString: symbol + " " + position)
        cell.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        cell.textColor = lines.isEmpty ? .secondaryLabelColor : removed ? .systemRed : .systemGreen
        return cell
    }

    /// 业务作用：鼠标和列表键盘导航共用当前差异定位。
    /// 参数说明:
    /// - notification: 原始差异表发布的选中变化。
    /// 返回：向本次比较会话交付实际选中项，重新装载时不移动正文。
    public func tableViewSelectionDidChange(_ notification: Notification) {
        let index = changes.selectedRow
        if !replacingRows, comparison?.hunks.indices.contains(index) == true {
            onChangeSelected?(index)
        }
    }

    /// 业务作用：回到当前完整结果的上一处差异，越过首项时循环至末项。
    /// 参数说明: 无。
    /// 返回：存在差异时更新列表选中并定位。
    @objc func previousChange() {
        if let count = comparison?.hunks.count, count > 0 {
            select(changes.selectedRow <= 0 ? count - 1 : changes.selectedRow - 1)
        }
    }

    /// 业务作用：前往当前完整结果的下一处差异，越过末项时回到首项。
    /// 参数说明: 无。
    /// 返回：存在差异时更新列表选中并定位。
    @objc func nextChange() {
        if let count = comparison?.hunks.count, count > 0 {
            select((changes.selectedRow + 1) % count)
        }
    }

    /// 业务作用：让导航按钮使用与列表相同的选择事件入口，单次点击只应用一次定位。
    /// 参数说明:
    /// - index: 本次比较的有效差异位置。
    /// 返回：原选中项重复触发时重新定位，否则由选中事件交付，列表滚动到该项。
    private func select(_ index: Int) {
        if changes.selectedRow == index {
            onChangeSelected?(index)
        }
        else {
            changes.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
        changes.scrollRowToVisible(index)
    }
}
