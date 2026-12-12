import Foundation

public enum MacroSearchCommand: String, Codable, CaseIterable, Sendable {
    case next, previous, count, all, open, highlight, replaceOne, replaceAll, replaceOpen
    case files, replaceFiles, projects, replaceProjects
}

public struct SearchMarkOptions: Codable, Sendable, Equatable {
    public var clearPrevious = false
    public var bookmarkLines = false

    /// 业务作用：新查找标记默认保留原有颜色和书签，由用户明确选择是否清除颜色或添加书签。
    /// 参数说明: 无。
    /// 返回：同时适用于原生标记页和宏归档的默认选项。
    public init() {}
}

public struct MacroFileSearchScope: Codable, Equatable, Sendable {
    public struct Project: Codable, Equatable, Sendable {
        public let index: Int
        public let path: String?
        public let unsavedIdentity: UUID?

        /// 业务作用：命名项目沿原路径重新取得定义，未命名项目只认明确录制的当前定义。
        /// 参数说明:
        /// - index: 已选项目面板编号，从零开始。
        /// - path: 已命名项目原绝对路径。
        /// - unsavedIdentity: 未命名项目的运行期定义代次。
        /// 返回：用于播放前复验的项目来源。
        public init(index: Int, path: String?, unsavedIdentity: UUID? = nil) {
            self.index = index
            self.path = path
            self.unsavedIdentity = unsavedIdentity
        }
    }

    public let directory: String?
    public let projects: [Project]
    public let filters: String

    /// 业务作用：保存用户确认过的目录或项目来源和过滤输入，播放时不依赖查找窗口的当前字段。
    /// 参数说明:
    /// - directory: 文件查找的实际绝对根路径。
    /// - projects: 项目查找的实际面板及定义来源。
    /// - filters: 原始包含与排除表达式。
    /// 返回：由所属宏搜索动作统一校验的来源参数。
    public init(directory: String? = nil, projects: [Project] = [], filters: String) {
        self.directory = directory
        self.projects = projects
        self.filters = filters
    }
}

public struct MacroSearchAction: Codable, Equatable, Sendable {
    public let command: MacroSearchCommand
    public let options: SearchOptions
    public let stayAfterReplace: Bool
    public let fileScope: MacroFileSearchScope?
    public let marking: SearchMarkOptions?

    /// 业务作用：搜索宏固定完整原文、全部选项和替换后停留策略，不读取播放时的查找窗口设置。
    /// 参数说明:
    /// - command: 当前文档、目录或项目的查找或替换动作。
    /// - options: 录制时完整条件及计算预算。
    /// - stayAfterReplace: 单次替换后停留在结果范围，而非自动导航下一处。
    /// - fileScope: 文件动作所需的原目录、项目及过滤条件。
    /// - marking: 标记全部时确认的替换旧颜色及添加书签选项。
    /// 返回：通过容量和动作门禁的不可变配置；无效输入不产生部分动作。
    public init(
        command: MacroSearchCommand,
        options: SearchOptions,
        stayAfterReplace: Bool,
        fileScope: MacroFileSearchScope? = nil,
        marking: SearchMarkOptions? = nil
    ) throws {
        self.command = command
        self.options = options
        self.stayAfterReplace = stayAfterReplace
        self.fileScope = fileScope
        self.marking = marking
        try validateSupport()
    }

    /// 业务作用：直接构造和归档解码均校验搜索资源预算，宏不能借选项取得无限匹配或替换容量。
    /// 参数说明: 无。
    /// 返回：合法表达式、预算和所属范围继续。缺少确定来源或含不兼容范围的动作拒绝执行。
    public func validateSupport() throws {
        try options.validateInput()
        guard (command == .highlight) == (marking != nil) else {
            throw NateError.message("查找标记宏必须包含完整的颜色与书签选项。")
        }
        guard options.replacement.utf8.count <= 64 * 1024 * 1024,
            (1...100_000).contains(options.maxMatches), (1...5_000_000).contains(options.stepLimit)
        else {
            throw NateError.message("宏搜索的替换文字、匹配数量或计算预算超出允许范围。")
        }
        if let scope = fileScope {
            let dir = command == .files || command == .replaceFiles
            let project = command == .projects || command == .replaceProjects
            guard scope.filters.utf8.count <= 65_536, !scope.filters.utf8.contains(0),
                dir && scope.directory.map(Self.validPath) == true && scope.projects.isEmpty
                    || project && scope.directory == nil && (1...3).contains(scope.projects.count)
                        && Set(scope.projects.map(\.index)).count == scope.projects.count
                        && scope.projects.allSatisfy({
                            (0...2).contains($0.index)
                                && ($0.path.map(Self.validPath) == true && $0.unsavedIdentity == nil
                                    || $0.path == nil && $0.unsavedIdentity != nil)
                        })
            else {
                throw NateError.message("宏的目录、过滤表达式或项目范围无效。")
            }
        }
        else {
            switch command {
            case .files, .replaceFiles, .projects, .replaceProjects:
                throw NateError.message("宏的跨文件搜索缺少明确范围。")
            default:
                guard
                    options.mode != .regex || command == .highlight
                        || command != .previous && !options.backwards
                else {
                    throw NateError.message("正则默认禁用反向搜索；请使用正向匹配导航。")
                }
            }
        }
    }

    /// 业务作用：归档路径必须对应明确的绝对磁盘位置，不能由播放时的工作目录补足。
    /// 参数说明:
    /// - path: 宏保存的目录或项目定义路径。
    /// 返回：路径为有界绝对原文且不含 NUL 时为真。
    private static func validPath(_ path: String) -> Bool {
        path.hasPrefix("/") && path.utf8.count <= 16_384 && !path.utf8.contains(0)
    }
}
