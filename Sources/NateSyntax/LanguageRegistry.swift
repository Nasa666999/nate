import Foundation
import NateCore

public struct LanguageDefinition: Codable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var extensions: [String]
    public var lineComment: String
    public var blockStart: String
    public var blockEnd: String
    public var keywords: [String]
    public var keywordGroups: [String: [String]]?
    var perlGrammarKeywords: [String]? = nil
    var identifierRules: UnicodeIdentifierRules?
    var terminalStyles: [String: LanguageTokenStyle]?
    var lexicalStyles: [String: LanguageTokenStyle]?
    var embeddedScriptRules: ScriptRules? = nil

    private enum CodingKeys: String, CodingKey {
        case id, name, extensions, lineComment, blockStart, blockEnd, keywords, keywordGroups
        case identifierRules, terminalStyles, lexicalStyles, perlGrammarKeywords
    }

    /// 业务作用：按内置语言身份选择共享 C 词法与折叠规则，避免把仅有相似括号的语言误归入同一语法。
    /// 参数说明: 无。
    /// 返回：C、C++、Java、C#、Go、Swift、ActionScript、独立 JavaScript、TypeScript 与资源文件为真。
    public var usesSharedCLexer: Bool {
        ["c", "cpp", "java", "cs", "go", "swift", "actionscript", "rc", "javascript.js", "typescript"]
            .contains(id)
    }

    /// 业务作用：几何只等待可能改变字体或隐藏字符的内置样式，纯颜色资源不阻断原生列定位。
    /// 参数说明: 无。
    /// 返回：ANSI 控制序列或实际字体装饰可能改变字形时为真，其它内置资源的基础字体已具备完整证据。
    public var requiresLexicalGeometry: Bool {
        if ["escseq", "errorlist"].contains(id) {
            return true
        }
        return lexicalStyles?.values.contains(where: {
            $0.fontStyle & 3 != 0
        }) == true
            || terminalStyles?.values.contains(where: {
                $0.fontStyle & 3 != 0
            }) == true
    }
}

struct LanguageTokenStyle: Codable, Sendable {
    var foreground: String?
    var background: String?
    var fontStyle: Int
}

public struct LanguageRegistry: Sendable {
    public let languages: [LanguageDefinition]

    /// 业务作用：将完整校验后的自定义语言作为一个资源代次加入注册表。
    /// 参数说明:
    /// - definitions: 已完成解析且名称不冲突的 UDL 集合。
    /// 返回：新的完整注册表，旧快照仍有效。
    public func adding(_ definitions: [UDLDefinition]) -> LanguageRegistry {
        var result = languages
        for definition in definitions {
            result.removeAll {
                $0.id == definition.id
            }
            result.append(definition.languageDefinition())
        }
        return LanguageRegistry(languages: result)
    }

    /// 业务作用：构造一次性发布的不可变注册表。
    /// 参数说明:
    /// - languages: 完整有序语言资源。
    /// 返回：新的注册表。
    init(languages: [LanguageDefinition]) {
        self.languages = languages
    }

    /// 业务作用：删除已明确移除的自定义资源身份，不触碰内置语言。
    /// 参数说明:
    /// - ids: 待移除的 UDL 标识。
    /// 返回：剩余语言的完整注册表。
    public func removing(_ ids: Set<String>) -> LanguageRegistry {
        LanguageRegistry(
            languages: languages.filter {
                !ids.contains($0.id)
            }
        )
    }

    /// 业务作用：载入随包语言，并让 HTML 从同一份已确认清单获取实际 JavaScript 词法规则。
    /// 参数说明:
    /// - directory: 注入的语言资源目录。
    /// 返回：完整注册表；主清单无法读取时失败，内嵌词法规则缺席时保留标记语言本身。
    public init(directory: URL) throws {
        var loaded = try JSONDecoder().decode(
            [LanguageDefinition].self,
            from: Data(contentsOf: directory.appendingPathComponent("registry.json"))
        )
        if let perl = loaded.firstIndex(where: { $0.id == "perl" }) {
            // 自定义着色词可能与包名重合，语法判断使用加载时的随包词表。
            loaded[perl].perlGrammarKeywords = loaded[perl].keywords
        }
        Self.prepareEmbeddedScripts(in: &loaded)
        if let jsp = loaded.firstIndex(where: { $0.id == "jsp" }),
            let java = loaded.first(where: { $0.id == "java" })
        {
            loaded[jsp].keywords = java.keywords
        }
        languages = loaded
    }

