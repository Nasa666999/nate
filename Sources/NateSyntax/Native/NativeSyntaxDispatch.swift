import Foundation
import NateCore

extension SyntaxScanner {
    /// 业务作用：独立词法器按固定语言与同源状态分派，旧原生状态失去语言资格时拒绝继续解释。
    /// 参数说明:
    /// - text: 当前完整行或已确认的连续显示片段。
    /// - base: 当前片段在固定原文中的字节起点。
    /// - state: 本次调用流程独立持有的完整连续状态。
    /// 返回：适用词法器的完整结果，拒绝时返回空数组及诊断；其它语言返回空值交由通用入口处理。
    func nativeHighlight(_ text: String, base: Int, state: inout SyntaxState) -> [SyntaxToken]? {
        if language.id == StructuredTextScanner.identifier {
            return rowHighlight(
                text,
                base: base,
                rules: structuredTextRules,
                cache: \.structuredText,
                state: &state
            )
        }
        // 块注释的连续范围只在当前 Structured Text 定义下有意义。
        guard state.structuredText.rules == nil else {
            state.diagnostic = "词法语言已改变，不能继续 Structured Text 的原状态。"
            return []
        }
        // 声明作用域和物理指示列必须与固定 COBOL 源一致，不能跨语言续接。
        guard state.cobol.rules == nil || language.id == "cobol" else {
            state.diagnostic = "词法语言已改变，不能继续 COBOL 的原状态。"
            return []
        }
        // 真正的物理结束符决定 REM 延续，不能把旧 VB 行状态交给另一种语言。
        guard state.visualBasic.rules == nil || language.id == "vb" else {
            state.diagnostic = "词法语言已改变，不能继续 VB 的原状态。"
            return []
        }
        // OScript 的文档指令、真实字面和续接行首只有同一冻结原文及词表才可恢复。
        guard state.oscript.rules == nil || language.id == "oscript" else {
            state.diagnostic = "词法语言已改变，不能继续 OScript 的原状态。"
            return []
        }
        // BaanC 文档和字符串续行依赖固定原文与九组词表，不能向其它语言传播原状态。
        guard state.baan.rules == nil || language.id == "baanc" else {
            state.diagnostic = "词法语言已改变，不能继续 BaanC 的原状态。"
            return []
        }
        if language.id == "cobol" {
            return rowHighlight(text, base: base, rules: cobolRules, cache: \.cobol, state: &state)
        }
        if language.id == "vb" {
            return rowHighlight(
                text,
                base: base,
                rules: visualBasicRules,
                cache: \.visualBasic,
                state: &state
            )
        }
        if language.id == "baanc" {
            return rowHighlight(text, base: base, rules: baanRules, cache: \.baan, state: &state)
        }
        if language.id == "oscript" {
            return rowHighlight(text, base: base, rules: oscriptRules, cache: \.oscript, state: &state)
        }
        // 嵌套注释、原样字面和嵌入语法只有同一语言词表及固定正文才能继续使用旧状态。
        guard state.visualProlog.rules == nil || language.id == "visualprolog" else {
            state.diagnostic = "词法语言已改变，不能继续 Visual Prolog 的原状态。"
            return []
        }
        if language.id == "visualprolog" {
            return rowHighlight(
                text,
                base: base,
                rules: visualPrologRules,
                cache: \.visualProlog,
                state: &state
            )
        }
        // GDScript 的真实字符串、路径及声明只可在同源规则和固定正文内续接。
        guard state.gdscript.rules == nil || language.id == "gdscript" else {
            state.diagnostic = "词法语言已改变，不能继续 GDScript 的原状态。"
            return []
        }
        if language.id == "gdscript" {
            return rowHighlight(text, base: base, rules: gdscriptRules, cache: \.gdscript, state: &state)
        }
        // Haskell 的嵌套注释、预处理和字面只能从同一冻结正文及语言规则继续。
        guard state.haskell.rules == nil || language.id == "haskell" else {
            state.diagnostic = "词法语言已改变，不能继续 Haskell 的原状态。"
            return []
        }
        if language.id == "haskell" {
            return rowHighlight(text, base: base, rules: haskellRules, cache: \.haskell, state: &state)
        }
        // 跨行的 PostScript 字面只承接同一原文及词表，语言切换后必须重新取得词法证据。
        guard state.postScript.rules == nil || language.id == "postscript" else {
            state.diagnostic = "词法语言已改变，不能继续 PostScript 的原状态。"
            return []
        }
        if language.id == "postscript" {
            return rowHighlight(text, base: base, rules: postScriptRules, cache: \.postScript, state: &state)
        }
        // 嵌套注释与 SML 字面间隔只能随同一语言规则及固定原文续接。
        guard state.caml.rules == nil || language.id == "caml" else {
            state.diagnostic = "词法语言已改变，不能继续 Caml 的原状态。"
            return []
        }
        if language.id == "caml" {
            return rowHighlight(text, base: base, rules: camlRules, cache: \.caml, state: &state)
        }
        // 跨行的 SAS 注释及字符串只能向同一规则和同一连续正文传播。
        guard state.sas.rules == nil || language.id == "sas" else {
            state.diagnostic = "词法语言已改变，不能继续 SAS 的原状态。"
            return []
        }
        if language.id == "sas" {
            return rowHighlight(text, base: base, rules: sasRules, cache: \.sas, state: &state)
        }
        // 引号原子与文档注释需要固定的 Erlang 词表，切换语言会收回原连续范围。
        guard state.erlang.rules == nil || language.id == "erlang" else {
            state.diagnostic = "词法语言已改变，不能继续 Erlang 的原状态。"
            return []
        }
        if language.id == "erlang" {
            return rowHighlight(text, base: base, rules: erlangRules, cache: \.erlang, state: &state)
        }
        // Verilog 保护段、注释及续行状态只沿当前定义和同一份冻结正文传播。
        guard state.verilog.rules == nil || language.id == "verilog" else {
            state.diagnostic = "词法语言已改变，不能继续 Verilog 的原状态。"
            return []
        }
        if language.id == "verilog" {
            return rowHighlight(text, base: base, rules: verilogRules, cache: \.verilog, state: &state)
        }
        // Tcl 替换和注释续行只在原语言、同一词表及相同冻结正文之间保留。
        guard state.tcl.rules == nil || language.id == "tcl" else {
            state.diagnostic = "词法语言已改变，不能继续 Tcl 的原状态。"
            return []
        }
        if language.id == "tcl" {
            return rowHighlight(text, base: base, rules: tclRules, cache: \.tcl, state: &state)
        }
        // VHDL 的块注释和跨行字符证据只能随原词表和同一份固定正文传播。
        guard state.vhdl.rules == nil || language.id == "vhdl" else {
            state.diagnostic = "词法语言已改变，不能继续 VHDL 的原状态。"
            return []
        }
        if language.id == "vhdl" {
            return rowHighlight(text, base: base, rules: vhdlRules, cache: \.vhdl, state: &state)
        }
        // 原生嵌套注释和跨行字面只属于当前 Nim 规则及同一份冻结正文。
        guard state.nim.rules == nil || language.id == "nim" else {
            state.diagnostic = "词法语言已改变，不能继续 Nim 的原状态。"
            return []
        }
        if language.id == "nim" {
            return rowHighlight(text, base: base, rules: nimRules, cache: \.nim, state: &state)
        }
        // 安装脚本的注释和字面状态必须与进入时的实际语言一致。
        guard state.nsis.rules == nil || language.id == "nsis" else {
            state.diagnostic = "词法语言已改变，不能继续 NSIS 的原状态。"
            return []
        }
        if language.id == "nsis" {
            return rowHighlight(text, base: base, rules: nsisRules, cache: \.nsis, state: &state)
        }
        // 未完成的安装指令和 Pascal 注释只允许在原语言及原正文上延续。
        guard state.inno.rules == nil || language.id == "inno" else {
            state.diagnostic = "词法语言已改变，不能继续 Inno Setup 的原状态。"
            return []
        }
        if language.id == "inno" {
            return rowHighlight(text, base: base, rules: innoRules, cache: \.inno, state: &state)
        }
        // 多行注释和已确认的原生名称只属于同一方言，变更语言后拒绝继承原状态。
        guard (state.blitzbasic.rules == nil || language.id == "blitzbasic"),
            (state.purebasic.rules == nil || language.id == "purebasic"),
            (state.freebasic.rules == nil || language.id == "freebasic")
        else {
            state.diagnostic = "词法语言已改变，不能继续 Basic 的原状态。"
            return []
        }
        switch NativeBasicLanguage(rawValue: language.id) {
        case .blitzbasic:
            return rowHighlight(text, base: base, rules: basicRules, cache: \.blitzbasic, state: &state)
        case .purebasic:
            return rowHighlight(text, base: base, rules: basicRules, cache: \.purebasic, state: &state)
        case .freebasic:
            return rowHighlight(text, base: base, rules: basicRules, cache: \.freebasic, state: &state)
        case nil:
            break
        }
        // 只有同一 MATLAB 正文可以继承索引、参数块及跨行注释状态。
        guard state.matlab.rules == nil || language.id == "matlab" else {
            state.diagnostic = "词法语言已改变，不能继续 MATLAB 的原状态。"
            return []
        }
        if language.id == "matlab" {
            return rowHighlight(text, base: base, rules: matlabRules, cache: \.matlab, state: &state)
        }
        // 块注释与双方括号原文只可在当前 Hollywood 语言和同一正文中继续传播。
        guard state.hollywood.rules == nil || language.id == "hollywood" else {
            state.diagnostic = "词法语言已改变，不能继续 Hollywood 的原状态。"
            return []
        }
        if language.id == "hollywood" {
            return rowHighlight(text, base: base, rules: hollywoodRules, cache: \.hollywood, state: &state)
        }
        // 连续反斜杠行绑定当前原文与词表，改变语言后立即撤销先前续行的分类资格。
        guard state.csound.rules == nil || language.id == "csound" else {
            state.diagnostic = "词法语言已改变，不能继续 Csound 的原状态。"
            return []
        }
        if language.id == "csound" {
            return rowHighlight(text, base: base, rules: csoundRules, cache: \.csound, state: &state)
        }
        // 命令起点和未闭合引号仅属于同一 Gui4Cli 语言及正文，切换语言后撤销此续接资格。
        guard state.gui4cli.rules == nil || language.id == "gui4cli" else {
            state.diagnostic = "词法语言已改变，不能继续 Gui4Cli 的原状态。"
            return []
        }
        if language.id == "gui4cli" {
            return rowHighlight(text, base: base, rules: gui4cliRules, cache: \.gui4cli, state: &state)
        }
        // Smalltalk 引号和注释只可在原语言继续，改变语言后撤销旧词法状态。
        guard state.smalltalk.rules == nil || language.id == "smalltalk" else {
            state.diagnostic = "词法语言已改变，不能继续 Smalltalk 的原状态。"
            return []
        }
        if language.id == "smalltalk" {
            return rowHighlight(text, base: base, rules: smalltalkRules, cache: \.smalltalk, state: &state)
        }
        // 两种嵌套注释、三引号和 CR 候选只在相同的 AviSynth 规则下取得续接资格。
        guard state.avisynth.rules == nil || language.id == "avs" else {
            state.diagnostic = "词法语言已改变，不能继续 AviSynth 的原状态。"
            return []
        }
        if language.id == "avs" {
            return rowHighlight(text, base: base, rules: avisynthRules, cache: \.avisynth, state: &state)
        }
        // 块注释与引号只有在继续处理 KiXtart 时才保留原来的续接资格。
        guard state.kixtart.rules == nil || language.id == "kix" else {
            state.diagnostic = "词法语言已改变，不能继续 KiXtart 的原状态。"
            return []
        }
        if language.id == "kix" {
            return rowHighlight(text, base: base, rules: kixtartRules, cache: \.kixtart, state: &state)
        }
        // REBOL 的前言及嵌套字面只能在同一语言资源和连续原文中继承。
        guard state.rebol.rules == nil || language.id == "rebol" else {
            state.diagnostic = "词法语言已改变，不能继续 REBOL 的原状态。"
            return []
        }
        if language.id == "rebol" {
            return RebolLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: rebolRules,
                deadline: deadline,
                state: &state
            )
        }
        // 文件行首可能延续字面的结束动作，语言改变必须收回旧检查点的使用资格。
        guard state.mmixal.rules == nil || language.id == "mmixal" else {
            state.diagnostic = "词法语言已改变，不能继续 MMIXAL 的原状态。"
            return []
        }
        if language.id == "mmixal" {
            return MMIXALLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: mmixalRules,
                deadline: deadline,
                state: &state
            )
        }
        // Forth 仍可持有原正文的定义和字面，切到其它语言后立即收回续接资格。
        guard state.forth.rules == nil || language.id == "forth" else {
            state.diagnostic = "词法语言已改变，不能继续 Forth 的原状态。"
            return []
        }
        if language.id == "forth" {
            return rowHighlight(text, base: base, rules: forthRules, cache: \.forth, state: &state)
        }
        // eScript 的续行组可保留注释或字面，切换语言后旧的同源状态立即失效。
        guard state.escript.rules == nil || language.id == "escript" else {
            state.diagnostic = "词法语言已改变，不能继续 eScript 的原状态。"
            return []
        }
        if language.id == "escript" {
            return EScriptLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: escriptRules,
                deadline: deadline,
                state: &state
            )
        }
        // Ruby 的字面、文档注释及数据段需要完整词法身份，切换语言时先撤销旧传播资格。
        guard state.ruby.rules == nil || language.id == "ruby" else {
            state.diagnostic = "词法语言已改变，不能继续 Ruby 的原状态。"
            return []
        }
        if language.id == "ruby" {
            return RubyLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: rubyRules,
                deadline: deadline,
                state: &state
            )
        }
        // Bash 的引用和 here-document 属于固定规则及原正文，语言切换须重新建立来源资格。
        guard state.bash.identity == nil || language.id == "bash" else {
            state.diagnostic = "词法语言已改变，不能继续 Bash 的原状态。"
            return []
        }
        if language.id == "bash" {
            return BashLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: bashRules,
                deadline: deadline,
                state: &state
            )
        }
        // AutoIt 的块注释、include 与续行字面只属于同一完整规则，语言切换必须重建原文资格。
        guard state.autoit.resource == nil || language.id == "autoit" else {
            state.diagnostic = "词法语言已改变，不能继续 AutoIt 的原状态。"
            return []
        }
        if language.id == "autoit" {
            return AutoItLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: autoitRules,
                deadline: deadline,
                state: &state
            )
        }
        // OID 与跨行字符串只属于同一 ASN.1 规则，语言切换必须重建连续原文资格。
        guard state.asn1.resource == nil || language.id == "asn1" else {
            state.diagnostic = "词法语言已改变，不能继续 ASN.1 的原状态。"
            return []
        }
        if language.id == "asn1" {
            return ASN1Lexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: asn1Rules,
                deadline: deadline,
                state: &state
            )
        }
        // Ada 属性撇号和原生字面绑定同一规则，切换语言不得继承旧原文状态。
        guard state.ada.resource == nil || language.id == "ada" else {
            state.diagnostic = "词法语言已改变，不能继续 Ada 的原状态。"
            return []
        }
        if language.id == "ada" {
            return AdaLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: adaRules,
                deadline: deadline,
                state: &state
            )
        }
        // 固定列、续行及字面资格绑定格式和来源，另一语言不能继续使用此前的原文状态。
        guard state.fortran.resource == nil || ["fortran", "fortran77"].contains(language.id) else {
            state.diagnostic = "词法语言已改变，不能继续 Fortran 的原状态。"
            return []
        }
        if ["fortran", "fortran77"].contains(language.id) {
            return FortranLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: fortranRules,
                deadline: deadline,
                state: &state
            )
        }
        // 汇编指令、引号及续行资格属于同一完整规则，语言切换必须撤销旧状态。
        guard state.asm.resource == nil || language.id == "asm" else {
            state.diagnostic = "词法语言已改变，不能继续汇编的原状态。"
            return []
        }
        if language.id == "asm" {
            return ASMLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: asmRules,
                deadline: deadline,
                state: &state
            )
        }
        // nnCron 环境变量及字面资格属于同一完整规则，语言切换不能延续此前的原文状态。
        guard state.nncrontab.resource == nil || language.id == "nncrontab" else {
            state.diagnostic = "词法语言已改变，不能继续 nnCron 的原状态。"
            return []
        }
        if language.id == "nncrontab" {
            return NncronLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: nncrontabRules,
                deadline: deadline,
                state: &state
            )
        }
        // Pascal 声明、汇编及多行字面属于同一完整规则，语言变化必须撤销旧状态资格。
        guard state.pascal.resource == nil || language.id == "pascal" else {
            state.diagnostic = "词法语言已改变，不能继续 Pascal 的原状态。"
            return []
        }
        if language.id == "pascal" {
            return PascalLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: pascalRules,
                deadline: deadline,
                state: &state
            )
        }
        // CMake 引号及变量资格属于同一完整规则，语言变化必须重建连续证据。
        guard state.cmake.resource == nil || language.id == "cmake" else {
            state.diagnostic = "词法语言已改变，不能继续 CMake 的原状态。"
            return []
        }
        if language.id == "cmake" {
            return CMakeLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: cmakeRules,
                deadline: deadline,
                state: &state
            )
        }
        // TOML 后继键名与行元数据属于同一规则，语言变化必须重建连续证据。
        guard state.toml.resource == nil || language.id == "toml" else {
            state.diagnostic = "词法语言已改变，不能继续 TOML 的原状态。"
            return []
        }
        if language.id == "toml" {
            return TOMLLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: tomlRules,
                deadline: deadline,
                state: &state
            )
        }
        // Batch 文本命令资格属于完整物理行，语言变化必须重建连续证据。
        guard state.batch.resource == nil || language.id == "batch" else {
            state.diagnostic = "词法语言已改变，不能继续 Batch 的原状态。"
            return []
        }
        if language.id == "batch" {
            return BatchLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: batchRules,
                deadline: deadline,
                state: &state
            )
        }
        // CSS 未决段可以影响此前物理行，语言切换必须重建该语言自己的连续证据。
        guard state.css.resource == nil || language.id == "css" else {
            state.diagnostic = "词法语言已改变，不能继续 CSS 的原状态。"
            return []
        }
        if language.id == "css" {
            return CSSLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: cssRules,
                deadline: deadline,
                state: &state
            )
        }
        // SQL 的引号和物理分类缓存属于自己的规则，切换语言必须显式重建连续状态。
        guard state.sql.resource == nil || language.id == "sql" else {
            state.diagnostic = "词法语言已改变，不能继续 SQL 的原状态。"
            return []
        }
        if language.id == "sql" {
            return SQLLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: sqlRules,
                deadline: deadline,
                state: &state
            )
        }
        // T-SQL 前向证据属于自己的语言规则，切换语言必须从中性状态开始，不能继续旧缓存。
        guard state.mssql.resource == nil || language.id == "mssql" else {
            state.diagnostic = "词法语言已改变，不能继续 T-SQL 的原状态。"
            return []
        }
        if language.id == "mssql" {
            return MSSQLLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: mssqlRules,
                deadline: deadline,
                state: &state
            )
        }
        if ["javascript.js", "typescript"].contains(language.id) {
            return ScriptLexing.highlight(
                text,
                base: base,
                language: language.id,
                snapshot: snapshot,
                rules: scriptRules,
                deadline: deadline,
                state: &state
            )
        }
        if language.id == "lua" {
            return LuaLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: luaRules,
                deadline: deadline,
                state: &state
            )
        }
        if language.id == "r" {
            return RLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: rRules,
                deadline: deadline,
                state: &state
            )
        }
        if language.id == "objc" {
            return ObjCLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: objcRules,
                deadline: deadline,
                state: &state
            )
        }
        if language.id == "powershell" {
            return PowerShellLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: powershellRules,
                deadline: deadline,
                state: &state
            )
        }
        if language.id == "yaml" {
            return YAMLLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: yamlRules,
                deadline: deadline,
                state: &state
            )
        }
        if language.id == "rust" {
            return RustLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                language: language,
                resource: rustResource,
                deadline: deadline,
                state: &state
            )
        }
        if ["lisp", "scheme"].contains(language.id) {
            return LispLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                language: language.id,
                styles: language.lexicalStyles,
                keywords: keywords,
                secondary: secondaryKeywords,
                deadline: deadline,
                state: &state
            )
        }
        if language.id == "latex" {
            return LatexLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                styles: language.lexicalStyles,
                deadline: deadline,
                state: &state
            )
        }
        if language.id == "registry" {
            return RegistryLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                styles: language.lexicalStyles,
                deadline: deadline,
                state: &state
            )
        }
        if ["ini", "props", "diff", "makefile", "ihex", "srec", "tehex", "tex", "spice"].contains(language.id)
        {
            let mode: LineLexicalMode =
                language.id == "makefile"
                ? .makefile : (LineLexicalMode(rawValue: language.id) ?? .properties)
            return PropertyLexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                styles: language.lexicalStyles,
                mode: mode,
                directives: language.id == "makefile" ? language.keywords : [],
                spice: spiceRules,
                deadline: deadline,
                state: &state
            )
        }
        if ["escseq", "errorlist"].contains(language.id) {
            return ANSILexing.highlight(
                text,
                base: base,
                snapshot: snapshot,
                styles: language.terminalStyles,
                errorList: language.id == "errorlist",
                deadline: deadline,
                state: &state
            )
        }
        return nil
    }

    /// 业务作用：原生物理行词法只承接当前语言自己的状态，交叉语言或未确认来源不发布样式。
    /// 参数说明:
    /// - text: 当前待分类的连续原始片段。
    /// - base: 片段在原文中的字节起点。
    /// - rules: 本轮固定的语言词表和样式。
    /// - cache: 当前语言在完整词法状态中的独立缓存位置。
    /// - state: 持有各语言传播结果和诊断的独立状态。
    /// 返回：完整且有界的类别投影。规则、原文或其它状态无效时只记录诊断。
    private func rowHighlight<Lexer: NativeRowLexer>(
        _ text: String,
        base: Int,
        rules: NativeOrderedWordRules?,
        cache: WritableKeyPath<SyntaxState, NativeRowCache<Lexer>>,
        state: inout SyntaxState
    ) -> [SyntaxToken] {
        guard state.diagnostic == nil else {
            return []
        }
        var unrelated = state
        unrelated[keyPath: cache] = NativeRowCache()
        // 切换语言时旧模式仍可能持有未闭合字面，只有当前语言缓存通过完整复验才继续。
        guard unrelated == SyntaxState() else {
            state.diagnostic = "原生高亮不能继承其它语言的词法状态。"
            return []
        }
        do {
            return try NativeRowLexing<Lexer>.highlight(
                text,
                base: base,
                snapshot: snapshot,
                rules: rules,
                deadline: deadline,
                cache: &state[keyPath: cache]
            )
        }
        catch {
            state.diagnostic = error.localizedDescription
            return []
        }
    }
}
