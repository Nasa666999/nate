import Foundation

public enum FileDirectoryMode: String, Sendable, Codable, CaseIterable {
    case lastUsed
    case currentDocument
    case custom
}

public enum FileOpenWindowMode: String, Sendable, Codable, CaseIterable {
    case reuseWindow
    case newWindow
}

public struct FileOpeningSettings: Sendable, Codable, Equatable {
    public static let defaultANSICodePage: UInt32 = 1252
    public static let ansiCodePages: [UInt32] = [874, 932, 936, 949, 950] + Array(1250...1258)

    public let defaultLanguage: String
    public let lineEnding: LineEnding
    public let recentFileLimit: Int
    public let directoryMode: FileDirectoryMode
    public let customDirectory: String
    public let finderWindowMode: FileOpenWindowMode
    public let readsEncodingDeclarations: Bool
    public let suggestsLegacyEncoding: Bool
    public let fallbackCodePage: UInt32?
    public let ansiCodePage: UInt32

    private enum CodingKeys: String, CodingKey {
        case defaultLanguage
        case lineEnding
        case recentFileLimit
        case directoryMode
        case customDirectory
        case finderWindowMode
        case readsEncodingDeclarations
        case suggestsLegacyEncoding
        case fallbackCodePage
        case ansiCodePage
    }

    /// 业务作用：初始化新建与打开偏好，普通打开允许文件声明，未知编码可查看统计候选。
    /// 参数说明: 无。
    /// 返回：不需要访问文件系统或改写现有文档的默认偏好。
    public init() {
        defaultLanguage = "normal"
        lineEnding = .lf
        recentFileLimit = 30
        directoryMode = .lastUsed
        customDirectory = ""
        finderWindowMode = .reuseWindow
        readsEncodingDeclarations = true
        suggestsLegacyEncoding = true
        fallbackCodePage = nil
        ansiCodePage = Self.defaultANSICodePage
    }

    /// 业务作用：完整验证文件入口与新建文档偏好，目录只是用户草稿，不在读取配置时访问磁盘。
    /// 参数说明:
    /// - defaultLanguage: 内置语言或 UDL 的稳定身份，当前资源缺席时仍保留原身份。
    /// - lineEnding: 只用于以后新建文档的输入换行。
    /// - recentFileLimit: 显示及记录最近文件的上限，零表示停用。
    /// - directoryMode: 文件对话框的起始目录来源。
    /// - customDirectory: 自定义绝对路径，未启用时可以为空并保留草稿。
    /// - finderWindowMode: Finder 打开每组路径时复用窗口或建立独立窗口。
    /// - readsEncodingDeclarations: 普通打开文件是否检查原 XML 或 HTML 编码声明。
    /// - suggestsLegacyEncoding: 无法识别编码时是否向手动打开窗口提供统计候选。
    /// - fallbackCodePage: 缺少前置证据且严格 UTF-8 失败时使用的明确传统代码页。
    /// - ansiCodePage: 编码菜单中 ANSI 命令的实际 Windows 代码页。
    /// 返回：所有字段完整合法时建立偏好；无效身份、容量或目录格式整体拒绝。
    public init(
        defaultLanguage: String,
        lineEnding: LineEnding,
        recentFileLimit: Int,
        directoryMode: FileDirectoryMode,
        customDirectory: String,
        finderWindowMode: FileOpenWindowMode = .reuseWindow,
        readsEncodingDeclarations: Bool = true,
        suggestsLegacyEncoding: Bool = true,
        fallbackCodePage: UInt32? = nil,
        ansiCodePage: UInt32 = Self.defaultANSICodePage
    ) throws {
        guard !defaultLanguage.isEmpty, defaultLanguage.utf8.count <= 8192,
            !defaultLanguage.unicodeScalars.contains(where: {
                $0.properties.generalCategory == .control || [0x2028, 0x2029].contains($0.value)
            }),
            (0...200).contains(recentFileLimit)
        else {
            throw NateError.message("默认语言身份须为 8 KiB 以内的完整名称，最近文件数量须为 0–200。")
        }
        guard customDirectory.utf8.count <= 8192, !customDirectory.utf8.contains(0),
            customDirectory.isEmpty || customDirectory.utf8.first == 47,
            directoryMode != .custom || !customDirectory.isEmpty
        else {
            throw NateError.message("自定义目录须为不含 NUL、最多 8 KiB 的绝对路径。")
        }
        guard
            fallbackCodePage.map({ (1...65_535).contains($0) && ![1200, 1201, 20127, 65001].contains($0) })
                ?? true
        else {
            throw NateError.message("回退编码须为有效的传统代码页。")
        }
        guard Self.ansiCodePages.contains(ansiCodePage) else {
            throw NateError.message("不支持将 ANSI 绑定到 CP\(ansiCodePage)。")
        }
        self.defaultLanguage = defaultLanguage
        self.lineEnding = lineEnding
        self.recentFileLimit = recentFileLimit
        self.directoryMode = directoryMode
        self.customDirectory = customDirectory
        self.finderWindowMode = finderWindowMode
        self.readsEncodingDeclarations = readsEncodingDeclarations
        self.suggestsLegacyEncoding = suggestsLegacyEncoding
        self.fallbackCodePage = fallbackCodePage
        self.ansiCodePage = ansiCodePage
    }

