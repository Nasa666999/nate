import AppKit
import NateCore
import NatePlatform
import NateStorage

@MainActor
struct NatePluginReplacement {
    let plugin: NateInstalledPlugin
    let command: NatePluginCommand
    let source: NatePluginSource
    let transaction: PreparedTransaction
}

@MainActor
struct NatePluginSource {
    let proof: RunCommandSourceProof
    let snapshot: DocumentSnapshot
    let range: ByteRange

    /// 业务作用：固定插件明确读取的当前真实文档和原字节范围，不借用旧视图或输入法候选。
    /// 参数说明:
    /// - application: 当前实际工作区。
    /// - command: 用户明确选中的已安装命令。
    /// 返回：全文或单个有效连续选区的原快照；候选、无选区、权限不足或超量时拒绝。
    init(application: ApplicationController, command: NatePluginCommand) throws {
        guard let document = application.active, let window = application.mainWindow,
            !document.closing, !document.buffer.isEditingSuspended,
            window.editor.document === document.buffer,
            !window.hasMarkedEditorInput, !window.incrementalSearch.isEditingInput,
            application.findWindow?.isEditingInput != true,
            application.documents.contains(where: {
                $0 === document
            }), command.output != .replace || !document.buffer.isReadOnly
        else {
            throw NateError.message("当前正文或编辑权限不可用，请结束输入法候选后重试。")
        }
        let editor = window.editor
        snapshot = document.buffer.snapshot
        if command.input == .selection {
            guard let state = editor.viewSelectionState, state == document.buffer.selectionState,
                !editor.hasStaleRectangleLayout, let selection = state.singleStreamRange, !selection.isEmpty
            else {
                throw NateError.message("请先在正文中选中一个普通连续范围。")
            }
            range = selection
        }
        else {
            range = ByteRange(0, snapshot.text.byteCount)
        }
        guard range.count <= NatePluginPackage.maximumTextBytes else {
            throw NateError.message("本次插件正文输入超过 4 MiB，请缩小范围。")
        }
        proof = RunCommandSourceProof(document: document, window: window, editor: editor)
    }

    /// 业务作用：只在当前编辑器仍持有原权限时允许取得输出或执行替换。
    /// 参数说明:
    /// - application: 当前界面和工作区。
    /// - writing: 是否要提交原选区替换。
    /// 返回：原来源完整有效，且需要写入时仍可编辑，才为真。
    func matches(_ application: ApplicationController, writing: Bool) -> Bool {
        proof.matches(application) && !proof.document.buffer.isEditingSuspended
            && (!writing || !proof.document.buffer.isReadOnly)
    }
}

private struct NativePluginExecutionResult: Sendable {
    let text: String
    let transaction: PreparedTransaction?
}

extension ApplicationController {
    /// 业务作用：运行需明确确认实际插件、命令和正文输入范围，再在后台发送已固定原字节。
    /// 参数说明: 无。
    /// 返回：显示本次授权范围；无来源、取消或只读时不启动程序。
    func requestNativePluginRun() {
        guard !closing, nativePlugins.task == nil, let panel = nativePlugins.panel,
            let plugin = panel.selected, let command = panel.selectedCommand
        else {
            return
        }
        nativePlugins.pending = nil
        panel.showResult("", replacement: false)
        do {
            let source =
                command.input == .none ? nil : try NatePluginSource(application: self, command: command)
            let input =
                source.map {
                    "\($0.proof.name) · \(command.input.displayName) · \($0.range.count) 字节"
                } ?? command.input.displayName
            let output = command.output == .replace ? "结果可在预览后确认替换。" : "结果以只读文本预览。"
            confirmNativePlugin(
                in: panel,
                title: "运行“\(command.title)”？",
                details: "\(plugin.manifest.name) · \(plugin.manifest.id)\n输入：\(input)\n\(output)",
                button: "运行"
            ) { [weak self] in
                self?.startNativePluginRun(plugin, command: command, source: source, in: panel)
            }
        }
        catch {
            panel.status.stringValue = error.localizedDescription
        }
    }

