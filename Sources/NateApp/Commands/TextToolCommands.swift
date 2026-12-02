import AppKit
import NateCore
import NatePlatform
import NateStorage
import NateUI

@MainActor
final class TextToolRuntime {
    let io = IOExecutor(
        name: "nate.text.tools",
        concurrency: 1,
        maximumStalled: 0
    )
    var generation = UUID()
    var task: Task<Void, Never>?
    var succeeded: UUID?
    var bytesPanel: ByteResultPanel?
    var exportTask: Task<Void, Never>?
    var converterPanel: CharacterConverterPanel?
    var converterOrigin: RunCommandSourceProof?
    var hexOptions = HexEncodingOptions()
    var hexDefaults: UserDefaults?
    var hexWarning: String?

    /// 业务作用：文本工具独立限制同步转换并保留实际占用，不与文件读写或进程执行相互阻塞。
    /// 参数说明: 无。
    /// 返回：初始没有待提交结果或字节窗口的运行状态。
    init() {}
}

private enum PreparedTextTool: Sendable {
    case text(PreparedTransaction)
    case bytes(Data)
    case digest(String)
}

extension ApplicationController {
    /// 业务作用：新的输入、选择或退出先撤销文本工具发布资格，真实工作句柄保留至计算退出。
    /// 参数说明: 无。
    /// 返回：取消不发布部分转换，不提前开放另一个计算通道。
    func cancelTextTool() {
        textTools.generation = UUID()
        textTools.task?.cancel()
        textTools.succeeded = nil
    }

