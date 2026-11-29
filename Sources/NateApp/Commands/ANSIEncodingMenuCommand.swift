import NateStorage

enum ANSIEncodingMenuCommand: String {
    case convert = "encodingANSI"
    case reinterpret = "reinterpretANSI"

    /// 业务作用：菜单动作携带用户看到的具体代码页，偏好后续变化不会改变这次选择。
    /// 参数说明:
    /// - encoding: 创建菜单时固定的具体 Windows 代码页。
    /// 返回：供菜单用于一次分派的动作身份与代码页。
    func routeID(for encoding: TextEncoding) -> String {
        rawValue + ":" + String(encoding.codePage)
    }

    /// 业务作用：还原菜单固定的具体代码页并验证它可以作为 ANSI 绑定。
    /// 参数说明:
    /// - id: 带原菜单代码页的动作身份。
    /// 返回：可执行的动作和编码，未知或不支持的身份为空。
    static func resolve(_ id: String) -> (action: Self, encoding: TextEncoding)? {
        let fields = id.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard fields.count == 2, let action = Self(rawValue: String(fields[0])),
            let page = UInt32(fields[1]),
            let encoding = TextEncoding.ansiChoices.first(where: { $0.codePage == page })
        else {
            return nil
        }
        return (action, encoding)
    }
}
