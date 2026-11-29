import AppKit
import NateCore

struct DocumentTabLayoutPreference {
    private struct Archive: Codable {
        let format: Int
        let layout: DocumentTabLayout
        let showsOnLeft: Bool?
    }

    static let initial = Self(display: .multiline, showsOnLeft: false)

    let display: DocumentTabLayout
    let showsOnLeft: Bool

    /// 业务作用：顶部展示偏好在临时使用左侧标签栏时仍有独立值。
    /// 参数说明: 无。
    /// 返回：当前窗口应该采用的实际标签布局。
    var windowLayout: DocumentTabLayout {
        showsOnLeft ? .vertical : display
    }

    /// 业务作用：完整读取新旧标签布局归档，保留用户此前明确选择的展示或位置。
    /// 参数说明:
    /// - data: 标签布局键中的原始归档。
    /// 返回：合法配置；未知格式、字段或容量超限时抛错。
    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 1024,
            let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw NateError.message("标签布局不是完整的 1 KiB 以内归档。")
        }
        let archive = try JSONDecoder().decode(Archive.self, from: data)
        switch archive.format {
        case 1 where Set(fields.keys) == ["format", "layout"]:
            return archive.layout == .vertical
                ? Self(display: .multiline, showsOnLeft: true)
                : Self(display: archive.layout, showsOnLeft: false)
        case 2 where Set(fields.keys) == ["format", "layout", "showsOnLeft"] && archive.layout != .vertical:
            if let showsOnLeft = archive.showsOnLeft {
                return Self(display: archive.layout, showsOnLeft: showsOnLeft)
            }
        default:
            break
        }
        throw NateError.message("标签布局格式或字段尚不受支持。")
    }

    /// 业务作用：完整保存顶部展示及左侧位置，重启和配置导入沿用同一契约。
    /// 参数说明: 无。
    /// 返回：编码后的完整字节；编码失败由调用方保留原设置。
    func encoded() throws -> Data {
        try JSONEncoder().encode(Archive(format: 2, layout: display, showsOnLeft: showsOnLeft))
    }

    /// 业务作用：顶部展示命令立即采用所选行数，左侧位置开关保留用户选定的顶部行数。
    /// 参数说明:
    /// - command: 用户明确选择的顶部展现方式或左侧位置开关。
    /// 返回：本次选择产生的完整布局偏好。
    func choosing(_ command: DocumentTabLayout) -> Self {
        if command == .vertical {
            return Self(display: display, showsOnLeft: !showsOnLeft)
        }
        return Self(display: command, showsOnLeft: false)
    }

    /// 业务作用：统一菜单选中状态，使顶部展示始终只选中一种方式。
    /// 参数说明:
    /// - command: 待绘制的标签展示或位置命令。
    /// 返回：当前偏好与该命令的状态是否吻合。
    func isSelected(_ command: DocumentTabLayout) -> Bool {
        command == .vertical ? showsOnLeft : display == command
    }
}

extension ApplicationController {
    /// 业务作用：读取用于布局窗口的有效标签设置。
    /// 参数说明: 无。
    /// 返回：窗口应该使用的标签布局。
    func currentDocumentTabLayout() -> DocumentTabLayout {
        currentDocumentTabLayoutPreference().windowLayout
    }

    /// 业务作用：读取顶部展示及左侧位置；未设置时默认多行，损坏归档提示并保留原值。
    /// 参数说明: 无。
    /// 返回：已验证的完整偏好或默认多行；读取不改写原设置。
    func currentDocumentTabLayoutPreference() -> DocumentTabLayoutPreference {
        let domain = tabPreferences.defaults ?? .standard
        tabPreferences.layoutWarning = nil
        guard let object = domain.object(forKey: "documentTabLayout") else {
            return .initial
        }
        do {
            guard let data = object as? Data else {
                throw NateError.message("标签布局归档类型不正确。")
            }
            return try DocumentTabLayoutPreference.decode(data)
        }
        catch {
            tabPreferences.layoutWarning = "标签布局未被读取，原归档已保留。本次采用多行展示。" + error.localizedDescription
            return .initial
        }
    }

    /// 业务作用：明确选择后保存整份偏好，并在已有窗口原位应用。
    /// 参数说明:
    /// - layout: 用户通过共享命令选择的顶部展示或左侧位置开关。
    /// 返回：完整编码后一次保存；失败保留原偏好与窗口布局，正文及候选不被提交。
    func chooseDocumentTabLayout(_ layout: DocumentTabLayout) {
        guard !closing, let window = mainWindow else {
            return
        }
        do {
            let selection = currentDocumentTabLayoutPreference().choosing(layout)
            let data = try selection.encoded()
            // 完整偏好先编码保存，再向各实际窗口发布同一次选择。
            (tabPreferences.defaults ?? .standard).set(data, forKey: "documentTabLayout")
            tabPreferences.layoutWarning = nil
            for editorWindow in editorWindows {
                editorWindow.setDocumentTabLayout(selection.windowLayout)
            }
            refreshUI()
        }
        catch {
            window.status.stringValue = "标签布局未保存：" + error.localizedDescription
        }
    }

    /// 业务作用：顶部展示子菜单提供互斥行数，左侧位置通过独立开关保留。
    /// 参数说明:
    /// - parent: 当前视图菜单。
    /// 返回：安装两种展示方式和左侧位置命令，保留各命令的快捷键标识。
    func addTabLayoutMenu(to parent: NSMenu) {
        let menu = NSMenu(title: "标签栏显示方式")
        for (name, mode) in [("多行展示", DocumentTabLayout.multiline), ("单行展示", .horizontal)] {
            add(menu, name, "tabLayout:" + mode.rawValue)
        }
        attach(menu, to: parent)
        add(parent, "在左侧显示标签栏", "tabLayout:vertical")
    }
}
