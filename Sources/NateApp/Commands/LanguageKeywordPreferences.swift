import AppKit
import NateCore
import NatePlatform
import NateSyntax
import NateUI

struct LanguageKeywordArchive: Codable {
    static let preferenceKey = "languageKeywordAdditions"
    static let maximumBytes = 1_048_576
    let format: Int
    var languages: [String: [String: [String]]]

    /// 业务作用：本机设置与配置包采用相同的词表归档，字段不完整或重复时拒绝整份数据。
    /// 参数说明:
    /// - raw: 当前偏好字段的原始对象。
    /// - permit: 当前配置读取仍有校验资格。
    /// 返回：明确支持的词表，未设置时为空；类型、字节或结构无效时抛错。
    static func decode(
        _ raw: Any?,
        permit: @escaping @Sendable () -> Bool = {
            true
        }
    ) throws -> Self {
        guard let raw else {
            return Self(format: 1, languages: [:])
        }
        guard let data = raw as? Data, data.count <= maximumBytes else {
            throw NateError.message("关键字设置需要 1 MiB 以内的合法档案。")
        }
        try UserConfigurationJSON.validate(data, permit: permit)
        let languages = try UserConfigurationSchema.payload(
            [String: [String: [String]]].self,
            from: data,
            field: "languages"
        )
        return Self(format: 1, languages: languages)
    }

    /// 业务作用：始终以随包词表校验全部定义，未知语言、未知词组及非法词条不能进入活动规则。
    /// 参数说明:
    /// - bundled: 当前已加载的随包语言定义。
    /// 返回：完整有效的注册表；未加载资源时仅允许空配置。
    func applying(to bundled: LanguageRegistry?) throws -> LanguageRegistry? {
        if languages.isEmpty {
            return bundled
        }
        guard let bundled else {
            throw NateError.message("语言资源尚未加载，无法验证自定义关键字。")
        }
        return try bundled.applyingKeywordAdditions(languages)
    }
}

extension ApplicationController {

    /// 业务作用：启动时固定随包基线，再把一份完整合法的用户词表应用于所有内置语言。
    /// 参数说明: 无。
    /// 返回：已配置的词表参与后续高亮；原归档不可读时沿用随包词表并显示原因。
    func configureKeywordAdditions() {
        guard let bundled = registry else {
            return
        }
        bundledKeywordRegistry = bundled
        do {
            let data = configurationDefaults().object(forKey: LanguageKeywordArchive.preferenceKey)
            registry = try LanguageKeywordArchive.decode(data).applying(to: bundled)
        }
        catch {
            SystemIntegration.alert("语言关键字未载入", error.localizedDescription)
        }
    }

    /// 业务作用：语言设置只对存在可配置词组的当前内置文档开放，避免错改其它语言或候选输入。
    /// 参数说明: 无。
    /// 返回：当前真实文档可作为词表编辑目标时为真。
    var canEditLanguageKeywords: Bool {
        guard !closing, let id = active?.language, mainWindow?.hasMarkedEditorInput != true,
            let language = bundledKeywordRegistry?.language(id)
        else {
            return false
        }
        return !language.configurableKeywordGroups.isEmpty
    }

    /// 业务作用：以固定语言身份打开新增词条表单，重开或另一表单写入后旧内容不能覆盖新设置。
    /// 参数说明: 无。
    /// 返回：显示与原文档分离的设置窗口；保存成功后刷新所有编辑视图的词法。
    func editLanguageKeywords() {
        guard canEditLanguageKeywords, let id = active?.language, let bundled = bundledKeywordRegistry,
            let language = bundled.language(id)
        else {
            return
        }
        let defaults = configurationDefaults()
        let key = LanguageKeywordArchive.preferenceKey
        do {
            let current = defaults.object(forKey: key)
            var archive = try LanguageKeywordArchive.decode(current)
            let groups = archive.languages[id] ?? [:]
            let text = groups.keys.sorted().flatMap { group in
                (groups[group] ?? []).map { group + "\t" + $0 }
            }.joined(separator: "\n")
            let editor = ResourceEditor(
                title: language.name + " 自定义关键字",
                source: text,
                instruction: "每行填写词表名和一个词，中间使用 Tab。清空后保存可恢复随包词表。"
            )
            let available = "可用词表：" + language.configurableKeywordGroups.joined(separator: "、")
            editor.setDiagnostics([available])
            var baseline = current as? Data
            var generation = keywordGeneration
            editor.onSave = { [weak self, weak editor] source in
                guard let self, let editor else {
                    return
                }
                do {
                    let stored = defaults.object(forKey: key)
                    let sameStorage = baseline.map { $0 == stored as? Data } ?? (stored == nil)
                    // 导入和其它词表发布会撤销旧表单资格，哪怕最终字节又变回原样。
                    guard !self.closing, self.mainWindow?.hasMarkedEditorInput != true,
                        self.configurationDefaults() === defaults, self.keywordGeneration == generation,
                        sameStorage
                    else {
                        throw NateError.message("语言设置或输入上下文已改变，请重新打开词表。")
                    }
                    let values = try Self.keywordEntries(source)
                    var candidate = archive
                    candidate.languages[id] = values.isEmpty ? nil : values
                    let configured = try bundled.applyingKeywordAdditions(candidate.languages)
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys]
                    let encoded = try encoder.encode(candidate)
                    guard encoded.count <= LanguageKeywordArchive.maximumBytes else {
                        throw NateError.message("全部自定义关键字归档超过 1 MiB。")
                    }
                    // 新词表全部验证后才持久化并应用，已打开的 UDL 保留自己的定义。
                    defaults.set(encoded, forKey: key)
                    generation = UUID()
                    self.keywordGeneration = generation
                    baseline = encoded
                    archive = candidate
                    self.registry = configured.adding(Array(self.userLanguages.values))
                    self.cancelCompletion()
                    self.refreshUI()
                    editor.applyValidation(for: source, diagnostics: [available], status: "关键字已保存并生效。")
                }
                catch {
                    editor.applyValidation(
                        for: source,
                        diagnostics: [available, error.localizedDescription],
                        status: "关键字设置未应用。"
                    )
                }
            }
            retainedWindows.append(editor)
            editor.showWindow(nil)
        }
        catch {
            SystemIntegration.alert("无法打开语言关键字", error.localizedDescription)
        }
    }

    /// 业务作用：按每行的原始词表和词条读取内容，避免空行或多余字段改变词法。
    /// 参数说明:
    /// - source: 设置表单当前完整内容。
    /// 返回：逐组保持输入顺序的词条；行字段或容量无效时整份抛错。
    private static func keywordEntries(_ source: String) throws -> [String: [String]] {
        guard source.utf8.count <= LanguageKeywordArchive.maximumBytes else {
            throw NateError.message("关键字输入超过 1 MiB。")
        }
        var values: [String: [String]] = [:]
        for line in source.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard pair.count == 2, !pair[0].isEmpty, !pair[1].isEmpty else {
                throw NateError.message("每行需要一个词表名、一个 Tab 和一个词。")
            }
            values[String(pair[0]), default: []].append(String(pair[1]))
        }
        return values
    }
}
