import Foundation
import NateCore

public enum SyntaxKind: String, Sendable {
    case keyword, string, comment, number, punctuation, heading, tag, text
}

public struct SyntaxToken: Sendable {
    public let range: ByteRange
    public let kind: SyntaxKind
    public let foreground: String?
    public let background: String?
    public let fontStyle: Int
    public let fontName: String?
    public let fontSize: Int?
    public let lexicalStyle: String
    public let nativeStyle: UInt8?
    public let foldMarker: SyntaxFoldMarker?
    public let indentationWarning: Bool

    /// 业务作用：携带可配置语法呈现，样式不进入正文历史。
    /// 参数说明:
    /// - range: 所属快照字节范围。
    /// - kind: 默认主题分类。
    /// - foreground: 资源显式指定的前景色，为空时继承主题。
    /// - background: 资源显式指定的背景色，为空时继承视图底色。
    /// - fontStyle: UDL 粗体、斜体和下划线位集合。
    /// - fontName: 资源指定的字体名称，为空时继承编辑器字体。
    /// - fontSize: 资源指定的一至五百一十二点字号，为空时继承编辑器字号。
    /// - lexicalStyle: 原词法样式身份，为空时采用基础类别；颜色相同不代表词法作用域相同。
    /// - nativeStyle: 已确认的原生数字样式，为空时从有限数字词法身份读取；不改变结构类别。
    /// - foldMarker: 词法过程明确确认的折叠动作及其实际上下文，没有标记时为空。
    /// - indentationWarning: 原生词法已确认存在独立的水平空白警示。
    /// 返回：独立呈现属性。
    public init(
        range: ByteRange,
        kind: SyntaxKind,
        foreground: String? = nil,
        background: String? = nil,
        fontStyle: Int = 0,
        fontName: String? = nil,
        fontSize: Int? = nil,
        lexicalStyle: String? = nil,
        nativeStyle: UInt8? = nil,
        foldMarker: SyntaxFoldMarker? = nil,
        indentationWarning: Bool = false
    ) {
        self.range = range
        self.kind = kind
        self.foreground = foreground
        self.background = background
        self.fontStyle = fontStyle
        self.fontName = fontName
        self.fontSize = fontSize
        self.lexicalStyle = lexicalStyle ?? kind.rawValue
        self.nativeStyle = nativeStyle ?? Self.numericStyle(lexicalStyle)
        self.foldMarker = foldMarker
        self.indentationWarning = indentationWarning
    }

    /// 业务作用：数字样式保留独立的主题覆盖身份，语义词法名称继续用于结构匹配。
    /// 参数说明:
    /// - identity: 当前已经确认的完整词法身份。
    /// 返回：至多 256 UTF-8 字节且末段为原生数字类别时提供编号，其它身份保持为空。
    private static func numericStyle(_ identity: String?) -> UInt8? {
        guard let identity, identity.utf8.count <= 256,
            let separator = identity.lastIndex(of: ":")
        else {
            return nil
        }
        return UInt8(identity[identity.index(after: separator)...])
    }

    /// 业务作用：代码结构只使用真实代码标点，字符串、注释、宏体和未判定的 Erlang 词元不能制造主代码块。
    /// 参数说明: 无。
    /// 返回：当前范围不应贡献代码折叠或结构缩进标点时为真。
    public var isStructureOpaque: Bool {
        kind == .string || kind == .comment || lexicalStyle == "c:preprocessor" || lexicalStyle == "oscript:4"
            || lexicalStyle == "cobol:9" || lexicalStyle == "vb:5"
            || lexicalStyle.hasPrefix("ruby:interpolation:")
            || lexicalStyle == "objc:9"
            || lexicalStyle == "r:10" || lexicalStyle == "r:11" || lexicalStyle == "lua:9"
            || lexicalStyle == "script:9"
            || lexicalStyle == "nncrontab:2"
            || lexicalStyle == "ada:11"
            || lexicalStyle == "autoit:12"
            || lexicalStyle == "erlang:19" || lexicalStyle == "erlang:31"
            || lexicalStyle == "haskell:17" || lexicalStyle == "haskell:18"
            || ["pascal:5", "pascal:6", "pascal:14"].contains(lexicalStyle)
    }
}

