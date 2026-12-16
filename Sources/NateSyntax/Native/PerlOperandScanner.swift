import NateCore

enum PerlOperandScanner {
    /// 业务作用：区分无括号调用的列表起点与作用在调用结果上的运算符。
    /// 参数说明:
    /// - bytes: 当前代码片段的原字节。
    /// - start: 名称或首参代码块之后的首个有效词元起点。
    /// - end: 该词元的排他终点。
    /// - token: 扫描器已确认的字面、标量或关键字样式。
    /// - followedByQualifier: 当前词元是否仍有包限定后缀。
    /// - position: 普通参数起点或已经接收首个代码块后的列表起点。
    /// 返回：只有已开始读取无括号参数列表时，调用才继续接收同层逗号。
    static func startsListArgument(
        in bytes: [UInt8],
        from start: Int,
        to end: Int,
        token: SyntaxToken?,
        followedByQualifier: Bool,
        position: PerlListStart
    ) -> Bool {
        // 已确认的字面、数值和标量不能按其首字节解释，空匹配和小数也能独立成为参数。
        if let token, token.kind != .keyword {
            return true
        }
        let next = start + 1 < bytes.count ? bytes[start + 1] : nil
        switch bytes[start] {
        case 40:
            // 代码块已作为首参传入时，后面的圆括号是剩余列表中的分组，不能再界定整次调用。
            return position == .afterBlock
        case 41, 44, 59, 61, 62, 63, 93, 94, 124, 125:
            // 外层分隔或只接受左值的运算都不能开启新的右侧列表。
            return false
        case 33:
            return next != 61 && next != 126
        case 38:
            return next != 38
        case 45:
            // 负号可引出实参，方法箭头则接收前一调用的返回值。
            return next != 62
        case 46:
            // .7 是数值实参，分开的点号拼接已有的调用结果。
            return next.map {
                (48...57).contains($0)
            } ?? false
        default:
            guard !followedByQualifier, (2...3).contains(end - start) else {
                return true
            }
            switch String(decoding: bytes[start..<end], as: UTF8.self) {
            case "eq", "ne", "lt", "le", "gt", "ge", "cmp":
                return false
            default:
                return true
            }
        }
    }

    /// 业务作用：从已确认的操作数位置读取句柄或文件名模式，隔离内部限定符和列表标点。
    /// 参数说明:
    /// - bytes: 当前物理行的原始字节。
    /// - start: 初次遇到的左尖括号位置或未闭合模式的续行起点。
    /// - continuationDepth: 前一行保留的未闭合深度，匹配最外层右尖括号后清零。
    /// 返回：本行片段的排他终点。不能构成句柄或模式的双尖括号交回移位和引用文档分支。
    static func angleEnd(in bytes: [UInt8], at start: Int, continuationDepth: inout Int) -> Int? {
        var cursor = start
        var depth = continuationDepth
        var canContinue = depth > 0
        if !canContinue {
            guard start + 1 < bytes.count else {
                return nil
            }
            if bytes[start + 1] == 60 {
                return bytes[start...].starts(with: "<<>>".utf8) ? start + 4 : nil
            }
            cursor += 1
            depth = 1
        }
        // 简单句柄之外的内容可构成 glob。两者都允许包名中的单引号，闭合后都可作为 // 的左值。
        while cursor < bytes.count {
            if bytes[cursor] == 92 {
                cursor += 2
                continue
            }
            if bytes[cursor] == 60 {
                depth += 1
            }
            else if bytes[cursor] == 62 {
                depth -= 1
                if depth == 0 {
                    continuationDepth = 0
                    return cursor + 1
                }
                // Perl 在首行找到未转义的 > 后才按嵌套模式继续读取，单独的残缺开端不能吞掉后续代码。
                canContinue = true
            }
            cursor += 1
        }
        continuationDepth = canContinue ? depth : 0
        return bytes.count
    }

