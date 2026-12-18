struct PerlCodeContext: Equatable, Sendable {
    private typealias Name = [UInt8]

    enum DynamicQuoteFragment {
        case opening
        case continuation
    }

    private enum Tail: Equatable {
        case other
        case operand
        case optionalArgument
        case variableName
        case fileHandleName
        case printCommand
        case printArguments
        case indirectHandle
        case bareHandle
        case bracedHandle
        case hashSubscriptKey
        case argumentTakingSubroutine
        case namePrefix(Name?, forPrint: Bool)
        case qualifiedName(Name?, forPrint: Bool)
        case methodName
        case coreName
        case coreQualifier
        case useKeyword
        case noKeyword
        case constantKeyword
        case constantHashKey
        case constantName(Name)
        case packageKeyword
        case packageName(Name?)
        case packageQualifier(Name?)
        case lexicalDeclarator(DeclarationScope)
        case subKeyword(DeclarationScope)
        case subNamePrefix(Name?)
        case subQualifier(Name?)
        case subName(Subroutine)
        case subPrototype(PerlPrototype)
        case subAttribute(Subroutine)
        case subAttributeName(Subroutine, isPrototype: Bool)
        case controlHead
        case loopHead
        case loopVariable
        case controlBody
        case labelName
        case statementStart
        case statementEnd
    }

    private struct MarkedBrace: Equatable {
        let depth: Int
        let endsStatement: Bool
        let subroutine: Subroutine?
    }

    private struct MarkedParenthesis: Equatable {
        let depth: Int
        let closing: Tail
        let readsPrototype: Bool
    }

    private struct LexicalScope: Equatable {
        let depth: Int
        let package: Name?
        let features: Features
        let sourceUsesUTF8: Bool
        let numericWarnings: NumericWarnings
    }

    private enum NumericWarnings: Equatable {
        case standard
        case enabled
        case disabled
    }

    private struct UTF8Pragma: Equatable {
        let enabled: Bool
        let braceDepth: Int
        let parenthesisDepth: Int
        let bracketDepth: Int
        let outerCount: Int
        var arguments = PerlUTF8Arguments()
        var wordList = FeatureValue.empty

        /// 业务作用：累计当前及外层 UTF-8 导入占用的参数状态。
        /// 参数说明: 无。
        /// 返回：所有活动 UTF-8 声明实际保留的状态数。
        var retainedCount: Int {
            outerCount + arguments.retainedCount
        }
    }

    private struct Subroutine: Equatable {
        let name: Name?
        var lexicalDepth: Int? = nil
        var binding: PerlCallBinding = .list
        var alias: PackageAlias? = nil
    }

    private enum DeclarationScope: Equatable {
        case package
        case lexical
        case alias
    }

    private enum FeatureImportAction: Equatable {
        case enable
        case disableFeatures
        case disableExperimental
        case warnings(enabled: Bool)

        /// 业务作用：让 warnings 实参单独解析警告类别，不改变 feature 词表。
        /// 参数说明: 无。
        /// 返回：当前声明操作词法警告时为真。
        var readsWarningCategories: Bool {
            if case .warnings = self {
                return true
            }
            return false
        }
    }

    private struct Features: OptionSet, Sendable {
        let rawValue: UInt8

        static let signatures = Self(rawValue: 1 << 0)
        static let extraPairedDelimiters = Self(rawValue: 1 << 1)
        static let bitwise = Self(rawValue: 1 << 2)
        static let numericWarningCategory = Self(rawValue: 1 << 3)
        static let otherWarningCategory = Self(rawValue: 1 << 4)
        static let all: Self = [.signatures, .extraPairedDelimiters, .bitwise]
    }

    private struct FeatureScalar: Equatable {
        let features: Features
        let isTruthy: Bool?
        var negativeTruth: PerlUTF8Arguments.Negation? = nil
    }

    private struct FeatureValue: Equatable {
        enum ListForm: Equatable {
            case explicitEmpty
            case evaluatedEmpty
            case literalScalar
            case expression

            /// 业务作用：仅在实参数量可以确定为零时允许按空列表合并。
            /// 参数说明: 无。
            /// 返回：显式空列表和求值后为空的列表均为真，未知表达式为假。
            var isEmpty: Bool {
                self == .explicitEmpty || self == .evaluatedEmpty
            }
        }

        var features: Features = []
        var last: FeatureScalar?
        var form: ListForm = .literalScalar
        var containsUnknown: Bool = false

        static let empty = Self(form: .explicitEmpty)
        static let unknown = Self(
            last: FeatureScalar(features: [], isTruthy: nil),
            form: .expression,
            containsUnknown: true
        )

        /// 业务作用：按列表语境合并实参，同时保留逗号表达式在标量语境中的最终值。
        /// 参数说明:
        /// - value: 紧接当前列表的静态值或未知表达式。
        /// 返回：保留功能名和列表是否确定为空，右端空列表在标量语境中产生未定义值。
        mutating func append(_ value: Self) {
            features.formUnion(value.features)
            last = value.last
            containsUnknown = containsUnknown || value.containsUnknown
            // 单个空列表会抑制导入调用，逗号连接的多个空列表会实际传入零个参数。
            form = form.isEmpty && value.form.isEmpty ? .evaluatedEmpty : .expression
        }

        /// 业务作用：跨片段合并同一 qw 中的词，保留只有一个词时的字面标量身份。
        /// 参数说明:
        /// - words: 当前词或当前物理行内已读取的词组。
        /// 返回：纯空白片段不产生新实参，第二个词起按列表计算。
        mutating func appendWords(_ words: Self) {
            if words.form.isEmpty {
                return
            }
            if form.isEmpty {
                self = words
            }
            else {
                append(words)
            }
        }
    }

    private struct FeatureArguments: Equatable {
        enum LogicalCondition: Equatable {
            case none
            case literal
            case expression
            case listExpression
        }

        enum Operand: Equatable {
            case empty
            case unarySign(plus: Bool)
            case bareword(FeatureValue)
            case value(FeatureValue)
            case replaceWithRight
            case keepLeft(FeatureValue, receivedRight: Bool)
            case unknown
        }

        var groupingDepth = 0
        var previous: FeatureValue?
        var operand: Operand = .empty
        var condition: LogicalCondition = .none
        var inRightwardList = false

        /// 业务作用：取得列表位置已确认的实参，尚未完成的表达式不会提供功能名。
        /// 参数说明: 无。
        /// 返回：没有实参时为空，显式空列表和无法确定内容的表达式各自保留身份。
        var value: FeatureValue? {
            // 单词形式的逻辑运算优先级低于逗号，本层整个列表须等待求值。
            if condition == .listExpression {
                return .unknown
            }
            var current: FeatureValue
            switch operand {
            case .value(let selected), .keepLeft(let selected, receivedRight: true):
                current = selected
            case .empty:
                return previous
            default:
                current = .unknown
            }
            if condition == .expression {
                // 列表条件即使真假已知也保留求值步骤。选中空列表时会调用零参数 unimport，
                // 只有字面标量条件能直接折叠为抑制调用的显式空列表。
                current.form = current.form.isEmpty ? .evaluatedEmpty : .expression
            }
            guard var list = previous else {
                return current
            }
            list.append(current)
            return list
        }

        /// 业务作用：把字面、分组或动态表达式交给当前列表项，保留已确认的短路结果。
        /// 参数说明:
        /// - value: 本次读取的静态值或未知表达式。
        /// 返回：记录实际参与导入的值。
        mutating func receive(_ value: FeatureValue) {
            switch operand {
            case .empty, .replaceWithRight:
                operand = .value(value)
            case .keepLeft(let left, _):
                // 右侧可能包含多个词元，只确认其存在，不能用未执行的内容改写左值。
                operand = .keepLeft(left, receivedRight: true)
            default:
                operand = .unknown
            }
        }

        /// 业务作用：仅在短路条件可以静态确认时选择有效参数。
        /// 参数说明:
        /// - isAnd: 逻辑与为真，逻辑或为假。
        /// 返回：等待右侧值；未知条件及未分组的复合运算保持未知。
        mutating func beginLogical(_ isAnd: Bool) {
            guard condition == .none, case .value(let left) = operand,
                let isTruthy = left.last == nil ? false : left.last?.isTruthy
            else {
                operand = .unknown
                return
            }
            condition = left.form == .literalScalar ? .literal : .expression
            if isTruthy == isAnd {
                operand = .replaceWithRight
            }
            else {
                // 逻辑左操作数在标量语境中读取；短路返回时只保留它的最后一个值。
                operand = .keepLeft(
                    FeatureValue(features: left.last?.features ?? [], last: left.last),
                    receivedRight: false
                )
            }
        }
    }

    private struct FeatureImport: Equatable {
        enum WordOperator: Equatable {
            case binary
            case negation
            case listCall(PerlListStart)
        }

        let action: FeatureImportAction
        let braceDepth: Int
        let bracketDepth: Int
        let outerCount: Int
        var arguments = [FeatureArguments()]
        var wordList: FeatureValue?
        var pendingWordOperator: WordOperator?

        /// 业务作用：汇总嵌套声明及其尚未归并的列表状态，避免每个内层声明重复占用整份预算。
        /// 参数说明: 无。
        /// 返回：当前声明和所有外层声明实际保留的参数状态数。
        var retainedCount: Int {
            outerCount + arguments.count
        }
    }

    private struct PackageAlias: Equatable {
        let name: Name
        let depth: Int
    }

    private struct SubroutinePrototype: Equatable {
        let binding: PerlCallBinding
        let isDefined: Bool
    }

    private enum LexicalTarget: Equatable {
        case prototype(SubroutinePrototype)
        case package(Name)
    }

    private struct LexicalBinding: Equatable {
        let depth: Int
        let target: LexicalTarget
    }

    private struct LexicalBindingScope: Equatable {
        let depth: Int
        var previous: [Name: LexicalBinding?] = [:]
    }

    private struct ConstantHash: Equatable {
        let braceDepth: Int
        let parenthesisDepth: Int
        let bracketDepth: Int
        var expectsKey = true
        var elements: [ConstantElement] = [.start]
        var keys: [Name] = []
        var keySet: Set<Name> = []
        var keyBudgetExceeded = false
    }

    private enum ConstantElement: Equatable {
        case start
        case scalar
        case pendingNegation
        case pendingCall(PerlListStart)
        case listExpression
        case expanded(wasKey: Bool, keyCount: Int, exceededBudget: Bool)
    }

    private struct ConstantImport: Equatable {
        let package: Name?
        let braceDepth: Int
        let parenthesisDepth: Int
        let bracketDepth: Int
        var names: Set<Name> = []
    }

    private struct StaticQuotePrefix: Equatable {
        var remaining: Int
        var body: Name = []
    }

    private var tail: Tail = .statementStart
    private var parenthesisDepth = 0
    private var markedParentheses: [MarkedParenthesis] = []
    private var braceDepth = 0
    private var bracketDepth = 0
    private var markedBraces: [MarkedBrace] = []
    private static let rootPackage = Name("main".utf8)
    private var currentPackage: Name? = Self.rootPackage
    private var features: Features = []
    private var numericWarnings: NumericWarnings = .standard
    private(set) var sourceUsesUTF8 = false
    private var utf8Pragmas: [UTF8Pragma] = []
    private static let featureArgumentLimit = 4096
    private var featureImports: [FeatureImport] = []
    private(set) var featureArgumentBudgetExceeded = false
    private var deferredQuoteName: Name?
    private var staticQuotePrefix: StaticQuotePrefix?
    private var importGlobDepth = 0
    private var acceptsModuleVersion = false
    private var lexicalScopes: [LexicalScope] = []
    // Perl 的符号身份取决于原字节，包名和标识符都需保留组合字符的原写法。
    private var nullaryPackagePrototypes: [Name: SubroutinePrototype] = [:]
    private var argumentPackagePrototypes: [Name: SubroutinePrototype] = [:]
    private(set) var packagePrototypeBudgetExceeded = false
    private var constantHashes: [ConstantHash] = []
    private var constantImports: [ConstantImport] = []
    // 嵌套列表与待生效导入共享暂存空间，发布的符号表另按实际限定名称计数。
    private static let constantStagingLimit = 16_384
    private var stagedConstantKeyCount = 0
    private var lexicalSubroutines: [Name: LexicalBinding] = [:]
    private var lexicalBindingScopes: [LexicalBindingScope] = []
    private var lexicalBindingCount = 0

    /// 业务作用：按 Perl 的 ASCII 空白划分引用操作符、注释和词条的边界。
    /// 参数说明:
    /// - byte: 当前原始源码字节。
    /// 返回：空格、水平或垂直制表、换页及 CR、LF 时为真。
    static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 32 || (9...13).contains(byte)
    }

    /// 业务作用：向替换扫描提供当前词法块适用的额外成对定界规则。
    /// 参数说明: 无。
    /// 返回：当前 Perl 作用域已启用 extra_paired_delimiters 时为真。
    var usesExtendedPerlDelimiters: Bool {
        features.contains(.extraPairedDelimiters)
    }

    /// 业务作用：确认可直接跟引用正文的语句边界、文件句柄或调用。
    /// 参数说明: 无。
    /// 返回：裸句柄、花括号句柄、可接收参数的裸调用或语句块结束后为真。
    var allowsHeredocAfterPrefix: Bool {
        tail == .bracedHandle || tail == .bareHandle || tail == .argumentTakingSubroutine
            || tail == .statementEnd
    }

    /// 业务作用：让处在静态实参位置的跨行引用接受 Perl 的名称字符定界符。
    /// 参数说明: 无。
    /// 返回：当前正在读取功能、UTF-8 实参或常量名时为真。
    var expectsStaticQuote: Bool {
        isReadingFeatureArguments || isReadingUTF8Arguments || tail == .constantKeyword
            || tail == .constantHashKey
    }

    /// 业务作用：让声明内的普通引号和反引号跨行保留正文边界，包括动态子表达式和常量值。
    /// 参数说明: 无。
    /// 返回：功能、常量或 UTF-8 导入尚未结束且当前不在原型内时为真，不授予静态名称资格。
    var isReadingImport: Bool {
        // 嵌套声明原型中的美元符号是参数标记，不能把随后的右括号读作标点标量。
        if case .subPrototype = tail {
            return false
        }
        return !featureImports.isEmpty || !constantImports.isEmpty || isReadingUTF8Arguments
    }

    /// 业务作用：仅在 UTF-8 声明所属层还原字面实参，保持下标和嵌套代码块的独立语境。
    /// 参数说明: 无。
    /// 返回：当前词元位于当前 UTF-8 声明的代码块和方括号层时为真。
    private var isReadingUTF8Arguments: Bool {
        guard let pragma = utf8Pragmas.last else {
            return false
        }
        return pragma.braceDepth == braceDepth && pragma.bracketDepth == bracketDepth
    }

    /// 业务作用：只让同一声明层的词元参与功能参数的分组、短路选择及提交。
    /// 参数说明: 无。
    /// 返回：当前位于功能声明内且已离开实参中的下标或代码块时为真。
    private var isReadingFeatureArguments: Bool {
        guard let declaration = featureImports.last else {
            return false
        }
        return declaration.braceDepth == braceDepth && declaration.bracketDepth == bracketDepth
    }

    /// 业务作用：在导入表达式的各层共享值起点，避免把比较、除法或名称中的符号当成字面开端。
    /// 参数说明: 无。
    /// 返回：仍在导入中，且当前语境可接受独立操作数时为真。
    private var expectsImportOperand: Bool {
        guard isReadingImport else {
            return false
        }
        switch tail {
        case .other, .optionalArgument, .argumentTakingSubroutine, .hashSubscriptKey,
            .statementStart, .statementEnd, .printCommand, .printArguments,
            .constantKeyword, .constantHashKey, .controlHead, .loopHead:
            return true
        default:
            return false
        }
    }

    /// 业务作用：在导入表达式中区分省略 m 的匹配、除法和定义或运算。
    /// 参数说明:
    /// - followedBySlash: 当前斜杠紧接另一个斜杠时为真。
    /// 返回：等待操作数且当前斜杠能开启匹配时为真。
    func allowsImportMatch(followedBySlash: Bool) -> Bool {
        // 可省略参数的内置操作符可直接作为 // 的左值，单斜杠仍可引出匹配参数。
        expectsImportOperand && !(followedBySlash && tail == .optionalArgument)
    }

    /// 业务作用：在导入表达式中保留双字符词元的边界，让同层短路判断能区分运算和空正则。
    /// 参数说明:
    /// - byte: 已确认连续出现两次的 ASCII 字节。
    /// 返回：自增减、包限定、乘方、左移、逻辑、定义或及范围运算应合并时为真。
    func formsRepeatedOperator(_ byte: UInt8) -> Bool {
        if byte == 43 || byte == 45 || byte == 58 {
            return true
        }
        // 已有左值时，乘方或左移的第二个符号不能单独引出类型球、句柄或文件名模式。
        if byte == 42 || byte == 60 {
            return isReadingImport && tail == .operand
        }
        return isReadingImport && (byte == 38 || byte == 46 || byte == 47 || byte == 124)
    }

    /// 业务作用：在 UTF-8 实参中保留比较、绑定、赋值和范围运算的完整词元，以确定分支范围。
    /// 参数说明:
    /// - bytes: 当前物理行的原字节。
    /// - start: 候选运算符的位置。
    /// 返回：匹配的多字符运算的排他终点，其它标点沿用普通语境。
    func utf8OperatorEnd(in bytes: [UInt8], at start: Int) -> Int? {
        guard start + 1 < bytes.count,
            [33, 37, 38, 42, 43, 45, 46, 47, 60, 61, 62, 94, 120, 124, 126].contains(bytes[start]),
            isReadingUTF8Arguments
        else {
            return nil
        }
        let first = bytes[start]
        // x= 只在独立运算位置合并，紧随变量前缀或限定符的 x 仍是名称。
        if first == 120,
            expectsQualifiedNameComponent(separated: false) || tail == .methodName || tail == .coreQualifier
        {
            return nil
        }
        let next = bytes[start + 1]
        let third = start + 2 < bytes.count ? bytes[start + 2] : nil
        if third == 61,
            next == first && [38, 42, 47, 60, 62, 124].contains(first)
                || next == 46 && [38, 94, 124].contains(first)
        {
            return start + 3
        }
        if next == 46, [38, 94, 124].contains(first), features.contains(.bitwise) {
            // bitwise 启用时点号属于运算符，关闭时紧随其后的 .7 仍可独立作数值。
            return start + 2
        }
        if first == 46, next == 46 {
            return third == 46 ? start + 3 : start + 2
        }
        if first == 126 {
            return next == 126 || next == 46 ? start + 2 : nil
        }
        if next == 61 {
            if first == 60, start + 2 < bytes.count, bytes[start + 2] == 62 {
                return start + 3
            }
            return start + 2
        }
        if next == 126 && (first == 61 || first == 33) || next == 62 && first == 62 {
            return start + 2
        }
        return nil
    }

    /// 业务作用：让续行优先归属尚未闭合的文件名模式，避免正文被当作独立代码或 POD。
    /// 参数说明: 无。
    /// 返回：已确认嵌套的文件名模式仍有未配对的左尖括号时为真。
    var continuesImportGlob: Bool {
        importGlobDepth > 0
    }

    /// 业务作用：将导入表达式中的句柄读取和文件名模式作为一个动态操作数，隔离内部的限定符与列表标点。
    /// 参数说明:
    /// - bytes: 当前物理行的原始字节。
    /// - start: 初次遇到的左尖括号位置或未闭合模式的续行起点。
    /// 返回：本行片段的排他终点，跨行时只保存嵌套深度。比较、左移和引用文档交回各自的扫描分支。
    mutating func importAngleEnd(in bytes: [UInt8], at start: Int) -> Int? {
        // 首段只能在值起点开启。续行已占据一个操作数，不能再要求外层仍处于等待值的状态。
        guard continuesImportGlob || expectsImportOperand else {
            return nil
        }
        return PerlOperandScanner.angleEnd(in: bytes, at: start, continuationDepth: &importGlobDepth)
    }

    /// 业务作用：在打印命令和它的实参列表开端保留文件句柄的语法资格。
    /// 参数说明: 无。
    /// 返回：最近词元是打印命令或该命令的首个左圆括号时为真。
    var isPrintPrefix: Bool {
        tail == .printCommand || tail == .printArguments
    }

    /// 业务作用：打印命令与标量位于相邻物理行时，后续带引号正文仍可使用已确认的间接句柄。
    /// 参数说明: 无。
    /// 返回：最近的有效词元是打印命令的间接标量句柄时为真。
    var followsIndirectHandle: Bool {
        tail == .indirectHandle
    }

    /// 业务作用：保留刚进入哈希下标的语境，让单字裸键可以在右花括号前闭合。
    /// 参数说明: 无。
    /// 返回：当前位置仍是哈希下标的第一个有效词元时为真。
    var expectsHashSubscriptKey: Bool {
        tail == .hashSubscriptKey
    }

    /// 业务作用：优先识别 use 与 no 的模块版本，在功能和 UTF-8 实参中保留完整数字范围。
    /// 参数说明:
    /// - bytes: 当前物理片段。
    /// - start: 候选版本或数值条件的起点。
    /// 返回：声明中数值词元的排他终点，其它位置交给普通词法。
    func declarationNumberEnd(in bytes: [UInt8], at start: Int) -> Int? {
        if acceptsModuleVersion, let end = Self.versionEnd(in: bytes, at: start) {
            return end
        }
        guard isReadingFeatureArguments || isReadingUTF8Arguments else {
            return nil
        }
        var index = start
        guard
            (48...57).contains(bytes[index])
                || bytes[index] == 46 && index + 1 < bytes.count && (48...57).contains(bytes[index + 1])
        else {
            return nil
        }
        let prefix =
            bytes[index] == 48 && index + 1 < bytes.count
            ? NativeBasicCharacters.lowercase(bytes[index + 1]) : 0
        let hex = prefix == 120
        let hasBasePrefix = hex || prefix == 98 || prefix == 111
        let legacyOctal = (48...55).contains(prefix) || prefix == 95
        if hasBasePrefix {
            index += 2
        }
        while index < bytes.count {
            let byte = bytes[index]
            // 范围运算可直接跟在数值后面，两个点都不能归入小数。
            if byte == 46, index + 1 < bytes.count, bytes[index + 1] == 46 {
                break
            }
            if byte == 95 || NativeBasicCharacters.isDecimal(byte)
                || hex && NativeBasicCharacters.isHexadecimal(byte)
            {
                index += 1
            }
            else if NativeBasicCharacters.lowercase(byte) == (hasBasePrefix ? 112 : 101)
                || legacyOctal && NativeBasicCharacters.lowercase(byte) == 112
            {
                // 指数的符号属于数值，不能单独作为运算符使条件变为未知。
                index += 1
                if index < bytes.count, bytes[index] == 43 || bytes[index] == 45 {
                    index += 1
                }
            }
            else {
                break
            }
        }
        return index
    }

    /// 业务作用：让普通变量、打印句柄和循环变量在名称开始前共用相同的限定符与引号规则。
    /// 参数说明: 无。
    /// 返回：已读取变量前缀，仍需取得名称才能判定后续操作数时为真。
    private var awaitsVariableName: Bool {
        tail == .variableName || tail == .fileHandleName || tail == .loopVariable
    }

    /// 业务作用：限定符及变量前缀后的名称继续按代码读取，跨行时也不能取得引用操作符的身份。
    /// 参数说明:
    /// - separated: 当前词元与前一词元之间有空白或物理行边界时为真。
    /// 返回：当前位置可以尝试识别独立 Perl 引用操作符时为真。
    func allowsQuoteOperator(separated: Bool) -> Bool {
        if case .qualifiedName(_, let forPrint) = tail {
            // 打印命令后的包名句柄结束于空白；紧接 :: 的名称仍属于同一限定名称。
            return forPrint && separated
        }
        switch tail {
        case .packageQualifier, .subKeyword, .subQualifier, .subAttribute, .subAttributeName:
            return false
        default:
            return tail != .methodName && tail != .coreQualifier && !awaitsVariableName
                && tail != .packageKeyword
        }
    }

    /// 业务作用：区分变量根包前缀、已有名称中的旧式包限定符和普通单引号字符串。
    /// 参数说明:
    /// - bytes: 当前物理片段的原字节。
    /// - index: 候选单引号的位置。
    /// 返回：撇号后紧跟名称，且当前正等待变量名或前方紧邻可限定的名称时为真。
    func usesApostropheQualifier(in bytes: [UInt8], at index: Int) -> Bool {
        guard index + 1 < bytes.count, SyntaxEngine.isWord(bytes[index + 1]) else {
            return false
        }
        // 空白、注释和排队的引用正文不会消费变量前缀，根包名称的撇号可以位于下一代码行的开头。
        if awaitsVariableName {
            return true
        }
        // 已读完的名称不能隔着空白吸收后面的字符串，普通包限定仍要求两侧名称相连。
        guard index > 0, SyntaxEngine.isWord(bytes[index - 1]) || (48...57).contains(bytes[index - 1]) else {
            return false
        }
        switch tail {
        case .namePrefix, .subNamePrefix, .packageName, .coreName, .indirectHandle, .operand:
            return true
        default:
            return false
        }
    }

    /// 业务作用：在声明和已经限定的名称中继续读取包名成分，即使该成分和内置词同名。
    /// 参数说明:
    /// - separated: 当前词元与前一词元之间存在空白或物理行边界时为真。
    /// 返回：词法语境已确认当前位置可读取名称成分时为真。
    func expectsQualifiedNameComponent(separated: Bool) -> Bool {
        switch tail {
        case .packageKeyword, .packageQualifier, .subKeyword, .subQualifier:
            return true
        case .qualifiedName(_, let forPrint):
            return !forPrint || !separated
        default:
            return awaitsVariableName
        }
    }

    /// 业务作用：当尖括号左侧没有本行代码时，沿最后确认的词元区分续接左移与引用正文。
    /// 参数说明:
    /// - quoteSeparated: 引号与两个尖括号之间存在水平空白时为真。
    /// 返回：前一行已有左操作数时为真；紧接引用定界符的间接文件句柄仍可开启正文。
    func continuesShift(quoteSeparated: Bool) -> Bool {
        tail == .operand || tail == .indirectHandle && quoteSeparated
    }

    /// 业务作用：沿已扫描的原始代码更新 Perl 续行语境，并保留原型内有无正文的区别。
    /// 参数说明:
    /// - bytes: 当前物理片段的原字节。
    /// - start: 当前词元的起点。
    /// - end: 当前词元的排他终点。
    /// - token: 已确认的呈现词元；没有独立样式的源码仍按原字节更新状态。
    /// - nextIsApostropheQualifier: 当前原始名称后紧接可作旧式限定符的单引号。
    /// - isImportValueName: 导入或打印句柄后的非保留裸名称，不受用户着色词影响。
    /// - pendingPerlQuote: 当前名称可能为等待跨行定界符的引用操作符时为真。
    /// - perlQuote: 扫描器已验证的引用正文范围及定界符。
    /// - dynamicQuoteFragment: 跨行动态引用的首次定界或已登记操作数的续片段。
    /// - scannedAngleOperand: 扫描器已确认句柄或文件名模式的首段。
    /// 返回：保留随后判断移位和文件句柄所需的词元状态。
    mutating func consume(
        in bytes: [UInt8],
        from start: Int,
        to end: Int,
        token: SyntaxToken?,
        nextIsApostropheQualifier: Bool,
        isImportValueName: Bool = false,
        pendingPerlQuote: Bool,
        perlQuote: PerlQuotedFragment?,
        dynamicQuoteFragment: DynamicQuoteFragment? = nil,
        scannedAngleOperand: Bool = false
    ) {
        let first = bytes[start]
        if case .subPrototype(var prototype) = tail, token != nil || first != 41 {
            // 原型内的分号分隔必选和可选参数，不应结束外层声明或发布尚未完成的子程序。
            prototype.consume(bytes[start..<end])
            tail = .subPrototype(prototype)
            return
        }
        if token?.kind == .comment {
            return
        }
        if Self.isWhitespace(first), perlQuote == nil, token?.nativeStyle != 30 {
            return
        }
        if let name = deferredQuoteName {
            deferredQuoteName = nil
            // 只有扫描器确认了开启定界符，先前等待的名称才取得引用身份。
            if perlQuote == nil, !isReadingUTF8Arguments || dynamicQuoteFragment != .opening {
                consume(
                    in: name,
                    from: 0,
                    to: name.count,
                    token: nil,
                    nextIsApostropheQualifier: false,
                    pendingPerlQuote: false,
                    perlQuote: nil
                )
            }
        }
        if pendingPerlQuote {
            deferredQuoteName = Name(bytes[start..<end])
            return
        }
        if acceptsModuleVersion {
            acceptsModuleVersion = false
            if token?.kind == .number, Self.versionEnd(in: bytes, at: start) == end {
                // 模块版本只负责版本校验，后续名称、显式空列表或无参数语义仍须独立处理。
                return
            }
        }
        // 单独的一元加号不改变静态键、列表或哈希引用的含义。
        if first == 43, end == start + 1,
            tail == .constantKeyword
                || constantListIndex.map({ constantHashes[$0].elements.last == .start }) == true
        {
            return
        }
        var quotedScalar: Name?
        let readsQuotedImport = token?.kind == .string && token?.nativeStyle != 30 && isReadingImport
        if readsQuotedImport, expectsStaticQuote {
            quotedScalar = staticQuotedBytes(
                in: bytes[start..<end],
                style: token?.nativeStyle,
                quote: perlQuote,
                forConstant: !isReadingFeatureArguments && !isReadingUTF8Arguments
            )
        }
        let followedByQualifier =
            nextIsApostropheQualifier
            || end + 1 < bytes.count && bytes[end] == 58 && bytes[end + 1] == 58
        if !utf8Pragmas.isEmpty, dynamicQuoteFragment != .continuation {
            // 跨行模式或命令的首段已经占据操作数，后续正文不能冲掉外层选择和待闭合的问号。
            consumeUTF8Pragma(
                bytes[start..<end],
                token: token,
                quote: perlQuote,
                quotedScalar: quotedScalar,
                isValueName: isImportValueName || followedByQualifier || token?.kind == .keyword,
                followedByQualifier: followedByQualifier,
                scannedAngleOperand: scannedAngleOperand
            )
        }
        if readsQuotedImport, perlQuote?.endsLiteral == false {
            // 动态值和超出静态暂存范围的值也只占一个列表位置，闭合前不能推进外层声明。
            return
        }
        if !constantHashes.isEmpty,
            consumeConstantListToken(
                in: bytes,
                from: start,
                to: end,
                token: token,
                quote: perlQuote,
                followedByQualifier: followedByQualifier
            )
        {
            return
        }
        if tail == .useKeyword,
            let defaults = Self.versionDefaults(in: bytes, startingAt: start)
        {
            selectFeatures(defaults.features)
            if defaults.enablesWarnings {
                selectNumericWarnings(.enabled)
            }
            tail = .other
            return
        }
        if isReadingFeatureArguments {
            let index = featureImports.count - 1
            if let pending = featureImports[index].pendingWordOperator {
                // 注释和物理行不结束裸名称，胖逗号仍可将同名逻辑词确认为字符串键。
                featureImports[index].pendingWordOperator = nil
                if token != nil || !bytes[start..<end].elementsEqual("=>".utf8) {
                    let level = featureImports[index].arguments.count - 1
                    if pending == .binary {
                        // and、or、xor 低于逗号，影响当前分组的整个列表。
                        featureImports[index].arguments[level].condition = .listExpression
                        featureImports[index].arguments[level].operand = .unknown
                    }
                    else if pending == .negation {
                        // 显式括号只限定本次否定，不能解除外层列表调用对同组逗号的约束。
                        if token != nil || first != 40 {
                            featureImports[index].arguments[level].inRightwardList = true
                        }
                    }
                    else if pending == .listCall(.acceptsBlock), token == nil, first == 123 {
                        // 块内的逗号由内层结构处理。回到本层后，再区分外层分隔符和调用的其余参数。
                        featureImports[index].pendingWordOperator = .listCall(.afterBlock)
                    }
                    else if case .listCall(let position) = pending {
                        // 只有已开始传参的无括号调用才接收后续功能名，不能把结果运算当成首个实参。
                        featureImports[index].arguments[level].inRightwardList =
                            PerlOperandScanner.startsListArgument(
                                in: bytes,
                                from: start,
                                to: end,
                                token: token,
                                followedByQualifier: followedByQualifier,
                                position: position
                            )
                    }
                }
            }
            if token == nil, first == 59 || first == 125 {
                // 只有实参边界确认后，功能切换才影响同一行的后续词元。
                let declaration = featureImports.removeLast()
                finishFeatureImport(declaration)
                tail = .other
            }
            else if token == nil, first == 91 || first == 123 {
                // 下标或代码块只影响本项。内部语句交给普通词法，闭合后再接收同层的后续实参。
                let level = featureImports[index].arguments.count - 1
                featureImports[index].arguments[level].receive(.unknown)
            }
            else if Self.consumeFeatureArgument(
                in: bytes[start..<end],
                token: token,
                quote: perlQuote,
                quotedScalar: quotedScalar,
                isNameComponent: expectsQualifiedNameComponent(separated: false) || tail == .methodName
                    || followedByQualifier,
                availableStates: Self.featureArgumentLimit - (utf8Pragmas.last?.retainedCount ?? 0),
                declaration: &featureImports[index],
                budgetExceeded: &featureArgumentBudgetExceeded
            ) {
                tail = featureArgumentTail(
                    for: bytes[start..<end],
                    token: token,
                    isValueName: isImportValueName,
                    followedByQualifier: followedByQualifier
                )
                return
            }
            else {
                featureImports.removeLast()
                tail = .other
            }
        }
        if case .packageName = tail,
            token?.kind == .number || first == 46 && end < bytes.count && (48...57).contains(bytes[end])
        {
            return
        }
        if tail == .constantKeyword || tail == .constantHashKey, let name = quotedScalar {
            // 仅用已确认的字面原名记录候选键，参数分隔符到达后才可登记包符号。
            if (1...256).contains(name.count), let initial = name.first, SyntaxEngine.isWord(initial),
                name.allSatisfy({ SyntaxEngine.isWord($0) || (48...57).contains($0) })
            {
                tail = .constantName(name)
                return
            }
        }
        if token?.nativeStyle == 12 {
            // 简单标量可作间接打印句柄或循环变量。数组末索引已经是一个数值操作数。
            if end > start + 1, bytes[start + 1] != 35 {
                if isPrintPrefix {
                    tail = .indirectHandle
                    return
                }
                if tail == .loopHead {
                    return
                }
            }
            tail = .operand
            return
        }
        if token?.kind == .string || token?.kind == .number {
            tail = .operand
            return
        }
        if end - start == 2 {
            let following = bytes[start + 1]
            if first == following, first == 43 || first == 45 {
                tail = tail == .operand || tail == .indirectHandle ? .operand : .other
                return
            }
            if first == 58, following == 58 {
                consumeQualifier()
                return
            }
            if first == 45, following == 62 {
                tail = .methodName
                return
            }
            if first == 61, following == 62 {
                consumeConstantSeparator()
                return
            }
        }
        switch first {
        case 36:
            if tail == .loopHead {
                tail = .loopVariable
            }
            else if isPrintPrefix {
                // 美元符号已划分名称边界，命令与标量之间可以没有空白。
                tail = .fileHandleName
            }
            else {
                tail = .variableName
            }
        case 37:
            // 已有左操作数时，百分号开启右侧表达式，不能占用下一行引用的名称。
            tail = continuesShift(quoteSeparated: true) ? .other : .variableName
        case 42 where expectsImportOperand:
            // 只有值起点才引出类型球，乘号后仍可读取普通引号和正则。
            tail = .variableName
        case 60 where continuesImportGlob || end - start >= 2 && bytes[end - 1] == 62:
            // 跨行模式只在首段登记操作数，闭合后的斜杠或尖括号仍属于运算符。
            tail = .operand
        case 38:
            // 显式 & 调用已开始一个表达式，不能继承同名裸调用的参数判定。
            if tail != .operand, start == 0 || bytes[start - 1] != 38, end < bytes.count,
                SyntaxEngine.isWord(bytes[end])
                    || (end + 1 < bytes.count && bytes[end] == 58 && bytes[end + 1] == 58)
            {
                tail = .variableName
            }
            else {
                tail = .other
            }
        case 39:
            consumeQualifier()
        case 64:
            tail = .variableName
        case 40:
            if let hash = constantListIndex, constantHashes[hash].elements.count < 4096,
                constantHashes[hash].elements.last == .start
            {
                let level = constantHashes[hash].elements.count - 1
                constantHashes[hash].elements[level] = .expanded(
                    wasKey: constantHashes[hash].expectsKey,
                    keyCount: constantHashes[hash].keys.count,
                    exceededBudget: constantHashes[hash].keyBudgetExceeded
                )
                constantHashes[hash].elements.append(.start)
                parenthesisDepth += 1
                tail = constantHashes[hash].expectsKey ? .constantHashKey : .other
                return
            }
            parenthesisDepth += 1
            if tail == .constantKeyword {
                return
            }
            let closing: Tail?
            var readsPrototype = false
            switch tail {
            case .controlHead, .loopHead:
                closing = .controlBody
            case .subName:
                closing = tail
                readsPrototype = !features.contains(.signatures)
            case .subAttributeName(let declaration, let isPrototype):
                // 显式原型属性可和签名并存；属性闭合后，下一组括号仍由签名语境解释。
                if isPrototype {
                    closing = .subName(declaration)
                    readsPrototype = true
                }
                else {
                    closing = tail
                }
            default:
                closing = nil
            }
            // 返回命名声明时保留其身份，属性仍可延续到真正的函数体。
            if let closing, markedParentheses.count < 4096 {
                markedParentheses.append(
                    MarkedParenthesis(
                        depth: parenthesisDepth,
                        closing: closing,
                        readsPrototype: readsPrototype
                    )
                )
            }
            if readsPrototype {
                tail = .subPrototype(.empty)
            }
            else {
                tail = tail == .printCommand ? .printArguments : .other
            }
        case 41:
            if let hash = constantListIndex, constantHashes[hash].elements.count > 1 {
                finishConstantListElement(at: hash)
                constantHashes[hash].elements.removeLast()
                parenthesisDepth -= 1
                tail = .operand
                return
            }
            if let mark = markedParentheses.last, mark.depth == parenthesisDepth {
                markedParentheses.removeLast()
                if mark.readsPrototype, case .subPrototype(let prototype) = tail,
                    case .subName(var subroutine) = mark.closing
                {
                    subroutine.binding = prototype.binding
                    tail = .subName(subroutine)
                }
                else {
                    tail = mark.closing
                }
            }
            else {
                tail = .operand
            }
            parenthesisDepth = max(0, parenthesisDepth - 1)
        case 91:
            bracketDepth += 1
            tail = .other
        case 93:
            bracketDepth = max(0, bracketDepth - 1)
            tail = .operand
        case 44:
            consumeConstantSeparator()
        case 58:
            switch tail {
            case .subName(let subroutine), .subAttributeName(let subroutine, _):
                tail = .subAttribute(subroutine)
            case .labelName:
                tail = .statementStart
            default:
                tail = .other
            }
        case 59:
            finishConstantImport()
            if case .packageName(let name) = tail {
                selectPackage(name)
            }
            if let subroutine = declaredSubroutine {
                registerPrototype(of: subroutine, isDefinition: false)
            }
            tail = parenthesisDepth == 0 ? .statementStart : .other
        case 123:
            let startsHashSubscript = tail == .operand || tail == .methodName || tail == .indirectHandle
            braceDepth += 1
            if tail == .constantKeyword, constantHashes.count < 4096 {
                constantHashes.append(
                    ConstantHash(
                        braceDepth: braceDepth,
                        parenthesisDepth: parenthesisDepth,
                        bracketDepth: bracketDepth
                    )
                )
                tail = .constantHashKey
                return
            }
            let subroutine = declaredSubroutine
            let endsStatement: Bool
            if case .packageName(let name) = tail {
                selectPackage(name)
                endsStatement = true
            }
            else {
                endsStatement =
                    subroutine != nil || tail == .controlBody || tail == .statementStart
                    || tail == .statementEnd
            }
            // 稀疏记录有语法身份的开端；普通花括号仍推进深度，保持外层句柄和语句的配对。
            if isPrintPrefix || endsStatement, markedBraces.count < 4096 {
                markedBraces.append(
                    MarkedBrace(depth: braceDepth, endsStatement: endsStatement, subroutine: subroutine)
                )
            }
            if endsStatement {
                tail = .statementStart
            }
            else {
                tail = startsHashSubscript ? .hashSubscriptKey : .other
            }
        case 125:
            // Perl 允许省略块内最后一条语句的分号，先确认导入边界再退出包和词法作用域。
            finishConstantImport()
            if let subroutine = declaredSubroutine {
                registerPrototype(of: subroutine, isDefinition: false)
            }
            if constantHashes.last?.braceDepth == braceDepth {
                let active = constantListIndex
                if let active, constantHashes[active].elements.count == 1 {
                    finishConstantListElement(at: active)
                }
                let hash = constantHashes.removeLast()
                stagedConstantKeyCount -= hash.keys.count
                if active != nil, hash.elements.count == 1 {
                    // 完整列表无法收齐键时停止发布，避免后续调用使用不完整的原型表。
                    if hash.keyBudgetExceeded {
                        packagePrototypeBudgetExceeded = true
                    }
                    for name in hash.keys {
                        stageConstant(name)
                    }
                }
            }
            // 词法绑定随声明块退出，同名包子程序及外层词法子程序重新参与裸名称解析。
            if let scope = lexicalBindingScopes.last, scope.depth == braceDepth {
                lexicalBindingScopes.removeLast()
                lexicalBindingCount -= scope.previous.count
                for (name, previous) in scope.previous {
                    lexicalSubroutines[name] = previous
                }
            }
            // 包、功能和源码编码声明只作用于所属块；退出时恢复外层词法规则。
            if let scope = lexicalScopes.last, scope.depth == braceDepth {
                currentPackage = scope.package
                features = scope.features
                sourceUsesUTF8 = scope.sourceUsesUTF8
                numericWarnings = scope.numericWarnings
                lexicalScopes.removeLast()
            }
            if let mark = markedBraces.last, mark.depth == braceDepth {
                markedBraces.removeLast()
                // 函数体解析完成后才发布声明。递归调用在此前只能使用已经生效的前置原型。
                if let subroutine = mark.subroutine {
                    registerPrototype(of: subroutine, isDefinition: true)
                }
                tail = mark.endsStatement ? .statementEnd : .bracedHandle
            }
            else {
                tail = .operand
            }
            braceDepth = max(0, braceDepth - 1)
            // 仅当首参代码块回到调用所在层时才恢复实参起点，块内的普通右花括号仍是操作数。
            // 若保留左值语境，紧接的匹配、文件名模式或引用文档会被读成二元运算。
            if isReadingUTF8Arguments && utf8Pragmas.last?.arguments.awaitsArgumentsAfterBlock == true
                || isReadingFeatureArguments
                    && featureImports.last?.pendingWordOperator == .listCall(.afterBlock)
                || constantListIndex.map({
                    constantHashes[$0].elements.last == .pendingCall(.afterBlock)
                }) == true
            {
                tail = .argumentTakingSubroutine
            }
        default:
            if !SyntaxEngine.isWord(first) {
                tail = .other
                return
            }
            if tail == .statementStart || tail == .statementEnd {
                // 标签和冒号属于同一物理行，双冒号和表达式里的冒号仍使用各自的语义。
                var separator = end
                while separator < bytes.count, bytes[separator] == 32 || bytes[separator] == 9 {
                    separator += 1
                }
                if separator < bytes.count, bytes[separator] == 58,
                    separator + 1 == bytes.count || bytes[separator + 1] != 58
                {
                    tail = .labelName
                    return
                }
            }
            consumeWord(
                bytes[start..<end],
                attachedToPrefix: start > 0 && [36, 37, 38, 39, 58, 62, 64].contains(bytes[start - 1]),
                isImportValueName: isImportValueName,
                followedByQualifier: followedByQualifier
            )
        }
    }

    /// 业务作用：让双冒号和已确认的旧式单引号按同一包名规则传播语境。
    /// 参数说明: 无。
    /// 返回：更新下一名称的限定、变量、句柄或声明身份。
    private mutating func consumeQualifier() {
        // 根包限定符只指定名称起点，不能把尚未读完的变量改成包调用，否则会丢失句柄或循环头语境。
        if awaitsVariableName {
            return
        }
        switch tail {
        case .operand: tail = .variableName
        case .indirectHandle: tail = .fileHandleName
        case .namePrefix(let name, let forPrint): tail = .qualifiedName(name, forPrint: forPrint)
        case .printCommand, .printArguments:
            tail = .qualifiedName(Self.rootPackage, forPrint: true)
        case .packageKeyword: tail = .packageQualifier(Self.rootPackage)
        case .packageName(let name): tail = .packageQualifier(name)
        case .coreName: tail = .coreQualifier
        case .subKeyword: tail = .subQualifier(Self.rootPackage)
        case .subNamePrefix(let prefix): tail = .subQualifier(prefix)
        case .other, .statementStart, .statementEnd:
            tail = .qualifiedName(Self.rootPackage, forPrint: false)
        default:
            tail = .qualifiedName(nil, forPrint: false)
        }
    }

    /// 业务作用：在完整包声明的边界切换常量作用域，并为离开花括号保留外层包。
    /// 参数说明:
    /// - name: 已识别的包名；超出名称预算时为空。
    /// 返回：切换当前包，同一深度的多次声明仍恢复到进入该块时的包。
    private mutating func selectPackage(_ name: Name?) {
        if preserveScope() {
            currentPackage = name
        }
    }

    /// 业务作用：在功能声明闭合后按实际静态实参更新当前词法作用域。
    /// 参数说明:
    /// - declaration: 尚未影响代码着色的功能声明。
    /// 返回：按有效参数切换功能，实际零参数调用的 no feature 恢复默认集。
    private mutating func finishFeatureImport(_ declaration: FeatureImport) {
        // 折叠保存的外层圆括号仍须全部闭合，未完成的分组不能泄露到后续语句。
        guard declaration.arguments.count == 1, declaration.arguments[0].groupingDepth == 0,
            declaration.wordList == nil
        else {
            return
        }
        let arguments = declaration.arguments[0].value
        if case .warnings(let enabled) = declaration.action {
            // 空括号省略 pragma 调用。未能确定动态警告列表时，不再根据旧配置折叠可能产生警告的转换。
            guard arguments?.form != .explicitEmpty else {
                return
            }
            if arguments?.containsUnknown == true {
                selectNumericWarnings(.standard)
            }
            else if arguments == nil || arguments?.form == .evaluatedEmpty
                || arguments?.features.contains(.numericWarningCategory) == true
            {
                selectNumericWarnings(enabled ? .enabled : .disabled)
            }
            else if arguments?.features.contains(.otherWarningCategory) == true {
                if numericWarnings == .standard {
                    // 首次显式指定其它类别时，numeric 保持关闭，且已有明确词法掩码。
                    selectNumericWarnings(.disabled)
                }
            }
            else {
                selectNumericWarnings(.standard)
            }
            return
        }
        // 省略实参和求值后为空的列表都会执行零参数调用。显式 () 和未知表达式保留当前配置。
        if declaration.action == .disableFeatures, arguments == nil || arguments?.form == .evaluatedEmpty {
            selectFeatures([])
            return
        }
        let mentioned = arguments?.features ?? []
        selectFeatures(
            declaration.action == .enable ? features.union(mentioned) : features.subtracting(mentioned)
        )
    }

    /// 业务作用：为功能实参的下一词元区分名称前缀、完整操作数和等待操作数的位置。
    /// 参数说明:
    /// - literal: 当前词元的非空原字节。
    /// - token: 已确认的呈现词元，普通符号与未着色的名称可为空。
    /// - isValueName: 当前词元为非保留的裸名称时为真。
    /// - followedByQualifier: 名称后紧跟包限定符时为真，不能把该名称按独立调用解释。
    /// 返回：下一处包限定符、匹配或下标应依据的词法语境，并保留需要确认参数边界的列表调用。
    private mutating func featureArgumentTail(
        for literal: ArraySlice<UInt8>,
        token: SyntaxToken?,
        isValueName: Bool,
        followedByQualifier: Bool
    ) -> Tail {
        if token?.kind == .string || token?.kind == .number || token?.nativeStyle == 12 {
            return .operand
        }
        let first = literal[literal.startIndex]
        switch first {
        case 36, 64:
            return .variableName
        case 37, 42:
            // 只有等待操作数时才引出哈希或类型球名称。取模、乘法和乘方之后仍可读取引号或正则。
            return tail == .operand ? .other : .variableName
        case 39,
            58 where literal.count == 2:
            // 普通包调用要沿两种限定符解析实际符号，变量和显式调用不能继承同名子程序的原型。
            if case .namePrefix(let name, _) = tail {
                return .qualifiedName(name, forPrint: false)
            }
            if tail == .coreName {
                return .coreQualifier
            }
            if expectsImportOperand {
                return .qualifiedName(Self.rootPackage, forPrint: false)
            }
            return .variableName
        case 38 where literal.count == 1 && tail != .operand:
            // 等待操作数的单个 & 引出显式调用名，已有左值时仍保留按位与。
            return .variableName
        case 45 where literal.last == 62:
            return .methodName
        case 60 where continuesImportGlob || literal.last == 62, 41:
            return .operand
        case 43, 45:
            return literal.count == 2 && tail == .operand ? .operand : .other
        default:
            if tail == .variableName || tail == .methodName {
                return .operand
            }
            guard SyntaxEngine.isWord(first) else {
                return .other
            }
            if case .qualifiedName(let prefix, _) = tail {
                let name = Self.qualifiedName(literal, after: prefix, isPackage: followedByQualifier)
                if followedByQualifier {
                    return .namePrefix(name, forPrint: false)
                }
                if let name, let prototype = packagePrototype(named: name) {
                    return featureCallTail(prototype)
                }
                return .operand
            }
            if followedByQualifier {
                if literal.elementsEqual("CORE".utf8) {
                    return .coreName
                }
                return .namePrefix(literal.count <= 256 ? Name(literal) : nil, forPrint: false)
            }
            if let prototype = barePrototype(named: literal) {
                return featureCallTail(prototype)
            }
            return Self.importWordTail(literal, isValueName: isValueName)
        }
    }

    /// 业务作用：让功能列表中的已知调用遵守实际原型，防止右侧实参冒充独立的功能名。
    /// 参数说明:
    /// - prototype: 当前名称在作用域中实际生效的原型。
    /// 返回：调用后的词法语境。列表调用保留到下一有效词元，再决定是否接收同层逗号。
    private mutating func featureCallTail(_ prototype: SubroutinePrototype) -> Tail {
        let index = featureImports.count - 1
        // 已进入右侧列表的调用不改变外层范围，内置逻辑词仍按自身的优先级处理。
        if let position = prototype.binding.listStart, featureImports[index].pendingWordOperator == nil,
            featureImports[index].arguments.last?.inRightwardList == false
        {
            featureImports[index].pendingWordOperator = .listCall(position)
        }
        return prototype.binding == .nullary ? .operand : .argumentTakingSubroutine
    }

    /// 业务作用：让导入顶层和动态子表达式按同一规则区分裸值、可选参数和等待实参的调用。
    /// 参数说明:
    /// - word: 已排除限定符及已知原型的完整裸名称。
    /// - isValueName: 该词不属于内置保留词时为真。
    /// 返回：后继斜杠、尖括号及名称前缀所需的值语境。
    private static func importWordTail(_ word: ArraySlice<UInt8>, isValueName: Bool) -> Tail {
        if isValueName {
            return .operand
        }
        // 可省略参数的内置操作符允许紧接 //，但其后的实际引号仍可开始参数。
        switch String(decoding: word, as: UTF8.self) {
        case "getc", "pop", "pos", "readline", "readpipe", "readlink", "shift", "undef", "umask":
            return .optionalArgument
        case "__FILE__", "__LINE__", "__PACKAGE__", "__SUB__", "__CLASS__",
            "fork", "getppid", "time", "times", "wait", "wantarray", "getlogin",
            "getgrent", "gethostent", "getnetent", "getprotoent", "getpwent", "getservent",
            "endgrent", "endhostent", "endnetent", "endprotoent", "endpwent", "endservent",
            "setpwent", "setgrent":
            return .operand
        default:
            return .other
        }
    }

    /// 业务作用：保留尚未到达列表边界的功能实参，按嵌套分组和短路运算确定有效值。
    /// 参数说明:
    /// - literal: 当前词元原字节。
    /// - token: 词法确认的词元。
    /// - quote: 引用型词元的实际定界信息。
    /// - quotedScalar: 已完整还原的引号标量，动态值及词组列表为空。
    /// - isNameComponent: 当前单词属于变量、显式调用、方法或包限定名时为真。
    /// - availableStates: 扣除活动 UTF-8 声明占用后的参数状态容量。
    /// - declaration: 当前仍需确认的功能参数。
    /// - budgetExceeded: 需要保留的不同参数状态超出容量时阻止发布本行样式。
    /// 返回：仍可读取实参时为真，配对失败或容量不足时结束当前声明。
    private static func consumeFeatureArgument(
        in literal: ArraySlice<UInt8>,
        token: SyntaxToken?,
        quote: PerlQuotedFragment?,
        quotedScalar: Name?,
        isNameComponent: Bool,
        availableStates: Int,
        declaration: inout FeatureImport,
        budgetExceeded: inout Bool
    ) -> Bool {
        let level = declaration.arguments.count - 1
        if !isNameComponent, token?.kind != .string, let first = literal.first, SyntaxEngine.isWord(first) {
            // 先保留短路左值和已确认的实参，等下一个有效词元区分裸键、调用和逻辑运算。
            if literal.elementsEqual("and".utf8) || literal.elementsEqual("or".utf8)
                || literal.elementsEqual("xor".utf8)
            {
                declaration.pendingWordOperator = .binary
            }
            else if literal.elementsEqual("not".utf8) {
                declaration.pendingWordOperator = .negation
            }
        }
        if declaration.arguments[level].inRightwardList,
            token != nil || literal.first != 40 && literal.first != 41
        {
            // 否定或调用的右侧不再提供独立功能名。圆括号仍须配对，优先级更低的单词运算仍须确认。
            return true
        }
        if token?.kind == .string {
            if token?.nativeStyle == 30, let quote {
                var list = declaration.wordList ?? .empty
                list.appendWords(
                    featureWords(
                        in: literal,
                        quote: quote,
                        readsWarningCategories: declaration.action.readsWarningCategories
                    )
                )
                if !quote.endsLiteral {
                    declaration.wordList = list
                    return true
                }
                declaration.wordList = nil
                declaration.arguments[level].receive(list)
            }
            else {
                let value =
                    quotedScalar.map {
                        featureValue(
                            named: $0[...],
                            readsWarningCategories: declaration.action.readsWarningCategories
                        )
                    } ?? .unknown
                declaration.arguments[level].receive(value)
            }
            return true
        }
        if token?.kind == .number {
            let scalar = FeatureScalar(features: [], isTruthy: numericTruth(in: literal))
            if case .unarySign = declaration.arguments[level].operand {
                // 一元正负号与数字可隔开，符号不影响零值判断。
                declaration.arguments[level].operand = .empty
            }
            declaration.arguments[level].receive(FeatureValue(last: scalar))
            return true
        }
        if literal.count == 1, literal.first == 43 || literal.first == 45,
            declaration.arguments[level].operand == .empty
                || declaration.arguments[level].operand == .replaceWithRight
        {
            declaration.arguments[level].operand = .unarySign(plus: literal.first == 43)
            return true
        }
        if literal.elementsEqual("&&".utf8) || literal.elementsEqual("||".utf8) {
            declaration.arguments[level].beginLogical(literal.first == 38)
            return true
        }
        if literal.first == 44 || literal.first == 61 && literal.elementsEqual("=>".utf8) {
            var current = declaration.arguments[level]
            // 胖逗号只把紧邻的裸名称当作字符串。普通逗号及右侧裸名称仍可能表示调用。
            if literal.first == 61, case .bareword(let key) = current.operand {
                current.operand = .value(key)
            }
            declaration.arguments[level] = FeatureArguments(
                groupingDepth: current.groupingDepth,
                previous: current.value,
                condition: current.condition == .listExpression ? .listExpression : .none
            )
            return true
        }
        switch literal.first {
        case 40:
            // 仅包裹内层值的连续圆括号共用一份状态，有待合并的左值或列表才需要保留外层。
            if declaration.arguments[level].operand == .empty, declaration.arguments[level].previous == nil {
                declaration.arguments[level].groupingDepth += 1
                return true
            }
            guard declaration.retainedCount < availableStates else {
                // 放弃部分外层值会改变最终功能集，容量不足时整次分析都不能发布。
                budgetExceeded = true
                return false
            }
            declaration.arguments.append(FeatureArguments(groupingDepth: 1))
        case 41:
            let depth = declaration.arguments[level].groupingDepth
            guard depth > 0 else {
                return false
            }
            let group = declaration.arguments[level].value ?? .empty
            if depth == 1, level > 0 {
                declaration.arguments.removeLast()
                declaration.arguments[level - 1].receive(group)
            }
            else {
                declaration.arguments[level] = FeatureArguments(
                    groupingDepth: depth - 1,
                    operand: .value(group)
                )
            }
        case 46 where literal.count == 2, 47 where literal.count == 2, 63:
            // 同层的 //、三元和范围运算超出单次静态短路选择，保留其它独立列表项。
            declaration.arguments[level].operand = .unknown
        default:
            if let first = literal.first, SyntaxEngine.isWord(first) {
                switch declaration.arguments[level].operand {
                case .empty, .replaceWithRight, .unarySign(plus: true):
                    // 分隔符可在下一物理行，检查点仅保留候选值，见到 => 前不能启用功能。
                    declaration.arguments[level].operand = .bareword(
                        featureValue(
                            named: literal,
                            readsWarningCategories: declaration.action.readsWarningCategories
                        )
                    )
                    return true
                default:
                    break
                }
            }
            declaration.arguments[level].receive(.unknown)
        }
        return true
    }

    /// 业务作用：在当前词法块内更新影响子程序原型及替换定界符的语法开关。
    /// 参数说明:
    /// - selection: 当前词法块生效的功能集。
    /// 返回：为后续代码保存功能配置；状态不变时沿用当前作用域。
    private mutating func selectFeatures(_ selection: Features) {
        if selection != features, preserveScope() {
            features = selection
        }
    }

    /// 业务作用：在 pragma 的当前声明边界提交源码编码，明确空导入仍保留原语境。
    /// 参数说明:
    /// - literal: 当前有效词元的原字节。
    /// - token: 词元样式，用于区分数值、标量和引用。
    /// - quote: 当前引用片段的正文和闭合边界。
    /// - quotedScalar: 完整还原的静态引用内容，动态或不完整时为空。
    /// - isValueName: 已识别的裸名称或紧随包限定符的名称成分。
    /// - followedByQualifier: 当前名称之后仍有包限定符时为真。
    /// - scannedAngleOperand: 当前词元是已确认的句柄读取或文件名模式首段。
    /// 返回：完整声明生效后，后续花括号标量依照当前 UTF-8 规则判断句柄身份。
    private mutating func consumeUTF8Pragma(
        _ literal: ArraySlice<UInt8>,
        token: SyntaxToken?,
        quote: PerlQuotedFragment?,
        quotedScalar: Name?,
        isValueName: Bool,
        followedByQualifier: Bool,
        scannedAngleOperand: Bool
    ) {
        guard let first = literal.first else {
            return
        }
        let index = utf8Pragmas.count - 1
        let isPunctuation = token == nil && literal.count == 1
        let sameBlock = braceDepth == utf8Pragmas[index].braceDepth
        let sameBrackets = bracketDepth == utf8Pragmas[index].bracketDepth
        let sameLevel =
            sameBlock && sameBrackets && parenthesisDepth == utf8Pragmas[index].parenthesisDepth
        if isPunctuation, sameBlock, first == 125 || first == 59 && sameLevel {
            var pragma = utf8Pragmas.removeLast()
            // 到达完整声明边界才切换作用域。编译期选中的空列表会省略 import 或 unimport。
            if sameLevel, sourceUsesUTF8 != pragma.enabled, !pragma.arguments.suppressesCall(),
                preserveScope()
            {
                sourceUsesUTF8 = pragma.enabled
            }
            return
        }
        // 下标和嵌套代码块的内容不能充当外层折叠条件或推进参数分隔。
        guard sameBlock, sameBrackets, !featureArgumentBudgetExceeded else {
            return
        }
        if token?.nativeStyle == 30, let quote {
            // 闭合后才知道 qw 是空列表、字面标量还是含多个条目的列表。
            utf8Pragmas[index].wordList.appendWords(
                Self.featureWords(in: literal, quote: quote, numericWarnings: numericWarnings)
            )
            if quote.endsLiteral {
                let words = utf8Pragmas[index].wordList
                utf8Pragmas[index].wordList = .empty
                let value: PerlUTF8Arguments.Value
                if words.form.isEmpty {
                    value = .empty
                }
                else if let truth = words.last?.isTruthy {
                    value =
                        words.form == .literalScalar
                        ? .constant(truth: truth, negativeTruth: words.last?.negativeTruth)
                        : .literalList(lastTruth: truth)
                }
                else {
                    value = .dynamic
                }
                utf8Pragmas[index].arguments.receive(value)
            }
        }
        else if token?.kind == .string {
            if quote?.endsLiteral != false {
                let value =
                    quotedScalar.map {
                        PerlUTF8Arguments.Value.constant(
                            truth: Self.isTruthyString($0),
                            negativeTruth: Self.stringNegation($0[...], numericWarnings: numericWarnings)
                        )
                    } ?? .dynamic
                utf8Pragmas[index].arguments.receive(value)
            }
        }
        else if token?.kind == .number {
            let value =
                Self.numericTruth(in: literal).map {
                    PerlUTF8Arguments.Value.constant(truth: $0, negativeTruth: .truth($0))
                } ?? .dynamic
            utf8Pragmas[index].arguments.receive(value)
        }
        else if isPunctuation, first == 91 || first == 123 {
            utf8Pragmas[index].arguments.receive(.dynamic, subscriptOpening: first)
        }
        else if token?.nativeStyle == 12 || scannedAngleOperand {
            utf8Pragmas[index].arguments.receive(.dynamic, isScalarName: token?.nativeStyle == 12)
        }
        else {
            let binding = utf8CallBinding(for: literal, followedByQualifier: followedByQualifier)
            utf8Pragmas[index].arguments.consumeOperator(
                literal,
                isValueName: isValueName,
                isCoreNegation: isCoreNegationName(literal),
                binding: binding
            )
        }
        if utf8Pragmas[index].retainedCount + (featureImports.last?.retainedCount ?? 0)
            > Self.featureArgumentLimit
        {
            // 缺失的分组可能反转后续着色，不发布超出暂存限额的结果。
            featureArgumentBudgetExceeded = true
        }
    }

    /// 业务作用：复用当前包和词法原型，区分省略括号的一元调用与向右接收列表的调用。
    /// 参数说明:
    /// - word: 候选名称的原字节。
    /// - followedByQualifier: 名称后仍需读取包限定符时为真。
    /// 返回：已确认的调用绑定，方法、变量和未解析的包名保留动态操作数身份。
    private func utf8CallBinding(for word: ArraySlice<UInt8>, followedByQualifier: Bool) -> PerlCallBinding? {
        guard !followedByQualifier, let first = word.first, SyntaxEngine.isWord(first),
            tail != .variableName, tail != .methodName
        else {
            return nil
        }
        if case .qualifiedName(let prefix, forPrint: false) = tail {
            guard let name = Self.qualifiedName(word, after: prefix, isPackage: false) else {
                return nil
            }
            if prefix?.elementsEqual("CORE".utf8) != true {
                return packagePrototype(named: name)?.binding
            }
        }
        else if tail != .coreQualifier, let prototype = barePrototype(named: word) {
            return prototype.binding
        }
        // 内置一元及列表运算分别采用自身语法，同名普通包调用仍以实际声明为准。
        switch word.count <= 9 ? String(decoding: word, as: UTF8.self) : "" {
        case "abs", "chomp", "chop", "chr", "cos", "defined", "delete", "each", "exists", "exp", "fc",
            "gmtime", "hex", "int", "keys", "lc", "lcfirst", "length", "localtime", "log", "oct", "ord",
            "pop", "pos", "prototype", "quotemeta", "rand", "ref", "scalar", "shift", "sin", "sqrt", "srand",
            "study", "uc", "ucfirst", "values":
            return .unary
        case "atan2", "index", "join", "pack", "push", "reverse", "rindex", "splice", "split", "sprintf",
            "substr", "unpack", "unshift", "vec":
            return .list
        case "grep", "map":
            return .blockList
        case "sort":
            return .sortList
        default:
            return nil
        }
    }

    /// 业务作用：将 numeric 警告语境保存在当前词法块，控制可能产生警告的折叠。
    /// 参数说明:
    /// - selection: 当前声明可确定的数值警告语境。
    /// 返回：更新当前块语境，容量不足时保留仍可恢复的外层状态。
    private mutating func selectNumericWarnings(_ selection: NumericWarnings) {
        if selection != numericWarnings, preserveScope() {
            numericWarnings = selection
        }
    }

    /// 业务作用：确认限定取反的真实包归属，避免把方法及显式子程序调用折叠为运算符。
    /// 参数说明:
    /// - word: 当前限定名的末段原字节。
    /// 返回：词元在运算符语境中确实属于 CORE::not 时为真。
    private func isCoreNegationName(_ word: ArraySlice<UInt8>) -> Bool {
        guard word.elementsEqual("not".utf8) else {
            return false
        }
        if case .qualifiedName(let package, forPrint: false) = tail {
            return package?.elementsEqual("CORE".utf8) == true
        }
        return tail == .coreQualifier
    }

    /// 业务作用：为作用域内的首个包或语法变更保存外层状态。
    /// 参数说明: 无。
    /// 返回：变更可以安全应用时为真；超出保存预算时保留当前状态。
    private mutating func preserveScope() -> Bool {
        if braceDepth > 0, lexicalScopes.last?.depth != braceDepth {
            // 同层多条声明都必须还原到进入该块时的状态。
            guard lexicalScopes.count < 4096 else {
                return false
            }
            lexicalScopes.append(
                LexicalScope(
                    depth: braceDepth,
                    package: currentPackage,
                    features: features,
                    sourceUsesUTF8: sourceUsesUTF8,
                    numericWarnings: numericWarnings
                )
            )
        }
        return true
    }

    /// 业务作用：保留命名声明在分号或函数体边界处的身份。
    /// 参数说明: 无。
    /// 返回：已读完的声明，其他词元无声明。
    private var declaredSubroutine: Subroutine? {
        switch tail {
        case .subName(let declared), .subAttributeName(let declared, _):
            return declared
        default:
            return nil
        }
    }

    /// 业务作用：在前置声明或函数体闭合后登记词法及包级原型。
    /// 参数说明:
    /// - subroutine: 已到达有效结束边界的子程序声明。
    /// - isDefinition: 函数体实际闭合时为真；仅有分号的声明可保留既有原型。
    /// 返回：按实际生效的声明更新后续裸名称的解释。
    private mutating func registerPrototype(of subroutine: Subroutine, isDefinition: Bool) {
        if let name = subroutine.name {
            let prototype = SubroutinePrototype(
                binding: subroutine.binding,
                isDefined: isDefinition
            )
            if let alias = subroutine.alias {
                // 别名固定指向声明包；后续切包或同名包定义不会改变它的目标。
                setLexicalBinding(alias.name, depth: alias.depth, target: .package(name))
            }
            if let depth = subroutine.lexicalDepth {
                // 前置声明不能覆盖已定义的词法子程序；新作用域的声明仍可遮盖外层绑定。
                if !isDefinition, let previous = lexicalSubroutines[name], previous.depth == depth,
                    case .prototype(let prototype) = previous.target, prototype.isDefined
                {
                    return
                }
                setLexicalBinding(
                    name,
                    depth: depth,
                    target: .prototype(prototype)
                )
            }
            else {
                let previous = packagePrototype(named: name)
                // 尚未定义的包子程序采用最新的前置声明，无原型声明也可清除先前的显式原型。
                if isDefinition || previous?.isDefined != true {
                    publishPackagePrototype(prototype, named: name)
                }
            }
        }
    }

    /// 业务作用：以统一的包符号身份查找空原型、常量或可接收参数的子程序。
    /// 参数说明:
    /// - name: 含包前缀的实际名称。
    /// 返回：当前生效的原型信息；名称未登记时为空。
    private func packagePrototype(named name: Name) -> SubroutinePrototype? {
        nullaryPackagePrototypes[name] ?? argumentPackagePrototypes[name]
    }

    /// 业务作用：为两类包符号独立分配容量，保留重定义后的唯一解释。
    /// 参数说明:
    /// - prototype: 已确认生效的包原型。
    /// - name: 含包前缀的实际名称。
    /// 返回：容量可用时登记原型；超出独立容量时记录停止发布的原因。
    private mutating func publishPackagePrototype(_ prototype: SubroutinePrototype, named name: Name) {
        if prototype.binding == .nullary {
            guard nullaryPackagePrototypes[name] != nil || nullaryPackagePrototypes.count < 4096 else {
                packagePrototypeBudgetExceeded = true
                return
            }
            argumentPackagePrototypes.removeValue(forKey: name)
            nullaryPackagePrototypes[name] = prototype
        }
        else {
            guard argumentPackagePrototypes[name] != nil || argumentPackagePrototypes.count < 4096 else {
                packagePrototypeBudgetExceeded = true
                return
            }
            nullaryPackagePrototypes.removeValue(forKey: name)
            argumentPackagePrototypes[name] = prototype
        }
    }

    /// 业务作用：登记词法子程序或包别名，并保存其遮盖前的绑定。
    /// 参数说明:
    /// - name: 词法子程序未限定的原始名称。
    /// - depth: 该声明所属的词法块深度。
    /// - target: 自有的原型身份或声明时固定的包级名称。
    /// 返回：后续裸名称使用该声明，退出所属块时恢复此前的绑定。
    private mutating func setLexicalBinding(_ name: Name, depth: Int, target: LexicalTarget) {
        let previous = lexicalSubroutines[name]
        if previous?.depth != depth {
            // 同一作用域的重声明复用原恢复点。有参数的绑定也必须保留，才能遮盖外层空原型。
            guard lexicalBindingCount < 4096 else {
                return
            }
            if lexicalBindingScopes.last?.depth != depth {
                lexicalBindingScopes.append(LexicalBindingScope(depth: depth))
            }
            let index = lexicalBindingScopes.count - 1
            lexicalBindingScopes[index].previous.updateValue(previous, forKey: name)
            lexicalBindingCount += 1
        }
        lexicalSubroutines[name] = LexicalBinding(depth: depth, target: target)
    }

    /// 业务作用：定位当前可展开的常量列表，跳过嵌套引用和普通实参。
    /// 参数说明: 无。
    /// 返回：当前活动哈希下标，无法归属时为空。
    private var constantListIndex: Int? {
        guard let hash = constantHashes.last, hash.braceDepth == braceDepth,
            hash.parenthesisDepth + hash.elements.count - 1 == parenthesisDepth,
            hash.bracketDepth == bracketDepth
        else {
            return nil
        }
        return constantHashes.count - 1
    }

    /// 业务作用：区分可展开的常量键值列表和只占一个位置的表达式，保留当前分组的绑定范围。
    /// 参数说明:
    /// - bytes: 当前物理片段的原字节。
    /// - start: 词元的原字节起点。
    /// - end: 词元的排他终点。
    /// - token: 已确认的呈现词元。
    /// - quote: 扫描器已确认的引用片段及其完整定界信息。
    /// - followedByQualifier: 当前名称后紧接包限定符时为真，不能按独立运算符处理。
    /// 返回：已处理词组或表达式内部的分隔符时为真，其余词元仍参与常规结构扫描。
    private mutating func consumeConstantListToken(
        in bytes: [UInt8],
        from start: Int,
        to end: Int,
        token: SyntaxToken?,
        quote: PerlQuotedFragment?,
        followedByQualifier: Bool
    ) -> Bool {
        guard let hash = constantListIndex, let element = constantHashes[hash].elements.last else {
            return false
        }
        let level = constantHashes[hash].elements.count - 1
        let first = bytes[start]
        let arrow = token == nil && first == 61 && end - start == 2 && bytes[start + 1] == 62
        let separator = arrow || token == nil && first == 44
        if element == .pendingNegation {
            // 空白和注释不能决定 not 的身份。胖逗号确认裸键，显式参数则止于对应右括号。
            let bounded = arrow || token == nil && first == 40
            constantHashes[hash].elements[level] = bounded ? .scalar : .listExpression
        }
        else if case .pendingCall(let position) = element {
            if position == .acceptsBlock, token == nil, first == 123 {
                // 首位 & 接收独立代码块。保留当前哈希位置，块后没有其它实参时逗号仍分隔外层键值。
                constantHashes[hash].elements[level] = .pendingCall(.afterBlock)
                return false
            }
            // 名称后的方法箭头和二元运算作用在调用结果上，不改变后面独立键的归属。
            let startsList = PerlOperandScanner.startsListArgument(
                in: bytes,
                from: start,
                to: end,
                token: token,
                followedByQualifier: followedByQualifier,
                position: position
            )
            constantHashes[hash].elements[level] = startsList ? .listExpression : .scalar
        }
        if constantHashes[hash].elements[level] == .listExpression {
            // 裸 not 或无括号调用中的逗号和词组不再产生外层键值，嵌套结构仍须扫描到本组结束。
            if separator {
                tail = .other
                return true
            }
            return false
        }
        if separator || token == nil && (first == 41 || first == 125 || first == 40 && element == .start) {
            return false
        }
        if token?.nativeStyle == 30, let quote {
            if quote.startsLiteral, element == .start {
                constantHashes[hash].elements[level] = .expanded(
                    wasKey: constantHashes[hash].expectsKey,
                    keyCount: constantHashes[hash].keys.count,
                    exceededBudget: constantHashes[hash].keyBudgetExceeded
                )
                consumeConstantWords(in: bytes, quote: quote, at: hash)
                return true
            }
            if !quote.startsLiteral, case .expanded = element {
                consumeConstantWords(in: bytes, quote: quote, at: hash)
                return true
            }
        }
        if case .expanded(let wasKey, let keyCount, let exceededBudget) = element {
            // 分组后继续求值时，整项是一个表达式，需撤回此前按独立列表推导的键值位置。
            let removed = constantHashes[hash].keys.count - keyCount
            for _ in 0..<removed {
                let name = constantHashes[hash].keys.removeLast()
                constantHashes[hash].keySet.remove(name)
            }
            stagedConstantKeyCount -= removed
            constantHashes[hash].keyBudgetExceeded = exceededBudget
            constantHashes[hash].expectsKey = wasKey
        }
        // 变量、方法和普通包名中的同名词不能充当内置否定。包调用的参数边界由实际生效的原型确定。
        if token?.kind != .string, bytes[start..<end].elementsEqual("not".utf8),
            expectsImportOperand || tail == .coreQualifier, !followedByQualifier
        {
            constantHashes[hash].elements[level] = .pendingNegation
        }
        else {
            constantHashes[hash].elements[level] = .scalar
        }
        return false
    }

    /// 业务作用：按 Perl 空白展开 qw，维持常量哈希在续行中的实际键值位置。
    /// 参数说明:
    /// - bytes: 当前物理行的原字节。
    /// - quote: 扫描器确认的词组正文范围及定界符。
    /// - hash: 当前常量哈希下标。
    /// 返回：登记可静态确认的键，其它词条仍参与键值计数。
    private mutating func consumeConstantWords(in bytes: [UInt8], quote: PerlQuotedFragment, at hash: Int) {
        for word in bytes[quote.body].split(whereSeparator: Self.isWhitespace) {
            if constantHashes[hash].expectsKey, word.count <= 512 {
                let name = quote.unescape(word)
                if name.count <= 256, let first = name.first, SyntaxEngine.isWord(first),
                    name.allSatisfy({ SyntaxEngine.isWord($0) || (48...57).contains($0) })
                {
                    collectConstantKey(name, at: hash)
                }
            }
            constantHashes[hash].expectsKey.toggle()
        }
        tail = .operand
    }

    /// 业务作用：结束当前列表项，只让尚未展开的标量占用一个键值位置。
    /// 参数说明:
    /// - hash: 当前常量哈希下标。
    /// 返回：补齐可确认的键，并准备接收同层的下一个元素。
    private mutating func finishConstantListElement(at hash: Int) {
        let level = constantHashes[hash].elements.count - 1
        let element = constantHashes[hash].elements[level]
        if element == .scalar || element == .listExpression {
            // 表达式内部的末尾名称不代表独立常量，离开本组时只结算外层的当前位置。
            if element == .scalar, constantHashes[hash].expectsKey, case .constantName(let name) = tail {
                collectConstantKey(name, at: hash)
            }
            constantHashes[hash].expectsKey.toggle()
        }
        constantHashes[hash].elements[level] = .start
    }

    /// 业务作用：按符号身份为字面键分配容量，并保存分组回退所需的首次出现顺序。
    /// 参数说明:
    /// - name: 已确认的原始字面键。
    /// - hash: 当前常量哈希下标。
    /// 返回：登记唯一的键；超出容量时保留当前分组的超额状态。
    private mutating func collectConstantKey(_ name: Name, at hash: Int) {
        guard !constantHashes[hash].keySet.contains(name) else {
            return
        }
        // 每个哈希单独去重。外层暂存的同名键还未定义，内层仍可登记它。
        guard constantHashes[hash].keys.count < 4096, stagedConstantKeyCount < Self.constantStagingLimit
        else {
            constantHashes[hash].keyBudgetExceeded = true
            return
        }
        constantHashes[hash].keySet.insert(name)
        constantHashes[hash].keys.append(name)
        stagedConstantKeyCount += 1
    }

    /// 业务作用：在当前容器中确认逗号跨过的常量键及后续参数语境。
    /// 参数说明: 无。
    /// 返回：记录已确认的名称，并进入当前位置对应的下一参数语境。
    private mutating func consumeConstantSeparator() {
        if let hash = constantListIndex {
            finishConstantListElement(at: hash)
            tail = constantHashes[hash].expectsKey ? .constantHashKey : .other
            return
        }
        if case .constantName(let name) = tail {
            stageConstant(name)
        }
        tail = .other
    }

    /// 业务作用：保留已确认的常量名，值表达式仍使用导入前的包符号。
    /// 参数说明:
    /// - name: 定界符之后确认的原字节名称。
    /// 返回：在作用域和容量可确认时保留名称，等到整条导入结束再生效。
    private mutating func stageConstant(_ name: Name) {
        guard let owner = constantImports.last?.package else {
            return
        }
        let index = constantImports.count - 1
        let qualified = owner + [58, 58] + name
        guard !constantImports[index].names.contains(qualified) else {
            return
        }
        // 等到语句完整再按实际包符号分配原型容量；暂存键只受自身导入及暂存空间约束。
        guard constantImports[index].names.count < 4096, stagedConstantKeyCount < Self.constantStagingLimit
        else {
            packagePrototypeBudgetExceeded = true
            return
        }
        constantImports[index].names.insert(qualified)
        stagedConstantKeyCount += 1
    }

    /// 业务作用：在导入语句的实际结束边界发布常量原型，跳过值表达式内部的分号或花括号。
    /// 参数说明: 无。
    /// 返回：若语句闭合，常量替换对应包符号并供后续调用使用。
    private mutating func finishConstantImport() {
        guard let declaration = constantImports.last, declaration.braceDepth == braceDepth,
            declaration.parenthesisDepth == parenthesisDepth, declaration.bracketDepth == bracketDepth
        else {
            return
        }
        constantImports.removeLast()
        stagedConstantKeyCount -= declaration.names.count
        // 只有完整导入能替换旧子程序。值表达式里的调用在此前使用原符号。
        for name in declaration.names {
            publishPackagePrototype(
                SubroutinePrototype(
                    binding: .nullary,
                    isDefined: true
                ),
                named: name
            )
        }
    }

    /// 业务作用：识别 use VERSION 选择的签名和点号位运算语法，未确认的版本继续按普通词元读取。
    /// 参数说明:
    /// - bytes: 当前物理片段的原字节。
    /// - start: use 后第一个有效词元的位置。
    /// 返回：版本选择的功能及是否开启警告，未读到完整版本时为空。
    private static func versionDefaults(in bytes: [UInt8], startingAt start: Int)
        -> (features: Features, enablesWarnings: Bool)?
    {
        guard let end = versionEnd(in: bytes, at: start) else {
            return nil
        }
        let dotted = bytes[start] == 118
        let first = dotted ? start + 1 : start
        return featureBundle(bytes[first..<end], dotted: dotted)
    }

    /// 业务作用：在有界原文中确认十进制和 v 字符串版本范围。
    /// 参数说明:
    /// - bytes: 当前物理片段。
    /// - start: 字面版本候选起点。
    /// 返回：完整版本的排他终点，超出容量或并非版本时为空。
    private static func versionEnd(in bytes: [UInt8], at start: Int) -> Int? {
        let first = bytes[start] == 118 ? start + 1 : start
        guard first < bytes.count, (48...57).contains(bytes[first]) else {
            return nil
        }
        var end = first + 1
        while end < bytes.count, end - first < 32,
            NativeBasicCharacters.isDecimal(bytes[end]) || bytes[end] == 95
        {
            end += 1
        }
        guard
            end == bytes.count || [34, 35, 39, 40, 59, 123].contains(bytes[end])
                || NativeBasicCharacters.isSpace(bytes[end])
        else {
            return nil
        }
        return end
    }

    /// 业务作用：按 Perl 主次版本确定预设功能集，区分分段版本与十进制版本。
    /// 参数说明:
    /// - version: 无引号的有界版本字节。
    /// - dotted: 使用分段形式时为真；十进制形式的次版本占小数点后三位。
    /// 返回：版本集启用的词法功能和默认警告，缺少有效版本成分时为空。
    private static func featureBundle(_ version: ArraySlice<UInt8>, dotted: Bool)
        -> (features: Features, enablesWarnings: Bool)?
    {
        guard version.count <= 32 else {
            return nil
        }
        let digitsAndSeparators = version.filter {
            $0 != 95
        }
        let parts = digitsAndSeparators.split(separator: 46, omittingEmptySubsequences: false)
        guard parts.count >= 2, (dotted || parts.count == 2),
            let major = Int(String(decoding: parts[0], as: UTF8.self))
        else {
            return nil
        }
        var minorBytes = Name(dotted ? parts[1] : parts[1].prefix(3))
        if !dotted, minorBytes.count < 3 {
            minorBytes.append(contentsOf: repeatElement(48, count: 3 - minorBytes.count))
        }
        guard let minor = Int(String(decoding: minorBytes, as: UTF8.self)) else {
            return nil
        }
        if major > 5 || major == 5 && minor >= 36 {
            return ([.signatures, .bitwise], true)
        }
        return (major == 5 && minor >= 28 ? .bitwise : [], major == 5 && minor >= 35)
    }

    /// 业务作用：逐词读取当前 qw 片段，保留长列表末端的功能名和标量真假。
    /// 参数说明:
    /// - literal: 当前词组片段的原字节。
    /// - quote: 扫描器已确认的正文范围及定界符。
    /// - numericWarnings: UTF-8 实参的当前数值警告状态，未提供时不额外计算词条取负。
    /// - readsWarningCategories: 词条属于 warnings 类别列表时为真。
    /// 返回：当前片段可确认的功能名及末项标量，空白片段不占实参位置。
    private static func featureWords(
        in literal: ArraySlice<UInt8>,
        quote: PerlQuotedFragment,
        numericWarnings: NumericWarnings? = nil,
        readsWarningCategories: Bool = false
    ) -> FeatureValue {
        // 逐个读取词条，沿用物理行的统一预算。长列表中后面的有效功能名仍可生效。
        var result = FeatureValue.empty
        var start = quote.body.lowerBound
        while start < quote.body.upperBound {
            if isWhitespace(literal[start]) {
                start += 1
                continue
            }
            var end = start + 1
            while end < quote.body.upperBound, !isWhitespace(literal[end]) {
                end += 1
            }
            if end - start <= 1024 {
                let decoded = quote.unescape(literal[start..<end])
                var word = featureValue(named: decoded[...], readsWarningCategories: readsWarningCategories)
                if let numericWarnings {
                    word.last?.negativeTruth = stringNegation(decoded[...], numericWarnings: numericWarnings)
                }
                result.appendWords(word)
            }
            else {
                result.appendWords(FeatureValue(last: FeatureScalar(features: [], isTruthy: true)))
            }
            start = end
        }
        return result
    }

    /// 业务作用：按 Perl 的字符串取负规则确认值，保留可能发出数值警告的运行时表达式。
    /// 参数说明:
    /// - bytes: 完整还原后的字符串原字节。
    /// - numericWarnings: 当前词法作用域的数值警告语境。
    /// 返回：可确定的真假及额外一层取负语义，可能产生警告的转换为空。
    private static func stringNegation(_ bytes: ArraySlice<UInt8>, numericWarnings: NumericWarnings)
        -> PerlUTF8Arguments.Negation?
    {
        if bytes.elementsEqual("0 but true".utf8) {
            return .truth(false)
        }
        if let first = bytes.first, (65...90).contains(first) || (97...122).contains(first) || first == 95 {
            // Perl 对字母或下划线开头的字符串加负号，原串的非空结果保持为真。
            return .truth(true)
        }
        let leftTrimmed = bytes.drop(while: Self.isWhitespace)
        let trimmed =
            leftTrimmed.lastIndex(where: { !isWhitespace($0) }).map { leftTrimmed[...$0] }
            ?? leftTrimmed[leftTrimmed.endIndex...]
        let numberEnd = decimalPrefixEnd(in: trimmed)
        let complete = numberEnd == trimmed.endIndex
        let decimal = numberEnd.flatMap {
            Double(String(decoding: trimmed[..<$0], as: UTF8.self))
        }
        if bytes.first == 43 {
            // 前导 + 直接改成字符串负号，即使 +0 的结果也是真值。后续取负才转换为数值零。
            return complete && decimal == 0 ? .negativeZeroString : .truth(true)
        }
        if complete, let decimal {
            return .truth(decimal != 0)
        }
        let unsigned = trimmed.first == 43 || trimmed.first == 45 ? trimmed.dropFirst() : trimmed
        let lower = unsigned.map(NativeBasicCharacters.lowercase)
        if lower.elementsEqual("inf".utf8) || lower.elementsEqual("infinity".utf8)
            || lower.elementsEqual("nan".utf8)
            || bytes.first == 45
        {
            // 非数字负号串翻转为加号串，无穷和 NaN 的数值结果也是真。
            return .truth(true)
        }
        guard numericWarnings == .disabled else {
            return nil
        }
        // 关闭 numeric 后，Perl 可以折叠有后缀的数字和没有数字前缀的零值。
        return .truth(lower.starts(with: "inf".utf8) || lower.starts(with: "nan".utf8) || (decimal ?? 0) != 0)
    }

    /// 业务作用：识别字符串数值转换可读取的十进制前缀，保留不完整指数后的有效尾数。
    /// 参数说明:
    /// - bytes: 去掉首尾 Perl 空白的静态字符串原字节。
    /// 返回：有效数字的排他终点，没有任何数位时为空。
    private static func decimalPrefixEnd(in bytes: ArraySlice<UInt8>) -> Int? {
        var end = bytes.startIndex
        if bytes.first == 43 || bytes.first == 45 {
            end += 1
        }
        let integral = end
        while end < bytes.endIndex, NativeBasicCharacters.isDecimal(bytes[end]) {
            end += 1
        }
        let hasIntegral = end > integral
        if end < bytes.endIndex, bytes[end] == 46 {
            end += 1
            let fractional = end
            while end < bytes.endIndex, NativeBasicCharacters.isDecimal(bytes[end]) {
                end += 1
            }
            guard hasIntegral || end > fractional else {
                return nil
            }
        }
        else if !hasIntegral {
            return nil
        }
        if end < bytes.endIndex, bytes[end] == 69 || bytes[end] == 101 {
            let mantissaEnd = end
            end += 1
            if end < bytes.endIndex, bytes[end] == 43 || bytes[end] == 45 {
                end += 1
            }
            let exponent = end
            while end < bytes.endIndex, NativeBasicCharacters.isDecimal(bytes[end]) {
                end += 1
            }
            if end == exponent {
                return mantissaEnd
            }
        }
        return end
    }

    /// 业务作用：只按数字本身判断 Perl 短路条件，字符串仍按各自的真假规则处理。
    /// 参数说明:
    /// - literal: 当前未加引号的数值词元。
    /// 返回：数值为零时为假，非零时为真，不能确认的表达式为空。
    private static func numericTruth(in literal: ArraySlice<UInt8>) -> Bool? {
        let digits = literal.filter {
            $0 != 95
        }
        if digits.count > 1, digits[0] == 48 {
            let prefix = NativeBasicCharacters.lowercase(digits[1])
            switch prefix {
            case 98:
                return basedNumberTruth(in: digits.dropFirst(2), bits: 1)
            case 111:
                return basedNumberTruth(in: digits.dropFirst(2), bits: 3)
            case 120:
                return basedNumberTruth(in: digits.dropFirst(2), bits: 4)
            case 48...55 where digits.contains(112) || digits.contains(80):
                // 旧式八进制以单个零开头，也可带二进制指数。
                return basedNumberTruth(in: digits.dropFirst(), bits: 3)
            default:
                break
            }
        }
        // 十进制直接按浮点值判断，避免把 0e2 或下溢到零的值判为真。
        guard let number = Double(String(decoding: digits, as: UTF8.self)) else {
            return nil
        }
        return number != 0
    }

    /// 业务作用：按 Perl 的二进制浮点字面规则读取 p 后的有符号十进制指数。
    /// 参数说明:
    /// - suffix: 已去掉分隔符的指数部分，允许以正负号开头。
    /// 返回：保留首次超出正规指数范围的前缀，数位缺失或后续出现非数位时为空。
    private static func binaryExponent(_ suffix: ArraySlice<UInt8>) -> Int? {
        let negative = suffix.first == 45
        let digits = negative || suffix.first == 43 ? suffix.dropFirst() : suffix
        guard !digits.isEmpty else {
            return nil
        }
        let limit = negative ? -Double.leastNormalMagnitude.exponent : Double.greatestFiniteMagnitude.exponent
        var magnitude = 0
        for byte in digits {
            guard (48...57).contains(byte) else {
                return nil
            }
            // 首次越界的数位仍影响次正规数。余下数位只校验格式，不再累积，长指数也不会溢出。
            if magnitude <= limit {
                magnitude = magnitude * 10 + Int(byte - 48)
            }
        }
        return negative ? -magnitude : magnitude
    }

    /// 业务作用：判定 Perl 二、八、十六进制字面量，按实际保留的小数位折算二次幂。
    /// 参数说明:
    /// - body: 去掉进制前缀和分隔符的数字。
    /// - bits: 每位数字对应的二进制位数。
    /// 返回：合法字面值经浮点折算后的真假，缺失数位或格式不完整时为空。
    private static func basedNumberTruth(in body: ArraySlice<UInt8>, bits: Int) -> Bool? {
        let marker = body.firstIndex {
            $0 == 112 || $0 == 80
        }
        var exponent = 0
        if let marker {
            guard let power = binaryExponent(body[(marker + 1)...]) else {
                return nil
            }
            exponent = power
        }
        let precision = Double.significandBitCount + 1
        var usedBits = 0
        var nonzero = false
        var fraction = false
        var hasDigit = false
        for byte in body[..<(marker ?? body.endIndex)] {
            if byte == 46, !fraction, marker != nil {
                fraction = true
                continue
            }
            guard let digit = hexDigit(byte), digit < 1 << bits else {
                return nil
            }
            hasDigit = true
            if fraction {
                // Perl 在尾数边界只纳入末位的高位部分，后续小数位不再改变二次幂。
                if usedBits < precision {
                    usedBits += bits
                    let retained = usedBits > precision ? usedBits - precision : bits
                    exponent -= retained
                    nonzero = nonzero || digit >> (bits - retained) != 0
                }
            }
            else if nonzero || digit != 0 {
                if !nonzero {
                    // 首个非零整数位按四位数字去除前导零，后续数位按各自进制占用有效位。
                    usedBits = Int.bitWidth - digit.leadingZeroBitCount - 4
                    nonzero = true
                }
                usedBits += bits
            }
        }
        guard hasDigit else {
            return nil
        }
        // 先算二次幂再乘整数尾数。幂下溢后不能靠尾数放大，零乘无穷得到的 NaN 在 Perl 中也为真。
        return exponent > Double.greatestFiniteMagnitude.exponent
            || nonzero && exponent >= Double.leastNonzeroMagnitude.exponent
    }

    /// 业务作用：根据已还原的 Perl 字面值识别功能名及标量真假。
    /// 参数说明:
    /// - name: 完整静态值的原字节。
    /// - readsWarningCategories: 字面参数属于 warnings 声明时为真。
    /// 返回：当前声明下可确认的功能名或警告类别及短路条件。
    private static func featureValue(named name: ArraySlice<UInt8>, readsWarningCategories: Bool = false)
        -> FeatureValue
    {
        let mentioned: Features
        if !readsWarningCategories {
            mentioned = namedFeatures(name)
        }
        else if name.elementsEqual("numeric".utf8) || name.elementsEqual("all".utf8) {
            mentioned = .numericWarningCategory
        }
        else if name.elementsEqual("FATAL".utf8) || name.elementsEqual("NONFATAL".utf8) {
            mentioned = []
        }
        else {
            mentioned = .otherWarningCategory
        }
        let isTruthy = isTruthyString(name)
        return FeatureValue(features: mentioned, last: FeatureScalar(features: mentioned, isTruthy: isTruthy))
    }

    /// 业务作用：为静态导入条件共享 Perl 字符串真值，保留字符串与数字的语义区别。
    /// 参数说明:
    /// - bytes: 完整还原的字符串原字节。
    /// 返回：空串及单个 ASCII 零为假，其余字符串为真。
    private static func isTruthyString(_ bytes: some Collection<UInt8>) -> Bool {
        !bytes.isEmpty && !bytes.elementsEqual("0".utf8)
    }

    /// 业务作用：为功能参数和常量键还原双引号型字面的定界符与静态数值转义。
    /// 参数说明:
    /// - value: 已去掉定界符的参数字节。
    /// - quote: qq 的实际定界符；双引号字面为空。
    /// - forConstant: 登记常量时，要求非 ASCII 名称在 Perl 中已按 Unicode 解释。
    /// 返回：可静态确认的 UTF-8 字节；存在插值、非法转义或无法确认名称编码时为空。
    private static func decodeDoubleQuotedBytes(
        _ value: ArraySlice<UInt8>,
        quote: PerlQuotedFragment?,
        forConstant: Bool
    ) -> Name? {
        var decoded: Name = []
        var usesUnicode = false
        var hasHighByte = false
        var index = value.startIndex
        while index < value.endIndex {
            let byte = value[index]
            index += 1
            if byte != 92 {
                // 插值的实际内容取决于程序运行时的值，不能据此登记符号或切换词法功能。
                guard byte != 36, byte != 64 else {
                    return nil
                }
                usesUnicode = usesUnicode || byte >= 128
                decoded.append(byte)
                continue
            }
            if let delimiter = quote?.escapedDelimiter(in: value[index...]) {
                // 先由定界规则消费当前转义，避免把已还原的分隔符再次当成数值转义前缀。
                usesUnicode = usesUnicode || delimiter.count > 1
                decoded.append(contentsOf: delimiter)
                index += delimiter.count
                continue
            }
            let explicitUnicode = index < value.endIndex && value[index] == 78
            guard let scalar = numericEscapeScalar(in: value, at: &index) else {
                return nil
            }
            // 整个字面共享字符语义，后面的 Unicode 转义也能让前面的高位字节表示对应的字符。
            usesUnicode = usesUnicode || explicitUnicode || scalar.value > UInt8.max
            hasHighByte = hasHighByte || !scalar.isASCII
            decoded.append(contentsOf: scalar.utf8)
        }
        // 纯字节串里的高位转义可用来判断真假，但不能拼成同字节的 UTF-8 常量名。
        if forConstant, hasHighByte, !usesUnicode {
            return nil
        }
        return decoded
    }

    /// 业务作用：将双引号型字面中的十六进制、八进制和显式 U+ 码点转义还原为单个 Unicode 标量。
    /// 参数说明:
    /// - value: 当前字面的完整内部字节。
    /// - index: 反斜杠后的原字节位置，成功时推进到转义之后。
    /// 返回：可按原码点编码的标量；语法不完整、代理码点、越界值或符号名称均为空。
    private static func numericEscapeScalar(
        in value: ArraySlice<UInt8>,
        at index: inout Int
    ) -> Unicode.Scalar? {
        guard index < value.endIndex else {
            return nil
        }
        let marker = value[index]
        let codePoint = marker == 78
        let radix = marker == 120 || codePoint ? 16 : 8
        let prefixed = marker == 120 || marker == 111 || codePoint
        if prefixed {
            index += 1
        }
        let braced = prefixed && index < value.endIndex && value[index] == 123
        if braced {
            index += 1
            while index < value.endIndex, value[index] == 32 || value[index] == 9 {
                index += 1
            }
            if codePoint {
                // 字符名称可能由当前程序定义，只有显式 U+ 码点可独立还原。
                guard value[index...].starts(with: "U+".utf8) else {
                    return nil
                }
                index += 2
            }
        }
        else if marker == 111 || codePoint {
            return nil
        }
        var code = 0
        var digits = 0
        var previousWasUnderscore = false
        let limit = radix == 16 ? 2 : 3
        // 字面长度已经有界。按数值限制累积，可接受零填充且不会发生整数溢出。
        while index < value.endIndex, braced || digits < limit {
            let byte = value[index]
            if braced, byte == 95, !previousWasUnderscore {
                // 连续的下划线不能按完整数值解释，U+ 还要求最后一位是数字。
                previousWasUnderscore = true
                index += 1
                continue
            }
            guard let digit = hexDigit(byte), digit < radix else {
                break
            }
            code = code * radix + digit
            guard code <= 0x10_FFFF else {
                return nil
            }
            previousWasUnderscore = false
            digits += 1
            index += 1
        }
        guard digits > 0, !codePoint || !previousWasUnderscore else {
            return nil
        }
        if braced {
            // 十六进制和八进制数位结束后可跨过换页及物理行尾。数位前及 U+ 形式只接受横向空白。
            while index < value.endIndex,
                codePoint ? value[index] == 32 || value[index] == 9 : isWhitespace(value[index])
            {
                index += 1
            }
            guard index < value.endIndex, value[index] == 125 else {
                return nil
            }
            index += 1
        }
        return Unicode.Scalar(code)
    }

    /// 业务作用：解析 Perl 静态名称数值转义的 ASCII 数位。
    /// 参数说明:
    /// - byte: 数值转义中的候选字节。
    /// 返回：十六进制数位的值，其它字节为空。
    private static func hexDigit(_ byte: UInt8) -> Int? {
        switch byte {
        case 48...57: return Int(byte - 48)
        case 65...70: return Int(byte - 65) + 10
        case 97...102: return Int(byte - 97) + 10
        default: return nil
        }
    }

    /// 业务作用：用同一套定界及转义规则解析静态功能名和常量键，避免两处登记不同的名称。
    /// 参数说明:
    /// - literal: 当前物理片段的原字节，保留已经进入字面的实际行尾。
    /// - style: 词法编号，用于区别普通引号、反引号与自选定界符的 q 和 qq。
    /// - quote: 扫描器已经确认的引用正文和定界符。
    /// - forConstant: 对常量名施加 Unicode 名称约束，功能实参仍可按字节串判断真假。
    /// 返回：完整且可确认的字面字节，未闭合、超长、存在插值或无法静态判断时为空。
    private mutating func staticQuotedBytes(
        in literal: ArraySlice<UInt8>,
        style: UInt8?,
        quote: PerlQuotedFragment?,
        forConstant: Bool
    ) -> Name? {
        let limit = 1024
        guard let quote else {
            guard (2...limit).contains(literal.count), let first = literal.first,
                first == 34 || first == 39, literal.last == first
            else {
                return nil
            }
            let value = literal.dropFirst().dropLast()
            return first == 39
                ? Name(value) : Self.decodeDoubleQuotedBytes(value, quote: nil, forConstant: forConstant)
        }
        // 反引号的值取决于命令输出，不能用命令正文推断名称或真假。q 和 qq 仍可选用反引号作定界符。
        if style == nil, quote.opening == [96] {
            return nil
        }
        let value: ArraySlice<UInt8>
        if quote.startsLiteral && quote.endsLiteral {
            guard literal.count <= limit else {
                return nil
            }
            value = literal[quote.body]
        }
        else {
            if quote.startsLiteral {
                staticQuotePrefix = StaticQuotePrefix(remaining: limit)
            }
            // 以完整词元的原字节核算已有上限。放弃超长前缀后，续行不能单独成为静态名称。
            guard let remaining = staticQuotePrefix?.remaining, literal.count <= remaining else {
                staticQuotePrefix = nil
                return nil
            }
            staticQuotePrefix?.remaining -= literal.count
            staticQuotePrefix?.body.append(contentsOf: literal[quote.body])
            guard quote.endsLiteral, let prefix = staticQuotePrefix else {
                return nil
            }
            staticQuotePrefix = nil
            value = prefix.body[...]
        }
        if style == 26 || quote.opening == [39] && style == nil {
            return quote.unescape(value)
        }
        return Self.decodeDoubleQuotedBytes(value, quote: style == 27 ? quote : nil, forConstant: forConstant)
    }

    /// 业务作用：将 Perl 字面功能名或功能集映射到高亮需要的词法功能。
    /// 参数说明:
    /// - name: 单个未转义的 Perl 功能名。
    /// 返回：名称直接选择或由预设集包含的功能。
    private static func namedFeatures(_ name: ArraySlice<UInt8>) -> Features {
        if name.elementsEqual(":all".utf8) {
            return .all
        }
        if name.elementsEqual("extra_paired_delimiters".utf8) {
            return .extraPairedDelimiters
        }
        if name.elementsEqual("signatures".utf8) {
            return .signatures
        }
        if name.elementsEqual("bitwise".utf8) {
            return .bitwise
        }
        return name.first == 58 ? featureBundle(name.dropFirst(), dotted: true)?.features ?? [] : []
    }

    /// 业务作用：拼接已扫描的限定名，限制保存名称所需的空间和逐词元处理时间。
    /// 参数说明:
    /// - word: 紧接限定符的名称成分。
    /// - prefix: 已确认的左侧包名；为空时表示限定链不完整或超出预算。
    /// - isPackage: 当前名称是包时，折叠显式的根包前缀。
    /// 返回：完整且未超预算的名称；无法确认时为空，后续成分不单独当作完整包名。
    private static func qualifiedName(
        _ word: ArraySlice<UInt8>,
        after prefix: Name?,
        isPackage: Bool
    ) -> Name? {
        if isPackage, prefix == Self.rootPackage {
            return word.count <= 256 ? Name(word) : nil
        }
        let limit = isPackage ? 256 : 514
        guard let prefix, prefix.count + 2 + word.count <= limit else {
            return nil
        }
        return prefix + [58, 58] + word
    }

    /// 业务作用：按词法绑定和当前包解析裸调用，以区分左操作数与可接收参数的子程序。
    /// 参数说明:
    /// - word: 当前未限定的名称原字节。
    /// 返回：生效的词法或包原型，名称未知时为空。
    private func barePrototype(named word: ArraySlice<UInt8>) -> SubroutinePrototype? {
        guard word.count <= 256 else {
            return nil
        }
        if !lexicalSubroutines.isEmpty, let binding = lexicalSubroutines[Name(word)] {
            switch binding.target {
            case .prototype(let prototype):
                return prototype
            case .package(let name):
                return packagePrototype(named: name)
            }
        }
        guard !nullaryPackagePrototypes.isEmpty || !argumentPackagePrototypes.isEmpty,
            let name = Self.qualifiedName(word, after: currentPackage, isPackage: false)
        else {
            return nil
        }
        return packagePrototype(named: name)
    }

    /// 业务作用：应用已解析的子程序原型，区分左移操作数、单参数调用与接收右侧列表的调用。
    /// 参数说明:
    /// - prototype: 当前作用域中实际生效的原型。
    /// 返回：更新后续操作数语境，常量哈希中的列表调用等到下一个有效词元再确定参数边界。
    private mutating func consumeSubroutine(_ prototype: SubroutinePrototype) {
        tail = prototype.binding == .nullary ? .operand : .argumentTakingSubroutine
        // 只有当前层独立表达式才能开始新的列表调用，不能覆盖外层已确定的否定或调用范围。
        guard let position = prototype.binding.listStart, let hash = constantListIndex,
            constantHashes[hash].elements.last == .scalar
        else {
            return
        }
        let level = constantHashes[hash].elements.count - 1
        constantHashes[hash].elements[level] = .pendingCall(position)
    }

    /// 业务作用：解析未限定的子程序声明，保留已有词法前置声明或包别名的归属。
    /// 参数说明:
    /// - word: 声明名称的原字节。
    /// - scope: 普通声明、私有声明或包别名。
    /// 返回：用于记录原型和恢复词法绑定的声明身份。
    private func unqualifiedSubroutine(_ word: ArraySlice<UInt8>, scope: DeclarationScope) -> Subroutine {
        let qualified = Self.qualifiedName(word, after: currentPackage, isPackage: false)
        guard word.count <= 256 else {
            return Subroutine(name: scope == .package ? qualified : nil)
        }
        if scope == .lexical {
            return Subroutine(name: Name(word), lexicalDepth: braceDepth)
        }
        if scope == .alias {
            return Subroutine(name: qualified, alias: PackageAlias(name: Name(word), depth: braceDepth))
        }
        if !lexicalSubroutines.isEmpty, let binding = lexicalSubroutines[Name(word)] {
            switch binding.target {
            case .prototype:
                return Subroutine(name: Name(word), lexicalDepth: binding.depth)
            case .package(let name):
                return Subroutine(name: name)
            }
        }
        return Subroutine(name: qualified)
    }

    /// 业务作用：在已知词元边界区分变量、裸方法、已声明常量与可开启文件句柄的内置命令。
    /// 参数说明:
    /// - word: 当前完整名称的原字节。
    /// - attachedToPrefix: 名称紧随可能改变其解释的标点时为真。
    /// - isImportValueName: 导入或打印句柄后可独立作为操作数的非保留裸名称。
    /// - followedByQualifier: 同一名称后直接接有包限定符时为真。
    /// 返回：更新续行状态，不查询或执行 Perl 代码。
    private mutating func consumeWord(
        _ word: ArraySlice<UInt8>,
        attachedToPrefix: Bool,
        isImportValueName: Bool,
        followedByQualifier: Bool
    ) {
        switch tail {
        case .variableName, .methodName:
            tail = .operand
        case .fileHandleName:
            tail = .indirectHandle
        case _ where isPrintPrefix && followedByQualifier:
            let name = word.count <= 256 ? Name(word) : nil
            tail = .namePrefix(name, forPrint: true)
        case .qualifiedName(let prefix, let forPrint) where !forPrint || attachedToPrefix:
            let name = Self.qualifiedName(word, after: prefix, isPackage: followedByQualifier)
            if followedByQualifier {
                tail = .namePrefix(name, forPrint: forPrint)
            }
            else if let name, let prototype = packagePrototype(named: name) {
                consumeSubroutine(prototype)
            }
            else if forPrint, let last = word.last, (48...57).contains(last) {
                tail = .bareHandle
            }
            else if isReadingImport, !forPrint {
                tail = .operand
            }
            else {
                tail = .other
            }
        case .loopVariable:
            tail = .loopHead
        case .loopHead
        where word.elementsEqual("my".utf8) || word.elementsEqual("our".utf8)
            || word.elementsEqual("state".utf8):
            break
        case .useKeyword where word.elementsEqual("constant".utf8):
            if constantImports.count < 4096 {
                constantImports.append(
                    ConstantImport(
                        package: currentPackage,
                        braceDepth: braceDepth,
                        parenthesisDepth: parenthesisDepth,
                        bracketDepth: bracketDepth
                    )
                )
                tail = .constantKeyword
                acceptsModuleVersion = true
            }
            else {
                tail = .other
            }
        case _
        where (tail == .useKeyword || tail == .noKeyword)
            && !followedByQualifier && word.elementsEqual("utf8".utf8):
            // 词法声明结束时才切换源码规则，模块名、版本和参数都在原作用域内读取。
            let outerCount = utf8Pragmas.last?.retainedCount ?? 0
            guard outerCount + (featureImports.last?.retainedCount ?? 0) < Self.featureArgumentLimit else {
                featureArgumentBudgetExceeded = true
                return
            }
            utf8Pragmas.append(
                UTF8Pragma(
                    enabled: tail == .useKeyword,
                    braceDepth: braceDepth,
                    parenthesisDepth: parenthesisDepth,
                    bracketDepth: bracketDepth,
                    outerCount: outerCount
                )
            )
            tail = .other
            acceptsModuleVersion = true
        case _
        where (tail == .useKeyword || tail == .noKeyword)
            && !followedByQualifier
            && (word.elementsEqual("feature".utf8) || word.elementsEqual("experimental".utf8)
                || word.elementsEqual("warnings".utf8)):
            let action: FeatureImportAction
            if word.elementsEqual("warnings".utf8) {
                action = .warnings(enabled: tail == .useKeyword)
            }
            else if tail == .useKeyword {
                action = .enable
            }
            else {
                action = word.elementsEqual("feature".utf8) ? .disableFeatures : .disableExperimental
            }
            // 嵌套实参可再声明功能，超过暂存容量时不能按缺失的外层语境发布样式。
            let outerCount = featureImports.last?.retainedCount ?? 0
            guard outerCount + (utf8Pragmas.last?.retainedCount ?? 0) < Self.featureArgumentLimit else {
                featureArgumentBudgetExceeded = true
                return
            }
            featureImports.append(
                FeatureImport(
                    action: action,
                    braceDepth: braceDepth,
                    bracketDepth: bracketDepth,
                    outerCount: outerCount
                )
            )
            tail = .other
            acceptsModuleVersion = true
        case _ where (tail == .constantKeyword || tail == .constantHashKey) && word.count <= 256:
            tail = .constantName(Name(word))
        case .packageKeyword:
            let name = word.count <= 256 ? Name(word) : nil
            tail = .packageName(name)
        case .packageQualifier(let prefix):
            tail = .packageName(Self.qualifiedName(word, after: prefix, isPackage: true))
        case .packageName
        where word.first == 118 && word.count > 1 && word.dropFirst().allSatisfy({ (48...57).contains($0) }):
            break
        case .subKeyword(let scope):
            if followedByQualifier {
                tail = .subNamePrefix(word.count <= 256 ? Name(word) : nil)
            }
            else {
                tail = .subName(unqualifiedSubroutine(word, scope: scope))
            }
        case .subQualifier(let prefix):
            let name = Self.qualifiedName(word, after: prefix, isPackage: followedByQualifier)
            tail = followedByQualifier ? .subNamePrefix(name) : .subName(Subroutine(name: name))
        case .subAttribute(let subroutine), .subAttributeName(let subroutine, _):
            tail = .subAttributeName(subroutine, isPrototype: word.elementsEqual("prototype".utf8))
        default:
            if followedByQualifier {
                // 已确认的包名先于命令词解释，CORE 保留专用的内置命令入口。
                if !attachedToPrefix, word.elementsEqual("CORE".utf8) {
                    tail = .coreName
                }
                else {
                    let name = word.count <= 256 ? Name(word) : nil
                    tail = .namePrefix(name, forPrint: false)
                }
                return
            }
            // 仅比较本词元，已扫描的限定符决定名称能否取得内置命令的身份。
            if tail == .coreQualifier || !attachedToPrefix {
                if (3...6).contains(word.count),
                    word.elementsEqual("print".utf8) || word.elementsEqual("printf".utf8)
                        || word.elementsEqual("say".utf8)
                {
                    tail = .printCommand
                    return
                }
                if word.elementsEqual("CORE".utf8), tail != .coreQualifier {
                    tail = .coreName
                    return
                }
                if word.elementsEqual("use".utf8), tail != .coreQualifier {
                    tail = .useKeyword
                    return
                }
                if word.elementsEqual("no".utf8), tail != .coreQualifier {
                    tail = .noKeyword
                    return
                }
                if (2...8).contains(word.count), tail != .coreQualifier {
                    switch String(decoding: word, as: UTF8.self) {
                    case "if", "elsif", "unless", "while", "until", "given", "when":
                        tail = .controlHead
                        return
                    case "for", "foreach":
                        tail = .loopHead
                        return
                    case "else", "continue":
                        tail = .controlBody
                        return
                    case "BEGIN", "END", "CHECK", "INIT", "UNITCHECK":
                        tail = .controlBody
                        return
                    case "package":
                        tail = .packageKeyword
                        return
                    case "sub":
                        if case .lexicalDeclarator(let scope) = tail {
                            tail = .subKeyword(scope)
                        }
                        else {
                            tail = .subKeyword(.package)
                        }
                        return
                    case "my", "state":
                        tail = .lexicalDeclarator(.lexical)
                        return
                    case "our":
                        tail = .lexicalDeclarator(.alias)
                        return
                    default:
                        break
                    }
                }
            }
            if let prototype = barePrototype(named: word) {
                consumeSubroutine(prototype)
            }
            else if isPrintPrefix, let last = word.last, (48...57).contains(last) {
                // 名称末尾的数字属于裸句柄，声明过的常量已在上方保留操作数身份。
                tail = .bareHandle
            }
            else if isReadingImport || tail == .indirectHandle {
                // 短控制变量已在指定字符结束，随后裸名称可成为左移的独立操作数。
                tail = Self.importWordTail(word, isValueName: isImportValueName)
            }
            else {
                tail = .other
            }
        }
    }
}
