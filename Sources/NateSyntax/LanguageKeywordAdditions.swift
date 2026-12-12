import Foundation
import NateCore

extension LanguageDefinition {
    /// 业务作用：只开放当前内置词法确实使用的词表，保留 UDL 既有独立编辑入口。
    /// 参数说明: 无。
    /// 返回：按稳定字段名排序的可增加词条组。
    public var configurableKeywordGroups: [String] {
        guard !id.hasPrefix("udl:"),
            !["normal", "nfo", "searchResult", "markdown", "html", "xml", "javascript"].contains(id)
        else {
            return []
        }
        if let keywordGroups, !keywordGroups.isEmpty {
            return keywordGroups.keys.sorted()
        }
        return keywords.isEmpty ? [] : ["keywords"]
    }

    /// 业务作用：同名文档更新嵌入脚本词表后，现有高亮缓存也必须失去发布资格。
    /// 参数说明: 无。
    /// 返回：实际嵌入规则的完整身份，没有嵌入词法时为空。
    public var embeddedSyntaxIdentity: Data? {
        embeddedScriptRules?.identity
    }
}

extension LanguageRegistry {
    /// 业务作用：在随包词表上一次性叠加全部有效设置，撤销词条时直接回到同一随包规则。
    /// 参数说明:
    /// - additions: 按语言标识及原组名登记的额外词条，原顺序和字节有业务意义。
    /// 返回：经全部校验的新注册表；未知词组或超量内容不发布部分定义。
    public func applyingKeywordAdditions(_ additions: [String: [String: [String]]]) throws -> LanguageRegistry
    {
        guard additions.count <= languages.count else {
            throw NateError.message("语言词表设置包含过多语言。")
        }
        var updated = languages
        for (id, groups) in additions {
            guard let index = updated.firstIndex(where: { $0.id == id }) else {
                throw NateError.message("无法识别语言词表：" + id)
            }
            let allowed = updated[index].configurableKeywordGroups
            guard !allowed.isEmpty, groups.keys.allSatisfy(allowed.contains) else {
                throw NateError.message("当前语言包含无法使用的词表：" + id)
            }
            var count = 0
            for group in groups.keys.sorted() {
                let words = groups[group] ?? []
                guard words.count <= 4096 - count,
                    words.allSatisfy({
                        !$0.isEmpty && $0.utf8.count <= 255
                            && !$0.unicodeScalars.contains { scalar in
                                scalar.properties.isWhitespace
                                    || scalar.properties.generalCategory == .control
                            }
                    })
                else {
                    throw NateError.message("每种语言最多增加 4096 个词条，每项为 1 至 255 字节的完整词。")
                }
                count += words.count
                if group != "keywords" {
                    var field = updated[index].keywordGroups?[group] ?? []
                    Self.appendDistinct(words, to: &field)
                    updated[index].keywordGroups?[group] = field
                }
                // 共享扫描器和候选来源也读取扁平词表，归档更新后它们需要同一份有效新增词条。
                Self.appendDistinct(words, to: &updated[index].keywords)
            }
        }
        if additions["javascript.js"] != nil {
            Self.prepareEmbeddedScripts(in: &updated)
        }
        return LanguageRegistry(languages: updated)
    }

    /// 业务作用：按真实原字节保留随包优先级，不丢弃归档中规范等价但编码不同的词。
    /// 参数说明:
    /// - additions: 用户配置中的有序词条。
    /// - target: 当前词法组既有完整词表。
    /// 返回：原词表之后按各词条首个实际字节位置追加。
    private static func appendDistinct(_ additions: [String], to target: inout [String]) {
        var seen = Set(target.map { Data($0.utf8) })
        for word in additions where seen.insert(Data(word.utf8)).inserted {
            target.append(word)
        }
    }
}
