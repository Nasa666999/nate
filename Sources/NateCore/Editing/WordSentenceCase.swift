import Foundation

enum WordSentenceCase {
    case word(force: Bool)
    case sentence(force: Bool)

    /// 业务作用：原有强制命令和新增保留命令各自绑定词首或句首规则。
    /// 参数说明:
    /// - command: 当前正文命令。
    /// 返回：四种词首或句首转换的实际语义，其它编辑命令为空。
    init?(_ command: TextCommand) {
        switch command {
        case .titlecase: self = .word(force: true)
        case .titlecaseBlend: self = .word(force: false)
        case .sentencecase: self = .sentence(force: true)
        case .sentencecaseBlend: self = .sentence(force: false)
        default: return nil
        }
    }

    /// 业务作用：独立字符串入口沿与选区相同的词首、句首和 Unicode 映射。
    /// 参数说明:
    /// - source: 明确交给转换的完整字符串。
    /// 返回：转换后的文字，原标点、行尾、空白及其它不适用字符按原字节保留。
    func apply(to source: String) -> String {
        var result = ""
        result.reserveCapacity(source.utf8.count)
        visit(source) { raw, replacement in
            if let replacement {
                result.append(replacement)
            }
            else {
                result.append(contentsOf: raw)
            }
        }
        return result
    }

    /// 业务作用：以每个实际字素推进词句边界，选区事务可只登记发生变化的原字节。
    /// 参数说明:
    /// - source: 一个已固定的连续选择或显式输入。
    /// - body: 顺序接收原字素及可选替换的处理入口。
    /// 返回：遍历完整输入；调用方因取消或容量拒绝时停止，不改变正文。
    func visit(_ source: String, _ body: (Substring, String?) throws -> Void) rethrows {
        let force: Bool
        switch self {
        case .word(let forced), .sentence(let forced):
            force = forced
        }
        // 强制模式沿整段 Unicode 小写规则保留上下文，例如词末 Sigma。字素对应不完整时按实际原字素处理。
        let lowered = force ? source.lowercased() : nil
        var lower = lowered.flatMap { value in
            value.count == source.count ? value.makeIterator() : nil
        }
        var sentence = SentenceCaseBoundaries()
        var previous: Character?
        var beforePrevious: Character?
        var index = source.startIndex
        while index < source.endIndex {
            let character = source[index]
            let nextIndex = source.index(after: index)
            let next = nextIndex < source.endIndex ? source[nextIndex] : nil
            let plannedLower = lower?.next()
            let replacement: String?
            switch self {
            case .word:
                let insideContraction = Self.isApostrophe(previous) && Self.isAlphanumeric(beforePrevious)
                let opensWord = !Self.isAlphanumeric(previous) && !insideContraction
                if character.isLetter && opensWord {
                    replacement = String(character).capitalized
                }
                else if character.isLetter && force {
                    replacement = plannedLower.map(String.init) ?? String(character).lowercased()
                }
                else {
                    replacement = nil
                }
            case .sentence:
                if sentence.starts(with: character, followedBy: next)
                    || Self.isPronounI(character, after: previous, before: next)
                {
                    replacement = String(character).uppercased()
                }
                else if character.isLetter && force {
                    replacement = plannedLower.map(String.init) ?? String(character).lowercased()
                }
                else {
                    replacement = nil
                }
            }
            try body(source[index..<nextIndex], replacement)
            beforePrevious = previous
            previous = character
            index = nextIndex
        }
    }

    /// 业务作用：字母与数字都维持词内语境，数字后的字母不能被当作新词首。
    /// 参数说明:
    /// - character: 与待判断词首相邻的原字素。
    /// 返回：实际为 Unicode 字母或数字时为真。
    private static func isAlphanumeric(_ character: Character?) -> Bool {
        character.map { $0.isLetter || $0.isNumber } ?? false
    }

    /// 业务作用：词内撇号保留缩写语境，独立引号仍允许后续字母成为词首。
    /// 参数说明:
    /// - character: 词首候选前方的原字素。
    /// 返回：ASCII 或常用弯撇号时为真。
    private static func isApostrophe(_ character: Character?) -> Bool {
        character == "'" || character == "’" || character == "‘"
    }

    /// 业务作用：保留英语独立代词 I 和其缩写中的大写，不改词内的普通 i。
    /// 参数说明:
    /// - character: 当前实际字素。
    /// - previous: 同一选择内前方原字素。
    /// - next: 同一选择内后方原字素。
    /// 返回：原邻接正文可确认是独立代词时为真。
    private static func isPronounI(
        _ character: Character,
        after previous: Character?,
        before next: Character?
    ) -> Bool {
        (character == "i" || character == "I")
            && (previous?.isWhitespace == true || previous == "(" || previous == "\"")
            && (next?.isWhitespace == true || isApostrophe(next))
    }
}

private struct SentenceCaseBoundaries {
    var leading = true
    var hadCR = false
    var hadLF = false

    /// 业务作用：句首识别保留标点相邻词、物理段落分隔和中文句末标点的真实范围。
    /// 参数说明:
    /// - character: 当前实际原字素。
    /// - next: 同一原选择中后继字素。
    /// 返回：当前字素为句首字母时为真，并推进后续句首状态。
    mutating func starts(with character: Character, followedBy next: Character?) -> Bool {
        if character.isLetter {
            let result = leading
            leading = false
            hadCR = false
            hadLF = false
            return result
        }
        switch character {
        case ".", "!", "?":
            leading = next.map { !$0.isLetter && !$0.isNumber } ?? true
        case "。", "！", "？":
            leading = true
        case "\r", "\n", "\r\n":
            let containsCR = character != "\n"
            let containsLF = character != "\r"
            // 单个物理换行可以是同一句的折行；重复的同类结束符才确认新段落。
            leading = leading || (containsCR && hadCR) || (containsLF && hadLF)
            hadCR = hadCR || containsCR
            hadLF = hadLF || containsLF
        default:
            break
        }
        return false
    }
}