    /// 业务作用：确认特殊变量及带花括号的打印句柄名称，保留语法角色和原字节边界。
    /// 参数说明:
    /// - bytes: 当前物理片段的原字节。
    /// - start: 紧随美元符号的候选位置，空白与注释必须连续判定。
    /// - inImport: 导入中的标点都可能改变实参边界，普通代码在此识别含引号的名称。
    /// - afterPrint: 打印命令还未读取参数时为真，可确认花括号内的简单句柄。
    /// - sourceUsesUTF8: 当前词法块是否按 Perl 的 UTF-8 规则读取标识符。
    /// - base: 当前片段在同一快照中的字节起点。
    /// - source: 可连续取证的原文，无法确认后续内容时为空。
    /// - pendingHeredocs: 开端行已声明的引用正文，只有全部闭合后才能继续读取名称。
    /// - deadline: 所属高亮任务的共同截止。
    /// 返回：相对当前片段起点的排他终点，可跨物理行。复合解引用继续走代码扫描。
    private static func punctuationEnd(
        in bytes: [UInt8],
        at start: Int,
        inImport: Bool,
        afterPrint: Bool,
        sourceUsesUTF8: Bool,
        base: Int,
        source: PieceTree?,
        pendingHeredocs: [SupplementalDocumentBlock],
        deadline: ContinuousClock.Instant
    ) -> Int? {
        var confirmedSource: PieceTree?
        /// 业务作用：只允许与当前片段逐字节相符的原文提供后继，避免无关正文改变标量名称或续行范围。
        /// 参数说明: 无。
        /// 返回：有后继且原字节一致时复用本次标量判定的原文，独立片段或快照不匹配时为空。
        func matchingSource() -> PieceTree? {
            if let confirmedSource {
                return confirmedSource
            }
            // 控制变量和包限定也可能恰好在片段末尾，读取单个紧邻字节前同样需要确认来源。
            guard let source, base >= 0, bytes.count < source.byteCount - base,
                source.bytes(in: ByteRange(base, base + bytes.count)) == bytes
            else {
                return nil
            }
            confirmedSource = source
            return source
        }

        /// 业务作用：复验控制变量和包限定符的紧邻字节，不跨过空白拼接名称。
        /// 参数说明:
        /// - offset: 从当前片段起点计数的原始字节位置。
        /// 返回：当前片段或同一快照中的字节，缺少后继时为空。
        func byte(at offset: Int) -> UInt8? {
            if offset < bytes.count {
                return bytes[offset]
            }
            guard let source = matchingSource(), offset < source.byteCount - base else {
                return nil
            }
            return source.byte(at: base + offset)
        }

        /// 业务作用：在变量名或花括号边界跳过 Perl 空白及其引出的行注释，保持标量的单个实参身份。
        /// 参数说明:
        /// - offset: 名称或花括号的候选起点。
        /// 返回：首个有效字节和它的排他终点，原文或预算不足时不确认标量。
        func significantByte(from offset: Int) -> (UInt8, Int)? {
            var inComment = false

            /// 业务作用：跨读取块保留注释范围，避免把注释正文中的标点当成名称或闭合符。
            /// 参数说明:
            /// - chunk: 当前片段或同一快照中接续的原字节。
            /// - origin: 本块首字节相对当前片段的偏移。
            /// 返回：本块中遇到的有效字节及位置，仍处于空白或注释中时为空。
            func candidate(in chunk: [UInt8], origin: Int) -> (UInt8, Int)? {
                for index in max(0, offset - origin)..<chunk.count {
                    let value = chunk[index]
                    if inComment {
                        if value == 10 || value == 13 {
                            inComment = false
                        }
                    }
                    else if value == 35, origin + index > offset {
                        // 先遇到空白才可跳过注释，紧邻美元符号的井号保留给数组末索引。
                        inComment = true
                    }
                    else if !PerlCodeContext.isWhitespace(value) {
                        return (value, origin + index + 1)
                    }
                }
                return nil
            }

            if offset < bytes.count, let found = candidate(in: bytes, origin: 0) {
                return found
            }
            // 只有真实行尾才能沿快照继续，截断片段不能从无关正文拼接变量名。
            guard bytes.last == 10 || bytes.last == 13, let source = matchingSource() else {
                return nil
            }
            var cursor = max(offset, bytes.count)
            let limit = min(source.byteCount - base, 64 * 1024 * 1024)
            if offset <= bytes.count, !pendingHeredocs.isEmpty {
                // 仅第一次跨出开端行时跳过队列。随后查找名称或右花括号已经使用正文之后的原始偏移。
                guard cursor < limit,
                    let resume = SupplementalDocumentBlock.perlCodeStart(
                        after: pendingHeredocs,
                        in: source,
                        range: ByteRange(base + cursor, base + limit),
                        deadline: deadline
                    )
                else {
                    return nil
                }
                cursor = resume - base
            }
            // 只在当前行无法确认时分块查阅后文，长注释和空白共用高亮任务的截止。
            while cursor < limit {
                guard !Task.isCancelled, ContinuousClock.now < deadline else {
                    return nil
                }
                let end = min(cursor + 4096, limit)
                let chunk = source.bytes(in: ByteRange(base + cursor, base + end))
                if let found = candidate(in: chunk, origin: cursor) {
                    return found
                }
                cursor = end
            }
            return nil
        }

        guard var (mark, end) = significantByte(from: start) else {
            return nil
        }
        let braced = mark == 123
        if braced {
            guard let name = significantByte(from: end) else {
                return nil
            }
            (mark, end) = name
            // 只有完整的简单名称可以代替通用花括号分组，例如普通名称和显式包名。
            if afterPrint,
                let nameEnd = printNameEnd(
                    first: mark,
                    after: end,
                    sourceUsesUTF8: sourceUsesUTF8,
                    byte: byte,
                    deadline: deadline
                ),
                let (closing, limit) = significantByte(from: nameEnd), closing == 125
            {
                return limit
            }
        }
        if afterPrint, !braced, (48...57).contains(mark) {
            return specialNameEnd(after: end, letters: false, byte: byte, deadline: deadline)
        }
        let isControl = mark == 94 && byte(at: end).map(isControlSuffix) == true
        let acceptsPunctuation = inImport || afterPrint || braced && isControl
        guard
            acceptsPunctuation
                ? "!\"$%&'()+,-./:;<=>?@[\\]^`{|}~".utf8.contains(mark) : mark == 34 || mark == 39
        else {
            return nil
        }
        if isControl {
            // 控制变量的第二个字符必须紧邻 ^。只有花括号能把之后的 ASCII 名称字节并入同一标量。
            end += 1
            if braced {
                guard let nameEnd = specialNameEnd(after: end, letters: true, byte: byte, deadline: deadline)
                else {
                    return nil
                }
                end = nameEnd
            }
        }
        if braced {
            // 只合并完整的标点名称，${$ref} 等解引用仍需逐层读取。
            guard let (closing, limit) = significantByte(from: end), closing == 125 else {
                return nil
            }
            return limit
        }
        guard let next = byte(at: end) else {
            return end
        }
        // 根包限定符是后续名称的一部分，不能把 $'name 或 $::name 截成独立标量。
        if mark == 39 && SyntaxEngine.isWord(next) || mark == 58 && next == 58 {
            return nil
        }
        // 第二个美元符号引出变量引用时，保留其名称、限定符或花括号供下一步扫描。
        if mark == 36,
            SyntaxEngine.isWord(next) || (48...57).contains(next) || next == 36 || next == 123
                || next == 58 && byte(at: end + 1) == 58
        {
            return nil
        }
        return end
    }

