import AppKit
import NateSyntax

public struct LargeDocumentSuspensions: OptionSet, Sendable {
    public let rawValue: UInt8
    public static let highlights = Self(rawValue: 1 << 0)
    public static let automaticCompletion = Self(rawValue: 1 << 1)
    public static let documentMap = Self(rawValue: 1 << 2)
    public static let bracketMatching = Self(rawValue: 1 << 3)
    public static let textLinks = Self(rawValue: 1 << 4)

    /// 业务作用：表示正文达到阈值时用户实际暂停的呈现能力。
    /// 参数说明:
    /// - rawValue: 已选能力组成的位掩码。
    /// 返回：可用于逐文档判断的完整能力集合。
    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }
}

public struct LargeDocumentPresentationPolicy: Equatable, Sendable {
    public let threshold: Int
    public let features: LargeDocumentSuspensions
    public static let disabled = Self(threshold: 0, features: [])

    /// 业务作用：将明确的阈值和能力配置注入每个普通编辑器，不影响共享正文的保存与修改权。
    /// 参数说明:
    /// - threshold: 以当前已提交 UTF-8 字节计算的门槛，零表示关闭。
    /// - features: 到达门槛时暂停的实际能力。
    /// 返回：固定阈值和可见能力选择。
    public init(threshold: Int, features: LargeDocumentSuspensions) {
        self.threshold = threshold
        self.features = features
    }

    /// 业务作用：独立按每份正文实时确定降级，不将当前活动标签的状态应用到其它文件。
    /// 参数说明:
    /// - bytes: 当前正文 UTF-8 的实际字节数。
    /// 返回：到达有效阈值后采用明确暂停集合，其余文档为空。
    public func applied(to bytes: Int) -> LargeDocumentSuspensions {
        threshold > 0 && bytes >= threshold ? features : []
    }
}

extension EditorView {
    /// 业务作用：高成本呈现只根据本视图真实文档的大小判断，预编辑与轮换标签不会扩大作用范围。
    /// 参数说明: 无。
    /// 返回：本视图当前暂停的能力。
    public var largeDocumentSuspensions: LargeDocumentSuspensions {
        largeDocumentPolicy.applied(to: document.text.byteCount)
    }

    /// 业务作用：应用新的配置时撤销等待中的高成本结果，不改变任何原文件或恢复状态。
    /// 参数说明:
    /// - policy: 新配置计算出的阈值与能力集合。
    /// 返回：新策略在下次原生刷新时生效，当前选择及真实正文保留。
    func applyLargeDocumentPolicy(_ policy: LargeDocumentPresentationPolicy) {
        guard largeDocumentPolicy != policy else {
            return
        }
        let hadLinks = recognizesTextLinks
        largeDocumentPolicy = policy
        if hadLinks, !recognizesTextLinks {
            // 偏好往返也会撤销旧识别任务，即使期间没有窗口重绘。
            textLinks.reset()
            toolTip = nil
            window?.invalidateCursorRects(for: self)
        }
        if largeDocumentSuspensions.contains(.automaticCompletion) {
            dismissCompletion()
        }
        needsDisplay = true
    }

    /// 业务作用：真实正文跨过阈值或偏好改变时，让呈现、矩形编辑和视口排版使用同一字形样式证据。
    /// 参数说明: 无。
    /// 返回：依据变化只刷新原语法和矩形几何；计算暂停时撤销等待中的智能高亮，不修改正文。
    func synchronizeLargeDocumentPresentation() {
        let paused = largeDocumentSuspensions.contains(.highlights)
        guard observedHighlightPause != paused else {
            return
        }
        // 高亮暂停只改变可见样式和几何。用户明确发起的结构导航仍依赖同一正文及语言规则。
        observedHighlightPause = paused
        updateRectangleStyleIdentity()
        clearSyntaxPresentation()
        layouts.removeAll()
        projection.measured.removeAll()
        if paused {
            cancelSelectedTextHighlights()
        }
    }

    /// 业务作用：普通绘制与显式按显示宽度拆行都使用当前实际可见的语法样式。
    /// 参数说明:
    /// - line: 当前实际物理行。
    /// 返回：高亮暂停时为中性样式，否则返回原词法结果。
    func presentationSyntaxTokens(for line: Int) -> [SyntaxToken] {
        largeDocumentSuspensions.contains(.highlights) ? [] : syntaxTokens(for: line)
    }
}