    /// 业务作用：归档恢复执行与原生表单相同的完整约束，损坏内容不能授予文件入口偏好。
    /// 参数说明:
    /// - decoder: 完整文件偏好归档。
    /// 返回：全部必填字段有效时恢复，缺席的新字段沿用默认打开行为，显式非法值整体失败。
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            defaultLanguage: values.decode(String.self, forKey: .defaultLanguage),
            lineEnding: values.decode(LineEnding.self, forKey: .lineEnding),
            recentFileLimit: values.decode(Int.self, forKey: .recentFileLimit),
            directoryMode: values.decode(FileDirectoryMode.self, forKey: .directoryMode),
            customDirectory: values.decode(String.self, forKey: .customDirectory),
            finderWindowMode: values.contains(.finderWindowMode)
                ? values.decode(FileOpenWindowMode.self, forKey: .finderWindowMode) : .reuseWindow,
            readsEncodingDeclarations: values.contains(.readsEncodingDeclarations)
                ? values.decode(Bool.self, forKey: .readsEncodingDeclarations) : true,
            suggestsLegacyEncoding: values.contains(.suggestsLegacyEncoding)
                ? values.decode(Bool.self, forKey: .suggestsLegacyEncoding) : true,
            fallbackCodePage: values.contains(.fallbackCodePage)
                ? values.decode(UInt32.self, forKey: .fallbackCodePage) : nil,
            ansiCodePage: values.contains(.ansiCodePage)
                ? values.decode(UInt32.self, forKey: .ansiCodePage) : Self.defaultANSICodePage
        )
    }

    /// 业务作用：原始路径和语言编码决定偏好来源，规范等价的不同字符序列不能共用旧表单权限。
    /// 参数说明:
    /// - lhs: 已固定的完整偏好。
    /// - rhs: 需要复验的当前偏好。
    /// 返回：所有打开及新建字段一致，且两个字符串的原始 UTF-8 编码完全一致时为真。
    public static func == (lhs: FileOpeningSettings, rhs: FileOpeningSettings) -> Bool {
        lhs.lineEnding == rhs.lineEnding && lhs.recentFileLimit == rhs.recentFileLimit
            && lhs.directoryMode == rhs.directoryMode
            && lhs.finderWindowMode == rhs.finderWindowMode
            && lhs.readsEncodingDeclarations == rhs.readsEncodingDeclarations
            && lhs.suggestsLegacyEncoding == rhs.suggestsLegacyEncoding
            && lhs.fallbackCodePage == rhs.fallbackCodePage
            && lhs.ansiCodePage == rhs.ansiCodePage
            && lhs.defaultLanguage.utf8.elementsEqual(rhs.defaultLanguage.utf8)
            && lhs.customDirectory.utf8.elementsEqual(rhs.customDirectory.utf8)
    }
}
