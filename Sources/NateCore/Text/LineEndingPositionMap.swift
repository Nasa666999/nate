struct LineEndingPositionMap: Sendable {
    let originalStarts: [Int]
    let originalWidth: Int
    let convertedWidth: Int
    var backwards = false

    /// 业务作用：用同一批宽度变化位置供撤销和重做，历史无需保留第二份索引或全文。
    /// 参数说明: 无。
    /// 返回：从转换结果回到原文的位置索引。
    func reversed() -> LineEndingPositionMap {
        var result = self
        result.backwards.toggle()
        return result
    }

    /// 业务作用：保留行尾两端及正文的相对位置，仅按所选附着方向收拢被缩短的 CRLF 内部。
    /// 参数说明:
    /// - position: 当前方向的原始字节位置。
    /// - affinity: 遇到被缩短的 CRLF 内部时依附的行尾一侧。
    /// 返回：映射时需加到原位置的字节差，每个相邻行尾的共同端点保持唯一。
    func adjustment(at position: Int, affinity: PositionAffinity) -> Int {
        let forwardDelta = convertedWidth - originalWidth
        let startShift = backwards ? forwardDelta : 0
        let delta = backwards ? -forwardDelta : forwardDelta
        let sourceWidth = backwards ? convertedWidth : originalWidth
        let resultWidth = backwards ? originalWidth : convertedWidth
        var lower = 0
        var upper = originalStarts.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if originalStarts[middle] + middle * startShift < position {
                lower = middle + 1
            }
            else {
                upper = middle
            }
        }
        if lower > 0 {
            let index = lower - 1
            let distance = position - (originalStarts[index] + index * startShift)
            if distance < sourceWidth {
                let boundary = affinity == .before ? 0 : resultWidth
                return index * delta + boundary - distance
            }
        }
        return lower * delta
    }
}