    /// 业务作用：按原安装和原正文执行一次，分别复验程序前后的权限与来源。
    /// 参数说明:
    /// - plugin: 用户确认的原安装记录。
    /// - command: 原清单中明确授权的命令。
    /// - source: 本次发送的原范围，空值仅用于无正文命令。
    /// - panel: 原确认及结果窗口。
    /// 返回：有效成功完整输出进入预览；失权、非零退出和错误不发布替换。
    func startNativePluginRun(
        _ plugin: NateInstalledPlugin,
        command: NatePluginCommand,
        source: NatePluginSource?,
        in panel: NatePluginWindow
    ) {
        let writing = command.output == .replace
        // 用户在确认期间可能切换文档、编辑或改变插件选择，旧确认不能发送任何新来源。
        guard panel.selected == plugin, panel.selectedCommand == command,
            (source == nil) == (command.input == .none), source?.matches(self, writing: writing) != false
        else {
            panel.status.stringValue = "插件选择或正文已变化，请重新确认运行。"
            return
        }
        guard let store = nativePluginStore(in: panel) else {
            return
        }
        let snapshot = source?.snapshot
        let range = source?.range
        performNativePluginWork(in: panel, message: "正在运行插件“\(command.title)”。", running: true) { token in
            let code = try store.executable(for: plugin) {
                !token.isCancelled
            }
            let bytes: Data
            if let snapshot, let range {
                bytes = Data(snapshot.text.bytes(in: range))
            }
            else {
                bytes = Data()
            }
            let output = try NatePluginExecutable.run(code, command: command.id, input: bytes) {
                token.isCancelled
            }
            guard output.status == 0 else {
                throw NateError.message("插件退出状态为 \(output.status)，没有采用其输出。")
            }
            // 插件运行过程中被更新、卸载或磁盘改写时，旧执行结果没有呈现和编辑权。
            guard try store.installed(plugin.manifest.id, permit: { !token.isCancelled }) == plugin else {
                throw NateError.message("插件安装已改变，已撤回旧结果。")
            }
            let transaction: PreparedTransaction?
            if writing, let snapshot, let range {
                transaction = try PreparedTransaction(
                    snapshot: snapshot,
                    edits: [TextEdit(range, output.output)],
                    name: "插件：" + command.title
                )
            }
            else {
                transaction = nil
            }
            return NativePluginExecutionResult(text: output.output, transaction: transaction)
        } done: { [weak self] result in
            guard let self else {
                return
            }
            guard panel.selected == plugin, panel.selectedCommand == command,
                source?.matches(self, writing: writing) != false
            else {
                panel.status.stringValue = "原正文、选区或插件已变化，旧结果已失效。"
                return
            }
            if let transaction = result.transaction, let source {
                self.nativePlugins.pending = NatePluginReplacement(
                    plugin: plugin,
                    command: command,
                    source: source,
                    transaction: transaction
                )
            }
            panel.showResult(result.text, replacement: result.transaction != nil)
            panel.status.stringValue =
                result.transaction == nil
                ? "插件输出完成（\(result.text.utf8.count) 字节）。"
                : "已准备替换预览（\(result.text.utf8.count) 字节），确认后才修改原范围。"
        }
    }

    /// 业务作用：只有原安装、原正文和原选择都未变化时，才提交一次可撤销替换。
    /// 参数说明: 无。
    /// 返回：成功时一次进入正常编辑和保存；失权或写入失败时保留原正文。
    func applyNativePluginReplacement() {
        guard !closing, nativePlugins.task == nil, let panel = nativePlugins.panel,
            let pending = nativePlugins.pending, let store = nativePluginStore(in: panel)
        else {
            return
        }
        nativePlugins.pending = nil
        panel.showResult(panel.result.string, replacement: false)
        guard pending.source.matches(self, writing: true), panel.selected == pending.plugin,
            panel.selectedCommand == pending.command
        else {
            panel.status.stringValue = "原正文、选择或插件发生变化，请重新运行。"
            return
        }
        let plugin = pending.plugin
        performNativePluginWork(in: panel, message: "正在复验本次正文替换。") { token in
            try store.installed(plugin.manifest.id, permit: { !token.isCancelled }) == plugin
        } done: { [weak self] unchanged in
            guard let self else {
                return
            }
            // 后台复验期间正文选择或编辑权可能再次变化，先验证再进入唯一提交入口。
            guard unchanged, pending.source.matches(self, writing: true), panel.selected == plugin,
                panel.selectedCommand == pending.command
            else {
                panel.status.stringValue = "原正文、选择或插件发生变化，未提交替换。"
                return
            }
            let proof = pending.source.proof
            do {
                let changed = try proof.document.buffer.commit(pending.transaction)
                proof.editor.refresh()
                if changed {
                    self.didEdit()
                }
                panel.status.stringValue = changed ? "插件替换已提交，可撤销。" : "原范围和插件结果相同。"
            }
            catch {
                panel.status.stringValue = "未提交插件替换：" + error.localizedDescription
            }
        }
    }
}
