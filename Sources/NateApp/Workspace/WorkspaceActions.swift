import AppKit
import NateCore
import NatePlatform
import NateStorage
import NateUI

extension ApplicationController {
    /// 业务作用：批量关闭固定开始时的文档集合，逐个执行内容保护。
    /// 参数说明:
    /// - command: 明确的关闭范围。
    /// - reference: 上下文被点击标签，为空时使用活动标签。
    /// - sourceWindow: 产生上下文菜单的实际窗口，文件菜单使用当前窗口。
    /// 返回：只逐项关闭原窗口中持续满足条件的标签，取消与保护失败停止后续关闭。
    func closeGroup(_ command: String, reference: UUID? = nil, in sourceWindow: EditorWindow? = nil) {
        guard !closing, let window = sourceWindow ?? mainWindow, isWorkspaceWindowAvailable(window) else {
            return
        }
        let tabs = workspaceTabDocuments(in: window)
        let reference = reference ?? window.editor.document.id
        // 原标签离开后，仍展示的旧菜单不能把关闭范围重解释成另一标签的位置。
        guard let index = tabs.firstIndex(where: { $0.buffer.id == reference }) else {
            return
        }
        /// 业务作用：在原顺序上判定范围，并按每次即将关闭时的实际保存和固定状态复验候选。
        /// 参数说明:
        /// - offset: 标签在批量命令开始时的位置。
        /// - document: 仍登记在原窗口的实际文档。
        /// 返回：当前命令明确涵盖该文档时为真。
        func matches(_ offset: Int, _ document: WorkspaceDocument) -> Bool {
            switch command {
            case "closeAll": return true
            case "closeOthers": return document.buffer.id != reference
            case "closeLeft": return offset < index
            case "closeRight": return offset > index
            case "closeClean": return !document.isDirty
            case "closeUnpinned": return !document.pinned
            default: return false
            }
        }
        let targets = tabs.enumerated().filter {
            matches($0.offset, $0.element)
        }
        Task {
            for (offset, document) in targets {
                guard !closing, isWorkspaceWindowAvailable(window) else {
                    break
                }
                let id = document.buffer.id
                // 上一项可能等待落盘或弹出确认，期间新编辑、固定或移走的标签必须保留。
                guard workspaceTabIDs(in: window).contains(id), matches(offset, document) else {
                    continue
                }
                await closeWorkspaceTab(id, in: window)
                // 取消或保护失败仍保留原标签时停止整组动作，不能继续弹出其它关闭确认并遮住未确认候选。
                if isWorkspaceWindowAvailable(window) && workspaceTabIDs(in: window).contains(id) {
                    break
                }
            }
        }
    }

    /// 业务作用：原生跳转支持逻辑行列与原字节位置，确认时只使用打开表单时的真实文档和视图。
    /// 参数说明: 无。
    /// 返回：仅成功定位时登记宏动作；取消、范围无效或来源已改变时保留原选择。
    func gotoLine() {
        // 候选先完整提交，才可固定原文、选择及实际正被编辑的窗口。
        guard let window = mainWindow, window.editor.finishComposition(),
            let (document, owner, editor) = quickFindContext(allowingStaleRectangle: true), owner === window
        else {
            return
        }
        let revision = document.buffer.revision
        let selection = editor.selectionGeneration
        let recording = macroRecording ? macroRecordingGeneration : nil
        let initial = String(document.buffer.text.lineNumber(at: editor.primarySelection?.head ?? 0) + 1)
        guard
            let value = SystemIntegration.prompt(
                "跳转行或位置",
                "输入行号或行号:列号，从 1 开始。输入 @ 后加数字可按 UTF-8 字节跳转，偏移从 0 开始。",
                initial: initial
            )
        else {
            return
        }
        // 模态期间后台或其它窗口可能已经改变源文档，旧位置不能沿同名标签或新修订继续。
        guard !closing, active === document, mainWindow === window,
            window.editor === editor, editor.document === document.buffer,
            document.buffer.revision == revision, editor.selectionGeneration == selection
        else {
            return
        }
        do {
            let destination = try DocumentJump(value)
            if performDocumentJump(destination, in: editor), recording == macroRecordingGeneration {
                appendRecordedMacroAction(.jump(destination))
            }
        }
        catch {
            window.status.stringValue = error.localizedDescription
        }
    }

