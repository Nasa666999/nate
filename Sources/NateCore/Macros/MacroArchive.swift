import CryptoKit
import Foundation

private struct LegacyMacroFields: Decodable {
    struct Value<Content: Decodable>: Decodable {
        let _0: Content
    }

    struct ClipboardCopy: Decodable {
        let cutting: Bool
        let copyLineWithoutSelection: Bool
    }

    struct Clipboard: Decodable {
        let _0: Data
        let adaptLineEndings: Bool
    }

    let completion: Value<CompletionInputCommand>?
    let jump: Value<DocumentJump>?
    let pairInput: Value<PairInputCommand>?
    let clipboardCopy: ClipboardCopy?
    let search: Value<MacroSearchAction>?
    let input: Value<String>?
    let command: Value<String>?
    let lineSort: Value<LineSortOptions>?
    let columnInsertion: Value<ColumnInsertionValue>?
    let editor: Value<String>?
    let clipboard: Clipboard?
}

public enum MacroArchive {
    public static let maximumBytes = 8_388_608
    public static let maximumActions = 10_000
    static let magic = Data("NATEMACR".utf8)

    /// 业务作用：完整宏使用有界二进制归档保存原始文字、排序参数与剪贴板形态，保存预算与载入一致。
    /// 参数说明:
    /// - actions: 按实际执行顺序排列的全部语义动作。
    /// - permit: 本次完整归档仍有执行资格。
    /// 返回：含整份 SHA-256 的不超过 8 MiB 归档；未知动作、超量或取消不提供部分配置。
    public static func encode(
        _ actions: [MacroAction],
        permit: @escaping @Sendable () -> Bool = {
            true
        }
    ) throws -> Data {
        let budget = MacroArchiveBudget(permit: permit)
        try budget.check()
        guard actions.count <= maximumActions else {
            throw NateError.message("宏动作超过一万项。")
        }
        var writer = MacroArchiveWriter(budget: budget)
        try writer.append(magic)
        writer.unsigned(UInt16(1))
        writer.unsigned(UInt32(actions.count))
        for (index, action) in actions.enumerated() {
            try budget.check()
            try action.validateSupport(isFinalAction: index == actions.count - 1)
            switch action {
            case .columnInsertion(let value):
                writer.unsigned(UInt8(10))
                try writer.columnInsertion(value)
            case .jump(let destination):
                writer.unsigned(UInt8(9))
                switch destination {
                case .line(let row, let column):
                    writer.unsigned(UInt8(0))
                    writer.unsigned(UInt64(row))
                    writer.unsigned(UInt64(column))
                case .byteOffset(let offset):
                    writer.unsigned(UInt8(1))
                    writer.unsigned(UInt64(offset))
                }
            case .completion(let command):
                guard
                    command.prefix.utf8.count + command.replacement.utf8.count <= maximumBytes
                        - writer.data.count - 41
                else {
                    throw NateError.message("宏补全及归档索引超过 8 MiB。")
                }
                writer.unsigned(UInt8(8))
                writer.unsigned(UInt32(command.prefix.utf8.count))
                try writer.append(Data(command.prefix.utf8))
                writer.unsigned(UInt32(command.replacement.utf8.count))
                try writer.append(Data(command.replacement.utf8))
            case .pairInput(let command):
                writer.unsigned(UInt8(7))
                writer.unsigned(
                    UInt8(
                        (command.skipExisting ? 1 : 0)
                            | (command.input.utf8.elementsEqual(command.pair.closing.utf8) ? 2 : 0)
                    )
                )
                writer.unsigned(UInt16(command.pair.opening.utf8.count))
                try writer.append(Data(command.pair.opening.utf8))
                writer.unsigned(UInt16(command.pair.closing.utf8.count))
                try writer.append(Data(command.pair.closing.utf8))
            case .clipboardCopy(let cutting, let line):
                writer.unsigned(UInt8(6))
                writer.unsigned(UInt8((cutting ? 1 : 0) | (line ? 2 : 0)))
            case .search(let search):
                guard
                    search.options.query.utf8.count + search.options.replacement.utf8.count <= maximumBytes
                        - writer.data.count - 37
                else {
                    throw NateError.message("宏搜索原文与归档索引超过 8 MiB。")
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                let data = try encoder.encode(search)
                writer.unsigned(UInt8(5))
                writer.unsigned(UInt32(data.count))
                try writer.append(data)
            case .input(let text):
                guard text.utf8.count <= maximumBytes - writer.data.count - 37 else {
                    throw NateError.message("宏输入与归档索引超过 8 MiB。")
                }
                writer.unsigned(UInt8(0))
                writer.unsigned(UInt32(text.utf8.count))
                try writer.append(Data(text.utf8))
            case .command(let name):
                writer.unsigned(UInt8(1))
                writer.unsigned(UInt16(name.utf8.count))
                try writer.append(Data(name.utf8))
            case .editor(let command):
                writer.unsigned(UInt8(4))
                writer.unsigned(UInt16(command.rawValue.utf8.count))
                try writer.append(Data(command.rawValue.utf8))
            case .lineSort(let options):
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                let data = try encoder.encode(options)
                writer.unsigned(UInt8(2))
                writer.unsigned(UInt32(data.count))
                try writer.append(data)
            case .clipboard(let payload, let adapting):
                var size = 20
                if case .rectangle = payload.shape {
                    size += 17
                }
                for fragment in payload.fragments {
                    try budget.check()
                    guard fragment.text.utf8.count <= maximumBytes - size - 17 else {
                        throw NateError.message("宏剪贴板载荷超过归档容量。")
                    }
                    size += 17 + fragment.text.utf8.count
                }
                // 在建立剪贴板编码之前确认整份宏仍有空间，避免先复制大载荷再发现后续无法保存。
                guard size <= maximumBytes - writer.data.count - 38 else {
                    throw NateError.message("宏剪贴板及归档索引超过 8 MiB。")
                }
                let data = try payload.encoded(deadline: budget.deadline, permit: permit)
                writer.unsigned(UInt8(3))
                writer.unsigned(UInt8(adapting ? 1 : 0))
                writer.unsigned(UInt32(data.count))
                try writer.append(data)
            }
        }
        try budget.check()
        let digest = Data(SHA256.hash(data: writer.data))
        try writer.append(digest)
        return writer.data
    }

    /// 业务作用：宏载入只接受完整受支持动作，二进制摘要与旧式 JSON 均在任何正文修改前验证。
    /// 参数说明:
    /// - data: 用户选择的完整文件，最多 8 MiB。
    /// - permit: 当前仍有完整载入资格。
    /// 返回：全部有效动作的原顺序；未知格式、截断、非法 UTF-8、超量或取消时保留原宏。
    public static func decode(
        _ data: Data,
        permit: @escaping @Sendable () -> Bool = {
            true
        }
    ) throws -> [MacroAction] {
        let budget = MacroArchiveBudget(permit: permit)
        try budget.check()
        guard data.count <= maximumBytes else {
            throw NateError.message("宏文件超过 8 MiB。")
        }
        guard data.starts(with: magic) else {
            return try decodeLegacy(data, budget: budget)
        }
        guard data.count >= 46 else {
            throw NateError.message("宏归档已经截断。")
        }
        let body = Data(data.dropLast(32))
        let digest = Data(SHA256.hash(data: body))
        try budget.check()
        guard digest.elementsEqual(data.suffix(32)) else {
            throw NateError.message("宏归档摘要不一致，原配置保留。")
        }
        var reader = MacroArchiveReader(data: body, budget: budget)
        _ = try reader.bytes(8)
        guard try reader.unsigned(UInt16.self) == 1 else {
            throw MacroArchiveError.unsupportedFormat
        }
        let count = Int(try reader.unsigned(UInt32.self))
        guard count <= maximumActions else {
            throw NateError.message("宏动作超过一万项。")
        }
        var actions: [MacroAction] = []
        for index in 0..<count {
            try budget.check()
            let action: MacroAction
            switch try reader.unsigned(UInt8.self) {
            case 10:
                action = .columnInsertion(try reader.columnInsertion())
            case 9:
                let kind = try reader.unsigned(UInt8.self)
                guard let position = Int(exactly: try reader.unsigned(UInt64.self)) else {
                    throw MacroArchiveError.unsupportedFormat
                }
                switch kind {
                case 0:
                    guard let column = Int(exactly: try reader.unsigned(UInt64.self)) else {
                        throw MacroArchiveError.unsupportedFormat
                    }
                    action = .jump(.line(position, column: column))
                case 1:
                    action = .jump(.byteOffset(position))
                default:
                    throw MacroArchiveError.unsupportedFormat
                }
            case 8:
                let prefixSize = Int(try reader.unsigned(UInt32.self))
                guard prefixSize <= CompletionInputCommand.maximumPrefixBytes,
                    let prefix = UTF8Text.decode(try reader.bytes(prefixSize))
                else {
                    throw MacroArchiveError.unsupportedFormat
                }
                let size = Int(try reader.unsigned(UInt32.self))
                guard size <= CompletionInputCommand.maximumReplacementBytes,
                    let text = UTF8Text.decode(try reader.bytes(size))
                else {
                    throw MacroArchiveError.unsupportedFormat
                }
                action = .completion(try CompletionInputCommand(prefix: prefix, replacement: text))
            case 7:
                let flags = try reader.unsigned(UInt8.self)
                guard flags <= 3 else {
                    throw MacroArchiveError.unsupportedFormat
                }
                let openingSize = Int(try reader.unsigned(UInt16.self))
                guard (1...64).contains(openingSize),
                    let opening = UTF8Text.decode(try reader.bytes(openingSize))
                else {
                    throw MacroArchiveError.unsupportedFormat
                }
                let closingSize = Int(try reader.unsigned(UInt16.self))
                guard (1...64).contains(closingSize),
                    let closing = UTF8Text.decode(try reader.bytes(closingSize))
                else {
                    throw MacroArchiveError.unsupportedFormat
                }
                let pair = try AutomaticPair(opening: opening, closing: closing)
                action = .pairInput(
                    try PairInputCommand(
                        pair: pair,
                        input: flags & 2 == 0 ? opening : closing,
                        skipExisting: flags & 1 != 0
                    )
                )
            case 6:
                let flags = try reader.unsigned(UInt8.self)
                guard flags <= 3 else {
                    throw MacroArchiveError.unsupportedFormat
                }
                action = .clipboardCopy(cutting: flags & 1 != 0, copyLineWithoutSelection: flags & 2 != 0)
            case 5:
                let size = Int(try reader.unsigned(UInt32.self))
                let bytes = try reader.bytes(size)
                try validateSearchObject(JSONSerialization.jsonObject(with: bytes))
                action = .search(try JSONDecoder().decode(MacroSearchAction.self, from: bytes))
            case 0:
                let size = Int(try reader.unsigned(UInt32.self))
                let bytes = try reader.bytes(size)
                guard let text = UTF8Text.decode(bytes) else {
                    throw NateError.message("宏输入包含非法 UTF-8。")
                }
                action = .input(text)
            case 1:
                let size = Int(try reader.unsigned(UInt16.self))
                let bytes = try reader.bytes(size)
                guard let name = UTF8Text.decode(bytes) else {
                    throw NateError.message("宏命令名称包含非法 UTF-8。")
                }
                action = .command(name)
            case 2:
                let size = Int(try reader.unsigned(UInt32.self))
                guard size <= 8192 else {
                    throw NateError.message("宏排序参数超过 8 KiB。")
                }
                let bytes = try reader.bytes(size)
                try validateSortObject(JSONSerialization.jsonObject(with: bytes))
                action = .lineSort(try JSONDecoder().decode(LineSortOptions.self, from: bytes))
            case 4:
                let size = Int(try reader.unsigned(UInt16.self))
                let bytes = try reader.bytes(size)
                guard let name = UTF8Text.decode(bytes),
                    let command = EditorCommand(rawValue: name)
                else {
                    throw MacroArchiveError.unsupportedFormat
                }
                action = .editor(command)
            case 3:
                let adapting = try reader.unsigned(UInt8.self)
                guard adapting <= 1 else {
                    throw MacroArchiveError.unsupportedFormat
                }
                let size = Int(try reader.unsigned(UInt32.self))
                let bytes = try reader.bytes(size)
                action = .clipboard(
                    try ClipboardPayload.decode(bytes, deadline: budget.deadline, permit: permit),
                    adaptLineEndings: adapting == 1
                )
            default:
                throw MacroArchiveError.unsupportedFormat
            }
            try action.validateSupport(isFinalAction: index == count - 1)
            actions.append(action)
        }
        guard reader.cursor == body.count else {
            throw MacroArchiveError.unsupportedFormat
        }
        try budget.check()
        return actions
    }

    /// 业务作用：旧式 JSON 宏仍完整读取，但未知动作包装字段不能在解码时被丢弃。
    /// 参数说明:
    /// - data: 已通过文件大小门禁的原始 JSON。
    /// - budget: 整份宏的共同执行预算。
    /// 返回：全部明确支持的动作；数量、字段或语义无效时整体失败。
    private static func decodeLegacy(_ data: Data, budget: MacroArchiveBudget) throws -> [MacroAction] {
        guard let objects = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
            objects.count <= maximumActions
        else {
            throw NateError.message("宏格式不是完整动作列表，或动作超过一万项。")
        }
        // JSONSerialization 用于复验字段形状，原始字符串从同一归档直接解码以保留前导 U+FEFF。
        try budget.check()
        let decoded = try JSONDecoder().decode([LegacyMacroFields].self, from: data)
        guard decoded.count == objects.count else {
            throw MacroArchiveError.unsupportedFormat
        }
        var actions: [MacroAction] = []
        for (index, object) in objects.enumerated() {
            try budget.check()
            guard object.count == 1, let (kind, value) = object.first,
                let fields = value as? [String: Any]
            else {
                throw MacroArchiveError.unsupportedFormat
            }
            let saved = decoded[index]
            let action: MacroAction
            switch kind {
            case "columnInsertion":
                guard Set(fields.keys) == ["_0"], let value = fields["_0"] as? [String: Any],
                    value.count == 1, let (mode, parameters) = value.first,
                    let configuration = parameters as? [String: Any], Set(configuration.keys) == ["_0"],
                    let insertion = saved.columnInsertion
                else {
                    throw MacroArchiveError.unsupportedFormat
                }
                switch (mode, insertion._0) {
                case ("text", .text):
                    break
                case ("numbers", .numbers):
                    guard let format = configuration["_0"] as? [String: Any],
                        Set(format.keys) == [
                            "start", "step", "radix", "repetitions", "padding", "minimumWidth", "uppercase",
                        ]
                    else {
                        throw MacroArchiveError.unsupportedFormat
                    }
                default:
                    throw MacroArchiveError.unsupportedFormat
                }
                action = .columnInsertion(insertion._0)
            case "jump":
                guard Set(fields.keys) == ["_0"], let encoded = fields["_0"] as? [String: Any],
                    encoded.count == 1, let (unit, parameters) = encoded.first,
                    let position = parameters as? [String: Any], let jump = saved.jump,
                    unit == "line" && Set(position.keys) == ["_0", "column"]
                        || unit == "byteOffset" && Set(position.keys) == ["_0"]
                else {
                    throw MacroArchiveError.unsupportedFormat
                }
                action = .jump(jump._0)
            case "completion":
                guard Set(fields.keys) == ["_0"], let command = fields["_0"] as? [String: Any],
                    Set(command.keys) == ["prefix", "replacement"], let literal = saved.completion
                else {
                    throw MacroArchiveError.unsupportedFormat
                }
                action = .completion(literal._0)
            case "pairInput":
                guard Set(fields.keys) == ["_0"], let command = fields["_0"] as? [String: Any],
                    Set(command.keys) == ["pair", "input", "skipExisting"],
                    let pair = command["pair"] as? [String: Any], Set(pair.keys) == ["opening", "closing"],
                    let verified = saved.pairInput
                else {
                    throw MacroArchiveError.unsupportedFormat
                }
                action = .pairInput(verified._0)
            case "clipboardCopy":
                guard Set(fields.keys) == ["cutting", "copyLineWithoutSelection"],
                    let copy = saved.clipboardCopy
                else {
                    throw MacroArchiveError.unsupportedFormat
                }
                action = .clipboardCopy(
                    cutting: copy.cutting,
                    copyLineWithoutSelection: copy.copyLineWithoutSelection
                )
            case "search":
                guard Set(fields.keys) == ["_0"], let search = fields["_0"], let verified = saved.search
                else {
                    throw MacroArchiveError.unsupportedFormat
                }
                try validateSearchObject(search)
                action = .search(verified._0)
            case "input", "command":
                guard Set(fields.keys) == ["_0"] else {
                    throw MacroArchiveError.unsupportedFormat
                }
                guard let text = (kind == "input" ? saved.input : saved.command)?._0
                else {
                    throw NateError.message("宏文字字段不是完整字符串。")
                }
                action = kind == "input" ? .input(text) : .command(text)
            case "lineSort":
                guard Set(fields.keys) == ["_0"], let options = fields["_0"], let verified = saved.lineSort
                else {
                    throw MacroArchiveError.unsupportedFormat
                }
                try validateSortObject(options)
                action = .lineSort(verified._0)
            case "editor":
                guard Set(fields.keys) == ["_0"], let name = saved.editor?._0,
                    let command = EditorCommand(rawValue: name)
                else {
                    throw MacroArchiveError.unsupportedFormat
                }
                action = .editor(command)
            case "clipboard":
                guard Set(fields.keys) == ["_0", "adaptLineEndings"], let source = saved.clipboard else {
                    throw MacroArchiveError.unsupportedFormat
                }
                action = .clipboard(
                    try ClipboardPayload.decode(source._0, deadline: budget.deadline, permit: budget.permit),
                    adaptLineEndings: source.adaptLineEndings
                )
            default:
                throw MacroArchiveError.unsupportedFormat
            }
            try budget.check()
            try action.validateSupport(isFinalAction: index == objects.count - 1)
            actions.append(action)
        }
        try budget.check()
        return actions
    }

    /// 业务作用：完整搜索状态不能忽略未来字段后按另一种表达式、范围或替换策略执行。
    /// 参数说明:
    /// - object: 从有界归档读取的单个搜索动作对象。
    /// 返回：原有搜索字段完整且可选词规则明确完整时继续，未知或残缺字段拒绝。
    private static func validateSearchObject(_ object: Any) throws {
        guard let fields = object as? [String: Any],
            Set(fields.keys).subtracting(["fileScope", "marking"]) == ["command", "options", "stayAfterReplace"],
            let options = fields["options"] as? [String: Any]
        else {
            throw MacroArchiveError.unsupportedFormat
        }
        if let object = fields["fileScope"] {
            guard let scope = object as? [String: Any],
                Set(scope.keys).subtracting(["directory"]) == ["projects", "filters"],
                let projects = scope["projects"] as? [[String: Any]],
                projects.allSatisfy({ Set($0.keys).subtracting(["path", "unsavedIdentity"]) == ["index"] })
            else {
                throw MacroArchiveError.unsupportedFormat
            }
        }
        if let object = fields["marking"] {
            guard let marking = object as? [String: Any],
                Set(marking.keys) == ["clearPrevious", "bookmarkLines"]
            else {
                throw MacroArchiveError.unsupportedFormat
            }
        }
        let required: Set<String> = [
            "query", "replacement", "mode", "caseSensitive", "wholeWord", "dotMatchesNewline",
            "wrap", "backwards", "selectionOnly", "recursive", "includeHidden", "ignoreOpenBuffers",
            "maxMatches", "stepLimit",
        ]
        let keys = Set(options.keys)
        guard keys == required || keys == required.union(["wordBoundaries"]) else {
            throw MacroArchiveError.unsupportedFormat
        }
        if let object = options["wordBoundaries"] {
            // 新词规则必须完整保留两个业务字段，不能忽略未来字段后按另一种边界执行宏。
            guard let words = object as? [String: Any],
                Set(words.keys) == ["useCustom", "additionalCharacters"]
            else {
                throw MacroArchiveError.unsupportedFormat
            }
        }
    }

    /// 业务作用：排序参数必须完整保留当前三个公开字段，不能忽略未来字段后按另一种键解释宏。
    /// 参数说明:
    /// - object: 从有界原始 JSON 取得的单个排序对象。
    /// 返回：字段集合明确且完整时继续，其它格式拒绝。
    private static func validateSortObject(_ object: Any) throws {
        guard let fields = object as? [String: Any],
            Set(fields.keys) == ["kind", "descending", "localeIdentifier"]
        else {
            throw MacroArchiveError.unsupportedFormat
        }
    }
}