    /// 业务作用：确认 Perl 控制标量的单个控制字符，包括会与括号或运算混淆的标点。
    /// 参数说明:
    /// - byte: 紧邻脱字符的原字节。
    /// 返回：字节属于控制字符的源码拼写时为真。
    private static func isControlSuffix(_ byte: UInt8) -> Bool {
        byte == 63 || (65...95).contains(byte)
    }

    /// 业务作用：在控制名或捕获编号的实际边界完成标量识别。
    /// 参数说明:
    /// - start: 必须保留的控制字符或首位数字之后的偏移。
    /// - letters: 花括号控制名允许 ASCII 单词字符，捕获编号只允许数字。
    /// - byte: 提供已核对来源的相邻原字节。
    /// - deadline: 所属高亮操作的共同截止。
    /// 返回：完整后缀的排他终点，取消或超时时为空。
    private static func specialNameEnd(
        after start: Int,
        letters: Bool,
        byte: (Int) -> UInt8?,
        deadline: ContinuousClock.Instant
    ) -> Int? {
        var cursor = start
        while let next = byte(cursor),
            (48...57).contains(next) || letters && next < 128 && SyntaxEngine.isWord(next)
        {
            guard (cursor - start) % 4096 != 0 || !Task.isCancelled && ContinuousClock.now < deadline else {
                return nil
            }
            cursor += 1
        }
        return cursor
    }