public struct SyntaxState: Sendable, Equatable {
    public var blockEnd = ""
    public var quote: UInt8?
    public var diagnostic: String?
    var supplementalLanguageBlock: SupplementalLanguageBlock?
    var supplementalDocumentBlock: SupplementalDocumentBlock?
    var pendingPerlHeredocs: [SupplementalDocumentBlock] = []
    var perlScalarContinuation: PerlSourceContinuation?
    var perlLineProjection: PerlLineProjection?
    var perlCodeContext = PerlCodeContext()
    var markupHighlight: MarkupHighlightState?
    var phpFragmentLiteral: PHPDocumentString?
    var python = PythonLexicalState()
    var json = JSONLexicalState()
    var c = CLexicalState()
    var registry = RegistryLexicalState()
    var latex = LatexLexicalState()
    var lisp = LispLexicalState()
    var rust = RustLexicalState()
    var yaml = YAMLLexicalState()
    var powershell = PowerShellLexicalState()
    var objc = ObjCLexicalState()
    var r = RLexicalState()
    var lua = LuaLexicalState()
    var scriptCache = ScriptLexicalCache()
    var mssql = MSSQLLexicalState()
    var mssqlCache = MSSQLLexicalCache()
    var sql = SQLLexicalState()
    var sqlCache = SQLLexicalCache()
    var css = CSSLexicalState()
    var cssCache = CSSLexicalCache()
    var batch = BatchLexicalState()
    var batchCache = BatchLexicalCache()
    var toml = TOMLLexicalState()
    var tomlCache = TOMLLexicalCache()
    var cmake = CMakeLexicalState()
    var cmakeCache = CMakeLexicalCache()
    var pascal = PascalLexicalState()
    var pascalCache = PascalLexicalCache()
    var nncrontab = NncronLexicalState()
    var nncrontabCache = NncronLexicalCache()
    var asm = ASMLexicalState()
    var asmCache = ASMLexicalCache()
    var fortran = FortranLexicalState()
    var fortranCache = FortranLexicalCache()
    var ada = AdaLexicalState()
    var adaCache = AdaLexicalCache()
    var asn1 = ASN1LexicalState()
    var asn1Cache = ASN1LexicalCache()
    var autoit = AutoItLexicalState()
    var autoitCache = AutoItLexicalCache()
    var bash = BashLexicalCache()
    var ruby = RubyLexicalCache()
    var escript = EScriptLexicalCache()
    var forth = NativeRowCache<ForthScanner>()
    var kixtart = NativeRowCache<KiXtartScanner>()
    var avisynth = NativeRowCache<AviSynthScanner>()
    var smalltalk = NativeRowCache<SmalltalkScanner>()
    var gui4cli = NativeRowCache<Gui4CliScanner>()
    var csound = NativeRowCache<CsoundScanner>()
    var hollywood = NativeRowCache<HollywoodScanner>()
    var blitzbasic = NativeRowCache<NativeBasicScanner<BlitzBasicDialect>>()
    var purebasic = NativeRowCache<NativeBasicScanner<PureBasicDialect>>()
    var freebasic = NativeRowCache<NativeBasicScanner<FreeBasicDialect>>()
    var matlab = NativeRowCache<MatlabScanner>()
    var inno = NativeRowCache<InnoScanner>()
    var nsis = NativeRowCache<NSISScanner>()
    var nim = NativeRowCache<NimScanner>()
    var vhdl = NativeRowCache<VHDLScanner>()
    var tcl = NativeRowCache<TclScanner>()
    var verilog = NativeRowCache<VerilogScanner>()
    var erlang = NativeRowCache<ErlangScanner>()
    var caml = NativeRowCache<CamlScanner>()
    var sas = NativeRowCache<SASScanner>()
    var postScript = NativeRowCache<PostScriptScanner>()
    var haskell = NativeRowCache<HaskellScanner>()
    var gdscript = NativeRowCache<GDScriptScanner>()
    var visualProlog = NativeRowCache<VisualPrologScanner>()
    var baan = NativeRowCache<BaanScanner>()
    var oscript = NativeRowCache<OScriptScanner>()
    var cobol = NativeRowCache<COBOLScanner>()
    var visualBasic = NativeRowCache<VisualBasicScanner>()
    var structuredText = NativeRowCache<StructuredTextScanner>()
    var mmixal = MMIXALLexicalCache()
    var rebol = RebolLexicalCache()

