import AppKit
import NateCore
import NatePlatform
import NateUI

struct LargeDocumentSettings: Codable, Equatable {
    static let preferenceKey = "largeDocumentSettings"
    var thresholdMiB = 200
    var pauseHighlights = true
    var pauseAutomaticCompletion = true
    var pauseDocumentMap = true
    var pauseBracketMatching: Bool? = nil
    var pauseTextLinks: Bool? = nil

    /// 业务作用：偏好、配置导入与运行时使用同一个明确阈值范围。
    /// 参数说明: 无。
    /// 返回：0 至 1024 MiB 的完整设置有效。零表示关闭，其它值拒绝应用。
    func validate() throws {
        guard (0...1024).contains(thresholdMiB) else {
            throw NateError.message("大文件阈值必须是 0 至 1024 MiB 的整数。")
        }
    }

    /// 业务作用：将用户选择换算为原字节阈值和精确暂停集合。
    /// 参数说明: 无。
    /// 返回：已验证范围内的逐文档呈现策略。
    var presentation: LargeDocumentPresentationPolicy {
        var options: LargeDocumentSuspensions = []
        if pauseHighlights {
            options.insert(.highlights)
        }
        if pauseAutomaticCompletion {
            options.insert(.automaticCompletion)
        }
        if pauseDocumentMap {
            options.insert(.documentMap)
        }
        if pauseBracketMatching == true {
            options.insert(.bracketMatching)
        }
        if pauseTextLinks == true {
            options.insert(.textLinks)
        }
        return LargeDocumentPresentationPolicy(threshold: thresholdMiB * 1_048_576, features: options)
    }
}

extension ApplicationController {
    /// 业务作用：读取当前完整性能偏好，旧归档或损坏值使用独立默认设置。
    /// 参数说明: 无。
    /// 返回：可执行的阈值与能力。读取不会覆盖原偏好。
    func currentLargeDocumentSettings() -> LargeDocumentSettings {
        guard let data = configurationDefaults().data(forKey: LargeDocumentSettings.preferenceKey),
            data.count <= 4096,
            let settings = try? JSONDecoder().decode(LargeDocumentSettings.self, from: data),
            (try? settings.validate()) != nil
        else {
            return LargeDocumentSettings()
        }
        return settings
    }

    /// 业务作用：明确确认后发布所有性能设置，每个真实视图独立按正文容量更新。
    /// 参数说明:
    /// - settings: 已选择的完整设置草稿。
    /// 返回：有效状态下一次保存并同步所有窗口，候选或退出保护期间不应用。
    func applyLargeDocumentSettings(_ settings: LargeDocumentSettings) throws {
        try settings.validate()
        // 改变字形呈现可能使组合文字旧像素失效，等待用户处理完各窗口的真实候选。
        guard !closing, !editorWindows.contains(where: \.hasMarkedEditorInput) else {
            throw NateError.message("请先结束输入法候选，再应用大文件模式。")
        }
        let data = try JSONEncoder().encode(settings)
        configurationDefaults().set(data, forKey: LargeDocumentSettings.preferenceKey)
        cancelCompletion()
        refreshUI()
    }

    /// 业务作用：用户可按设备能力配置阈值和具体暂停的工作，确保编辑功能仍可用。
    /// 参数说明: 无。
    /// 返回：确认并仍持有原偏好位置时应用，取消或来源变化时留用当前配置。
    func showLargeDocumentSettings() {
        guard !closing, !editorWindows.contains(where: \.hasMarkedEditorInput) else {
            return
        }
        let domain = configurationDefaults()
        let source = domain.object(forKey: LargeDocumentSettings.preferenceKey) as? NSObject
        let current = currentLargeDocumentSettings()
        let threshold = NSTextField(string: String(current.thresholdMiB))
        threshold.widthAnchor.constraint(equalToConstant: 95).isActive = true
        threshold.setAccessibilityLabel("大文件阈值 MiB")
        let highlights = NSButton(checkboxWithTitle: "暂停语法和选中文本高亮", target: nil, action: nil)
        let completion = NSButton(checkboxWithTitle: "暂停自动补全和参数提示", target: nil, action: nil)
        let map = NSButton(checkboxWithTitle: "暂停文档地图", target: nil, action: nil)
        let brackets = NSButton(checkboxWithTitle: "暂停自动括号匹配", target: nil, action: nil)
        let links = NSButton(checkboxWithTitle: "暂停链接识别", target: nil, action: nil)
        highlights.state = current.pauseHighlights ? .on : .off
        completion.state = current.pauseAutomaticCompletion ? .on : .off
        map.state = current.pauseDocumentMap ? .on : .off
        brackets.state = current.pauseBracketMatching == true ? .on : .off
        links.state = current.pauseTextLinks == true ? .on : .off
        let row = NSStackView(views: [
            NSTextField(labelWithString: "当前正文达到"), threshold, NSTextField(labelWithString: "MiB"),
        ])
        row.spacing = 8
        let controls = NSStackView(views: [row, highlights, completion, map, brackets, links])
        controls.orientation = .vertical
        controls.alignment = .leading
        controls.spacing = 8
        controls.frame = NSRect(x: 0, y: 0, width: 355, height: 155)
        let alert = NSAlert()
        alert.messageText = "性能与大文件"
        alert.informativeText = "按当前文档的 UTF-8 字节判断。设为 0 可关闭。正文编辑、搜索和保存仍可使用。"
        alert.accessoryView = controls
        alert.addButton(withTitle: "应用")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else {
            return
        }
        let updated = domain.object(forKey: LargeDocumentSettings.preferenceKey) as? NSObject
        // 另一个配置表单或导入流程中途更新同一偏好时，旧表单不得覆盖新的完整数据。
        guard configurationDefaults() === domain, source.map({ $0.isEqual(updated) }) ?? (updated == nil)
        else {
            mainWindow?.status.stringValue = "大文件设置已经变化，请重新打开表单。"
            return
        }
        guard let value = Int(threshold.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            SystemIntegration.alert("大文件阈值无效", "请输入 0 至 1024 MiB 的整数。")
            return
        }
        do {
            try applyLargeDocumentSettings(
                LargeDocumentSettings(
                    thresholdMiB: value,
                    pauseHighlights: highlights.state == .on,
                    pauseAutomaticCompletion: completion.state == .on,
                    pauseDocumentMap: map.state == .on,
                    pauseBracketMatching: brackets.state == .on,
                    pauseTextLinks: links.state == .on
                )
            )
        }
        catch {
            SystemIntegration.alert("大文件设置未应用", error.localizedDescription)
        }
    }
}