    /// 业务作用：沿花括号内的标量名称确认简单句柄，保留包限定的原始拼写。
    /// 参数说明:
    /// - first: 已确认的首个名称字节。
    /// - start: 首字节之后的原文偏移。
    /// - sourceUsesUTF8: 当前词法块是否按 UTF-8 读取标识符。
    /// - byte: 提供已核对来源的相邻原字节。
    /// - deadline: 读取长名称时适用的共同截止。
    /// 返回：名称的排他终点。根包前缀、表达式或未完成的限定名交给普通代码扫描。
    private static func printNameEnd(
        first: UInt8,
        after start: Int,
        sourceUsesUTF8: Bool,
        byte: (Int) -> UInt8?,
        deadline: ContinuousClock.Instant
    ) -> Int? {
        // UTF-8 花括号先取一个完整字符。数字不会进入后续的标识符扫描，第二位数字使它按表达式处理。
        if (48...57).contains(first) {
            return sourceUsesUTF8
                ? start : specialNameEnd(after: start, letters: false, byte: byte, deadline: deadline)
        }
        var cursor = start
        if sourceUsesUTF8 {
            guard let initial = identifierCharacter(at: start - 1, byte: byte), initial.startsName else {
                return nil
            }
            cursor = initial.end
        }
        else if first >= 128 || !SyntaxEngine.isWord(first) {
            return nil
        }
        enum Run {
            case none
            case ascii
            case unicode
        }
        var run = Run.none
        var nextDeadlineCheck = cursor
        while let next = byte(cursor) {
            // 长变量名仍受所属高亮期限约束，不能在时限后确认句柄。
            if cursor >= nextDeadlineCheck {
                guard !Task.isCancelled, ContinuousClock.now < deadline else {
                    return nil
                }
                nextDeadlineCheck = cursor + 4096
            }
            let isWord = next < 128 && SyntaxEngine.isWord(next)
            if (48...57).contains(next) || isWord {
                if run == .none {
                    run = sourceUsesUTF8 && isWord ? .unicode : .ascii
                }
                cursor += 1
            }
            else if sourceUsesUTF8, next >= 128,
                let part = identifierCharacter(at: cursor, byte: byte),
                part.startsName || run == .unicode && part.continuesName
            {
                // 首字符单独读取后，组合符必须续接一个已按 Unicode 规则开始的名称片段。
                // 由数字开始的 ASCII 片段仍按 ASCII 扫描，直到新的 Unicode 起始字符出现。
                run = .unicode
                cursor = part.end
            }
            else if next == 58, byte(cursor + 1) == 58 {
                // 已有包名里的双冒号可接数字、另一组双冒号或直接结束名称。
                run = .none
                cursor += 2
            }
            else if next == 39 {
                // 旧式撇号只在后方紧跟名称时构成限定符。
                if sourceUsesUTF8,
                    let part = identifierCharacter(at: cursor + 1, byte: byte), part.startsName
                {
                    run = .unicode
                    cursor = part.end
                }
                else if let first = byte(cursor + 1), first < 128, SyntaxEngine.isWord(first) {
                    run = .ascii
                    cursor += 2
                }
                else {
                    return nil
                }
            }
            else {
                break
            }
        }
        return cursor
    }

