import AppKit
import NateStorage

public enum FileDecodingChoice {
    case encoding(TextEncoding)
    case bytes
}

@MainActor
public enum FileDecodingDialog {
    /// 业务作用：显示已知解码失败及可能的统计候选，用户确认前不建立可编辑文档。
    /// 参数说明:
    /// - filename: 原打开目标的显示名称。
    /// - failure: 该目标已读取版本的解码结果与候选。
    /// 返回：明确选择的编码或只读字节视图；取消时为空。
    public static func choose(filename: String, failure: FileDecodingFailure) -> FileDecodingChoice? {
        let alert = NSAlert()
        alert.messageText = "选择 \(filename) 的编码"
        var explanation = failure.localizedDescription
        if let candidate = failure.suggestedEncoding {
            explanation += "\n统计候选：\(candidate.name)。请确认适用于该文件。"
        }
        alert.informativeText = explanation + "\n打开时保留原字节。"
        let open = alert.addButton(withTitle: "按所选编码打开")
        alert.addButton(withTitle: "只读字节查看")
        let cancel = alert.addButton(withTitle: "取消")
        cancel.keyEquivalent = "\u{1B}"
        let form = FileDecodingForm(open: open, suggestion: failure.suggestedEncoding)
        alert.accessoryView = form.popup
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return form.selectedEncoding.map { .encoding($0) }
        case .alertSecondButtonReturn:
            return .bytes
        default:
            return nil
        }
    }
}

@MainActor
private final class FileDecodingForm: NSObject {
    let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 26))
    private let open: NSButton

    /// 业务作用：把弹出菜单选择映射回准确的产品代码页；占位项没有打开权限。
    /// 参数说明: 无。
    /// 返回：当前选择的代码页，尚未选择时为空。
    var selectedEncoding: TextEncoding? {
        let index = popup.indexOfSelectedItem - 1
        guard TextEncoding.available.indices.contains(index) else {
            return nil
        }
        return TextEncoding.available[index]
    }

    /// 业务作用：在出现编码歧义时等待用户确认，不从固定菜单位置猜测文件编码。
    /// 参数说明:
    /// - open: 只有当前存在可确认编码时才启用的打开按钮。
    /// - suggestion: 从同一原字节样本取得的可选统计候选。
    /// 返回：候选或占位项所在的表单，不改变文件。
    init(open: NSButton, suggestion: TextEncoding?) {
        self.open = open
        super.init()
        popup.addItems(withTitles: ["请选择编码"] + TextEncoding.available.map(\.name))
        popup.setAccessibilityLabel("重新解释文件的编码")
        if let suggestion, let index = TextEncoding.available.firstIndex(of: suggestion) {
            popup.selectItem(at: index + 1)
        }
        popup.target = self
        popup.action = #selector(updateSelection)
        updateSelection()
    }

    /// 业务作用：让表单的确认权限始终跟随当前的实际代码页选择。
    /// 参数说明: 无。
    /// 返回：启用或停用打开按钮，仍须用户确认才重新读取。
    @objc private func updateSelection() {
        open.isEnabled = selectedEncoding != nil
    }
}
