import Foundation

public enum NatePluginInput: String, Sendable, Decodable {
    case none
    case selection
    case document
}

public enum NatePluginOutput: String, Sendable, Decodable {
    case preview
    case replace
}

public struct NatePluginCommand: Sendable, Decodable, Equatable {
    public let id: String
    public let title: String
    public let input: NatePluginInput
    public let output: NatePluginOutput
}

public struct NatePluginManifest: Sendable, Decodable, Equatable {
    public let id: String
    public let name: String
    public let version: String
    public let commands: [NatePluginCommand]
}

public struct NatePluginPackage: Sendable {
    public static let maximumExecutableBytes = 16 * 1024 * 1024
    public static let maximumManifestBytes = 16 * 1024
    public static let maximumBytes = 12 + maximumManifestBytes + maximumExecutableBytes
    public static let maximumTextBytes = 4 * 1024 * 1024

    public let manifest: NatePluginManifest
    public let executable: Data

    /// 业务作用：在待确认的原始包中固定协议版本、命令权限和程序字节。
    /// 参数说明:
    /// - bytes: 用户选定或已安装的完整包内容。
    /// 返回：完整元数据及有界程序字节；未知版本、字段冲突或无效能力拒绝整包。
    public init(bytes: Data) throws {
        let count = bytes.count
        guard count > 12, count <= Self.maximumBytes, bytes.prefix(8).elementsEqual("NATEPLG1".utf8) else {
            throw NateError.message("插件包大小或协议版本无效。")
        }
        let manifestLength = bytes.dropFirst(8).prefix(4).enumerated().reduce(0) {
            $0 | (Int($1.element) << (8 * $1.offset))
        }
        let executableLength = count - 12 - manifestLength
        guard (1...Self.maximumManifestBytes).contains(manifestLength),
            (1...Self.maximumExecutableBytes).contains(executableLength)
        else {
            throw NateError.message("插件元数据或程序长度不完整或超过容量预算。")
        }
        let metadata = Data(bytes.dropFirst(12).prefix(manifestLength))
        // 重复键和未知能力均拒绝，确认信息与启动后的实际权限不能有两种解释。
        try UserConfigurationJSON.validate(metadata)
        guard let fields = try JSONSerialization.jsonObject(with: metadata) as? [String: Any],
            Set(fields.keys) == ["id", "name", "version", "commands"],
            let commands = fields["commands"] as? [[String: Any]], commands.count <= 32,
            commands.allSatisfy({
                Set($0.keys) == ["id", "title", "input", "output"]
            })
        else {
            throw NateError.message("插件元数据包含未知字段、缺少必填字段或命令数量超限。")
        }
        let manifest = try JSONDecoder().decode(NatePluginManifest.self, from: metadata)
        guard Self.isManifestIdentifier(manifest.id), Self.isDisplayText(manifest.name),
            Self.isDisplayText(manifest.version, maximumBytes: 64), !manifest.commands.isEmpty,
            Set(manifest.commands.map(\.id)).count == manifest.commands.count,
            manifest.commands.allSatisfy({ command in
                Self.isCommandIdentifier(command.id) && Self.isDisplayText(command.title)
                    && (command.output != .replace || command.input != .none)
            })
        else {
            throw NateError.message("插件标识、显示元数据、命令权限或命令唯一性无效。")
        }
        self.manifest = manifest
        executable = Data(bytes.suffix(executableLength))
    }

    /// 业务作用：插件标识同时用于稳定注册和文件名，不能解释为任何路径控制字符。
    /// 参数说明:
    /// - id: 全局插件标识。
    /// 返回：至少两个以点分隔的 ASCII 标识段且总长不超过 128 字节时为真。
    public static func isManifestIdentifier(_ id: String) -> Bool {
        let parts = id.split(separator: ".", omittingEmptySubsequences: false)
        return id.utf8.count <= 128 && parts.count >= 2
            && parts.allSatisfy {
                isCommandIdentifier(String($0))
            }
    }

    /// 业务作用：限定传入进程的命令标识，禁止选项前缀、路径和非 ASCII 别名。
    /// 参数说明:
    /// - id: 元数据声明的单个命令标识或全局标识的一段。
    /// 返回：一个小写字母起始、最多 48 字节的固定标识时为真。
    private static func isCommandIdentifier(_ id: String) -> Bool {
        guard let first = id.utf8.first, (97...122).contains(first), id.utf8.count <= 48 else {
            return false
        }
        return id.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    /// 业务作用：确认界面的显示字段只能表达单行标签，不能以控制字符改写相邻权限说明。
    /// 参数说明:
    /// - value: 插件名称、版本或命令标题。
    /// - maximumBytes: 此字段允许的 UTF-8 字节数。
    /// 返回：有实际内容、无行结束符及范围控制码且未超限时为真。
    private static func isDisplayText(_ value: String, maximumBytes: Int = 160) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= maximumBytes
            && !value.unicodeScalars.contains {
                CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
            }
    }
}
