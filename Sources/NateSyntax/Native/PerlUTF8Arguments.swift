struct PerlUTF8Arguments: Equatable, Sendable {
    enum Negation: Equatable {
        case truth(Bool)
        case negativeZeroString

        /// 业务作用：还原取负结果的真假及下一次取负语义。
        /// 参数说明: 无。
        /// 返回：数值真假继续适用，字符串 -0 本身为真，下一次取负产生数值零。
        var value: Value {
            switch self {
            case .truth(let truth):
                return .constant(truth: truth, negativeTruth: self)
            case .negativeZeroString:
                return .constant(truth: true, negativeTruth: .truth(false))
            }
        }
    }

    enum Value: Equatable {
        case empty
        case constant(truth: Bool, negativeTruth: Negation?)
        case literalList(lastTruth: Bool)
        case dynamic

        /// 业务作用：为显式取反保留全部为字面的列表的标量末值。
        /// 参数说明: 无。
        /// 返回：字面标量或纯字面列表的末值真假，空列表及运行时值保持未知。
        var literalTailTruth: Bool? {
            switch self {
            case .constant(let truth, _), .literalList(let truth): return truth
            case .empty, .dynamic: return nil
            }
        }
    }

    private enum Prefix: Equatable {
        case plus
        case minus
        case negate
        case wordNegate
        case explicitNegate
        case runtime

        /// 业务作用：保留已知一元运算对空列表身份和标量条件的影响。
        /// 参数说明:
        /// - value: 一元运算接收的实参值。
        /// 返回：已知标量的一元结果，涉及取引用、位操作或状态变更时返回动态值。
        func applying(to value: Value) -> Value {
            if self == .plus {
                return value
            }
            if self == .runtime {
                return .dynamic
            }
            if self == .explicitNegate, let truth = value.literalTailTruth {
                return .constant(truth: !truth, negativeTruth: .truth(!truth))
            }
            guard case .constant(let truth, let negativeTruth) = value else {
                return .dynamic
            }
            if self == .negate || self == .wordNegate {
                return .constant(truth: !truth, negativeTruth: .truth(!truth))
            }
            return negativeTruth?.value ?? .dynamic
        }
    }

    private enum Binary: Equatable {
        case wordOr
        case wordXor
        case wordAnd
        case comma
        case assignment
        case logicalOr
        case definedOr
        case logicalAnd
        case range
        case scalarExpression

        /// 业务作用：按 Perl 的绑定顺序确定实参中的短路、逗号及普通标量运算。
        /// 参数说明: 无。
        /// 返回：优先级越大越先归约，三元运算介于逗号与范围运算之间。
        var precedence: Int {
            switch self {
            case .wordOr, .wordXor: 1
            case .wordAnd: 2
            case .comma: 5
            case .assignment: 6
            case .range: 8
            case .logicalOr, .definedOr: 9
            case .logicalAnd: 10
            case .scalarExpression: 11
            }
        }

        /// 业务作用：用字面左值选择短路结果，保留逗号列表的调用资格。
        /// 参数说明:
        /// - left: 当前运算的左值。
        /// - right: 已读取完整的右值。
        /// 返回：已知短路选中的值，逗号组合或无法折叠时返回动态值。
        func applying(to left: Value, and right: Value) -> Value {
            if self == .comma {
                // 逗号列表只在每项都是字面值时保存末项，含空列表或动态项仍保留调用资格。
                guard left.literalTailTruth != nil, let truth = right.literalTailTruth else {
                    return .dynamic
                }
                return .literalList(lastTruth: truth)
            }
            // 空列表和多个实参不能充当外层短路的编译期标量条件。
            guard case .constant(let truth, _) = left else {
                return .dynamic
            }
            switch self {
            case .wordOr, .logicalOr: return truth ? left : right
            case .wordXor:
                guard case .constant(let rightTruth, _) = right else {
                    return .dynamic
                }
                let result = truth != rightTruth
                return .constant(truth: result, negativeTruth: .truth(result))
            case .wordAnd, .logicalAnd: return truth ? right : left
            case .definedOr: return left
            case .comma, .assignment, .range, .scalarExpression: return .dynamic
            }
        }
    }

    private enum Pending: Equatable {
        case prefix(Prefix)
        case binary(Binary, left: Value)
        case rightwardCall
        case question(condition: Value)
        case alternative(condition: Value, positive: Value)

        /// 业务作用：限制归约范围，使三元真分支不会越过自己的问号。
        /// 参数说明: 无。
        /// 返回：可归约运算的优先级；等待冒号的问号为零。
        var precedence: Int {
            switch self {
            case .question: 0
            case .binary(let operation, _): operation.precedence
            case .alternative: 7
            case .rightwardCall: 4
            case .prefix(.wordNegate): 3
            case .prefix: 12
            }
        }

        /// 业务作用：在右侧表达式结束时确认该运算的有效实参。
        /// 参数说明:
        /// - right: 当前运算已完成的右操作数或三元假分支。
        /// 返回：按静态条件得到的结果。不能静态确认时保留调用资格。
        func applying(to right: Value) -> Value {
            switch self {
            case .prefix(let operation):
                return operation.applying(to: right)
            case .binary(let operation, let left):
                return operation.applying(to: left, and: right)
            case .alternative(.constant(let truth, _), let positive):
                return truth ? positive : right
            default:
                return .dynamic
            }
        }
    }

    private struct Frame: Equatable {
        enum Call: Equatable {
            case name
            case variable
            case explicitName
            case explicitVariable
            case explicitCallee
            case sortComparator
            case sortComparatorName
            case sortComparatorVariable
            case afterBlock
            case arguments(PerlCallBinding?)
            case parenthesized(depth: Int)
        }

        var groupingDepth = 0
        var value: Value?
        var pending: [Pending] = []
        var opaque = false
        var call: Call?

        /// 业务作用：读取单个已确认的值，防止相邻未知语法被合并成可折叠的分支。
        /// 参数说明:
        /// - operand: 独立词元或已闭合分组的值。
        /// - canNameComparator: 此处的标量或裸名称可作 sort 的可选比较子程序。
        /// 返回：按已确认的调用范围接收操作数，相邻未知值仍保留动态表达式。
        mutating func receive(_ operand: Value, canNameComparator: Bool = false) {
            if call == .sortComparatorName || call == .sortComparatorVariable {
                // 比较目标已经登记，实际列表到来时继续读同一次 sort。
                call = .sortComparator
                return
            }
            if call == .explicitName || call == .explicitVariable {
                // 标量扫描可能一次读完解引用名称，仍保留 & 调用的后续括号资格。
                call = .explicitCallee
                return
            }
            if call == .variable {
                // 后续完整标量或名称仍属于前导符号引出的同一个变量。
                value = .dynamic
                call = nil
                return
            }
            let namesComparator = call == .arguments(.sortList) && canNameComparator
            beginImplicitArgument()
            if value == nil {
                value = operand
                call = namesComparator ? .sortComparator : nil
            }
            else {
                invalidate()
            }
        }

        /// 业务作用：判断已解析的调用是否能接收无括号实参。
        /// 参数说明: 无。
        /// 返回：绑定允许省略括号传参时为真。首参块之后继续等待其余实参。
        var canReadImplicitArgument: Bool {
            if call == .afterBlock || call == .sortComparator {
                return true
            }
            guard case .arguments(let binding?) = call else {
                return false
            }
            return binding != .nullary
        }

        /// 业务作用：在确实开始传参时保留调用的右侧边界。
        /// 参数说明: 无。
        /// 返回：一元调用仅接收右操作数，列表调用继续接收同层逗号，外层短路及三元状态继续保留。
        mutating func beginImplicitArgument() {
            guard canReadImplicitArgument else {
                return
            }
            // sort 的比较目标和后续列表共用一个等待中的右向调用。
            if call != .sortComparator {
                pending.append(call == .arguments(.unary) ? .prefix(.runtime) : .rightwardCall)
            }
            value = nil
            call = nil
        }

        /// 业务作用：在另一个操作符或分组边界到来时，从右至左归约已完成的实参。
        /// 参数说明:
        /// - minimum: 可立即归约的最低优先级。
        /// 返回：归约截至尚未匹配的问号或优先级更低的运算。
        mutating func reduce(through minimum: Int) {
            while let last = pending.last, last.precedence >= minimum, let right = value {
                pending.removeLast()
                value = last.applying(to: right)
            }
        }

        /// 业务作用：遇到当前无法确认优先级的语法时，保留该组的动态调用资格。
        /// 参数说明: 无。
        /// 返回：丢弃本组的折叠证据，外层分组仍可将它作为一个动态值读取。
        mutating func invalidate() {
            opaque = true
            value = .dynamic
            pending.removeAll()
            call = nil
        }

        /// 业务作用：在实际边界确认空分组、末尾逗号和已选中的空分支。
        /// 参数说明:
        /// - grouped: 当前表达式具有显式括号时为真。
        /// 返回：只有完整且可确定的空列表才返回空值标记，省略全部实参仍调用 pragma。
        mutating func finish(grouped: Bool) -> Value {
            if value == nil, case .binary(.comma, let left)? = pending.last {
                // 末尾逗号不添加实参，前面已经组合的列表仍是动态表达式。
                pending.removeLast()
                value = left
            }
            if grouped, value == nil, pending.isEmpty {
                return .empty
            }
            reduce(through: 1)
            return pending.isEmpty ? value ?? .dynamic : .dynamic
        }

        /// 业务作用：按当前表达式位置登记前缀、逻辑和三元运算，区分冒号与低优先级列表分隔。
        /// 参数说明:
        /// - literal: 已确认处于语法层的运算词元原字节。
        /// - isValueName: 词法已识别为裸名称或包限定名称成分时为真。
        /// - isCoreNegation: 词法已确认当前名称是 CORE::not 运算符时为真。
        /// - binding: 当前名称实际解析出的调用原型。
        /// 返回：等待后续操作数或分支；不支持的运算只保留动态身份。
        mutating func consumeOperator(
            _ literal: ArraySlice<UInt8>,
            isValueName: Bool,
            isCoreNegation: Bool,
            binding: PerlCallBinding?
        ) {
            guard !opaque else {
                return
            }
            if call == .name, let first = literal.first, SyntaxEngine.isWord(first) {
                if isCoreNegation {
                    // 包前缀占用的动态值由真正的取反运算替换，后继显式括号仍能限定操作数。
                    value = nil
                    call = nil
                    pending.append(.prefix(.wordNegate))
                    return
                }
                // 限定名和方法名中的逻辑词仍是名称，整个调用只占一个操作数。
                call = .arguments(binding)
                return
            }
            if let first = literal.first, SyntaxEngine.isWord(first) {
                switch call {
                case .explicitName:
                    // 显式 & 调用不采用裸名称的原型，包括带有同名内置运算符的限定名。
                    call = .explicitCallee
                    return
                case .variable, .explicitVariable, .sortComparatorName, .sortComparatorVariable:
                    receive(.dynamic)
                    return
                default:
                    break
                }
            }
            let expectsValue = value == nil || canReadImplicitArgument
            if literal.count == 1, let sigil = literal.first,
                [36, 64].contains(sigil)
                    && (expectsValue || call == .variable || call == .name || call == .explicitName
                        || call == .explicitVariable || call == .sortComparatorVariable)
                    || [37, 38, 42].contains(sigil) && expectsValue
            {
                // 等待首参的名称允许变量与显式 & 调用，已有普通左值时仍按二元运算读取。
                let explicitVariable = call == .explicitName || call == .explicitVariable
                let comparatorVariable =
                    sigil == 36 && (call == .arguments(.sortList) || call == .sortComparatorVariable)
                beginImplicitArgument()
                value = .dynamic
                if sigil == 38 {
                    call = .explicitName
                }
                else if comparatorVariable {
                    call = .sortComparatorVariable
                }
                else {
                    call = explicitVariable ? .explicitVariable : .variable
                }
                return
            }
            let operation: Binary
            switch literal.count <= 5 ? String(decoding: literal, as: UTF8.self) : "" {
            case "+" where expectsValue:
                beginImplicitArgument()
                pending.append(.prefix(.plus))
                return
            case "-" where expectsValue:
                beginImplicitArgument()
                pending.append(.prefix(.minus))
                return
            case "!" where expectsValue:
                beginImplicitArgument()
                pending.append(.prefix(.negate))
                return
            case "++" where expectsValue, "--" where expectsValue,
                "~" where expectsValue, "~." where expectsValue, "\\" where expectsValue:
                beginImplicitArgument()
                pending.append(.prefix(.runtime))
                return
            case "not" where value == nil:
                pending.append(.prefix(.wordNegate))
                return
            case "::", "'":
                if call == .sortComparatorVariable {
                    return
                }
                if call == .arguments(.sortList) || call == .sortComparator {
                    // 根包及旧式限定符继续补全可选的比较目标，不能将名称末段当成新实参。
                    if call == .arguments(.sortList) {
                        beginImplicitArgument()
                        value = .dynamic
                    }
                    call = .sortComparatorName
                    return
                }
                guard value == nil || value == .dynamic else {
                    invalidate()
                    return
                }
                value = .dynamic
                if call == .explicitName || call == .explicitCallee {
                    call = .explicitName
                }
                else if call != .explicitVariable {
                    call = .name
                }
                return
            case "->" where value != nil:
                // 解引用后缀仍属于显式 & 的被调用目标，后继实参括号不进入外层。
                value = .dynamic
                call = call == .explicitCallee ? .explicitName : .name
                return
            case "++" where value != nil,
                "--" where value != nil:
                value = .dynamic
                call = nil
                return
            case "?":
                // 范围及更紧的运算先构成条件，三元运算本身继续向右结合。
                reduce(through: Binary.range.precedence)
                guard let value else {
                    invalidate()
                    return
                }
                pending.append(.question(condition: value))
                self.value = nil
                call = nil
                return
            case ":":
                reduce(through: 1)
                guard let value, case .question(let condition)? = pending.last else {
                    invalidate()
                    return
                }
                pending[pending.count - 1] = .alternative(condition: condition, positive: value)
                self.value = nil
                call = nil
                return
            case "," where value == nil:
                // 已打开的逗号列表允许重复分隔符。保留上一项，直到读到实际值或结束定界符。
                guard case .binary(.comma, _)? = pending.last else {
                    invalidate()
                    return
                }
                return
            case ",", "=>": operation = .comma
            case "=", "+=", "-=", "*=", "/=", "%=", "**=", ".=", "x=", "<<=", ">>=",
                "&=", "|=", "^=", "&.=", "|.=", "^.=", "&&=", "||=", "//=":
                operation = .assignment
            case "or": operation = .wordOr
            case "xor": operation = .wordXor
            case "and": operation = .wordAnd
            case "||": operation = .logicalOr
            case "//": operation = .definedOr
            case "&&": operation = .logicalAnd
            case "..", "...": operation = .range
            case "+", "-", "*", "/", "%", "**", "<<", ">>", ".", "<", ">",
                "==", "!=", "<=", ">=", "<=>", "=~", "!~", "eq", "ne", "lt", "le", "gt", "ge", "cmp", "isa",
                "&", "|", "^", "&.", "|.", "^.", "~~":
                operation = .scalarExpression
            case "x" where value != nil:
                operation = .scalarExpression
            default:
                if isValueName || binding != nil || literal.elementsEqual("undef".utf8) {
                    receive(.dynamic, canNameComparator: true)
                    if !opaque, call != .sortComparator {
                        call = .arguments(binding)
                    }
                }
                else {
                    // 运算范围无法确认时保留调用资格，不能越过可能归属于同组列表的分隔符。
                    invalidate()
                }
                return
            }
            // 赋值向右结合。三元真分支仍由尚未匹配的问号保护，不会归约外层赋值。
            reduce(through: operation.precedence + (operation == .assignment ? 1 : 0))
            guard let value else {
                invalidate()
                return
            }
            pending.append(.binary(operation, left: value))
            self.value = nil
            call = nil
        }
    }

    private var frames: [Frame] = [Frame()]
    private var outerOperatorCount = 0

    /// 业务作用：核算仍需保留的 UTF-8 导入表达式，限制检查点暂存占用。
    /// 参数说明: 无。
    /// 返回：外层和当前分组及尚未归约的运算总数。
    var retainedCount: Int {
        frames.count + outerOperatorCount + (frames.last?.pending.count ?? 0)
    }

    /// 业务作用：块关闭后让扫描器按实参起点识别模式、句柄和引用。
    /// 参数说明: 无。
    /// 返回：当前调用已读完首参代码块，后续仍可开始列表时为真。
    var awaitsArgumentsAfterBlock: Bool {
        frames.last?.call == .afterBlock
    }

    /// 业务作用：把完整的字面量或动态值加入当前导入表达式。
    /// 参数说明:
    /// - value: 当前已确认的实参值。
    /// - subscriptOpening: 下标或代码块的左定界符，其正文由独立语境扫描。
    /// - isScalarName: 当前动态值是完整标量，可在 sort 语境中命名比较目标。
    /// 返回：只有完整的空列表仍可抑制 pragma。
    mutating func receive(_ value: Value, subscriptOpening: UInt8? = nil, isScalarName: Bool = false) {
        let index = frames.count - 1
        if case .parenthesized = frames[index].call {
            return
        }
        if let subscriptOpening {
            if frames[index].call == .explicitCallee || frames[index].call == .explicitName
                || subscriptOpening == 123 && frames[index].call == .explicitVariable
            {
                // 花括号及箭头后的下标仍用于确认被调用目标，闭合后可接显式实参。
                frames[index].call = .explicitCallee
                return
            }
            if subscriptOpening == 123,
                frames[index].call == .arguments(.blockList) || frames[index].call == .arguments(.sortList)
            {
                // 首参块已耗用一个参数。离开块后只有实际开始传参，右侧逗号才归入该调用。
                frames[index].call = .afterBlock
                return
            }
            frames[index].beginImplicitArgument()
            frames[index].value = .dynamic
            frames[index].call = nil
        }
        else {
            frames[index].receive(value, canNameComparator: isScalarName)
        }
    }

    /// 业务作用：在每个匹配的括号内独立处理中间值和优先级，闭合后交给外层。
    /// 参数说明:
    /// - literal: 当前语法层的原始运算词元。
    /// - isValueName: 当前词元可构成动态名称值时为真。
    /// - isCoreNegation: 当前词元是显式 CORE 取反运算符时为真。
    /// - binding: 当前名称适用的词法或包调用原型。
    /// 返回：保留尚未闭合的表达式以供后续物理行或检查点续读。
    mutating func consumeOperator(
        _ literal: ArraySlice<UInt8>,
        isValueName: Bool,
        isCoreNegation: Bool,
        binding: PerlCallBinding?
    ) {
        let index = frames.count - 1
        let opens = literal.count == 1 && literal.first == 40
        let closes = literal.count == 1 && literal.first == 41
        if case .parenthesized(let depth) = frames[index].call {
            // 显式实参只改变调用自身。仍跟踪括号闭合，以免调用内的冒号、逻辑词或逗号进入外层。
            if opens {
                frames[index].call = .parenthesized(depth: depth + 1)
            }
            else if closes {
                frames[index].call = depth == 1 ? nil : .parenthesized(depth: depth - 1)
            }
        }
        else if opens, let call = frames[index].call, call != .variable, call != .explicitVariable,
            call != .sortComparatorVariable, call != .afterBlock
        {
            frames[index].call = .parenthesized(depth: 1)
        }
        else if opens {
            if frames[index].call == .afterBlock {
                // 首参代码块已经结束，后继分组属于剩余列表的首个实参。
                frames[index].beginImplicitArgument()
            }
            // not 接显式参数括号时按完整调用归约；裸 not 仍接收右侧逗号和符号逻辑运算。
            if frames[index].value == nil, frames[index].pending.last == .prefix(.wordNegate) {
                frames[index].pending[frames[index].pending.count - 1] = .prefix(.explicitNegate)
            }
            // 只包裹内层值的连续括号共用一个状态，免于为每一对括号保留相同内容。
            if frames[index].value == nil, frames[index].pending.isEmpty {
                frames[index].groupingDepth += 1
            }
            else {
                outerOperatorCount += frames[index].pending.count
                frames.append(Frame(groupingDepth: 1))
            }
        }
        else if closes, frames[index].groupingDepth > 0 {
            let depth = frames[index].groupingDepth
            let explicitEmpty =
                depth == 1 && index > 0 && frames[index].value == nil && frames[index].pending.isEmpty
                && frames[index - 1].pending.last == .prefix(.explicitNegate)
            // not() 的语法空括号直接提供假值。qw() 或内嵌空列表已登记实参，不能作同样折叠。
            let value: Value =
                explicitEmpty
                ? .constant(truth: false, negativeTruth: .truth(false)) : frames[index].finish(grouped: true)
            if depth == 1, index > 0 {
                frames.removeLast()
                outerOperatorCount -= frames[index - 1].pending.count
                receive(value)
            }
            else {
                frames[index] = Frame(groupingDepth: depth - 1, value: value)
            }
        }
        else {
            frames[index].consumeOperator(
                literal,
                isValueName: isValueName,
                isCoreNegation: isCoreNegation,
                binding: binding
            )
        }
    }

    /// 业务作用：在声明边界判断 Perl 是否省略 import 或 unimport 调用。
    /// 参数说明: 无。
    /// 返回：能静态归约为单个空列表时为真。
    mutating func suppressesCall() -> Bool {
        frames.count == 1 && frames[0].groupingDepth == 0 && frames[0].finish(grouped: false) == .empty
    }
}
