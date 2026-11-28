import Foundation

struct EScriptRules: Sendable {
    private let rules: NativeOrderedWordRules
    private static let roles: [EScriptStyle] = [.primary, .intrinsic, .control]

    /// 业务作用：词法状态用固定资源摘要区分 eScript 的实际规则。
    /// 参数说明: 无。
    /// 返回：当前有序词表及完整样式的稳定身份。
    var identity: Data {
        rules.identity
    }

    /// 业务作用：完整原生数字类别与主题属性保持独立映射。
    /// 参数说明: 无。
    /// 返回：已确认的全部 eScript 样式属性。
    var styles: [String: LanguageTokenStyle] {
        rules.styles
    }

    /// 业务作用：把 eScript 的三组实际词表和十二种样式固定到一次分析。
    /// 参数说明:
    /// - language: 当前正文绑定的完整语言定义。
    /// - deadline: 资源检查与正文分类共用的截止。
    /// 返回：完整原生规则，组或样式缺席及预算不足时为空。
    init?(language: LanguageDefinition, deadline: ContinuousClock.Instant) {
        guard
            let rules = NativeOrderedWordRules(
                language: language,
                identifier: "escript",
                channels: ["instre1", "instre2", "type1"],
                styleIDs: 0...11,
                deadline: deadline
            )
        else {
            return nil
        }
        self.rules = rules
    }

    /// 业务作用：完整原始名称按三类 eScript 词表优先级解释，正文仍保留原字节。
    /// 参数说明:
    /// - bytes: 包含续行证据的完整词元原字节。
    /// - budget: 同一文件的词表查找及扫描额度。
    /// 返回：首个真实关键字身份，全部未命中时使用普通名称。
    func style(for bytes: ArraySlice<UInt8>, budget: inout ANSILexingBudget) throws -> EScriptStyle {
        guard let group = try rules.matchingGroup(for: bytes, budget: &budget) else {
            return .identifier
        }
        return Self.roles[group]
    }
}
