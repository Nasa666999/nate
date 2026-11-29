import NateCore

struct VerilogSource {
    let bytes: [UInt8]
    private(set) var cursor = 0
    private(set) var rowStart = 0
    private(set) var bodyEnd: Int
    private(set) var ending: Int
    let includesFileEnd: Bool

    /// 业务作用：记录实际物理结束符，使 CR、LF、CRLF 与文件末端分别保留真实解释。
    /// 参数说明:
    /// - bytes: 已绑定同一份正文的完整物理行或续行组。
    /// - bodyEnd: 最后一物理行实际正文的结束坐标。
    /// 返回：位于首行的读头；行组边界不合法时抛错。
    init(bytes: [UInt8], bodyEnd: Int) throws {
        guard (0...bytes.count).contains(bodyEnd) else {
            throw NateError.invalidRange
        }
        self.bytes = bytes
        includesFileEnd = bodyEnd == bytes.count
        let row = Self.rowLimits(from: 0, in: bytes)
        self.bodyEnd = row.body
        ending = row.ending
    }

    /// 业务作用：确认读头还能使用当前原生行组或真实文件末端。
    /// 参数说明: 无。
    /// 返回：当前位置仍具有真实扫描语义时为真。
    var hasCurrent: Bool {
        cursor < bytes.count || (includesFileEnd && cursor == bytes.count)
    }

    /// 业务作用：在源中读到第一个物理标量时提供独立的行首证据。
    /// 参数说明: 无。
    /// 返回：当前读头恰位于实际物理行首时为真。
    var isAtRowStart: Bool {
        cursor == rowStart
    }

    /// 业务作用：为 Verilog 续行准确区分正文结束的位置与结束符末字节。
    /// 参数说明: 无。
    /// 返回：当前位置等于当前行第一结束字节或真实文件末端时为真。
    var isAtBodyEnd: Bool {
        cursor == bodyEnd
    }

    /// 业务作用：读取实际当前位置与下一完整 Unicode 标量。
    /// 参数说明: 无。
    /// 返回：当前和下一标量及当前标量的原字节宽度，界外值按 NUL 处理。
    var scalars: (current: UInt32, next: UInt32, width: Int) {
        let active = Self.read(in: bytes, at: cursor)
        return (active.value, Self.read(in: bytes, at: cursor + active.width).value, active.width)
    }

    /// 业务作用：沿真实 Unicode 边界推进，不把 CRLF 的两个字节当作两个物理行。
    /// 参数说明: 无。
    /// 返回：更新当前坐标和必要的下一物理行边界。
    mutating func advance() {
        cursor += Self.read(in: bytes, at: cursor).width
        // 只有实际结束符能建立下一物理行首。普通文件尾由当前行收束未闭合字面。
        if bodyEnd < ending && cursor >= ending && cursor <= bytes.count {
            rowStart = cursor
            let row = Self.rowLimits(from: cursor, in: bytes)
            bodyEnd = row.body
            ending = row.ending
        }
    }

    /// 业务作用：以实际源字节辨认预处理指令名称及原生前缀。
    /// 参数说明:
    /// - prefix: 当前指令要求的普通 ASCII 前缀。
    /// 返回：当前位置的固定原文具有该实际前缀时为真。
    func matches(_ prefix: [UInt8]) -> Bool {
        cursor <= bytes.count && bytes[cursor...].starts(with: prefix)
    }

    /// 业务作用：逐物理行确定正文长度和真实结束序列。
    /// 参数说明:
    /// - start: 当前实际物理行的字节起点。
    /// - bytes: 完整固定原字节行组。
    /// 返回：第一个结束符的绝对位置及完整行端点。
    private static func rowLimits(from start: Int, in bytes: [UInt8]) -> (body: Int, ending: Int) {
        guard let end = bytes[start...].firstIndex(where: { $0 == 10 || $0 == 13 }) else {
            return (bytes.count, bytes.count)
        }
        let pair = bytes[end] == 13 && end + 1 < bytes.count && bytes[end + 1] == 10
        return (end, end + (pair ? 2 : 1))
    }

    /// 业务作用：读取固定输入的实际 UTF-8 字节序列及标量，避免将多字节符号误作多个语法字节。
    /// 参数说明:
    /// - bytes: 已确认的 UTF-8 正文。
    /// - index: 当前标量的真实字节边界。
    /// 返回：实际标量及完整宽度，越过正文后返回 NUL 哨兵。
    private static func read(in bytes: [UInt8], at index: Int) -> (value: UInt32, width: Int) {
        guard index < bytes.count else {
            return (0, 1)
        }
        let first = bytes[index]
        if first < 128 {
            return (UInt32(first), 1)
        }
        let width = first < 224 ? 2 : first < 240 ? 3 : 4
        var value = UInt32(first & (127 >> width))
        for offset in 1..<width {
            value = value << 6 | UInt32(bytes[index + offset] & 63)
        }
        return (value, width)
    }
}