    /// 业务作用：直接跳转和宏播放共用同一真实编辑目标，计算完整后一次发布光标。
    /// 参数说明:
    /// - destination: 当前确认或播放的逻辑行列或实际字节位置。
    /// - editor: 本次源文档的实际编辑视图。
    /// 返回：成功取得真实位置及发布光标时为真；来源、编辑保护或位置无效时不改变选择。
    func performDocumentJump(_ destination: DocumentJump, in editor: EditorView) -> Bool {
        // 权限只来自当前窗口和正文实例，后台保护和未提交候选不允许被整行定位覆盖。
        guard !closing, let window = mainWindow, window.editor === editor,
            let document = active, editor.document === document.buffer,
            !document.closing, !document.buffer.isEditingSuspended, !window.hasMarkedEditorInput
        else {
            return false
        }
        do {
            let target = try destination.offset(in: document.buffer.text)
            editor.setCaret(target)
            return editor.primarySelection?.anchor == target && editor.primarySelection?.head == target
        }
        catch {
            window.status.stringValue = error.localizedDescription
            return false
        }
    }

    /// 业务作用：独立统计当前全文和真实选区，应用继续接受常规输入与保存。
    /// 参数说明: 无。
    /// 返回：以只读快照窗口显示独立指标，关闭旧窗口时撤销其潜在后台发布。
    func statistics() {
        // 打开工具窗口会移动焦点，候选或保护期间保持当前输入归属。
        guard let (document, owner, editor) = quickFindContext(allowingStaleRectangle: true) else {
            return
        }
        let source = document.buffer.snapshot.text
        let ranges = editor.viewSelections.map(\.range)
        for existing in retainedWindows where existing is DocumentStatisticsWindow {
            existing.close()
        }
        let controller = DocumentStatisticsWindow(
            title: document.name,
            text: source,
            ranges: ranges
        )
        controller.window?.appearance = owner.window?.effectiveAppearance
        controller.onClose = { [weak self, weak controller] in
            self?.retainedWindows.removeAll { $0 === controller }
        }
        retainedWindows.append(controller)
        controller.showWindow(nil)
    }

    /// 业务作用：转换编码先完整验证可表示性，再一次发布保存参数。
    /// 参数说明:
    /// - encoding: 发出命令时固定的具体编码。
    /// - document: 发出命令时固定的文档。
    /// 返回：验证失败时保留该文档的正文和编码。
    func convertEncoding(_ encoding: TextEncoding, in document: WorkspaceDocument) async {
        let catalog = codecs
        // 已关闭或处于格式保护的文档不能继续编码，也不能让旧结果取得格式发布权。
        guard !closing, !document.closing, !document.bindingChange, !document.buffer.isReadOnly,
            !document.buffer.isEditingSuspended, documents.contains(where: { $0 === document }),
            finishWorkspaceCompositions(documentID: document.buffer.id)
        else {
            return
        }
        let snapshot = document.buffer.snapshot
        do {
            _ = try await fileIO.run {
                try FileWriteContent(text: snapshot.text, encoding: encoding, catalog: catalog)
            }
            // 编码验证可能晚于保护状态或修订变化，只有原文档当前修订可收到保存参数。
            guard !closing, !document.closing, !document.bindingChange, !document.buffer.isReadOnly,
                !document.buffer.isEditingSuspended,
                documents.contains(where: { $0 === document })
            else {
                return
            }
            guard document.buffer.revision == snapshot.revision else {
                throw NateError.staleRevision
            }
            try document.setEncoding(encoding)
            document.dirtyHint = true
            refreshUI()
        }
        catch {
            SystemIntegration.alert("无法转换编码", error.localizedDescription)
        }
    }

    /// 业务作用：合并周期观察、唤醒和重新激活，并保留已经要求的完整磁盘复验。
    /// 参数说明:
    /// - force: 需要复验全部原字节，即使轻量时间戳没有变化时为真。
    /// 返回：至多一个后台观察任务；在途观察结束后处理期间收到的完整复验请求。
    func scheduleExternalObservation(force: Bool = false) {
        guard !closing else {
            return
        }
        externalObservationNeedsDigest = externalObservationNeedsDigest || force
        guard externalObservationTask == nil else {
            return
        }
        externalObservationTask = Task { [weak self] in
            guard let self else {
                return
            }
            defer {
                externalObservationTask = nil
            }
            while !closing && !Task.isCancelled {
                let completeRead = externalObservationNeedsDigest
                externalObservationNeedsDigest = false
                await inspectExternalChanges(force: completeRead)
                // 周期请求已被当前观察覆盖。唤醒期间收到的完整复验需要在旧观察后执行一次。
                guard externalObservationNeedsDigest else {
                    break
                }
            }
        }
    }