    /// 业务作用：按 Unicode 标量核对 Perl 名称身份，同时保持原始 UTF-8 坐标。
    /// 参数说明:
    /// - offset: 候选标量的首字节。
    /// - byte: 提供已核对来源的相邻原字节。
    /// 返回：标量的排他终点与起始、续接资格。残缺或无效字节返回空。
    private static func identifierCharacter(
        at offset: Int,
        byte: (Int) -> UInt8?
    ) -> (end: Int, startsName: Bool, continuesName: Bool)? {
        guard let first = byte(offset) else {
            return nil
        }
        if first < 128 {
            let startsName = SyntaxEngine.isWord(first)
            return (offset + 1, startsName, startsName || (48...57).contains(first))
        }
        let length: Int
        switch first {
        case 194...223: length = 2
        case 224...239: length = 3
        case 240...244: length = 4
        default: return nil
        }
        var bytes = [first]
        for index in 1..<length {
            guard let next = byte(offset + index), (128...191).contains(next) else {
                return nil
            }
            bytes.append(next)
        }
        let decoded = String(decoding: bytes, as: UTF8.self)
        guard decoded.unicodeScalars.count == 1, let scalar = decoded.unicodeScalars.first,
            scalar.value != 0xfffd
        else {
            return nil
        }
        let properties = scalar.properties
        let isWord: Bool
        switch properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber, .connectorPunctuation:
            isWord = true
        default:
            isWord = properties.isAlphabetic || properties.isJoinControl
        }
        return (offset + length, isWord && properties.isXIDStart, isWord && properties.isXIDContinue)
    }

    /// 业务作用：识别 Perl 特殊标量及数组末索引，保留它们在续行中的左操作数身份。
    /// 参数说明:
    /// - bytes: 当前已进入代码区的物理片段。
    /// - start: 已确认的美元符号位置。
    /// - inImport: 正在读取功能或常量导入时为真，需要保护实参中的全部标点名称。
    /// - afterPrint: 尚在打印命令开端时为真，允许确认简单花括号标量。
    /// - sourceUsesUTF8: 当前词法块是否按 Perl 的 UTF-8 规则读取标识符。
    /// - base: 当前片段的快照字节起点。
    /// - source: 同一快照的连续原文，独立输入不借用未提供的后继。
    /// - pendingHeredocs: 当前开端行之后要按顺序隔离的引用文档。
    /// - deadline: 跨行确认变量名时适用的共同截止。
    /// 返回：已确认标量或末索引的排他终点。花括号中的复合解引用仍交给代码扫描。
    static func scalarEnd(
        in bytes: [UInt8],
        at start: Int,
        inImport: Bool,
        afterPrint: Bool,
        sourceUsesUTF8: Bool,
        base: Int,
        source: PieceTree?,
        pendingHeredocs: [SupplementalDocumentBlock],
        deadline: ContinuousClock.Instant
    ) -> Int? {
        let name = start + 1
        // 打印和导入需要先确认标点和数字名称，其余普通代码只预读可能含引号或花括号的候选。
        if (inImport || afterPrint) && (name == bytes.count || bytes[name] != 35)
            || !inImport && !afterPrint && name < bytes.count
                && (bytes[name] == 34 || bytes[name] == 39 || bytes[name] == 123
                    || PerlCodeContext.isWhitespace(bytes[name]))
        {
            return punctuationEnd(
                in: bytes,
                at: name,
                inImport: inImport,
                afterPrint: afterPrint,
                sourceUsesUTF8: sourceUsesUTF8,
                base: base,
                source: source,
                pendingHeredocs: pendingHeredocs,
                deadline: deadline
            )
        }
        guard name < bytes.count else {
            return nil
        }
        var end = name + 1
        if [33, 45, 63, 64, 124].contains(bytes[name]) {
            return end
        }
        if bytes[name] == 94, end < bytes.count, isControlSuffix(bytes[end]) {
            return end + 1
        }
        if bytes[name] == 36, end == bytes.count || !SyntaxEngine.isWord(bytes[end]) && bytes[end] != 123 {
            return end
        }
        guard bytes[name] == 35, end < bytes.count else {
            return nil
        }
        if bytes[end] == 123 {
            // 解引用表达式继续走代码扫描，以保留嵌套括号、字符串与注释的实际范围。
            return end
        }
        if bytes[end] == 36 {
            end += 1
        }
        if end + 1 < bytes.count, bytes[end] == 58, bytes[end + 1] == 58 {
            end += 2
        }
        guard end < bytes.count, SyntaxEngine.isWord(bytes[end]) else {
            return nil
        }
        end += 1
        while end < bytes.count {
            if SyntaxEngine.isWord(bytes[end]) || (48...57).contains(bytes[end]) {
                end += 1
            }
            else if end + 2 < bytes.count, bytes[end] == 58, bytes[end + 1] == 58,
                SyntaxEngine.isWord(bytes[end + 2])
            {
                end += 3
            }
            else {
                break
            }
        }
        return end
    }
}