    /// 业务作用：为行间词法传播建立中性状态。
    /// 参数说明: 无。
    /// 返回：未处于跨行注释或字符串的状态。
    public init() {}
}

public struct SyntaxScanner: Sendable {
    let language: LanguageDefinition
    let keywords: Set<String>
    let perlGrammarKeywords: Set<String>?
    let secondaryKeywords: Set<String>
    let globalClasses: Set<String>
    let documentationKeywords: Set<String>
    let snapshot: DocumentSnapshot?
    let deadline: ContinuousClock.Instant
    let rustResource: Data?
    let yamlRules: YAMLRules?
    let powershellRules: PowerShellRules?
    let objcRules: ObjCRules?
    let rRules: RRules?
    let luaRules: LuaRules?
    let scriptRules: ScriptRules?
    let mssqlRules: MSSQLRules?
    let sqlRules: SQLRules?
    let cssRules: CSSRules?
    let batchRules: BatchRules?
    let tomlRules: TOMLRules?
    let cmakeRules: CMakeRules?
    let pascalRules: PascalRules?
    let nncrontabRules: NncronRules?
    let asmRules: ASMRules?
    let spiceRules: SpiceRules?
    let fortranRules: FortranRules?
    let adaRules: AdaRules?
    let asn1Rules: ASN1Rules?
    let autoitRules: AutoItRules?
    let bashRules: BashHighlightRules?
    let rubyRules: RubyHighlightRules?
    let escriptRules: EScriptRules?
    let forthRules: NativeOrderedWordRules?
    let kixtartRules: NativeOrderedWordRules?
    let avisynthRules: NativeOrderedWordRules?
    let smalltalkRules: NativeOrderedWordRules?
    let gui4cliRules: NativeOrderedWordRules?
    let csoundRules: NativeOrderedWordRules?
    let hollywoodRules: NativeOrderedWordRules?
    let basicRules: NativeOrderedWordRules?
    let matlabRules: NativeOrderedWordRules?
    let innoRules: NativeOrderedWordRules?
    let nsisRules: NativeOrderedWordRules?
    let nimRules: NativeOrderedWordRules?
    let vhdlRules: NativeOrderedWordRules?
    let tclRules: NativeOrderedWordRules?
    let verilogRules: NativeOrderedWordRules?
    let erlangRules: NativeOrderedWordRules?
    let camlRules: NativeOrderedWordRules?
    let sasRules: NativeOrderedWordRules?
    let postScriptRules: NativeOrderedWordRules?
    let haskellRules: NativeOrderedWordRules?
    let gdscriptRules: NativeOrderedWordRules?
    let visualPrologRules: NativeOrderedWordRules?
    let baanRules: NativeOrderedWordRules?
    let oscriptRules: NativeOrderedWordRules?
    let cobolRules: NativeOrderedWordRules?
    let visualBasicRules: NativeOrderedWordRules?
    let structuredTextRules: NativeOrderedWordRules?
    let mmixalRules: NativeOrderedWordRules?
    let rebolRules: NativeOrderedWordRules?

