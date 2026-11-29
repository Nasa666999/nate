import AppKit
import NateCore

@MainActor
public final class DocumentStatisticsWindow: NSWindowController, NSWindowDelegate {
    public var onClose: (() -> Void)?

    private let status = NSTextField(wrappingLabelWithString: "正在统计正文快照…")
    private var entireFields: [NSTextField] = []
    private var selectedFields: [NSTextField] = []
    private var worker: Task<Void, Never>?
    private var pending = true

    /// 业务作用：在独立窗口统计固定正文与视图实际选区，让超长计算可取消且编辑窗口保持响应。
    /// 参数说明:
    /// - title: 捕获统计时的实际文档名称。
    /// - text: 本次统计固定的正文。
    /// - ranges: 当前真实选区的原字节范围。
    /// 返回：全文和选区各自的只读指标，关闭窗口立即撤销发布资格。
    public init(title: String, text: PieceTree, ranges: [ByteRange]) {
        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 292),
            styleMask: [.titled, .closable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        window.title = title + " · 文档统计（正文快照）"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self

        let names = ["逻辑行", "字形簇", "Unicode 标量", "UTF-16 单元", "UTF-8 字节", "词数"]
        entireFields = names.map { _ in NSTextField(labelWithString: "—") }
        selectedFields = names.map { _ in NSTextField(labelWithString: "—") }
        var rows: [[NSView]] = [
            [
                NSTextField(labelWithString: "指标"),
                NSTextField(labelWithString: "全文"),
                NSTextField(labelWithString: "选区"),
            ]
        ]
        for (index, name) in names.enumerated() {
            rows.append([NSTextField(labelWithString: name), entireFields[index], selectedFields[index]])
        }
        let grid = NSGridView(views: rows)
        grid.columnSpacing = 28
        grid.rowSpacing = 8
        grid.column(at: 1).xPlacement = .trailing
        grid.column(at: 2).xPlacement = .trailing
        status.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [grid, status])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        window.contentView = content
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -16),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        window.center()
        worker = Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result {
                try DocumentStatistics(text: text, ranges: ranges)
            }
            await self?.publish(result)
        }
    }

    /// 业务作用：统计只由用户当前打开的正文快照启动。
    /// 参数说明:
    /// - coder: 系统窗口归档解码器。
    /// 返回：统计窗口不接受归档初始化。
    required init?(coder: NSCoder) {
        return nil
    }

    /// 业务作用：完整计算成功后才更新两个指标列，关闭或取消不能留下部分数值。
    /// 参数说明:
    /// - result: 本次快照完整指标或失败原因。
    /// 返回：只在窗口仍持有资格时更新实际结果或原因。
    private func publish(_ result: Result<DocumentStatistics, Error>) {
        guard pending else {
            return
        }
        pending = false
        worker = nil
        switch result {
        case .success(let statistics):
            fill(entireFields, with: statistics.wholeDocument)
            if let selection = statistics.selection {
                fill(selectedFields, with: selection)
                status.stringValue = "选区按实际正文统计，重叠范围只计一次。"
            }
            else {
                status.stringValue = "当前没有包含正文的选区。"
            }
        case .failure(let error):
            status.stringValue = error.localizedDescription
        }
    }

    /// 业务作用：两列采用相同指标和顺序，便于直接比较全文与选区。
    /// 参数说明:
    /// - fields: 对应一份完整指标的只读列控件。
    /// - counts: 同一快照计算得到的计数。
    /// 返回：对应列显示完整的本地化数值。
    private func fill(_ fields: [NSTextField], with counts: DocumentStatistics.Counts) {
        let values = [
            counts.lines, counts.graphemes, counts.scalars, counts.utf16Units, counts.bytes, counts.words,
        ]
        for (field, value) in zip(fields, values) {
            field.stringValue = value.formatted()
        }
    }

    /// 业务作用：撤销窗口的统计权并回收快照，关闭后不再呈现后台数值。
    /// 参数说明:
    /// - notification: 当前统计窗口关闭通知。
    /// 返回：取消仍在运行的统计并解除应用持有。
    public func windowWillClose(_ notification: Notification) {
        pending = false
        worker?.cancel()
        worker = nil
        onClose?()
    }
}