    /// 业务作用：复验外部变化，自动载入未修改的普通文档，并保护所有标签中的本地编辑。
    /// 参数说明:
    /// - force: 激活检查忽略轻量标记，周期观察只在元数据变化时读取摘要。
    /// 返回：普通文档可载入原位置上的改写或替换；冲突暂停原路径覆盖；只读监视要求已确认的原文件。
    func inspectExternalChanges(force: Bool = true) async {
        for document in documents
        where document.url != nil && document.saveTask == nil && !document.bindingChange && !document.closing
        {
            guard let url = document.url, let expected = document.baseline else {
                continue
            }
            let generation = document.targetGeneration
            let monitoring = document.monitoring
            let monitoringGeneration = document.monitoringGeneration
            let source = document.monitoringSource
            let ownsObservation = {
                !self.closing && !document.closing && document.saveTask == nil && !document.bindingChange
                    && document.targetGeneration == generation && document.url == url
                    && document.baseline == expected
                    && document.monitoringGeneration == monitoringGeneration
                    && document.monitoringSource == source
                    && self.documents.contains { $0 === document }
            }
            do {
                let stamp = try await readIO.read {
                    try FileStorage.stamp(url, identifyingVolume: true)
                }
                if !force && externalStamps[document.buffer.id] == stamp {
                    continue
                }
                let current = try await readIO.read {
                    try self.fileAccess.withRead(at: url) { _ in
                        try FileStorage.observeFile(url)
                    }
                }
                // 读取期间被关闭、改绑或接受了新的磁盘基线时，旧证据没有资格更新正文或保护状态。
                guard ownsObservation() else {
                    continue
                }
                // 轻量观察与完整读取之间也可能换卷，不能缓存另一份文件的跳读资格。
                guard current.volumeUUID == stamp.volumeUUID else {
                    externalStamps.removeValue(forKey: document.buffer.id)
                    if monitoring {
                        recordMonitoringIssue(document, reason: "观察期间监视目标切换了磁盘卷，原正文保留。")
                    }
                    else {
                        document.conflict = true
                        document.failure = "观察期间目标切换了磁盘卷，原正文保留，自动覆盖已暂停。"
                    }
                    continue
                }
                externalStamps[document.buffer.id] = stamp
                // 即使新卷复用了设备号、inode 和完整内容，也不能继承已经固定的监视来源。
                if monitoring, current.volumeUUID != expected.volumeUUID {
                    recordMonitoringIssue(document, reason: "监视路径已指向不同磁盘卷或原卷身份不可用。请检查后重新载入。")
                    continue
                }
                if current.baseline == expected {
                    if monitoring {
                        // 只有原路径、身份和摘要重新完全一致时，才能解除失联或截断后的监视保护。
                        document.monitoringSource = current
                        if document.conflict {
                            document.conflict = false
                            document.failure = nil
                            document.state = "监视中 · 原文件已恢复"
                        }
                    }
                    continue
                }
                document.evaluateDirty()
                // 有未保存的编辑时保留本地正文和共同基线，避免用任一侧静默覆盖另一侧。
                guard !document.isDirty else {
                    document.conflict = true
                    document.failure = "外部文件已变化；请重新载入、比较或另存为。自动覆盖已暂停。"
                    continue
                }
                if monitoring {
                    // 新 inode 或路径可能是日志轮转或别名改向，原窗口应继续提供最后可读版本。
                    // 同一个已核验卷重新出现时，系统可以为它重新分配设备号。
                    guard expected.volumeUUID != nil || current.baseline.device == expected.device,
                        current.baseline.inode == expected.inode,
                        current.baseline.resolvedPath == expected.resolvedPath
                    else {
                        recordMonitoringIssue(document, reason: "监视目标已被替换或移到其它路径。请检查后重新载入。")
                        continue
                    }
                    // 长度必须和旧基线来自同一原文件。较短正文可能是截断过程中的临时状态，不能获得发布权。
                    guard let source, source.baseline == expected else {
                        recordMonitoringIssue(document, reason: "原文件已变化，尚无法确认监视起点。请检查后重新载入。")
                        continue
                    }
                    guard current.byteCount >= source.byteCount else {
                        recordMonitoringIssue(document, reason: "监视文件已截断。请检查后重新载入。")
                        continue
                    }
                }
                else {
                    let sameVolume =
                        expected.volumeUUID.map {
                            current.volumeUUID == $0
                        } ?? (current.baseline.device == expected.device)
                    // 普通编辑器接受原位置上的原子保存，包括新 inode 和较短正文，但不能自动跟随别名改向或换卷。
                    guard sameVolume,
                        current.baseline.resolvedPath.utf8.elementsEqual(expected.resolvedPath.utf8)
                    else {
                        document.conflict = true
                        document.failure = "原路径已改向或磁盘卷已变化；正文保留，请检查后重新载入。"
                        continue
                    }
                }
                await reload(document, monitoredFile: current)
            }
            catch {
                // 过期的失败也不能把后来的路径或工作区标记为不可访问。
                guard ownsObservation() else {
                    continue
                }
                externalStamps.removeValue(forKey: document.buffer.id)
                if document.monitoring {
                    recordMonitoringIssue(document, reason: "监视目标缺失或不可访问：" + error.localizedDescription)
                }
                else {
                    document.conflict = true
                    document.failure = "原目标缺失或不可访问，自动保存不会重建：" + error.localizedDescription
                }
            }
        }
        refreshUI()
    }