    /// 业务作用：HTML、模板和独立嵌入模式共用当前注册表中生效的 JavaScript 词法。
    /// 参数说明:
    /// - languages: 待发布的完整语言表。
    /// 返回：实际脚本词表可用时，同一次发布刷新全部引用它的模式。
    static func prepareEmbeddedScripts(in languages: inout [LanguageDefinition]) {
        guard let script = languages.first(where: { $0.id == "javascript.js" }) else {
            return
        }
        let rules = ScriptRules(language: script, deadline: ContinuousClock.now.advanced(by: .seconds(5)))
        for index in languages.indices
        where ["html", "php", "jsp", "asp", "javascript"].contains(languages[index].id) {
            languages[index].embeddedScriptRules = rules
        }
    }

    /// 业务作用：按稳定标识查找语言规则，不依赖显示名称。
    /// 参数说明:
    /// - id: 官方标识或 UDL 标识。
    /// 返回：适用定义，不存在时为空。
    public func language(_ id: String) -> LanguageDefinition? {
        languages.first {
            $0.id == id
        }
    }

    /// 业务作用：文件与内容识别共用一份固定正文，未知日志按有限的多行证据选择既有呈现方式。
    /// 参数说明:
    /// - filename: 实际文件名。
    /// - text: 已解码的不可变原文。
    /// - associations: 用户文件名或扩展名关联，优先于任何内容提示。
    /// 返回：明确关联或有证据的内置语言，日志探测不取得资格时遵守文件名和首行结果。
    public func detect(filename: String, text: PieceTree, associations: [String: String] = [:]) -> String {
        let range = text.lineRange(0, includeEnding: false)
        var end = min(range.upper, 4096)
        while !text.isBoundary(end) {
            end -= 1
        }
        let firstLine = text.text(in: ByteRange(0, end))
        let fallback = detect(filename: filename, firstLine: firstLine, associations: associations)
        let name = filename.lowercased()
        let ext = (name as NSString).pathExtension
        // 明确关联即使选为普通文本也有完整优先权，禁止内容推断覆盖用户决定。
        guard fallback == "normal", associations[name] == nil, associations[ext] == nil,
            LogLanguageDetection.acceptsFilename(name)
        else {
            return fallback
        }
        if let detected = LogLanguageDetection.language(in: text), language(detected) != nil {
            return detected
        }
        return fallback
    }

    /// 业务作用：以扩展名、特殊文件名和首行内容识别语言，手动选择由调用方优先保留。
    /// 参数说明:
    /// - filename: 实际文件名。
    /// - firstLine: 正文首行提示。
    /// - associations: 用户关联，优先于内置资源。
    /// 返回：匹配语言标识，未知扩展名仍以纯文本打开。
    public func detect(filename: String, firstLine: String, associations: [String: String] = [:]) -> String {
        let name = filename.lowercased()
        let ext = (name as NSString).pathExtension
        if let id = associations[name] ?? associations[ext] {
            return id
        }
        if let definition = languages.first(where: {
            $0.id.hasPrefix("udl:") && !$0.id.hasPrefix("udl:Markdown (preinstalled")
                && $0.extensions.contains(ext)
        }) {
            return definition.id
        }
        let defaultLanguage = languages.first {
            $0.id != "searchResult"
                && $0.extensions.contains(
                    ext.isEmpty ? name.trimmingCharacters(in: CharacterSet(charactersIn: ".")) : ext
                )
        }?.id
        if let defaultLanguage, defaultLanguage != "normal" {
            return defaultLanguage
        }
        let special: [String: String] = [
            "makefile": "makefile", "gnumakefile": "makefile", "cmakelists.txt": "cmake",
            "sconstruct": "python", "sconscript": "python", "wscript": "python", "rakefile": "ruby",
            "vagrantfile": "ruby", "crontab": "bash", "pkgbuild": "bash", "apkbuild": "bash",
        ]
        // 普通文本扩展名仍允许固定文件名细化语言，用户关联和其它内置语言已经取得优先权。
        if let id = special[name] {
            return id
        }
        if let defaultLanguage {
            return defaultLanguage
        }
        if firstLine.hasPrefix("#!") {
            for (hint, id) in [
                ("python", "python"), ("ruby", "ruby"), ("perl", "perl"), ("node", "javascript.js"),
                ("sh", "bash"),
            ] {
                if firstLine.contains(hint) {
                    return id
                }
            }
        }
        if firstLine.hasPrefix("<?xml") {
            return "xml"
        }
        if firstLine.hasPrefix("<?php") {
            return "php"
        }
        if firstLine.lowercased().contains("<!doctype html") {
            return "html"
        }
        return "normal"
    }
}
