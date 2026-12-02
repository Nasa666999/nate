import AppKit

enum EditorNativeLayoutPolicy {
    static let asciiMinimumBytes = 65_536
    static let maximumWindowCharacters = 65_536
    static let maximumParagraphBytes = 1_048_576
    static let maximumCachedCharacters = 1_048_576
    static let maximumCachedLines = 256
    static let maximumDocumentBytes = 1_073_741_824

    /// 业务作用：实际原生布局规则参与持久矩形样式身份，规则改变后旧视觉列不能沿原授权继续修改。
    /// 参数说明: 无。
    /// 返回：当前窗口、段落与连字字距策略的稳定完整配置字节。
    static var identityData: Data {
        var identity = Data(
            "asciiMinimum=\(asciiMinimumBytes);windowCharacters=\(maximumWindowCharacters);paragraphBytes=\(maximumParagraphBytes);documentBytes=\(maximumDocumentBytes);asciiLigature=0;asciiKern=0;virtualSpace=endBodyStyle;tabColumns=actualGlyphFont;geometrySyntax=complete;wrapASCII=wordBreaks;narrowUnicode=fontProven;arabicUnwrapped=spaceBoundaries;arabicWrapped=nativeWordBreaks;arabicMixed=strongArabicBoundaries;arabicMixedWrap=nativeStrongStarts;arabicDigits=anAndEn;arabicUnwrappedNumericPunctuation=sourceSigns;arabicWrappedNumericPunctuation=wholeWords;arabicUnwrappedPairs=balancedASCII;arabicWrappedPairs=completeScopes;arabicWrappedTabs=nativeVisualRows;arabicUnwrappedTabs=originalGrid;arabicTrailingTabs=nativeGlyphs;arabicNativeSelection=trailingGlyphs;arabicWrappedIsolates=completeScopes;arabicUnwrappedIsolates=completeScopes;arabicWrappedEmbeddings=completeDirectionalScopes;arabicUnwrappedEmbeddings=completeDirectionalScopes;arabicDirectionalMarks=sourcePositions"
                .utf8
        )
        identity.append(contentsOf: ";unwrappedEmoticons=singleColorGlyphs".utf8)
        identity.append(contentsOf: ";wrappedEmoticons=nativeScalarRows".utf8)
        identity.append(contentsOf: ";unwrappedASCIIEmoticons=sourcePrefixAdvances".utf8)
        identity.append(contentsOf: ";unwrappedEmoticonTabs=originalGrid".utf8)
        identity.append(contentsOf: ";wrappedASCIIEmoticons=nativeWordBreaks".utf8)
        identity.append(contentsOf: ";wrappedEmoticonTabs=nativeVisualRows".utf8)
        identity.append(contentsOf: ";unwrappedSkinToneEmoticons=wholeClusters".utf8)
        identity.append(contentsOf: ";wrappedSkinToneEmoticons=wholeClusters".utf8)
        identity.append(contentsOf: ";unwrappedMixedEmoticonSkinTones=originalGlyphColumns".utf8)
        identity.append(contentsOf: ";wrappedMixedEmoticonSkinTones=nativeGlyphRows".utf8)
        identity.append(contentsOf: ";unwrappedASCIISkinToneEmoticons=sourcePrefixAdvances".utf8)
        identity.append(contentsOf: ";wrappedASCIISkinToneEmoticons=nativeClusterRows".utf8)
        identity.append(contentsOf: ";unwrappedSkinToneTabs=originalGrid".utf8)
        identity.append(contentsOf: ";wrappedSkinToneTabs=nativeClusterRows".utf8)
        return identity
    }
}

extension EditorView {
    /// 业务作用：原生段落超预算时持续显示明确边界，周期保存不得把暂停呈现误报成完整显示。
    /// 参数说明: 无。
    /// 返回：当前视口实际不可布局行的原因，其它视口为空。
    public var layoutAnalysisStatus: String? {
        let first = projection.line(at: max(0, visibleRect.minY - 8))
        let last = projection.line(at: visibleRect.maxY)
        return layouts.first {
            $0.key >= first && $0.key <= last && $0.value.unavailableReason != nil
        }?.value.unavailableReason
    }
}
