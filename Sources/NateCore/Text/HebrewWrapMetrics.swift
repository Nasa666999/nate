public struct HebrewWrapMetrics: Sendable, Equatable {
    public let width: Double
    public let letterAdvance: Double
    public let spaceAdvance: Double
    public let columns: Int

    /// 业务作用：固定右到左软换行使用的两类真实字形步距和正文容器宽度。
    /// 参数说明:
    /// - width: 当前真实正文容器可用的横向空间。
    /// - letterAdvance: AppKit 已确认的基本希伯来字母步距。
    /// - spaceAdvance: 同一视图普通空格的实际步距。
    /// 返回：可为后台提供有界视觉行的度量；无法表示或超出窗口容量时为空。
    public init?(width: Double, letterAdvance: Double, spaceAdvance: Double) {
        guard width.isFinite, width > 0,
            (0.015625...4096).contains(letterAdvance), (0.015625...4096).contains(spaceAdvance),
            width / min(letterAdvance, spaceAdvance) <= 8192
        else {
            return nil
        }
        self.width = width
        self.letterAdvance = letterAdvance
        self.spaceAdvance = spaceAdvance
        columns = max(1, Int(width / min(letterAdvance, spaceAdvance)))
    }

    /// 业务作用：用两类原生步距计算同一视觉行的真实横向距离，避免逐字加法的累计误差。
    /// 参数说明:
    /// - letters: 当前连续范围内完整希伯来字母的数量。
    /// - spaces: 同一范围内普通空格及已确认与空格等宽的 ASCII 文字数量。
    /// 返回：从当前视觉行右端读到给定边界的真实像素距离。
    public func distance(letters: Int, spaces: Int) -> Double {
        Double(letters) * letterAdvance + Double(spaces) * spaceAdvance
    }
}
