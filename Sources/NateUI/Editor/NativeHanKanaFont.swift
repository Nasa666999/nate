import AppKit
import NateCore

@MainActor
struct NativeHanKanaFont {
    private struct Key: Hashable {
        let base: NSFont
        let first: UInt16
        let companion: PlainHanLine.KanaCompanion
    }

    private struct MarkedKey: Hashable {
        let source: Key
        let appearance: NSAppearance.Name
    }

    private enum Entry<Value> {
        case accepted(Value)
        case unavailable
    }

    private struct KanaContexts {
        let shapes: [NativeEastAsianGlyphFont.Glyph]
        let starters: Set<UInt16>
    }

    let firstFont: NSFont
    let metrics: EastAsianGlyphMetrics
    let rendering: NativeEastAsianGlyphFont
    let alternateRendering: NativeEastAsianGlyphFont?
    private static var measured: [Key: Entry<Self>] = [:]
    private static var marked: [MarkedKey: Entry<FullwidthKanaMetrics>] = [:]

    /// 业务作用：按真实物理段首与相邻文字取得全角假名混排的原生字距和级联。
    /// 参数说明:
    /// - base: 当前编辑窗口实际基础字体。
    /// - first: 完整物理行的首个原标量。
    /// - companion: 该物理行具有的另一种文字。
    /// 返回：采用有限步距并且可在裁剪位置复现字体时交付当前度量，未知组合时为空。
    static func resolve(from base: NSFont, first: UInt16, companion: PlainHanLine.KanaCompanion = .han)
        -> Self?
    {
        let key = Key(base: base, first: first, companion: companion)
        if let cached = measured[key] {
            if case .accepted(let value) = cached {
                return value
            }
            return nil
        }
        let proof = measure(from: base, first: first, companion: companion)
        if measured.count >= 8 {
            measured.removeAll()
        }
        measured[key] = proof.map(Entry.accepted) ?? .unavailable
        return proof
    }

