import Foundation

enum BasicTextCase: String {
    case uppercase, lowercase, invertCase, randomCase

    /// 业务作用：兼容独立字符串入口的 Unicode 大小写规则，整段转换保留系统的相邻字母语境。
    /// 参数说明:
    /// - source: 调用者明确提供的完整文本范围。
    /// 返回：使用当前大小写规则的完整结果，标点和物理换行保持原字节。
    func apply(to source: String) -> String {
        switch self {
        case .uppercase:
            return source.uppercased()
        case .lowercase:
            return source.lowercased()
        case .invertCase, .randomCase:
            return source.map {
                replace(String($0))
            }.joined()
        }
    }

    /// 业务作用：以实际原字素登记变更，选区端点随转换结果更新且其它文字继续保留原字节。
    /// 参数说明:
    /// - source: 所有者已确认的一个原正文范围。
    /// - body: 顺序接收同一作用范围内的原字素与替换。
    /// 返回：完整保留整段 Unicode 大小写结果；映射无法对应原边界或执行失权时整体失败。
    func visit(_ source: String, _ body: (Substring, String?) throws -> Void) throws {
        let contextual = self == .uppercase || self == .lowercase ? apply(to: source) : nil
        let contextualBytes = contextual?.utf8
        var contextualOffset = contextualBytes?.startIndex
        var index = source.startIndex
        while index < source.endIndex {
            let next = source.index(after: index)
            let raw = source[index..<next]
            var replacement = replace(String(raw))
            if let contextualBytes, let start = contextualOffset {
                // 保留整段的实际语境结果，例如希腊文词末 Sigma，同时按完整原字素建立位置变更。
                guard
                    let end = contextualBytes.index(
                        start,
                        offsetBy: replacement.utf8.count,
                        limitedBy: contextualBytes.endIndex
                    )
                else {
                    throw NateError.message("大小写转换无法确认原字素边界，未修改正文。")
                }
                let bytes = contextualBytes[start..<end]
                if !bytes.elementsEqual(replacement.utf8) {
                    guard let exact = String(bytes: bytes, encoding: .utf8) else {
                        throw NateError.message("大小写转换无法确认完整字节边界，未修改正文。")
                    }
                    replacement = exact
                }
                contextualOffset = end
            }
            try body(raw, replacement)
            index = next
        }
        // 全文结果与逐字素映射必须完整对应，不能提交缺少尾部的部分转换。
        guard contextualOffset == contextualBytes?.endIndex else {
            throw NateError.message("大小写转换未覆盖完整正文范围，未修改正文。")
        }
    }

    /// 业务作用：确定单个原字素在四种普通大小写规则下的结果。
    /// 参数说明:
    /// - original: 保留实际 UTF-8 字节的单个原字素。
    /// 返回：大小写结果允许 Unicode 扩展，无法改变大小写的字素保留原值。
    private func replace(_ original: String) -> String {
        switch self {
        case .uppercase:
            return original.uppercased()
        case .lowercase:
            return original.lowercased()
        case .invertCase:
            let upper = original.uppercased()
            return original == upper ? original.lowercased() : upper
        case .randomCase:
            return Bool.random() ? original.uppercased() : original.lowercased()
        }
    }
}
