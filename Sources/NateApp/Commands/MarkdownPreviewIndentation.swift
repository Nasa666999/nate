struct MarkdownPreviewIndentation {
    let columns: Int
    let body: String.UTF8View.SubSequence

    private let bytes: String.UTF8View.SubSequence
    private let column: Int

    /// 业务作用：按四列制表位测量物理行的结构缩进，保留原有字节用于字面内容。
    /// 参数说明:
    /// - bytes: 待测量的行或已去除容器标记的字节。
    /// - column: 该片段在物理行上的起始列。
    /// 返回：缩进列数及跳过缩进后的字节视图。
    init(_ bytes: String.UTF8View.SubSequence, column: Int) {
        self.bytes = bytes
        self.column = column
        var cursor = bytes.startIndex
        var current = column
        while cursor < bytes.endIndex, bytes[cursor] == 32 || bytes[cursor] == 9 {
            current = Self.after(bytes[cursor], at: current)
            bytes.formIndex(after: &cursor)
        }
        columns = current - column
        body = bytes[cursor...]
    }

    /// 业务作用：仅扣除容器实际占用的列，切到 Tab 中间时将剩余列保留为空格。
    /// 参数说明:
    /// - count: 该容器需要扣除的列数。
    /// 返回：去除至多指定列数后的原文，结构缩进以外的 Tab 保持原状。
    func removing(_ count: Int) -> String {
        guard count < columns else {
            return String(decoding: body, as: UTF8.self)
        }
        var cursor = bytes.startIndex
        var current = column
        let target = column + count
        while current < target {
            current = Self.after(bytes[cursor], at: current)
            bytes.formIndex(after: &cursor)
        }
        return String(repeating: " ", count: current - target)
            + String(decoding: bytes[cursor...], as: UTF8.self)
    }

    /// 业务作用：计算一个结构空格或 Tab 占用的物理列数。
    /// 参数说明:
    /// - byte: 已确认是 ASCII 空格或 Tab 的字节。
    /// - column: 此字节所在的零基列。
    /// 返回：它结束后的下一列。
    private static func after(_ byte: UInt8, at column: Int) -> Int {
        column + (byte == 9 ? 4 - column % 4 : 1)
    }
}
