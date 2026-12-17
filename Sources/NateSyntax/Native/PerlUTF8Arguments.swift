struct PerlUTF8Arguments: Equatable, Sendable {
    enum Value: Equatable {
        case empty
        case constant(truth: Bool, negativeTruth: Bool?)
        case dynamic
    }

    private enum Prefix: Equatable {
        case plus
        case minus
        case negate
        case wordNegate

        /// 业务作用：保留已知一元运算对空列表身份和标量条件的影响。
        /// 参数说明:
        /// - value: 一元运算接收的实参值。
        /// 返回：加号保留原值，负号使用数值语境的真假，逻辑取反使用原标量的真假。
        func applying(to value: Value) -> Value {
            if self == .plus {
                return value
            }
            guard case .constant(let truth, let negativeTruth) = value else {
                return .dynamic
            }
            if self == .negate || self == .wordNegate {
                return .constant(truth: !truth, negativeTruth: !truth)
            }
            guard let negativeTruth else {
                return .dynamic
            }
            return .constant(truth: negativeTruth, negativeTruth: negativeTruth)
        }
    }

    private enum Binary: Equatable {
        case wordOr
        case wordXor
        case wordAnd
        case comma
        case logicalOr
        case definedOr
        case logicalAnd
        case scalarExpression

        /// 业务作用：按 Perl 的绑定顺序确定实参中的短路、逗号及普通标量运算。
        /// 参数说明: 无。
        /// 返回：优先级越大越先归约，三元运算介于逗号与符号逻辑运算之间。
        var precedence: Int {
            switch self {
            case .wordOr, .wordXor: 1
            case .wordAnd: 2
            case .comma: 4
            case .logicalOr, .definedOr: 6
            case .logicalAnd: 7
            case .scalarExpression: 8
            }
        }

        /// 业务作用：用字面左值选择短路结果，保留逗号列表的调用资格。
        /// 参数说明:
        /// - left: 当前运算的左值。
        /// - right: 已读取完整的右值。
        /// 返回：已知短路选中的值，逗号组合或无法折叠时返回动态值。
        func applying(to left: Value, and right: Value) -> Value {
            // 两个空列表组成的表达式仍会调用 pragma；空列表本身也不能充当编译期标量条件。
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
                return .constant(truth: result, negativeTruth: result)
            case .wordAnd, .logicalAnd: return truth ? right : left
            case .definedOr: return left
            case .comma, .scalarExpression: return .dynamic
            }
        }
    }

    private enum Pending: Equatable {
        case prefix(Prefix)
        case binary(Binary, left: Value)
        case question(condition: Value)
        case alternative(condition: Value, positive: Value)

        /// 业务作用：限制归约范围，使三元真分支不会越过自己的问号。
        /// 参数说明: 无。
        /// 返回：可归约运算的优先级；等待冒号的问号为零。
        var precedence: Int {
            switch self {
            case .question: 0
            case .binary(let operation, _): operation.precedence
            case .alternative: 5
            case .prefix(.wordNegate): 3
            case .prefix: 9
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
            case arguments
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
        /// 返回：连续出现两个操作数时，将本层保留为动态表达式。
        mutating func receive(_ operand: Value) {
            if value == nil {
                value = operand
                call = nil
            }
            else {
                invalidate()
            }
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
        /// 返回：等待后续操作数或分支；不支持的运算只保留动态身份。
        mutating func consumeOperator(_ literal: ArraySlice<UInt8>, isValueName: Bool, isCoreNegation: Bool) {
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
                call = .arguments
                return
            }
            let operation: Binary
            switch literal.count <= 5 ? String(decoding: literal, as: UTF8.self) : "" {
            case "+" where value == nil:
                pending.append(.prefix(.plus))
                return
            case "-" where value == nil:
                pending.append(.prefix(.minus))
                return
            case "!" where value == nil:
                pending.append(.prefix(.negate))
                return
            case "not" where value == nil:
                pending.append(.prefix(.wordNegate))
                return
            case "::", "'":
                guard value == nil || value == .dynamic else {
                    invalidate()
                    return
                }
                value = .dynamic
                call = .name
                return
            case "->" where value != nil:
                value = .dynamic
                call = .name
                return
            case "++" where value != nil,
                "--" where value != nil:
                value = .dynamic
                call = nil
                return
            case "?":
                // 相同优先级的三元运算保留到右侧继续处理。
                reduce(through: Binary.logicalOr.precedence)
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
            case ",", "=>": operation = .comma
            case "or": operation = .wordOr
            case "xor": operation = .wordXor
            case "and": operation = .wordAnd
            case "||": operation = .logicalOr
            case "//": operation = .definedOr
            case "&&": operation = .logicalAnd
            case "+", "-", "*", "/", "%", "**", "<<", ">>", ".", "<", ">",
                "==", "!=", "<=", ">=", "<=>", "=~", "!~", "eq", "ne", "lt", "le", "gt", "ge", "cmp", "isa",
                "&", "|", "^":
                operation = .scalarExpression
            case "x" where value != nil:
                operation = .scalarExpression
            default:
                if isValueName || literal.elementsEqual("undef".utf8) {
                    receive(.dynamic)
                    if !opaque {
                        call = .arguments
                    }
                }
                else {
                    // 运算范围无法确认时保留调用资格，不能越过可能归属于同组列表的分隔符。
                    invalidate()
                }
                return
            }
            reduce(through: operation.precedence)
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

    /// 业务作用：把完整的字面量或动态值加入当前导入表达式。
    /// 参数说明:
    /// - value: 当前已确认的实参值。
    /// - hasSubscript: 当前词元开启下标或代码块时为真，其正文由独立语境扫描。
    /// 返回：只有完整的空列表仍可抑制 pragma。
    mutating func receive(_ value: Value, hasSubscript: Bool = false) {
        let index = frames.count - 1
        if case .parenthesized = frames[index].call {
            return
        }
        if hasSubscript {
            frames[index].value = .dynamic
            frames[index].call = nil
        }
        else {
            frames[index].receive(value)
        }
    }

    /// 业务作用：在每个匹配的括号内独立处理中间值和优先级，闭合后交给外层。
    /// 参数说明:
    /// - literal: 当前语法层的原始运算词元。
    /// - isValueName: 当前词元可构成动态名称值时为真。
    /// - isCoreNegation: 当前词元是显式 CORE 取反运算符时为真。
    /// 返回：保留尚未闭合的表达式以供后续物理行或检查点续读。
    mutating func consumeOperator(_ literal: ArraySlice<UInt8>, isValueName: Bool, isCoreNegation: Bool) {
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
        else if opens, frames[index].call != nil {
            frames[index].call = .parenthesized(depth: 1)
        }
        else if opens {
            // not 接显式参数括号时按完整调用归约；裸 not 仍接收右侧逗号和符号逻辑运算。
            if frames[index].value == nil, frames[index].pending.last == .prefix(.wordNegate) {
                frames[index].pending[frames[index].pending.count - 1] = .prefix(.negate)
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
            let value = frames[index].finish(grouped: true)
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
            frames[index].consumeOperator(literal, isValueName: isValueName, isCoreNegation: isCoreNegation)
        }
    }

    /// 业务作用：在声明边界判断 Perl 是否省略 import 或 unimport 调用。
    /// 参数说明: 无。
    /// 返回：能静态归约为单个空列表时为真。
    mutating func suppressesCall() -> Bool {
        frames.count == 1 && frames[0].groupingDepth == 0 && frames[0].finish(grouped: false) == .empty
    }
}
