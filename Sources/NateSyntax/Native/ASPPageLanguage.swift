enum ASPPageLanguage: Equatable, Sendable {
    case vbScript, javaScript

    /// 业务作用：完整 ASP 页指令中的语言属性才可改变后续服务器代码的词法。
    /// 参数说明:
    /// - bytes: 页指令开端和结束之间的全部原字节。
    /// 返回：唯一且支持的脚本方言；重复、残缺或未知定义保留原方言。
    static func declared(in bytes: [UInt8]) -> Self? {
        var current = 0
        var scriptName: String?
        while current < bytes.count {
            skipWhitespace(bytes, cursor: &current)
            if current == bytes.count {
                break
            }
            let nameStart = current
            while current < bytes.count, SyntaxEngine.isWord(bytes[current]) {
                current += 1
            }
            guard current > nameStart else {
                return nil
            }
            let name = bytes[nameStart..<current]
            skipWhitespace(bytes, cursor: &current)
            guard current < bytes.count, bytes[current] == 61 else {
                return nil
            }
            current += 1
            skipWhitespace(bytes, cursor: &current)
            guard current < bytes.count else {
                return nil
            }
            let quote = bytes[current] == 34 || bytes[current] == 39 ? bytes[current] : nil
            if quote != nil {
                current += 1
            }
            let valueStart = current
            while current < bytes.count {
                let byte = bytes[current]
                if let quote {
                    if byte == quote {
                        break
                    }
                }
                else if MarkupTag.whitespace(byte) {
                    break
                }
                current += 1
            }
            let value = bytes[valueStart..<current]
            if quote != nil {
                guard current < bytes.count else {
                    return nil
                }
                current += 1
            }
            if name.map(NativeBasicCharacters.lowercase).elementsEqual("language".utf8) {
                guard scriptName == nil, value.count <= 32 else {
                    return nil
                }
                scriptName = String(decoding: value.map(NativeBasicCharacters.lowercase), as: UTF8.self)
            }
        }
        switch scriptName {
        case "vbscript": return .vbScript
        case "jscript", "javascript": return .javaScript
        default: return nil
        }
    }

    /// 业务作用：页指令允许属性名称、赋值符号和值之间出现物理换行或制表符。
    /// 参数说明:
    /// - bytes: 已完整取得的有界页指令。
    /// - cursor: 当前属性分隔位置。
    /// 返回：推进到首个有语义的字节或指令末端。
    private static func skipWhitespace(_ bytes: [UInt8], cursor: inout Int) {
        while cursor < bytes.count, MarkupTag.whitespace(bytes[cursor]) {
            cursor += 1
        }
    }
}