    /// 业务作用：一次后台分析固定语言资源并复用关键字集合，逐行传播不重复构建整份资源。
    /// 参数说明:
    /// - language: 本次分析采用的不可变语言定义。
    /// - snapshot: 完整呈现时用于确认后续字面证据；为空时只传播当前片段的状态。
    /// - deadline: 所属完整操作的共同截止，为空时最多五秒。
    /// 返回：可跨后台任务传递的扫描上下文，词法状态由每个调用流程分别持有。
    public init(
        language: LanguageDefinition,
        snapshot: DocumentSnapshot? = nil,
        deadline: ContinuousClock.Instant? = nil
    ) {
        self.language = language
        perlGrammarKeywords = language.perlGrammarKeywords.map { Set($0) }
        self.deadline = min(deadline ?? .now.advanced(by: .seconds(5)), .now.advanced(by: .seconds(5)))
        if language.id == "rust" {
            rustResource = RustLexing.ruleIdentity(language: language, deadline: self.deadline)
        }
        else {
            rustResource = nil
        }
        yamlRules = language.id == "yaml" ? YAMLRules(language: language, deadline: self.deadline) : nil
        powershellRules =
            language.id == "powershell"
            ? PowerShellRules(language: language, deadline: self.deadline) : nil
        objcRules = language.id == "objc" ? ObjCRules(language: language, deadline: self.deadline) : nil
        rRules = language.id == "r" ? RRules(language: language, deadline: self.deadline) : nil
        luaRules = language.id == "lua" ? LuaRules(language: language, deadline: self.deadline) : nil
        mssqlRules = language.id == "mssql" ? MSSQLRules(language: language, deadline: self.deadline) : nil
        sqlRules = language.id == "sql" ? SQLRules(language: language, deadline: self.deadline) : nil
        cssRules = language.id == "css" ? CSSRules(language: language, deadline: self.deadline) : nil
        batchRules = language.id == "batch" ? BatchRules(language: language, deadline: self.deadline) : nil
        tomlRules = language.id == "toml" ? TOMLRules(language: language, deadline: self.deadline) : nil
        cmakeRules = language.id == "cmake" ? CMakeRules(language: language, deadline: self.deadline) : nil
        pascalRules = language.id == "pascal" ? PascalRules(language: language, deadline: self.deadline) : nil
        nncrontabRules =
            language.id == "nncrontab" ? NncronRules(language: language, deadline: self.deadline) : nil
        asmRules = language.id == "asm" ? ASMRules(language: language, deadline: self.deadline) : nil
        spiceRules = language.id == "spice" ? SpiceRules(language: language, deadline: self.deadline) : nil
        fortranRules =
            ["fortran", "fortran77"].contains(language.id)
            ? FortranRules(language: language, deadline: self.deadline) : nil
        adaRules = language.id == "ada" ? AdaRules(language: language, deadline: self.deadline) : nil
        asn1Rules = language.id == "asn1" ? ASN1Rules(language: language, deadline: self.deadline) : nil
        autoitRules = language.id == "autoit" ? AutoItRules(language: language, deadline: self.deadline) : nil
        bashRules =
            language.id == "bash" ? BashHighlightRules(language: language, deadline: self.deadline) : nil
        rubyRules =
            language.id == "ruby" ? RubyHighlightRules(language: language, deadline: self.deadline) : nil
        escriptRules =
            language.id == "escript" ? EScriptRules(language: language, deadline: self.deadline) : nil
        forthRules =
            language.id == "forth"
            ? NativeOrderedWordRules(
                language: language,
                identifier: "forth",
                channels: ["instre1", "instre2", "type1", "type2", "type3", "type4"],
                styleIDs: 0...11,
                deadline: self.deadline
            ) : nil
        kixtartRules =
            language.id == "kix" && language.lexicalStyles?["31"] != nil
            ? NativeOrderedWordRules(
                language: language,
                identifier: "kix",
                channels: ["instre1", "instre2", "type1"],
                styleIDs: 0...10,
                deadline: self.deadline
            ) : nil
        avisynthRules = AviSynthScanner.configured(language, deadline: self.deadline)
        gui4cliRules = Gui4CliScanner.configured(language, deadline: self.deadline)
        csoundRules = CsoundScanner.configured(language, deadline: self.deadline)
        hollywoodRules = HollywoodScanner.configured(language, deadline: self.deadline)
        basicRules = NativeBasicLanguage.configured(language, deadline: self.deadline)
        matlabRules = MatlabScanner.configured(language, deadline: self.deadline)
        innoRules = InnoScanner.configured(language, deadline: self.deadline)
        nsisRules = NSISScanner.configured(language, deadline: self.deadline)
        nimRules = NimScanner.configured(language, deadline: self.deadline)
        vhdlRules = VHDLScanner.configured(language, deadline: self.deadline)
        tclRules = TclScanner.configured(language, deadline: self.deadline)
        verilogRules = VerilogScanner.configured(language, deadline: self.deadline)
        erlangRules = ErlangScanner.configured(language, deadline: self.deadline)
        camlRules = CamlScanner.configured(language, deadline: self.deadline)
        sasRules = SASScanner.configured(language, deadline: self.deadline)
        postScriptRules = PostScriptScanner.configured(language, deadline: self.deadline)
        haskellRules = HaskellScanner.configured(language, deadline: self.deadline)
        gdscriptRules = GDScriptScanner.configured(language, deadline: self.deadline)
        visualPrologRules = VisualPrologScanner.configured(language, deadline: self.deadline)
        baanRules = BaanScanner.configured(language, deadline: self.deadline)
        oscriptRules = OScriptScanner.configured(language, deadline: self.deadline)
        cobolRules = COBOLScanner.configured(language, deadline: self.deadline)
        visualBasicRules = VisualBasicScanner.configured(language, deadline: self.deadline)
        structuredTextRules = StructuredTextScanner.configured(language, deadline: self.deadline)
        smalltalkRules =
            language.id == "smalltalk"
            ? NativeOrderedWordRules(
                language: language,
                identifier: "smalltalk",
                channels: ["instre1"],
                styleIDs: 0...16,
                comparisonBytes: 255,
                deadline: self.deadline
            ) : nil
        mmixalRules =
            language.id == "mmixal"
            ? NativeOrderedWordRules(
                language: language,
                identifier: "mmixal",
                channels: ["instre1", "instre2", "type1"],
                styleIDs: 0...17,
                deadline: self.deadline
            ) : nil
        rebolRules = RebolLexing.rules(language: language, deadline: self.deadline)
        scriptRules =
            ["javascript.js", "typescript"].contains(language.id)
            ? ScriptRules(language: language, deadline: self.deadline) : nil
        self.snapshot =
            [
                "python", "escseq", "errorlist", "ini", "props", "diff", "makefile", "registry", "ihex",
                "srec", "tehex", "tex", "latex", "lisp", "scheme", "c", "cpp", "rust", "yaml", "powershell",
                "objc", "r", "lua", "mssql", "sql", "css", "batch", "toml", "cmake", "pascal", "nncrontab",
                "asm", "fortran", "fortran77", "ada", "asn1", "autoit", "bash", "ruby", "spice", "escript",
                "forth", "mmixal", "rebol", "kix", "avs", "smalltalk", "gui4cli", "csound", "hollywood",
                "matlab", "inno", "nsis", "nim", "vhdl", "tcl", "verilog", "erlang", "caml", "sas",
                "postscript", "haskell", "gdscript", "visualprolog", "baanc", "oscript", "cobol", "vb",
                "fcST", "html", "xml", "php", "jsp", "asp", "javascript", "perl",
            ].contains(
                language.id
            ) || language.usesSharedCLexer || NativeBasicLanguage(rawValue: language.id) != nil
            ? snapshot : nil
        if [
            "makefile", "rust", "yaml", "powershell", "objc", "r", "lua", "javascript.js", "typescript",
            "mssql", "sql", "css", "batch", "toml", "cmake", "pascal", "nncrontab", "asm", "fortran",
            "fortran77", "ada", "asn1", "autoit", "bash", "ruby", "spice", "escript", "forth", "kix", "avs",
            "smalltalk", "gui4cli", "csound", "hollywood", "matlab", "inno", "nsis", "nim", "vhdl", "tcl",
            "verilog", "erlang", "caml", "sas", "postscript", "haskell", "gdscript", "visualprolog", "baanc",
            "oscript", "cobol", "vb", "fcST",
        ]
        .contains(language.id) || NativeBasicLanguage(rawValue: language.id) != nil {
            // 独立扫描器已经有界复验有效词表，不能再为未使用的聚合字段建立额外集合。
            keywords = []
            secondaryKeywords = []
            globalClasses = []
            documentationKeywords = []
            return
        }
        keywords = Set(
            (language.usesSharedCLexer || ["python", "lisp", "scheme"].contains(language.id))
                ? language.keywordGroups?["instre1"] ?? language.keywords : language.keywords
        )
        secondaryKeywords = Set(
            language.keywordGroups?[language.usesSharedCLexer ? "type1" : "instre2"] ?? []
        )
        globalClasses = Set(language.usesSharedCLexer ? language.keywordGroups?["instre2"] ?? [] : [])
        documentationKeywords = Set(
            language.usesSharedCLexer && !["c", "cpp"].contains(language.id)
                ? language.keywordGroups?["cppDocumentation"] ?? []
                : language.keywordGroups?["type2"] ?? []
        )
    }