    /// 业务作用：后台准备实际正文转换和位置映射，主执行域在复验原编辑权和制表来源后提交一次。
    /// 参数说明:
    /// - command: 菜单或宏明确指定的行尾、制表、空白、词句大小写转换或正文行操作。
    /// 返回：已受理的转换身份；繁忙、候选提交失败或原文档不可编辑时为空。
    @discardableResult
    func performTextConversion(_ command: TextCommand) -> UUID? {
        let target = command.lineEndingTarget
        let convertingTabs = command.isTabConversion
        let basicCase = command.isBasicCaseConversion
        let convertingCase = basicCase || command.isWordSentenceCase
        let duplicating = command == .duplicate
        let deleting = command == .deleteLines
        let deduplicating = command.isLineDeduplication
        // 普通大小写与行尾格式先确认当前候选，其它转换只读已经获准的原正文。
        guard command.requiresTextPreparation, textTools.task == nil,
            (target == nil && !basicCase) || mainWindow?.editor.finishComposition() != false,
            let (document, window, editor) = quickFindContext(), !document.buffer.isReadOnly
        else {
            return nil
        }
        // 词句大小写只接受真实选择，普通大小写仅允许单个普通空光标处理全文。
        if convertingCase,
            !(basicCase && document.buffer.selectionState?.singleStreamRange != nil),
            !document.buffer.selections.contains(where: { !$0.range.isEmpty })
        {
            window.status.stringValue = "请先选中需要转换大小写的正文。"
            return nil
        }
        // 线性正文行操作不能借矩形或虚拟边缘授权任何原字节范围。
        if duplicating || deleting, document.buffer.selectionState?.hasOrdinaryByteSelections != true {
            window.status.stringValue = "正文行操作需要真实的普通正文选择。"
            return nil
        }
        // 依赖单一物理范围的空白操作不能用多个选区、矩形或虚拟光标扩大权限。
        guard
            target != nil || convertingCase || duplicating || deleting
                || document.buffer.selectionState?.singleStreamRange != nil
        else {
            window.status.stringValue =
                command.removesPhysicalRows
                ? "批量删除物理行需要单个普通光标或连续选区。"
                : "空白转换需要单个普通光标或连续选区。"
            return nil
        }
        // 合并行的权限来自真实跨行选择，强制发送菜单和宏也不能借用全文转换规则。
        if command == .joinLines,
            document.buffer.selectionState?.selectedLineJoinRange(in: document.buffer.text) == nil
        {
            window.status.stringValue = "请先选中至少两条需要合并的物理行。"
            return nil
        }
        // 更早的正文准备不能从同一快照抢先发布并改变本次转换的原文或选区。
        cancelLineSort()
        cancelColumnInsertion()
        cancelHistoryAction()
        cancelMultipleSelection()
        cancelQuickFind()
        cancelTextTool()
        let runtime = textTools
        let request = runtime.generation
        let snapshot = document.buffer.snapshot
        let bookmarks = command.removesPhysicalRows ? document.buffer.bookmarkSnapshot : nil
        let tabWidth = editor.tabSettings.width
        let tabGeneration = tabPreferences.generation
        let language = document.language
        let label =
            if target != nil {
                "行尾转换"
            }
            else if convertingTabs {
                "制表转换"
            }
            else if convertingCase {
                "大小写转换"
            }
            else if duplicating {
                "复制行或选区"
            }
            else if deleting {
                "删除行"
            }
            else if deduplicating {
                "重复行删除"
            }
            else {
                "空白转换"
            }
        let proof = MacroPlaybackProof(
            document: document,
            window: window,
            editor: editor,
            trackingMarks: true
        )
        let recording = macroRecordingGeneration
        let current: @MainActor () -> Bool = { [weak self] in
            guard let self, runtime.generation == request else {
                return false
            }
            return proof.matches(self)
                && (!convertingTabs
                    || (self.tabPreferences.generation == tabGeneration
                        && document.language == language && editor.tabSettings.width == tabWidth))
        }
        runtime.task = Task { [weak self] in
            defer {
                runtime.task = nil
            }
            guard let self, current() else {
                return
            }
            do {
                let worker = Task.detached(priority: .userInitiated) {
                    try PreparedTransaction(
                        convertingTextIn: snapshot,
                        command: command,
                        tabWidth: tabWidth,
                        bookmarks: bookmarks
                    )
                }
                let transaction = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                // 焦点、编辑权、正文、选择或列规则变化后，迟到转换不能覆盖新输入或推进宏。
                guard current() else {
                    return
                }
                // 没有实际变化的选区命令保留最后修改记录，宏不能跳过未发生的动作。
                guard target != nil || transaction.hasTextEdits else {
                    window.status.stringValue =
                        if deleting {
                            "当前选择没有含实际字节的物理行。"
                        }
                        else if deduplicating {
                            "选定范围没有需要删除的重复行。"
                        }
                        else if convertingCase {
                            "选定范围的大小写已经符合规则。"
                        }
                        else {
                            "选定范围没有需要转换的空白。"
                        }
                    return
                }
                let changed = try document.buffer.commit(transaction)
                editor.refresh(reveal: true)
                if changed {
                    self.didEdit()
                }
                if self.macroRecording, !self.macroPlaying, self.macroRecordingGeneration == recording {
                    self.appendRecordedMacroAction(.command(command.rawValue))
                }
                runtime.succeeded = request
                if let target {
                    window.status.stringValue =
                        changed ? "已转换为 \(target.rawValue) 行尾，可撤销。" : "文档已采用 \(target.rawValue) 行尾。"
                }
                else if convertingTabs {
                    window.status.stringValue = "已按 \(tabWidth) 列制表位转换空白，可撤销。"
                }
                else if convertingCase {
                    window.status.stringValue = "已转换选定正文的大小写，可撤销。"
                }
                else if duplicating {
                    window.status.stringValue = "已插入正文副本，可撤销。"
                }
                else if deleting {
                    window.status.stringValue = "已删除选定物理行，可撤销。"
                }
                else if deduplicating {
                    window.status.stringValue = "已删除重复行，可撤销。"
                }
                else {
                    window.status.stringValue = "已转换选定范围的空白，可撤销。"
                }
            }
            catch {
                if current() {
                    window.status.stringValue = label + "未提交：" + error.localizedDescription
                }
            }
        }
        window.status.stringValue = "正在准备" + label + "，可从工具菜单取消…"
        return request
    }