    /// 业务作用：在原文件失去自动更新依据时，保留最后正文并提供可见的非模态提示。
    /// 参数说明:
    /// - document: 仍由本次监视请求负责的文档。
    /// - reason: 当前不能使用磁盘内容的原因。
    /// 返回：标记文件冲突，原正文和磁盘基线继续用于查看与比较。
    func recordMonitoringIssue(_ document: WorkspaceDocument, reason: String) {
        document.conflict = true
        document.failure = reason
        document.state = "监视中 · 保留上次正文"
    }

    /// 业务作用：重命名先收束在途保存，未命名标签改名不创建磁盘文件。
    /// 参数说明: 无。
    /// 返回：成功后一起更新目标、名称和磁盘证据。
    func renameDocument() async {
        guard let active, let name = SystemIntegration.prompt("重命名", "输入新名称", initial: active.name),
            !name.isEmpty, !name.contains("/")
        else {
            return
        }
        guard let oldURL = active.url else {
            active.name = name
            refreshUI()
            return
        }
        guard await flush(active) else {
            return
        }
        // 先排除新保存请求，再收束挂起窗口内可能启动的最后一个写入者。
        guard !active.bindingChange else {
            return
        }
        active.bindingChange = true
        defer {
            active.bindingChange = false
        }
        guard await waitForOriginalSave(active) else {
            return
        }
        let destination = oldURL.deletingLastPathComponent().appendingPathComponent(name)
        let sourceKey = oldURL.resolvingSymlinksInPath().standardizedFileURL.path
        let destinationKey = destination.resolvingSymlinksInPath().standardizedFileURL.path
        guard sourceKey != destinationKey else {
            return
        }
        guard
            !documents.contains(where: {
                $0 !== active && $0.url?.resolvingSymlinksInPath().standardizedFileURL.path == destinationKey
            })
        else {
            SystemIntegration.alert("目标已打开", "同一目标不能建立两个原文件写入者。")
            return
        }
        let owner = UUID()
        guard reserveTarget(sourceKey, baseline: active.baseline, owner: owner) else {
            return
        }
        defer {
            releaseTarget(sourceKey, owner: owner)
        }
        guard reserveTarget(destinationKey, owner: owner) else {
            return
        }
        defer {
            releaseTarget(destinationKey, owner: owner)
        }
        let baseline = active.baseline
        let request = fileOperations.begin(
            title: "重命名文件",
            target: destination,
            documentID: active.buffer.id,
            revision: active.buffer.revision,
            targetGeneration: active.targetGeneration
        )
        active.savePermit = request.permission
        active.saveOperation = request
        defer {
            if active.saveOperation?.id == request.id {
                active.saveOperation = nil
                active.savePermit = nil
            }
        }
        do {
            let result = try await fileIO.run {
                try self.fileOperations.perform(request) {
                    request.observe(.waitingForAccess)
                    return try self.fileAccess.withMove(
                        from: oldURL,
                        to: destination,
                        permit: {
                            !request.permission.isCancelled
                        }
                    ) {
                        source,
                        target in
                        request.observe(.checkingBaseline)
                        // 协调访问不替代原磁盘证据，目标身份变化时必须停止路径副作用。
                        guard
                            try FileStorage.baseline(
                                source,
                                permit: {
                                    !request.permission.isCancelled
                                }
                            ) == baseline
                        else {
                            throw NateError.message("重命名前原文件已变化。")
                        }
                        request.observe(.publishing)
                        try request.permission.withPublication {
                            try FileManager.default.moveItem(at: source, to: target)
                        }
                        request.observe(.confirmingSavedFile)
                        let result = try FileStorage.baseline(target)
                        // 移动后的文件必须仍是原内容和身份，否则不能把新路径发布为可信保存点。
                        guard result.device == baseline?.device, result.inode == baseline?.inode,
                            result.digest == baseline?.digest, result.volumeUUID == baseline?.volumeUUID
                        else {
                            throw NateError.message("重命名后的目标内容或身份已经变化，请核验目标。")
                        }
                        return result
                    }
                }
            }
            active.targetGeneration += 1
            active.url = destination
            active.name = name
            active.baseline = result
            refreshUI()
        }
        catch {
            fileOperations.complete(request, error: error)
            if request.snapshot.requiresReconciliation {
                active.conflict = true
                active.failure = error.localizedDescription
            }
            SystemIntegration.alert("重命名", error.localizedDescription)
        }
    }