    /// 业务作用：在固定语言定义下识别当前行并更新其后续词法状态。
    /// 参数说明:
    /// - text: 当前完整行或连续片段。
    /// - base: 当前片段在原始正文中的 UTF-8 起点。
    /// - state: 当前流程独立持有的行首状态，结束后推进到下一行。
    /// 返回：当前片段的语法呈现范围，不修改正文。
    public func highlight(_ text: String, base: Int, state: inout SyntaxState) -> [SyntaxToken] {
        if language.id == "perl" {
            if let tokens = perlFragment(text, base: base, state: &state) {
                return tokens
            }
        }
        else if state.perlLineProjection != nil {
            // 其它语言不能承接已经预读到 Perl 行尾的词法状态。
            state.diagnostic = "未完成的 Perl 行内片段不能切换语言。"
            return []
        }
        if let native = nativeHighlight(text, base: base, state: &state) {
            return native
        }
        if language.usesSharedCLexer {
            return CLexing.highlight(
                text,
                base: base,
                language: language.id,
                keywords: keywords,
                secondaryKeywords: secondaryKeywords,
                globalClasses: globalClasses,
                documentationKeywords: documentationKeywords,
                snapshot: snapshot,
                scriptRules: scriptRules,
                deadline: deadline,
                state: &state
            )
        }
        if language.id == "json" || language.id == "json5" {
            return JSONLexing.highlight(
                text,
                base: base,
                extended: language.id == "json5",
                rules: language.identifierRules,
                deadline: deadline,
                state: &state
            )
        }
        if language.id == "python" {
            return PythonLexing.highlight(
                text,
                base: base,
                keywords: keywords,
                secondaryKeywords: secondaryKeywords,
                rules: language.identifierRules,
                snapshot: snapshot,
                deadline: deadline,
                state: &state
            )
        }
        if ["html", "xml", "php", "jsp", "asp"].contains(language.id) {
            return MarkupHighlighting.highlight(
                text,
                base: base,
                language: language,
                keywords: keywords,
                snapshot: snapshot,
                deadline: deadline,
                state: &state
            )
        }
        if language.id == "javascript" {
            return ScriptLexing.highlight(
                text,
                base: base,
                language: "javascript.js",
                snapshot: snapshot,
                rules: language.embeddedScriptRules,
                deadline: deadline,
                state: &state
            )
        }
        return SyntaxEngine.scan(
            text,
            base: base,
            language: language,
            keywords: keywords,
            perlGrammarKeywords: perlGrammarKeywords,
            snapshot: snapshot,
            state: &state,
            deadline: deadline
        )
    }
}