    /// 业务作用：取得实际混排字体在正常与次级假名段中的分解字形，供全文坐标和裁剪共用。
    /// 参数说明:
    /// - base: 当前真实基础字体。
    /// - first: 完整物理行的第一个原标量。
    /// - companion: 与全角假名同一物理行的实际文字。
    /// - appearance: 当前原生编辑视图的外观。
    /// 返回：两种文字的步距、附标和字形复现均符合时得到完整度量。
    static func markedMetrics(
        from base: NSFont,
        first: UInt16,
        companion: PlainHanLine.KanaCompanion,
        appearance: NSAppearance
    ) -> FullwidthKanaMetrics? {
        let key = MarkedKey(
            source: Key(base: base, first: first, companion: companion),
            appearance: appearance.name
        )
        if let cached = marked[key] {
            if case .accepted(let metrics) = cached {
                return metrics
            }
            return nil
        }
        guard let proof = resolve(from: base, first: first, companion: companion) else {
            return nil
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        let result = proof.measureMarked(
            from: base,
            first: first,
            companion: companion,
            appearance: appearance,
            deadline: deadline
        )
        // 短暂的计算截止不能把实际可用的字体永久记为不可用。
        guard ContinuousClock.now < deadline else {
            return nil
        }
        if marked.count >= 16 {
            marked.removeAll()
        }
        marked[key] = result.map(Entry.accepted) ?? .unavailable
        return result
    }

    /// 业务作用：以实际相邻文字测量全部允许的分解组合，检查段首级联延续时的宽度稳定性。
    /// 参数说明:
    /// - base: 当前原生基础字体。
    /// - first: 完整混排行的首标量。
    /// - companion: 原文使用的基本汉字或预组韩文。
    /// - appearance: 本次字体测量绑定的编辑视图外观。
    /// - deadline: 本次完整混排字体测量的共同截止。
    /// 返回：各可能级联的字形都可复现时交付完整宽度。
    private func measureMarked(
        from base: NSFont,
        first: UInt16,
        companion: PlainHanLine.KanaCompanion,
        appearance: NSAppearance,
        deadline: ContinuousClock.Instant
    ) -> FullwidthKanaMetrics? {
        let head = String(decoding: [first], as: UTF16.self)
        let (near, far) = companion == .han ? ("中", "鿿") : ("가", "힣")
        guard
            let ordinary = PlainHanLine.fullwidthKanaScalars.first(where: { scalar in
                var context = EastAsianGlyphMetrics.KanaContext.afterHan
                return !metrics.usesAlternateKana(scalar, context: &context)
            })
        else {
            return nil
        }
        let normal = String(decoding: [ordinary], as: UTF16.self)
        var neighbors = [
            (head + near, "ぁケ" + far),
            (head + near + normal, "ケ" + far + "ぁ"),
            (head + far + normal + "ア", near + "ぁ"),
        ]
        if let alternate = metrics.alternateKanaStarter {
            let starter = String(decoding: [alternate], as: UTF16.self)
            neighbors += [
                (head + near + starter, "ア" + far + "っ"),
                (head + far + starter + "ケ", near + "ぁ"),
            ]
        }
        var ordinaryAdvances: [FullwidthKanaMetrics.MarkedKana: Double] = [:]
        var alternateAdvances: [FullwidthKanaMetrics.MarkedKana: Double] = [:]
        for pair in FullwidthKanaMetrics.supportedMarkedKana {
            guard ContinuousClock.now < deadline else {
                return nil
            }
            for (before, after) in neighbors {
                guard
                    let sample = markedWidth(
                        pair,
                        before: before,
                        after: after,
                        base: base,
                        appearance: appearance
                    )
                else {
                    return nil
                }
                if sample.alternate {
                    guard abs(alternateAdvances[pair, default: sample.width] - sample.width) < 0.000_000_01
                    else {
                        return nil
                    }
                    alternateAdvances[pair] = sample.width
                }
                else {
                    guard abs(ordinaryAdvances[pair, default: sample.width] - sample.width) < 0.000_000_01
                    else {
                        return nil
                    }
                    ordinaryAdvances[pair] = sample.width
                }
            }
        }
        return FullwidthKanaMetrics.measuringMixedMarks(
            glyphs: metrics,
            advances: ordinaryAdvances,
            alternateAdvances: alternateAdvances
        )
    }

    /// 业务作用：检查混排原文中一个分解组合及相邻字形，确认附标增量可以独立累积。
    /// 参数说明:
    /// - pair: 当前允许的基字和附标组合。
    /// - before: 保留实际物理段首至当前假名的原邻接写法。
    /// - after: 当前组合之后用于校验级联不被改变的原文字。
    /// - base: 编辑视图实际基础字体。
    /// - appearance: 编辑视图实际外观。
    /// 返回：合格的实测原生宽度和实际次级状态，坐标或原字形失配时为空。
    private func markedWidth(
        _ pair: FullwidthKanaMetrics.MarkedKana,
        before: String,
        after: String,
        base: NSFont,
        appearance: NSAppearance
    ) -> (width: Double, alternate: Bool)? {
        let leading = before.utf16.count
        let raw = PieceTree(before + String(decoding: [pair.base, pair.mark], as: UTF16.self) + after)
        let candidate = LineLayout(
            snapshot: DocumentSnapshot(id: UUID(), revision: 0, text: raw),
            range: ByteRange(0, raw.byteCount),
            font: base,
            width: 64_000,
            tokens: [],
            rtl: false,
            appearance: appearance,
            nativeASCII: true
        )
        var renderingContext = EastAsianGlyphMetrics.KanaContext.ordinary
        // 宽度相同也须核对原字形，显式级联不能改变附标图形或原文位置。
        guard candidate.isSingleVisualLine,
            rendering.preservesFullwidthKanaGlyphs(
                in: candidate.content.rendered,
                alternate: alternateRendering,
                usesAlternate: {
                    metrics.usesAlternateKana($0, context: &renderingContext)
                }
            ),
            let nominal = metrics.caretPositions(
                in: (before + String(decoding: [pair.base], as: UTF16.self) + after).utf16
            )
        else {
            return nil
        }
        let width = Double(candidate.caret(at: leading + 2).minX - candidate.caret(at: leading).minX)
        let delta = width - (nominal[leading + 1] - nominal[leading])
        for (position, expected) in nominal.enumerated() {
            let follows = position > leading
            let actual = candidate.caret(at: follows ? position + 1 : position).minX
            guard abs(actual - expected - (follows ? delta : 0)) < 0.04 else {
                return nil
            }
        }
        var context = EastAsianGlyphMetrics.KanaContext.ordinary
        for unit in before.utf16 {
            _ = metrics.usesAlternateKana(unit, context: &context)
        }
        return (width, metrics.usesAlternateKana(pair.base, context: &context))
    }

    /// 业务作用：确认两种文字的全部受支持标量在真实段首下的字体、字形及实际步距。
    /// 参数说明:
    /// - base: 当前会传给 TextKit 的原生基础字体。
    /// - first: 不经转换的物理行首，用于还原真实级联。
    /// - companion: 全角假名相邻的基本汉字或预组韩文。
    /// 返回：通过多种相邻顺序及裁剪条件复验的配置，任何字形或步距无法同源时为空。
    private static func measure(from base: NSFont, first: UInt16, companion: PlainHanLine.KanaCompanion)
        -> Self?
    {
        let wide = companion == .han ? PlainHanLine.basicHanScalars : PlainHanLine.precomposedHangulScalars
        let kana = PlainHanLine.fullwidthKanaScalars
        let alphabet = wide + kana
        guard alphabet.contains(first) else {
            return nil
        }
        guard let native = NativeEastAsianGlyphFont.glyphs([first] + alphabet, from: base),
            let beginning = native.first
        else {
            return nil
        }
        let body = Array(native.dropFirst())
        let shapes = Dictionary(uniqueKeysWithValues: zip(alphabet, body))
        guard shapes[first]?.matches(beginning, allowsAlias: true) == true,
            let rendering = NativeEastAsianGlyphFont(base: base, alphabet: alphabet, shapes: body)
        else {
            return nil
        }
        // 汉字可由段首先选择的假名字体提供。必须检查真实邻接和裁剪，不能按文字区块推断字形。
        // Core Text 首次加载光学字号时可能生成不同描述对象，仍须验证可绘字型、字形及步距完全一致。
        for order in [Array(alphabet.reversed()), interspersedScalars(wide, companion: companion)] {
            guard let original = NativeEastAsianGlyphFont.glyphs([first] + order, from: base),
                zip(order, original.dropFirst()).allSatisfy({
                    shapes[$0]?.matches($1, allowsAlias: true) == true
                }),
                let projected = NativeEastAsianGlyphFont.glyphs(order, from: base, replay: rendering),
                zip(order, projected).allSatisfy({
                    shapes[$0]?.matches($1, allowsAlias: true) == true
                })
            else {
                return nil
            }
        }
        if companion == .hangul {
            // 如果后遇到的韩文改变了已经选定的整段级联，固定字距表在远处视口便不再有效。
            guard provesStableKanaAfterHangul(from: base, first: first, shapes: shapes),
                let metrics = EastAsianGlyphMetrics.hangulAndKana(
                    advances: shapes.mapValues { Double($0.advance) }
                )
            else {
                return nil
            }
            return Self(
                firstFont: beginning.font,
                metrics: metrics,
                rendering: rendering,
                alternateRendering: nil
            )
        }
        guard let contexts = measureKanaContexts(from: base, first: first, shapes: shapes) else {
            return nil
        }
        let alternate: NativeEastAsianGlyphFont?
        if contexts.starters.isEmpty {
            alternate = nil
        }
        else {
            // 假名段以次级字形开头时，裁剪到段内仍必须使用实际可绘字形，不能重新从裁剪首字猜测。
            guard let measured = NativeEastAsianGlyphFont(base: base, alphabet: kana, shapes: contexts.shapes),
                let replay = NativeEastAsianGlyphFont.glyphs(kana, from: base, replay: measured),
                zip(replay, contexts.shapes).allSatisfy({ $0.matches($1, allowsAlias: true) })
            else {
                return nil
            }
            alternate = measured
        }
        let alternateAdvances = Dictionary(
            uniqueKeysWithValues: zip(kana, contexts.shapes.map { Double($0.advance) })
        )
        guard
            let metrics = EastAsianGlyphMetrics.hanAndKana(
                advances: shapes.mapValues { Double($0.advance) },
                alternateKanaAdvances: alternateAdvances,
                alternateStarters: contexts.starters
            )
        else {
            return nil
        }
        return Self(
            firstFont: beginning.font,
            metrics: metrics,
            rendering: rendering,
            alternateRendering: alternate
        )
    }

    /// 业务作用：验证每个全角假名作为韩文后连续段的首字，确认局部邻接不会改变已选字形。
    /// 参数说明:
    /// - base: 当前实际基础字体。
    /// - first: 不经替换的物理段首。
    /// - shapes: 同一段首下经验证的混排字形表。
    /// 返回：每组前后边界及全部原字形保持一致时为真。
    private static func provesStableKanaAfterHangul(
        from base: NSFont, first: UInt16, shapes: [UInt16: NativeEastAsianGlyphFont.Glyph]
    ) -> Bool {
        let kana = PlainHanLine.fullwidthKanaScalars
        for (separator, order) in [(UInt16(0xAC00), kana), (0xD7A3, Array(kana.reversed()))] {
            var input = [first]
            input.reserveCapacity(2 + kana.count * (order.count + 2))
            for starter in kana {
                input.append(separator)
                input.append(starter)
                input.append(contentsOf: order)
            }
            input.append(separator)
            guard let measured = NativeEastAsianGlyphFont.glyphs(input, from: base),
                zip(input, measured).allSatisfy({ shapes[$0]?.matches($1, allowsAlias: true) == true })
            else {
                return false
            }
        }
        return true
    }

    /// 业务作用：验证汉字后的每个可能假名段首，并确认级联变更只作用于连续假名。
    /// 参数说明:
    /// - base: 当前实际原生基础字体。
    /// - first: 完整物理行的原始段首。
    /// - shapes: 物理段首下的原字形映射。
    /// 返回：经过不同汉字及假名邻接顺序复验的次级字形与段首；存在未知级联时为空。
    private static func measureKanaContexts(
        from base: NSFont,
        first: UInt16,
        shapes: [UInt16: NativeEastAsianGlyphFont.Glyph]
    ) -> KanaContexts? {
        let kana = PlainHanLine.fullwidthKanaScalars
        guard let inherited = NativeEastAsianGlyphFont.glyphs([first, 0x4E2D, 0x3094] + kana, from: base) else {
            return nil
        }
        let alternate = Array(inherited.dropFirst(3))
        let byScalar = Dictionary(uniqueKeysWithValues: zip(kana, alternate))
        var candidates: Set<UInt16>?
        for (han, order) in [(UInt16(0x4E2D), kana), (0x9FFF, Array(kana.reversed()))] {
            var input = [first]
            input.reserveCapacity(1 + kana.count * (order.count + 2) + 1)
            for starter in kana {
                input.append(han)
                input.append(starter)
                input.append(contentsOf: order)
            }
            input.append(han)
            guard let actual = NativeEastAsianGlyphFont.glyphs(input, from: base) else {
                return nil
            }
            var starters: Set<UInt16> = []
            let groupSize = order.count + 2
            for (index, starter) in kana.enumerated() {
                let offset = 1 + index * groupSize
                let range = (offset + 1)..<(offset + groupSize)
                // 次级级联必须在下一个原汉字前结束，切错范围会影响整行后续坐标。
                guard shapes[han]?.matches(actual[offset], allowsAlias: true) == true,
                    shapes[han]?.matches(actual[offset + groupSize], allowsAlias: true) == true
                else {
                    return nil
                }
                if range.allSatisfy({ shapes[input[$0]]?.matches(actual[$0], allowsAlias: true) == true }) {
                    continue
                }
                guard range.allSatisfy({ byScalar[input[$0]]?.matches(actual[$0], allowsAlias: true) == true }) else {
                    return nil
                }
                starters.insert(starter)
            }
            guard candidates == nil || candidates == starters else {
                return nil
            }
            candidates = starters
        }
        guard let starters = candidates else {
            return nil
        }
        return KanaContexts(shapes: starters.isEmpty ? [] : alternate, starters: starters)
    }

    /// 业务作用：交错两种文字，核对同一物理段首下的相邻级联。
    /// 参数说明:
    /// - wide: 与假名混排的全部基础汉字或预组韩文。
    /// - companion: 决定采用完整逐音节复验还是已知基本汉字的相邻样本。
    /// 返回：覆盖两种文字完整范围的交错样本，原 Unicode 标量保持不变。
    private static func interspersedScalars(_ wide: [UInt16], companion: PlainHanLine.KanaCompanion)
        -> [UInt16]
    {
        let kana = PlainHanLine.fullwidthKanaScalars
        var sample: [UInt16] = []
        sample.reserveCapacity(
            companion == .hangul ? wide.count * 3 + kana.count : wide.count + kana.count * 2
        )
        for (index, scalar) in wide.enumerated() {
            if companion == .hangul {
                sample.append(kana[index % kana.count])
                sample.append(scalar)
                sample.append(kana[(index + 1) % kana.count])
            }
            else {
                if index.isMultiple(of: 113) {
                    sample.append(kana[(index / 113) % kana.count])
                }
                sample.append(scalar)
            }
        }
        sample.append(contentsOf: kana)
        return sample
    }
}