    /// 业务作用：移到废纸篓后解除自动保存目标，后续周期不能重建旧路径。
    /// 参数说明: 无。
    /// 返回：保留可编辑正文，路径写入权失效。
    func trashDocument() async {
        guard let active, let url = active.url, await flush(active) else {
            return
        }
        let alert = NSAlert()
        alert.messageText = "将 \(active.name) 移到废纸篓？"
        alert.addButton(withTitle: "移到废纸篓")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else {
            return
        }
        guard !active.bindingChange else {
            return
        }
        // 移除目标期间禁止周期保存重建旧路径，完成后再解除绑定。
        active.bindingChange = true
        defer {
            active.bindingChange = false
        }
        guard await waitForOriginalSave(active) else {
            return
        }
        let targetKey = url.resolvingSymlinksInPath().standardizedFileURL.path
        let owner = UUID()
        guard reserveTarget(targetKey, baseline: active.baseline, owner: owner) else {
            return
        }
        defer {
            releaseTarget(targetKey, owner: owner)
        }
        let expected = active.baseline
        let request = fileOperations.begin(
            title: "移到废纸篓",
            target: url,
            documentID: active.buffer.id,
            revision: active.buffer.revision,
            targetGeneration: active.targetGeneration
        )
        active.savePermit = request.permission
        active.saveOperation = request
        defer {
            if active.saveOperation?.id == request.id {
                active.saveOperation = nil
                active.savePermit = nil
            }
        }
        do {
            try await fileIO.run {
                try self.fileOperations.perform(request) {
                    request.observe(.waitingForAccess)
                    try self.fileAccess.withWrite(
                        at: url,
                        intent: .deleting,
                        permit: {
                            !request.permission.isCancelled
                        }
                    ) {
                        target in
                        request.observe(.checkingBaseline)
                        // 删除仅针对刚确认的原文件，不能因系统协调成功而绕过内容复验。
                        guard
                            try FileStorage.baseline(
                                target,
                                permit: {
                                    !request.permission.isCancelled
                                }
                            ) == expected
                        else {
                            throw NateError.message("移到废纸篓前原文件已经变化，请重新检查。")
                        }
                        request.observe(.publishing)
                        try request.permission.withPublication {
                            try FileManager.default.trashItem(at: target, resultingItemURL: nil)
                        }
                        request.observe(.published)
                    }
                }
            }
            active.targetGeneration += 1
            active.url = nil
            active.pendingOriginalPath = nil
            active.pendingOriginalBaseline = nil
            active.baseline = nil
            active.state = "原文件已移到废纸篓 · 正文保留为临时文档"
            refreshUI()
            _ = await flushRecovery()
        }
        catch {
            fileOperations.complete(request, error: error)
            if request.snapshot.requiresReconciliation {
                active.conflict = true
                active.failure = error.localizedDescription
            }
            SystemIntegration.alert("无法移到废纸篓", error.localizedDescription)
        }
    }
}