    /// 业务作用：工具只接收一个真实连续选择，后台完成编解码与事务后再复验原控制权。
    /// 参数说明:
    /// - name: 菜单明确选择的稳定工具标识。
    /// 返回：合法输入进入有界独立通道；摘要、字节窗口和正文均只接受仍有效的完整结果。
    func runTextTool(_ name: String) {
        let digest = ["md5", "sha1", "sha256", "sha512"].contains(name)
        guard textTools.task == nil, let (document, window, editor) = quickFindContext(),
            digest || !document.buffer.isReadOnly,
            let state = editor.viewSelectionState, state.entries.count == 1,
            case .stream = state.shape, let entry = state.entries.first,
            entry.selection.virtualColumn == 0
        else {
            mainWindow?.status.stringValue = "文本工具需要正文中的一个连续选区或普通光标，且转换通道空闲。"
            return
        }
        cancelTextTool()
        let runtime = textTools, request = runtime.generation
        let snapshot = document.buffer.snapshot
        let hexOptions = name == "hexEncode" ? currentHexOptions() : runtime.hexOptions
        let hexWarning = name == "hexEncode" ? runtime.hexWarning : nil
        let range =
            entry.selection.range.isEmpty ? ByteRange(0, snapshot.text.byteCount) : entry.selection.range
        let proof = RunCommandSourceProof(
            document: document,
            window: window,
            editor: editor
        )
        let focus = editor.focusGeneration, board = NSPasteboard.general.changeCount
        let current: @MainActor () -> Bool = {
            [weak self] in
            guard let self, !Task.isCancelled, runtime.generation == request, proof.matches(self),
                let (_, actualWindow, actualEditor) = self.quickFindContext(), actualWindow === window,
                actualEditor === editor, editor.focusGeneration == focus,
                digest || !document.buffer.isReadOnly
            else {
                return false
            }
            return true
        }
        let token = CancellationToken()
        runtime.task = Task {
            defer {
                runtime.task = nil
            }
            do {
                let result = try await withTaskCancellationHandler {
                    try await runtime.io.run {
                        try token.check()
                        guard range.count <= MIMECodec.maximumBytes else {
                            throw NateError.message("工具完整输入超过 64 MiB，原内容保持不变。")
                        }
                        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                        if let algorithm = DigestAlgorithm(rawValue: name) {
                            let values = try TextDigests.values(
                                text: snapshot.text,
                                range: range,
                                deadline: deadline,
                                permit: {
                                    !token.isCancelled
                                }
                            )
                            return PreparedTextTool.digest(values.value(for: algorithm))
                        }
                        let source = snapshot.text.text(in: range)
                        let data: Data
                        if name == "hexEncode" {
                            data = try HexCodec.encode(
                                Data(source.utf8),
                                options: hexOptions,
                                lineEnding: snapshot.format.lineEnding,
                                deadline: deadline,
                                permit: {
                                    !token.isCancelled
                                }
                            )
                        }
                        else if name == "hexDecode" {
                            data = try HexCodec.decode(
                                Data(source.utf8),
                                deadline: deadline,
                                permit: {
                                    !token.isCancelled
                                }
                            )
                        }
                        else if let operation = MIMEOperation(rawValue: name) {
                            data = try MIMECodec.transform(
                                operation,
                                data: Data(source.utf8),
                                deadline: deadline,
                                permit: {
                                    !token.isCancelled
                                }
                            )
                        }
                        else {
                            data = Data(try TextTools.transform(name, text: source).utf8)
                        }
                        try token.check()
                        guard data.count <= MIMECodec.maximumBytes, ContinuousClock.now < deadline else {
                            throw NateError.message("工具完整结果超过 64 MiB 或五秒预算，原内容保持不变。")
                        }
                        guard let value = UTF8Text.decode(data) else {
                            return PreparedTextTool.bytes(data)
                        }
                        let plan = try PreparedSelectionInsertion(
                            snapshot: snapshot,
                            targets: [
                                SelectionInsertionTarget(
                                    id: entry.id,
                                    range: range,
                                    text: value
                                )
                            ],
                            name: name,
                            permit: {
                                !token.isCancelled && ContinuousClock.now < deadline
                            }
                        )
                        return PreparedTextTool.text(plan.transaction)
                    }
                } onCancel: {
                    token.cancel()
                }
                // 完整结果不授予新焦点、候选或权限的写入权；往返到相同状态也必须重新请求。
                guard current() else {
                    return
                }
                switch result {
                case .text(let transaction):
                    let changed = try document.buffer.commit(transaction)
                    editor.refresh()
                    if changed {
                        self.didEdit()
                    }
                    window.status.stringValue = "文本转换已完整完成，可撤销。"
                    if let hexWarning {
                        window.status.stringValue += " " + hexWarning
                    }
                case .bytes(let data):
                    self.showTextToolBytes(data, name: name)
                    window.status.stringValue = "解码得到非 UTF-8 字节，原文保持不变；完整结果已在独立窗口提供。"
                case .digest(let value):
                    // 等待时用户可能复制了新内容，摘要不能覆盖已经改变的剪贴板。
                    let copy = NSPasteboard.general.changeCount == board
                    if copy {
                        SystemIntegration.copy(value)
                    }
                    window.showResults(
                        "\(name.uppercased()) · UTF-8 原换行 · \(copy ? "已复制" : "剪贴板已改变，未覆盖")\n\(value)"
                    )
                }
                runtime.succeeded = request
            }
            catch {
                if current() {
                    window.status.stringValue = "转换未提交：" + error.localizedDescription
                }
            }
        }
        window.status.stringValue = "正在完整转换，可从工具菜单取消…"
    }
}
