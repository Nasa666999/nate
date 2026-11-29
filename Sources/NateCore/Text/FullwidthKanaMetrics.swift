import Foundation

public struct FullwidthKanaMetrics: Sendable, Equatable {
    public let primaryAdvance: Double
    private let secondaryAdvance: Double
    private let secondaryScalars: Set<UInt16>

    /// 业务作用：固定原生全角假名的实际步距分组，确保字宽不从标量名称或 Unicode 宽度类别推断。
    /// 参数说明:
    /// - advances: 每个受支持标量在同一原生字体设置下确认的横向步距。
    /// 返回：完整集合采用一或两种有限正步距时建立度量。缺字或更多步距时为空。
    public init?(advances: [UInt16: Double]) {
        let scalars = PlainHanLine.fullwidthKanaScalars
        guard advances.count == scalars.count, let first = scalars.first,
            let primary = advances[first], (0.015625...4096).contains(primary)
        else {
            return nil
        }
        var alternate: Double?
        var different: Set<UInt16> = []
        for scalar in scalars {
            guard let advance = advances[scalar], (0.015625...4096).contains(advance) else {
                return nil
            }
            if advance != primary {
                guard alternate == nil || alternate == advance else {
                    return nil
                }
                alternate = advance
                different.insert(scalar)
            }
        }
        primaryAdvance = primary
        secondaryAdvance = alternate ?? primary
        secondaryScalars = different
    }

    /// 业务作用：同一步距时继续复用正文的固定坐标，避免扫描不需要宽度索引的长行。
    /// 参数说明: 无。
    /// 返回：全部已验证标量使用相同步距时为真。
    public var isUniform: Bool {
        secondaryScalars.isEmpty
    }

    /// 业务作用：根据当前字体的实际字形归属识别另一种步距。
    /// 参数说明:
    /// - scalar: 纯假名行内已经确认的原标量。
    /// 返回：该标量采用第二种步距时为真。
    func usesSecondaryAdvance(_ scalar: UInt16) -> Bool {
        secondaryScalars.contains(scalar)
    }

    /// 业务作用：用整数计数计算完整前缀距离，避免超长行在逐字符浮点累加后偏离真实位置。
    /// 参数说明:
    /// - total: 从原文行首起算的完整标量数。
    /// - secondary: 其中实际使用第二种步距的标量数。
    /// 返回：完整原文前缀的横向距离。
    func distance(total: Int, secondary: Int) -> Double {
        Double(total - secondary) * primaryAdvance + Double(secondary) * secondaryAdvance
    }
}

struct FullwidthKanaDistances: Sendable {
    let metrics: FullwidthKanaMetrics
    let width: Double
    private let text: PieceTree
    private let checkpoints: [Int]
    private static let interval = 1024

    /// 业务作用：为已确认的纯三字节假名行建立两种实际步距的有界前缀计数。
    /// 参数说明:
    /// - text: 已由共享正文证明为完整独立全角假名的行切片。
    /// - metrics: 当前原生字形证明的步距及分组。
    /// - deadline: 同一行布局的完整测量截止。
    /// 返回：只有整个原文计数成功才交付索引，取消和超时抛出错误。
    init(text: PieceTree, metrics: FullwidthKanaMetrics, deadline: ContinuousClock.Instant) throws {
        let count = text.byteCount / 3
        var checkpoints = [0]
        checkpoints.reserveCapacity(count / Self.interval + 1)
        var character = 0
        var alternate = 0
        try text.forEachChunk(maximumBytes: 65_536) { chunk in
            // 逐块复验共同截止与任务权，测量失效时不能发布部分行宽或导航坐标。
            try PlainHanLine.requireTime(until: deadline)
            let bytes = chunk.bytes()
            for index in stride(from: 0, to: bytes.count, by: 3) {
                let scalar = PieceNode.fullwidthKanaScalar(second: bytes[index + 1], third: bytes[index + 2])
                if metrics.usesSecondaryAdvance(scalar) {
                    alternate += 1
                }
                character += 1
                if character.isMultiple(of: Self.interval) {
                    checkpoints.append(alternate)
                }
            }
        }
        try PlainHanLine.requireTime(until: deadline)
        self.text = text
        self.metrics = metrics
        self.checkpoints = checkpoints
        width = metrics.distance(total: count, secondary: alternate)
    }

    /// 业务作用：从固定行首到任意真实字符端点求完整距离，只读取一个索引间隔的原文。
    /// 参数说明:
    /// - character: 行内真实 UTF-16 端点。
    /// 返回：合法端点的完整坐标，超出行边界时为空。
    func distance(through character: Int) -> Double? {
        let count = text.byteCount / 3
        guard (0...count).contains(character) else {
            return nil
        }
        if character == count {
            return width
        }
        let block = character / Self.interval
        var alternate = checkpoints[block]
        let bytes = text.bytes(in: ByteRange(block * Self.interval * 3, character * 3))
        for index in stride(from: 0, to: bytes.count, by: 3) {
            let scalar = PieceNode.fullwidthKanaScalar(second: bytes[index + 1], third: bytes[index + 2])
            if metrics.usesSecondaryAdvance(scalar) {
                alternate += 1
            }
        }
        return metrics.distance(total: character, secondary: alternate)
    }

    /// 业务作用：从横向距离定位某一有界原生片段，不访问此前所有正文。
    /// 参数说明:
    /// - x: 相对完整行首的有限横向距离。
    /// 返回：不越过目标距离的最后一个真实字符端点，无效距离时为空。
    func character(atOrBefore x: Double) -> Int? {
        guard x.isFinite, (0...width).contains(x) else {
            return nil
        }
        let count = text.byteCount / 3
        if x == width {
            return count
        }
        var lower = 0
        var upper = checkpoints.count
        while lower + 1 < upper {
            let middle = lower + (upper - lower) / 2
            let distance = metrics.distance(total: middle * Self.interval, secondary: checkpoints[middle])
            if distance <= x {
                lower = middle
            }
            else {
                upper = middle
            }
        }
        var character = lower * Self.interval
        var alternate = checkpoints[lower]
        let bytes = text.bytes(in: ByteRange(character * 3, min(count, character + Self.interval) * 3))
        for index in stride(from: 0, to: bytes.count, by: 3) {
            let scalar = PieceNode.fullwidthKanaScalar(second: bytes[index + 1], third: bytes[index + 2])
            if metrics.usesSecondaryAdvance(scalar) {
                alternate += 1
            }
            if metrics.distance(total: character + 1, secondary: alternate) > x {
                break
            }
            character += 1
        }
        return character
    }
}
