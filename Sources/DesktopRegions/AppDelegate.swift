// Copyright 2026 Myf-ricey
// SPDX-License-Identifier: Apache-2.0

import Cocoa

final class AppDelegate: NSObject, NSApplicationDelegate {
    private enum PreferenceKey {
        static let usesMacDefaultGrid = "usesMacDefaultGridGlobally"
    }

    let store: RegionStore
    private let overflowConfirmation: ((String, String) -> Bool)?
    private var isConfirmingOverflow = false

    init(
        store: RegionStore = RegionStore(),
        desktopVisibility: DesktopItemVisibility = DesktopItemVisibility(),
        workspaceRecovery: WorkspaceRecovery = WorkspaceRecovery(),
        overflowConfirmation: ((String, String) -> Bool)? = nil
    ) {
        self.store = store
        self.desktopVisibility = desktopVisibility
        self.workspaceRecovery = workspaceRecovery
        self.overflowConfirmation = overflowConfirmation
        super.init()
    }
    private var regionWindows: [UUID: RegionWindowController] = [:]
    private var statusItem: NSStatusItem!
    private let finderDesktopMonitor = FinderDesktopMonitor()
    private(set) var settingsWindow: SettingsWindowController?
    private(set) var editMode = false
    private var editMenuItem: NSMenuItem?
    private var repositionWorkItems: [UUID: DispatchWorkItem] = [:]
    private var lastRepositionDates: [UUID: Date] = [:]
    private var hasRestoredBindings = false
    private var globalDragPreviewMonitor: Any?
    private var localInteractionPriorityMonitor: Any?
    private var finderDragPreviewActive = false
    private var fileDragTracker = FileDragTracker()
    private var isDraggingFiles: Bool { fileDragTracker.isActive && NSEvent.pressedMouseButtons != 0 }
    private var draggedItemCandidatePaths = Set<String>()
    private var dragAvailabilityState = FinderDragAvailabilityState()
    private var pendingDragCleanupWorkItem: DispatchWorkItem?
    private(set) var usesMacDefaultGrid = false
    private let loginItemManager = LoginItemManager()
    private var undoHistory = WorkspaceUndoHistory(limit: 50)
    private var isApplyingUndo = false
    private let desktopVisibility: DesktopItemVisibility
    private let workspaceRecovery: WorkspaceRecovery
    private var desktopChanges: DispatchSourceFileSystemObject?
    private let desktopDropController = DesktopDropController()
    private var folderSessions: [UUID: MappedFolderSession] = [:]
    private let fileOperationQueue = DispatchQueue(label: "com.ricey.desktop-regions.moves", qos: .userInitiated)
    private var fileMoveInProgress = false
    private struct DesktopPlacement {
        let region: Region
        let urls: [URL]
        let slots: [Int]
        let screen: NSScreen
    }

    private enum FileMoveTarget {
        case mappedRoot
        case folder(URL)
        case desktop(DesktopPlacement)
    }

    private var clipboardTimer: Timer?
    private var pendingDesktopPlacement: DesktopPlacement?
    private var fileTransferProtectedPaths = Set<String>()
    private var terminateAfterFileOperation = false
    private var isPreparingToQuit = false
    private var openRecoveryOnQuit = false

    deinit {
        desktopChanges?.cancel()
        clipboardTimer?.invalidate()
    }

    @MainActor private lazy var updateManager = AppUpdateManager { [weak self] in
        guard let self else { throw UpdatePolicy.error("应用正在退出，请重新打开后重试。") }
        guard !self.fileMoveInProgress else { throw UpdatePolicy.error("文件正在移动，请等待完成后再次更新。") }
        try self.desktopVisibility.restoreAll()
    }

    @MainActor @objc func checkForUpdates() { updateManager.check(manual: true) }

    var loginItemState: LoginItemState {
        loginItemManager.state
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(activateFromDuplicateLaunch(_:)),
            name: AppInstanceCoordinator.activationNotification,
            object: AppInstanceCoordinator.bundleIdentifier,
            suspensionBehavior: .deliverImmediately
        )
        loginItemManager.refreshEnabledItemPath()

        loadWorkspace()
        trackFileClipboard(.general)
        loadAndApplyGlobalGridPreference()

        watchDesktopChanges()
        reconcileDesktopBindings()
        setupStatusItem()
        rebuildRegionWindows()
        updateManager.didLaunch()
        finderDesktopMonitor.onSelectedItemsMoved = { [weak self] items, previousItems in
            self?.handleMovedDesktopItems(items, previousItems: previousItems)
        }
        finderDesktopMonitor.onSnapshotUpdated = { [weak self] items, selectedPaths in
            self?.handleFinderSnapshot(items: items, selectedPaths: selectedPaths)
        }
        finderDesktopMonitor.start()
        installGlobalDragPreviewMonitor()
        installLocalInteractionPriorityMonitor()
        if CommandLine.arguments.contains("--enable-login-item") {
            DispatchQueue.main.async { [weak self] in
                self?.setLaunchAtLoginEnabled(true)
            }
        }
        let hasShownWelcomeKey = "hasShownWelcomeForInteractiveDesktopRegions"
        if CommandLine.arguments.contains("--settings") || !UserDefaults.standard.bool(forKey: hasShownWelcomeKey) {
            UserDefaults.standard.set(true, forKey: hasShownWelcomeKey)
            DispatchQueue.main.async { [weak self] in
                self?.openSettings()
            }
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    func loadWorkspace() {
        guard store.isEmpty else { return }
        if let saved = workspaceRecovery.latestLayout() {
            store.replace(with: saved.regions)
            UserDefaults.standard.set(saved.usesMacDefaultGrid, forKey: PreferenceKey.usesMacDefaultGrid)
        } else {
            let frame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            store.replace(with: RegionStore.defaultRegions(in: frame))
        }
    }

    @objc func openSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(appDelegate: self)
        }
        settingsWindow?.refresh()
        settingsWindow?.setEditMode(editMode)
        settingsWindow?.expandFromEdge()
    }

    @objc func toggleEditMode() {
        editMode.toggle()
        finderDesktopMonitor.isEnabled = RegionInteractionPolicy(editMode: editMode).monitorsFinderDesktopPositions
        regionWindows.values.forEach { $0.setEditMode(editMode) }
        updateOcclusion()
        if editMode {
            endFinderDragPreview()
        }
        updateEditInteractionHitTesting(at: NSEvent.mouseLocation)
        let editMenuPresentation = EditModeMenuPresentation(editMode: editMode)
        editMenuItem?.title = editMenuPresentation.title
        editMenuItem?.state = editMenuPresentation.state
        settingsWindow?.setEditMode(editMode)
        settingsWindow?.setStatus(editMode ? "编辑模式已开启：拖动区块或把桌面文件拖入区块" : "编辑模式已关闭")
        if editMode {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let controller = self.store.regions
                    .first(where: { !$0.itemBindings.isEmpty })
                    .flatMap { self.regionWindows[$0.id] }
                    ?? self.regionWindows.values.first
                controller?.activateInteractionSurface()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        isPreparingToQuit = true
        finderDesktopMonitor.isEnabled = false
        finderDesktopMonitor.stop()
        desktopChanges?.cancel()
        desktopChanges = nil
        repositionWorkItems.values.forEach { $0.cancel() }
        desktopDropController.end()
        updateManager.cancel()
        pendingDragCleanupWorkItem?.cancel()
        folderSessions.removeAll()
        do { try desktopVisibility.restoreAll() } catch { NSLog("图标恢复失败：%@", error.localizedDescription) }
        DistributedNotificationCenter.default().removeObserver(
            self,
            name: AppInstanceCoordinator.activationNotification,
            object: AppInstanceCoordinator.bundleIdentifier
        )
        if let globalDragPreviewMonitor {
            NSEvent.removeMonitor(globalDragPreviewMonitor)
        }
        if let localInteractionPriorityMonitor {
            NSEvent.removeMonitor(localInteractionPriorityMonitor)
        }
    }

    @objc private func activateFromDuplicateLaunch(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
        openSettings()
    }

    @objc func undoLastAction() {
        guard !fileMoveInProgress, !isConfirmingOverflow, let step = undoHistory.nextStep else { return }
        guard !step.fileMoves.isEmpty else { applyWorkspaceUndo(step); return }
        let destinations = Set(step.fileMoves.map(\.destination))
        do { try desktopVisibility.restore(paths: destinations) }
        catch { _ = synchronizeFilePresentation(reportErrors: false); showError(error); return }
        desktopVisibility.temporarilyVisiblePaths.formUnion(destinations)
        fileTransferProtectedPaths.formUnion(destinations)
        fileMoveInProgress = true
        rebuildStatusMenu()
        settingsWindow?.setStatus(step.fileMoves.first?.copiedIdentity == nil ? "正在把文件移回原位置…" : "正在将副本移到废纸篓…")
        let accessSessions = Array(folderSessions.values)
        fileOperationQueue.async { [weak self, accessSessions] in
            let result = Result { try FolderFileOperations.undo(step.fileMoves) }
            DispatchQueue.main.async { [weak self, accessSessions] in
                _ = accessSessions
                guard let self else { return }
                self.fileMoveInProgress = false
                self.desktopVisibility.temporarilyVisiblePaths.subtract(destinations)
                self.fileTransferProtectedPaths.subtract(destinations)
                switch result {
                case .success: self.applyWorkspaceUndo(step)
                case .failure(let error):
                    _ = self.synchronizeFilePresentation()
                    self.showError(error)
                }
                self.folderSessions.values.forEach { $0.reload() }
                self.rebuildStatusMenu()
                self.finishPendingTermination()
            }
        }
    }

    private func applyWorkspaceUndo(_ step: WorkspaceUndoStep) {
        repositionWorkItems.values.forEach { $0.cancel() }
        repositionWorkItems.removeAll()
        lastRepositionDates.removeAll()
        pendingDragCleanupWorkItem?.cancel()
        pendingDragCleanupWorkItem = nil
        isApplyingUndo = true
        defer { isApplyingUndo = false }

        let hiddenPaths = Set(step.snapshot.regions.filter(\.hidesDesktopItems).flatMap {
            $0.itemBindings.filter(\.isExplicit).map(\.path)
        })
        if let error = restoreDesktopIconPositionsProgrammatically(
            step.snapshot.desktopIconPositions.filter { !hiddenPaths.contains($0.path) }
        ) {
            // File moves have already been undone; consume the step and
            // restore configuration even if Finder positioning was denied.
            settingsWindow?.setStatus("文件已恢复；Finder 图标位置恢复失败：\(error.localizedDescription)")
        }

        _ = undoHistory.popLast()
        usesMacDefaultGrid = step.snapshot.usesMacDefaultGrid
        UserDefaults.standard.set(
            usesMacDefaultGrid,
            forKey: PreferenceKey.usesMacDefaultGrid
        )
        store.replace(with: step.snapshot.regions)
        reconcileDesktopBindings(refreshPresentation: false)
        dragAvailabilityState.endDrag()
        dragAvailabilityState.clearPendingConfirmation()
        finderDesktopMonitor.clearTrackedMovements()
        draggedItemCandidatePaths.removeAll()
        finderDragPreviewActive = false
        rebuildRegionWindows()
        settingsWindow?.refresh()
        settingsWindow?.setMacDefaultGridEnabled(usesMacDefaultGrid)
        settingsWindow?.setStatus("已撤销：\(step.title)")
        rebuildStatusMenu()
    }

    func setLaunchAtLoginEnabled(_ enabled: Bool) {
        do {
            let state = try loginItemManager.setEnabled(enabled)
            settingsWindow?.setLaunchAtLoginState(state)
            switch state {
            case .enabled:
                settingsWindow?.setStatus("饭格将在登录 Mac 时自动启动")
            case .disabled:
                settingsWindow?.setStatus("已关闭登录时自动启动")
            case .unavailable:
                settingsWindow?.setStatus("暂时无法修改登录项，请重新打开饭格后再试")
            }
        } catch {
            settingsWindow?.setLaunchAtLoginState(loginItemManager.state)
            showError(error)
        }
    }

    func addRegion() {
        guard canChangeWorkspace() else { return }
        let undoSnapshot = makeWorkspaceSnapshot()
        let screenFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let base = store.regions.last?.frame ?? NSRect(
            x: screenFrame.minX + 48,
            y: screenFrame.minY + 48,
            width: 262,
            height: 425
        )
        let cascadeOffset = CGFloat((store.regions.count % 5) * 24)
        let defaultSize = NSSize(width: 262, height: 425)
        let desiredFrame = NSRect(
            x: base.minX + cascadeOffset,
            y: base.minY - cascadeOffset,
            width: defaultSize.width,
            height: defaultSize.height
        )
        let newFrame = frame(desiredFrame, clampedInside: screenFrame)
        var region = Region.defaultNewRegion(frame: newFrame)
        region.usesMacDefaultGrid = usesMacDefaultGrid
        if usesMacDefaultGrid {
            let metrics = FinderDesktopGridMetrics.current()
            region.setFrame(RegionLayout.snappedMacGridFrame(
                near: newFrame,
                region: region,
                visibleFrame: screenFrame,
                metrics: metrics,
                avoiding: store.regions.map { RegionLayout.visualCollisionFrame(for: $0, metrics: metrics) }
            ))
        }
        store.add(region)
        recordUndoStep(title: "新增分区", snapshot: undoSnapshot)
        rebuildRegionWindows()
        settingsWindow?.refresh()
    }

    func duplicateRegion(id: UUID) {
        guard canChangeWorkspace() else { return }
        guard let source = store.region(id: id) else { return }
        let undoSnapshot = makeWorkspaceSnapshot()
        let screenFrame = (
            screen(containing: source.frame) ?? NSScreen.main ?? NSScreen.screens.first
        )?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let desiredFrame = source.frame.offsetBy(dx: 24, dy: -24)
        var duplicate = source.duplicated(
            name: "\(source.name) 副本",
            frame: frame(desiredFrame, clampedInside: screenFrame)
        )
        duplicate.usesMacDefaultGrid = usesMacDefaultGrid
        if usesMacDefaultGrid {
            let metrics = FinderDesktopGridMetrics.current()
            duplicate.setFrame(RegionLayout.snappedMacGridFrame(
                near: duplicate.frame,
                region: duplicate,
                visibleFrame: screenFrame,
                metrics: metrics,
                avoiding: store.regions.map {
                    RegionLayout.visualCollisionFrame(for: $0, metrics: metrics)
                }
            ))
        }
        store.add(duplicate)
        recordUndoStep(title: "复制分区", snapshot: undoSnapshot)
        rebuildRegionWindows()
        settingsWindow?.refresh()
        settingsWindow?.setStatus("已创建“\(duplicate.name)”")
    }

    func mutateRegion(
        id: UUID,
        actionName: String = "修改分区",
        _ mutation: (inout Region) -> Void
    ) {
        guard canChangeWorkspace(), let previous = store.region(id: id) else { return }
        var updated = previous
        mutation(&updated)
        if !updated.isMapped, updated.gridCapacity < previous.gridCapacity,
           updated.boundItemCount > updated.gridCapacity {
            let extra = updated.boundItemCount - updated.gridCapacity
            let title = "缩小后会有 \(extra) 个项目需要滚动查看"
            let message = "新网格可同时显示 \(updated.gridCapacity) 个项目。其余项目会排在分区下方，向下滚动即可查看。"
            guard confirmGridOverflow(title, message: message), store.region(id: id) == previous else {
                if let current = store.region(id: id) {
                    regionWindows[id]?.update(with: current)
                    settingsWindow?.updateAdvancedEditor(current)
                }
                return
            }
            updated.allowsGridOverflow = true
        }
        let undoSnapshot = makeWorkspaceSnapshot()
        updated.usesMacDefaultGrid = usesMacDefaultGrid
        if MacDefaultGridPreferencePolicy.shouldExitPreservedGeometry(previous: previous, updated: updated) {
            updated.preservesMacGridGeometry = false
        }
        normalizeBindings(in: &updated)
        if updated.usesMacDefaultGrid, !updated.presentsOwnFiles,
           MacDefaultGridPreferencePolicy.changesGridSize(previous: previous, updated: updated) {
            let size = RegionLayout.macGridFrameSize(for: updated)
            updated.setFrame(NSRect(x: updated.frame.minX, y: updated.frame.maxY - size.height,
                                    width: size.width, height: size.height))
        }
        store.update(updated)
        let presentationChanged = previous.hidesDesktopItems != updated.hidesDesktopItems ||
            previous.itemBindings != updated.itemBindings || previous.fileSort != updated.fileSort ||
            previous.mappedFolderPath != updated.mappedFolderPath || previous.mappedFolderBookmark != updated.mappedFolderBookmark
        guard !presentationChanged || synchronizeFilePresentation() else {
            store.update(previous)
            _ = synchronizeFilePresentation()
            settingsWindow?.updateRegionRow(previous)
            settingsWindow?.updateAdvancedEditor(previous)
            return
        }
        if updated != previous { recordUndoStep(title: actionName, snapshot: undoSnapshot) }
        regionWindows[id]?.update(with: updated)
        settingsWindow?.updateRegionRow(updated)
        settingsWindow?.updateAdvancedEditor(updated)
        rebuildStatusMenu()
        refreshAvailableSlots()

        if RegionLayout.globalSlotCenters(in: previous) != RegionLayout.globalSlotCenters(in: updated) {
            scheduleBoundItemReposition(regionID: id, reason: .regionGeometryChanged)
        } else if previous.hidesDesktopItems && !updated.hidesDesktopItems {
            // Finder retains desktop positions while hidden. Let its next
            // snapshot confirm them and repair actual drift only; rewriting
            // every icon here blocks the main thread on redundant Apple events.
            finderDesktopMonitor.requestImmediatePoll()
        }
    }

    func setMacDefaultGridEnabled(_ enabled: Bool) {
        guard canChangeWorkspace() else { return }
        guard enabled != usesMacDefaultGrid else {
            settingsWindow?.setMacDefaultGridEnabled(enabled)
            return
        }
        let undoSnapshot = makeWorkspaceSnapshot()
        usesMacDefaultGrid = enabled
        UserDefaults.standard.set(enabled, forKey: PreferenceKey.usesMacDefaultGrid)
        applyGlobalGridPreference(repositionBoundItems: true)
        settingsWindow?.setMacDefaultGridEnabled(enabled)
        settingsWindow?.refresh()
        for region in store.regions {
            settingsWindow?.updateAdvancedEditor(region)
        }
        recordUndoStep(
            title: enabled ? "启用 Mac 默认网格" : "关闭 Mac 默认网格",
            snapshot: undoSnapshot
        )
        settingsWindow?.setStatus(
            enabled
                ? "所有分区已采用 Finder 桌面默认网格"
                : "已关闭 Finder 网格；分区尺寸与间距现在可单独调整"
        )
    }

    func openAdvancedSettings(for id: UUID) {
        openSettings()
        settingsWindow?.showAdvancedSettings(for: id)
    }

    func deleteRegion(id: UUID) {
        guard canChangeWorkspace() else { return }
        guard store.regions.count > 1 else {
            let alert = NSAlert()
            alert.messageText = "至少保留一个区域"
            alert.informativeText = "饭格需要一个背景区域才能正常工作。"
            alert.runModal()
            return
        }
        let undoSnapshot = makeWorkspaceSnapshot()
        regionWindows[id]?.close()
        regionWindows.removeValue(forKey: id)
        repositionWorkItems[id]?.cancel()
        repositionWorkItems.removeValue(forKey: id)
        lastRepositionDates.removeValue(forKey: id)
        store.remove(id: id)
        updateOcclusion()
        recordUndoStep(title: "删除分区", snapshot: undoSnapshot)
        settingsWindow?.refresh()
        rebuildStatusMenu()
        refreshAvailableSlots()
        _ = synchronizeFilePresentation()
    }

    func showRegionWindows() { rebuildRegionWindows() }

    private func rebuildRegionWindows() {
        let ids = Set(store.regions.map(\.id))
        for (id, controller) in regionWindows where !ids.contains(id) {
            controller.close()
            regionWindows.removeValue(forKey: id)
        }

        for region in store.regions {
            if let controller = regionWindows[region.id] {
                controller.update(with: region)
                controller.setEditMode(editMode)
            } else {
                let controller = RegionWindowController(region: region, editMode: editMode)
                controller.onPresentationChanged = { [weak self] in self?.updateOcclusion() }
                controller.isDraggingFiles = { [weak self] in self?.isDraggingFiles ?? false }
                controller.alignDragFrame = { [weak self] id, frame in
                    self?.alignedDragFrame(id: id, proposed: frame) ?? frame
                }
                controller.onSortChanged = { [weak self] id, options in
                    self?.mutateRegion(id: id, actionName: "修改文件排序") { $0.fileSort = options }
                }
                controller.onCollapseRequested = { [weak self] id in
                    self?.mutateRegion(id: id, actionName: "展开或收起分区") {
                        if $0.allowsCollapse { $0.isCollapsed.toggle() }
                    }
                }
                let revealForFinder: ([URL]) -> Void = { [weak self] urls in
                    guard let self else { return }
                    let paths = Set(urls.map(\.path))
                    self.desktopVisibility.temporarilyVisiblePaths.formUnion(paths)
                    do { try self.desktopVisibility.restore(paths: paths) } catch { self.showError(error) }
                }
                controller.onFilesCopied = { [weak self] in self?.copyFilesToClipboard($0) }
                controller.onFilesDragStarted = { [weak self] urls in
                    self?.beginFileDrag(regionID: region.id, urls: urls)
                }
                controller.onFilesDragMoved = { [weak self] point in
                    self?.updateFileDrag(at: point)
                }
                controller.onFilesRevealRequested = revealForFinder
                controller.onRenameFile = { [weak self] id, url, name in
                    self?.renameFile(url, to: name, in: id)
                }
                controller.onFilesTrashed = { [weak self] id, urls in
                    self?.trashFiles(urls, in: id)
                }
                controller.onFilesRevealEnded = { [weak self] urls in
                    guard let self else { return }
                    self.desktopVisibility.temporarilyVisiblePaths.subtract(Set(urls.map(\.path)).subtracting(self.fileTransferProtectedPaths))
                    _ = self.synchronizeFilePresentation()
                }
                controller.onFilesDragEnded = { [weak self] id, urls, operation in
                    self?.endFileDrag(regionID: id, urls: urls, operation: operation)
                }
                controller.onFrameChanged = { [weak self] id, frame in
                    self?.regionFrameChanged(id: id, frame: frame)
                }
                controller.onFilesDropped = { [weak self] id, urls, globalPoint, folder, operation in
                    self?.filesDropped(urls, into: id, near: globalPoint, folder: folder, operation: operation) ?? false
                }
                controller.onMoreRequested = { [weak self] id in
                    self?.openAdvancedSettings(for: id)
                }
                controller.onMacGridFrameRequested = { [weak self] id, proposedFrame, prefersTopOverflow in
                    self?.resolvedMacGridFrame(
                        regionID: id,
                        near: proposedFrame,
                        prefersTopOverflow: prefersTopOverflow
                    ) ?? proposedFrame
                }
                controller.onInteractionMouseMoved = { [weak self] point in
                    self?.updateEditInteractionHitTesting(at: point)
                }
                regionWindows[region.id] = controller
                controller.show()
            }
        }
        updateOcclusion()
        _ = synchronizeFilePresentation()
        updateEditInteractionHitTesting(at: NSEvent.mouseLocation)
        refreshAvailableSlots()
        rebuildStatusMenu()
    }

    func copyFilesToClipboard(_ urls: [URL], board: NSPasteboard = .general) {
        // Finder reads the originals when Paste is invoked, possibly much
        // later. A copy of an app-hidden original would inherit UF_HIDDEN.
        let paths = Set(urls.map { $0.standardizedFileURL.path })
        do { try desktopVisibility.restore(paths: paths) }
        catch { _ = synchronizeFilePresentation(reportErrors: false); showError(error); return }
        _ = RegionFileClipboard.write(urls, to: board)
        trackFileClipboard(board)
        _ = synchronizeFilePresentation()
    }

    private func trackFileClipboard(_ board: NSPasteboard) {
        clipboardTimer?.invalidate()
        clipboardTimer = nil
        desktopVisibility.clipboardPaths = []
        guard board.availableType(from: [RegionFileClipboard.marker]) != nil,
              let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        else { return }
        desktopVisibility.clipboardPaths = Set(urls.filter(isDesktopURL).map { $0.standardizedFileURL.path })
        guard !desktopVisibility.clipboardPaths.isEmpty else { return }
        let generation = board.changeCount
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, board.changeCount != generation else { return }
            self.trackFileClipboard(board)
            _ = self.synchronizeFilePresentation(reportErrors: false)
        }
        timer.tolerance = 0.15
        clipboardTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func beginFileDrag(regionID: UUID, urls: [URL]) {
        guard store.region(id: regionID)?.isMapped == false else { return }
        desktopDropController.acceptsPoint = { [weak self] point in
            guard let self,
                  RegionLayout.dropTargetRegion(at: point, in: self.presentedRegions) == nil,
                  NSScreen.screens.contains(where: { $0.visibleFrame.contains(point) }) else { return false }
            let screen = NSScreen.screens.first!
            return !self.finderDesktopMonitor.currentItems.contains {
                FinderIconHitTarget.contains(point,
                    iconCenter: self.globalPoint(forFinderPosition: $0.position, screen: screen),
                    iconSize: FinderDesktopGridMetrics.current().iconSize)
            }
        }
        desktopDropController.onDrop = { [weak self] urls, point in
            self?.releaseBoundFilesToDesktop(urls, at: point) ?? false
        }
        desktopDropController.begin(urls: urls)
    }

    func endFileDrag(regionID: UUID, urls: [URL], operation: NSDragOperation) {
        desktopDropController.end()
        // Internal destinations have already updated ownership. Never erase
        // their new bindings from the source's later endedAt callback.
        if operation.contains(.move), let source = store.region(id: regionID), !source.isMapped {
            let missingSourcePaths = Set(source.itemBindings.map(\.path)).intersection(urls.filter {
                !FolderFileOperations.entryExists(at: $0)
            }.map(\.path)).subtracting(fileTransferProtectedPaths)
            removeBindings(forPaths: missingSourcePaths)
        }
        _ = synchronizeFilePresentation()
    }

    func updateFileDrag(at point: NSPoint) {
        updateEditInteractionHitTesting(at: point)
        desktopDropController.update(at: point)
    }

    @discardableResult
    func releaseBoundFilesToDesktop(_ urls: [URL], at point: NSPoint) -> Bool {
        let urls = uniqueDesktopURLs(urls)
        guard !urls.isEmpty, urls.allSatisfy(isDesktopURL),
              RegionLayout.dropTargetRegion(at: point, in: presentedRegions) == nil,
              let screen = NSScreen.screens.first(where: { $0.visibleFrame.contains(point) }) else { return false }
        let paths = Set(urls.map(\.path))
        let ownedPaths = Set(store.regions.filter { !$0.isMapped }.flatMap { $0.itemBindings.map(\.path) })
        guard paths.isSubset(of: ownedPaths) else { return false }
        let snapshot = makeWorkspaceSnapshot()
        let metrics = FinderDesktopGridMetrics.current()
        let positions = urls.enumerated().map { index, url in
            let columns = max(1, Int((screen.visibleFrame.maxX - point.x) / metrics.pitch))
            let x = min(screen.visibleFrame.maxX - metrics.horizontalInset,
                        max(screen.visibleFrame.minX + metrics.horizontalInset, point.x + CGFloat(index % columns) * metrics.pitch))
            let y = max(screen.visibleFrame.minY + metrics.bottomInset,
                        min(screen.visibleFrame.maxY - metrics.topInset, point.y - CGFloat(index / columns) * metrics.pitch))
            // Finder positions use the primary display's top-left origin,
            // including for icons placed on a secondary display.
            let primary = NSScreen.screens.first!.frame
            return DesktopIconPosition(path: url.path, position: NSPoint(x: x - primary.minX, y: primary.maxY - y))
        }
        // Position while still hidden: unhiding first would briefly paint the
        // original desktop coordinates before Finder receives the new ones.
        if let error = restoreDesktopIconPositionsProgrammatically(positions) {
            showError(error)
            return false
        }
        desktopVisibility.temporarilyVisiblePaths.formUnion(paths)
        defer { desktopVisibility.temporarilyVisiblePaths.subtract(paths) }
        do { try desktopVisibility.restore(paths: paths) }
        catch { showError(error); return false }
        removeBindings(forPaths: paths)
        recordUndoStep(title: "把图标移出分区", snapshot: snapshot)
        settingsWindow?.setStatus("已将 \(urls.count) 个图标移回桌面")
        return true
    }

    func regionFrameChanged(id: UUID, frame: NSRect) {
        guard let previous = store.region(id: id), frame != previous.frame else { return }
        mutateRegion(id: id, actionName: "移动或缩放分区") { region in
            if !region.presentsOwnFiles, !region.usesMacDefaultGrid, frame.height != previous.frame.height {
                region.gridRows = RegionLayout.rowsFittingHeight(frame.height, in: region)
            }
            region.setFrame(frame)
        }
    }

    private func resolvedMacGridFrame(
        regionID: UUID,
        near proposedFrame: NSRect,
        prefersTopOverflow: Bool
    ) -> NSRect {
        guard var region = store.region(id: regionID) else { return proposedFrame }
        region.setFrame(proposedFrame)
        guard let screen = screen(containing: proposedFrame) ?? NSScreen.main ?? NSScreen.screens.first else {
            return proposedFrame
        }
        let metrics = FinderDesktopGridMetrics.current()
        return RegionLayout.snappedMacGridFrame(
            near: proposedFrame,
            region: region,
            visibleFrame: screen.visibleFrame,
            metrics: metrics,
            avoiding: store.regions
                .filter { $0.id != regionID }
                .map { RegionLayout.visualCollisionFrame(for: $0, metrics: metrics) },
            prefersTopOverflow: prefersTopOverflow
        )
    }

    func loadAndApplyGlobalGridPreference() {
        let defaults = UserDefaults.standard
        let hasPersistedValue = defaults.object(forKey: PreferenceKey.usesMacDefaultGrid) != nil
        let persistedValue = hasPersistedValue
            ? defaults.bool(forKey: PreferenceKey.usesMacDefaultGrid)
            : nil
        // One-time migration from the short-lived per-region version.  If any
        // region had it enabled, preserve the user's choice globally.
        usesMacDefaultGrid = MacDefaultGridPreferencePolicy.resolvedValue(
            persistedValue: persistedValue,
            regions: store.regions
        )
        if !hasPersistedValue {
            defaults.set(usesMacDefaultGrid, forKey: PreferenceKey.usesMacDefaultGrid)
        }
        applyGlobalGridPreference(repositionBoundItems: false, snapsPositions: false)
    }

    private func applyGlobalGridPreference(repositionBoundItems: Bool, snapsPositions: Bool = true) {
        let metrics = FinderDesktopGridMetrics.current()
        let previousRegions = Dictionary(uniqueKeysWithValues: store.regions.map { ($0.id, $0) })
        var occupiedFrames: [NSRect] = []
        let synchronizedRegions = MacDefaultGridPreferencePolicy.synchronizing(
            store.regions,
            enabled: usesMacDefaultGrid
        )
        let updatedRegions = synchronizedRegions.map { storedRegion -> Region in
            var region = storedRegion
            if snapsPositions, usesMacDefaultGrid, !region.presentsOwnFiles,
               let screen = screen(containing: region.frame) ?? NSScreen.main ?? NSScreen.screens.first {
                region.setFrame(RegionLayout.snappedMacGridFrame(
                    near: region.frame,
                    region: region,
                    visibleFrame: screen.visibleFrame,
                    metrics: metrics,
                    avoiding: occupiedFrames
                ))
            }
            occupiedFrames.append(RegionLayout.visualCollisionFrame(for: region, metrics: metrics))
            return region
        }
        store.replace(with: updatedRegions)

        for region in updatedRegions {
            regionWindows[region.id]?.update(with: region)
            settingsWindow?.updateRegionRow(region)
            if repositionBoundItems,
               let previous = previousRegions[region.id],
               RegionLayout.globalSlotCenters(in: previous)
                != RegionLayout.globalSlotCenters(in: region) {
                scheduleBoundItemReposition(regionID: region.id, reason: .regionGeometryChanged)
            }
        }
        refreshAvailableSlots()
        rebuildStatusMenu()
    }

    private func screen(containing frame: NSRect) -> NSScreen? {
        let center = NSPoint(x: frame.midX, y: frame.midY)
        return NSScreen.screens.first { $0.frame.contains(center) }
            ?? NSScreen.screens.max { lhs, rhs in
                lhs.frame.intersection(frame).width * lhs.frame.intersection(frame).height
                    < rhs.frame.intersection(frame).width * rhs.frame.intersection(frame).height
            }
    }

    private func frame(_ proposed: NSRect, clampedInside visible: NSRect) -> NSRect {
        let width = min(proposed.width, visible.width)
        let height = min(proposed.height, visible.height)
        return NSRect(
            x: min(max(proposed.minX, visible.minX), visible.maxX - width),
            y: min(max(proposed.minY, visible.minY), visible.maxY - height),
            width: width,
            height: height
        )
    }

    func filesDropped(_ urls: [URL], into id: UUID, near globalPoint: NSPoint, folder: URL?, operation: NSDragOperation = .move) -> Bool {
        guard operation == .move || operation == .copy else { return false }
        let copying = operation == .copy
        guard !urls.isEmpty, urls.allSatisfy(\.isFileURL), canChangeWorkspace(), let region = store.region(id: id),
              let screen = NSScreen.main ?? NSScreen.screens.first else { return false }
        guard let target = RegionLayout.dropTargetRegion(
            at: globalPoint,
            in: presentedRegions
        ), target.id == id else { return false }
        if let folder {
            guard !target.isCollapsed, region.ownsFileSurface else { return false }
            let path = folder.standardizedFileURL.path
            if region.isMapped {
                guard folder.deletingLastPathComponent().standardizedFileURL.path ==
                        folderSessions[id]?.folderURL.standardizedFileURL.path else { return false }
            } else {
                guard isDesktopURL(folder), region.itemBindings.contains(where: { $0.isExplicit && $0.path == path })
                    else { return false }
            }
            return transferFiles(urls, regionID: id, target: .folder(folder), copying: copying)
        }
        if region.isMapped {
            return transferFiles(urls, regionID: id, copying: copying)
        }
        let sources = FolderFileOperations.topLevelSources(urls)
        let movingPaths: Set<String> = copying ? [] : Set(sources.filter(isDesktopURL).map(\.path))
        guard let slotIndices = slotsForDrop(in: region, near: Array(repeating: globalPoint, count: sources.count),
                                             excludingPaths: movingPaths) else { return false }
        let desktop = desktopVisibility.desktopURL
        if copying {
            do {
                let plan = try FolderFileOperations.planMove(sources, into: desktop, copying: true)
                let placement = DesktopPlacement(region: region, urls: plan.map { URL(fileURLWithPath: $0.destination) },
                                                 slots: slotIndices, screen: screen)
                return transferFiles(sources, regionID: id, target: .desktop(placement), copying: true, plan: plan)
            } catch { showError(error); return false }
        }
        let finalURLs = sources.map { desktop.appendingPathComponent($0.lastPathComponent) }
        let placement = DesktopPlacement(region: region, urls: finalURLs, slots: slotIndices, screen: screen)
        let incoming = sources.filter { !isDesktopURL($0) }
        if !incoming.isEmpty {
            return transferFiles(incoming, regionID: id, target: .desktop(placement))
        }
        return finishDesktopDrop(placement, snapshot: makeWorkspaceSnapshot(), moves: [])
    }

    @discardableResult
    private func finishDesktopDrop(_ placement: DesktopPlacement, snapshot: WorkspaceSnapshot, moves: [FileMove]) -> Bool {
        let region = placement.region
        let positioningError = moveDesktopItemsProgrammatically(
            placement.urls, toSlotIndices: placement.slots, in: region, screen: placement.screen
        )
        if let positioningError, moves.isEmpty {
            showError(positioningError)
            return false
        }
        commitBindings(regionID: region.id, urls: placement.urls, slotIndices: placement.slots)
        let movingPaths = Set(placement.urls.map(\.path))
        dragAvailabilityState.confirm(paths: movingPaths)
        finderDesktopMonitor.stopTrackingMovements(for: movingPaths)
        if dragAvailabilityState.pendingConfirmationPaths.isEmpty {
            pendingDragCleanupWorkItem?.cancel()
            pendingDragCleanupWorkItem = nil
        }
        let verb = moves.first?.copiedIdentity == nil ? "移入" : "拷贝到"
        let title = moves.isEmpty ? "把图标放入分区" : "把文件\(verb)“\(region.name)”"
        recordUndoStep(title: title, snapshot: snapshot, fileMoves: moves)
        regionWindows[region.id]?.showDropFeedback()
        if let positioningError {
            // The originals are already on the desktop. Preserve bindings and
            // undo information even if Finder hasn't indexed their icons yet.
            scheduleBoundItemReposition(regionID: region.id, reason: .restoreBindings)
            settingsWindow?.setStatus("文件已移入分区，正在重试访达图标定位：\(positioningError.localizedDescription)")
        } else {
            settingsWindow?.setStatus("已将 \(placement.urls.count) 个项目放入“\(region.name)”")
        }
        return true
    }

    private func handleMovedDesktopItems(
        _ items: [FinderDesktopItem],
        previousItems: [FinderDesktopItem]
    ) {
        guard !isPreparingToQuit, !isConfirmingOverflow,
              let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let undoSnapshot = makeWorkspaceSnapshot(finderItems: previousItems)
        let movingPaths = Set(items.map { $0.url.standardizedFileURL.path })
        var placements: [UUID: [(item: FinderDesktopItem, point: NSPoint)]] = [:]
        var pathsToUnbind = Set<String>()
        var rejectedPaths = Set<String>()

        for item in items {
            let path = item.url.standardizedFileURL.path
            guard !fileTransferProtectedPaths.contains(path), FolderFileOperations.entryExists(at: item.url) else { continue }
            let globalPoint = globalPoint(forFinderPosition: item.position, screen: screen)
            guard let region = RegionLayout.dropTargetRegion(
                at: globalPoint,
                in: presentedRegions
            ) else {
                pathsToUnbind.insert(path)
                continue
            }
            if region.isMapped {
                transferFiles([item.url], regionID: region.id)
                continue
            }
            if region.isCollapsed { continue }
            placements[region.id, default: []].append((item, globalPoint))
        }

        var assignedItems = false
        for (regionID, values) in placements {
            guard let region = store.region(id: regionID) else { continue }
            let urls = values.map(\.item.url)
            let paths = Set(urls.map { $0.standardizedFileURL.path })
            guard let slots = slotsForDrop(in: region, near: values.map(\.point), excludingPaths: paths) else {
                rejectedPaths.formUnion(paths)
                continue
            }
            if let error = moveDesktopItemsProgrammatically(
                urls,
                toSlotIndices: slots,
                in: region,
                screen: screen
            ) {
                if !DesktopArranger.isMissingItemError(error) { showError(error) }
                continue
            }
            commitBindings(regionID: regionID, urls: urls, slotIndices: slots)
            assignedItems = true
            regionWindows[regionID]?.showDropFeedback()
            settingsWindow?.setStatus("已将 \(urls.count) 个桌面图标吸附到“\(region.name)”")
        }

        let rejectedPositions = previousItems.filter { rejectedPaths.contains($0.url.standardizedFileURL.path) }
            .map(DesktopIconPosition.init(item:))
        if !rejectedPositions.isEmpty,
           let error = restoreDesktopIconPositionsProgrammatically(rejectedPositions) {
            settingsWindow?.setStatus(error.localizedDescription)
        }
        if !pathsToUnbind.isEmpty {
            removeBindings(forPaths: pathsToUnbind)
            settingsWindow?.setStatus("已解除 \(pathsToUnbind.count) 个桌面图标与分区的绑定")
        }
        if assignedItems || !pathsToUnbind.isEmpty {
            recordUndoStep(title: "移动桌面图标", snapshot: undoSnapshot)
        }
        dragAvailabilityState.confirm(paths: movingPaths)
        finderDesktopMonitor.stopTrackingMovements(for: movingPaths)
        if dragAvailabilityState.pendingConfirmationPaths.isEmpty {
            pendingDragCleanupWorkItem?.cancel()
            pendingDragCleanupWorkItem = nil
        }
        refreshAvailableSlots()
    }

    private func handleFinderSnapshot(items: [FinderDesktopItem], selectedPaths: Set<String>) {
        guard !isPreparingToQuit else { return }
        if desktopChanges == nil {
            watchDesktopChanges()
            reconcileDesktopBindings()
        }
        let isInitialSnapshot = !hasRestoredBindings
        if !hasRestoredBindings && !fileMoveInProgress {
            hasRestoredBindings = true
            store.regions.forEach {
                scheduleBoundItemReposition(regionID: $0.id, reason: .restoreBindings)
            }
        }
        if !isInitialSnapshot {
            restoreDriftedBindings(items: items, selectedPaths: selectedPaths)
        }
        if finderDragPreviewActive {
            updateFinderDragPreview(at: NSEvent.mouseLocation)
        } else {
            refreshAvailableSlots()
        }
        updateEditInteractionHitTesting(at: NSEvent.mouseLocation)
    }

    private func restoreDriftedBindings(
        items: [FinderDesktopItem],
        selectedPaths: Set<String>
    ) {
        guard !editMode,
              !isApplyingUndo,
              let screen = NSScreen.main ?? NSScreen.screens.first
        else { return }

        let currentByPath = Dictionary(uniqueKeysWithValues: items.map {
            ($0.url.standardizedFileURL.path, $0.position)
        })
        let protectedPaths = dragAvailabilityState.excludedPaths(
            selectedPaths: selectedPaths
        )
        for region in store.regions where !region.itemBindings.isEmpty && !region.hidesDesktopItems && !region.isMapped {
            let targets = RegionLayout.finderIconPositions(
                in: region,
                screenFrame: screen.frame,
                count: Int.max
            )
            let hasDrift = region.itemBindings.contains { binding in
                guard binding.isExplicit,
                      targets.indices.contains(binding.slotIndex)
                else { return false }
                return FinderBindingDriftPolicy.hasDrift(
                    current: currentByPath[binding.path],
                    target: targets[binding.slotIndex],
                    isSelected: protectedPaths.contains(binding.path)
                )
            }
            if hasDrift {
                scheduleBoundItemReposition(regionID: region.id, reason: .finderDrift)
            }
        }
    }

    private func installGlobalDragPreviewMonitor() {
        guard globalDragPreviewMonitor == nil else { return }
        globalDragPreviewMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self] event in
            DispatchQueue.main.async {
                self?.handleGlobalMouseEvent(event)
            }
        }
    }

    private func installLocalInteractionPriorityMonitor() {
        guard localInteractionPriorityMonitor == nil else { return }
        localInteractionPriorityMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self] event in
            self?.trackFileDrag(event.type)
            self?.updateEditInteractionHitTesting(at: NSEvent.mouseLocation)
            return event
        }
    }

    private func handleGlobalMouseEvent(_ event: NSEvent) {
        trackFileDrag(event.type)
        switch event.type {
        case .mouseMoved:
            updateEditInteractionHitTesting(at: NSEvent.mouseLocation)
        case .leftMouseDown:
            updateEditInteractionHitTesting(at: NSEvent.mouseLocation)
            draggedItemCandidatePaths = desktopItemPaths(near: NSEvent.mouseLocation)
            // Protect the source binding immediately. A launch-time restore or
            // drift repair can otherwise run between mouse-down and the first
            // dragged event and pull the icon back before Finder commits it.
            dragAvailabilityState.beginPress(candidatePaths: draggedItemCandidatePaths)
        case .leftMouseDragged:
            updateEditInteractionHitTesting(at: NSEvent.mouseLocation)
            let finderIsFrontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder"
            guard FinderDragPreviewPolicy.shouldActivate(
                editMode: editMode,
                finderIsFrontmost: finderIsFrontmost,
                hasDesktopItemCandidate: !draggedItemCandidatePaths.isEmpty
            ) else {
                if finderDragPreviewActive || !draggedItemCandidatePaths.isEmpty {
                    endFinderDragPreview()
                }
                return
            }
            pendingDragCleanupWorkItem?.cancel()
            pendingDragCleanupWorkItem = nil
            dragAvailabilityState.beginDrag(candidatePaths: draggedItemCandidatePaths)
            finderDesktopMonitor.trackMovements(for: draggedItemCandidatePaths)
            finderDragPreviewActive = true
            updateFinderDragPreview(at: NSEvent.mouseLocation)
        case .leftMouseUp:
            endFinderDragPreview()
            updateEditInteractionHitTesting(at: NSEvent.mouseLocation)
        default:
            break
        }
    }

    private func updateFinderDragPreview(at mousePoint: NSPoint) {
        let excludedPaths = dragAvailabilityState.excludedPaths(
            selectedPaths: finderDesktopMonitor.currentSelectedPaths
                .union(draggedItemCandidatePaths)
        )
        refreshAvailableSlots(excludingPaths: excludedPaths)
        let hoveredRegion = RegionLayout.dropTargetRegion(
            at: mousePoint,
            in: presentedRegions
        )
        for region in store.regions {
            let occupied = occupiedSlotIndices(in: region, excludingPaths: excludedPaths)
            let hoveredSlot = hoveredRegion?.id == region.id
                ? RegionLayout.nearestAvailableSlot(to: mousePoint, in: region, excluding: occupied)
                : nil
            regionWindows[region.id]?.setFinderDragPreview(
                active: hoveredRegion?.id == region.id,
                hoveredSlotIndex: hoveredSlot
            )
        }
    }

    private func endFinderDragPreview() {
        guard finderDragPreviewActive || !draggedItemCandidatePaths.isEmpty else { return }
        let needsMovementConfirmation = !dragAvailabilityState.pendingConfirmationPaths.isEmpty
        finderDragPreviewActive = false
        dragAvailabilityState.endDrag()
        draggedItemCandidatePaths.removeAll()
        regionWindows.values.forEach { $0.setFinderDragPreview(active: false) }
        refreshAvailableSlots()
        schedulePendingDragCleanup()
        if needsMovementConfirmation {
            finderDesktopMonitor.requestImmediatePoll()
        }
    }

    private func desktopItemPaths(near mousePoint: NSPoint) -> Set<String> {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return [] }
        let candidates = finderDesktopMonitor.currentItems.map { item in
            FinderDragCandidate(
                path: item.url.standardizedFileURL.path,
                iconCenter: globalPoint(forFinderPosition: item.position, screen: screen)
            )
        }
        return FinderDragCandidatePolicy.candidatePaths(
            at: mousePoint,
            candidates: candidates,
            iconSize: FinderDesktopGridMetrics.current().iconSize
        )
    }

    private func schedulePendingDragCleanup() {
        pendingDragCleanupWorkItem?.cancel()
        guard !dragAvailabilityState.pendingConfirmationPaths.isEmpty else {
            pendingDragCleanupWorkItem = nil
            return
        }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.dragAvailabilityState.clearPendingConfirmation()
            self.finderDesktopMonitor.clearTrackedMovements()
            self.pendingDragCleanupWorkItem = nil
            self.refreshAvailableSlots()
        }
        pendingDragCleanupWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: workItem)
    }

    private func updateEditInteractionHitTesting(at mousePoint: NSPoint) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let metrics = FinderDesktopGridMetrics.current()
        let iconCenters = finderDesktopMonitor.currentItems.map {
            globalPoint(forFinderPosition: $0.position, screen: screen)
        }
        let isOverControlWindow = NSApp.windows.contains { window in
            window.isVisible &&
                !window.ignoresMouseEvents &&
                !(window is UnconstrainedRegionWindow) &&
                window.frame.contains(mousePoint)
        }
        regionWindows.values.forEach {
            $0.updateEditInteractionPassthrough(
                at: mousePoint,
                desktopIconCenters: iconCenters,
                iconSize: metrics.iconSize,
                isOverControlWindow: isOverControlWindow
            )
            $0.evaluateHover(draggingFiles: isDraggingFiles)
        }
    }

    private func trackFileDrag(_ type: NSEvent.EventType) {
        let board = NSPasteboard(name: .drag)
        switch type {
        case .leftMouseDown: fileDragTracker.mouseDown(changeCount: board.changeCount)
        case .leftMouseDragged:
            guard !fileDragTracker.isActive else { return }
            fileDragTracker.mouseDragged(changeCount: board.changeCount,
                                         containsFiles: board.types?.contains(.fileURL) == true)
        case .leftMouseUp: fileDragTracker.mouseUp()
        default: break
        }
    }

    private func updateOcclusion() {
        let metrics = FinderDesktopGridMetrics.current()
        let items = store.regions.compactMap { stored -> RegionOcclusionPolicy.Item? in
            guard let controller = regionWindows[stored.id] else { return nil }
            let region = controller.region
            return RegionOcclusionPolicy.Item(
                id: region.id,
                frame: RegionLayout.visualCollisionFrame(for: region, metrics: metrics),
                // 不能收起的分区一直显示，不让它盖掉别人。
                isExpanded: region.allowsCollapse && !region.isCollapsed,
                isPeeking: controller.isHoverPeeking,
                order: controller.expandedOrder)
        }
        let covered = editMode ? [] : RegionOcclusionPolicy.coveredIDs(items)
        for (id, controller) in regionWindows { controller.setCovered(covered.contains(id)) }
    }

    private func alignedDragFrame(id: UUID, proposed: NSRect) -> NSRect {
        guard let region = store.region(id: id) else { return proposed }
        let header = RegionLayout.globalHeaderRect(of: region, frame: proposed)
        let center = NSPoint(x: header.midX, y: header.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main
        else { return proposed }
        let others = store.regions.filter { $0.id != id }.map { RegionLayout.globalHeaderRect(of: $0) }
        let offset = RegionAlignment.offset(for: header, others: others, visible: screen.visibleFrame)
        return proposed.offsetBy(dx: offset.x, dy: offset.y)
    }

    /// 拖放要按用户看到的状态判断。临时展开的分区排在最后，重叠时优先命中。
    private var presentedRegions: [Region] {
        var resting: [Region] = []
        var peeking: [Region] = []
        for region in store.regions {
            if regionWindows[region.id]?.isCovered == true { continue }
            if let controller = regionWindows[region.id], controller.isHoverPeeking {
                peeking.append(controller.region)
            } else {
                resting.append(region)
            }
        }
        return resting + peeking
    }

    private func refreshAvailableSlots(excludingPaths: Set<String> = []) {
        let effectiveExcludedPaths = dragAvailabilityState.excludedPaths(
            selectedPaths: excludingPaths
        )
        for region in store.regions {
            let allSlots = Set(0..<region.gridCapacity)
            let occupied = occupiedSlotIndices(in: region, excludingPaths: effectiveExcludedPaths)
            regionWindows[region.id]?.setAvailableSlots(allSlots.subtracting(occupied))
        }
    }

    private func occupiedSlotIndices(in region: Region, excludingPaths: Set<String>) -> Set<Int> {
        let occupied = RegionBindingPolicy.occupiedSlotIndices(in: region, excludingPaths: excludingPaths)
        guard let pendingDesktopPlacement, pendingDesktopPlacement.region.id == region.id else { return occupied }
        return occupied.union(pendingDesktopPlacement.slots)
    }

    private func commitBindings(regionID: UUID, urls: [URL], slotIndices: [Int]) {
        let paths = Set(urls.map { $0.standardizedFileURL.path })
        var regions = store.regions
        guard let targetIndex = regions.firstIndex(where: { $0.id == regionID }) else { return }
        for index in regions.indices {
            let previousCount = regions[index].itemBindings.count
            regions[index].itemBindings.removeAll { paths.contains($0.path) }
            if index != targetIndex, regions[index].allowsGridOverflow,
               previousCount != regions[index].itemBindings.count {
                normalizeBindings(in: &regions[index])
            }
        }
        if slotIndices.contains(where: { $0 >= regions[targetIndex].gridCapacity }) {
            regions[targetIndex].allowsGridOverflow = true
        }
        for (url, slotIndex) in zip(urls, slotIndices) {
            regions[targetIndex].itemBindings.append(
                RegionItemBinding(path: url.standardizedFileURL.path, slotIndex: slotIndex)
            )
        }
        normalizeBindings(in: &regions[targetIndex])
        store.replace(with: regions)
        syncRegionsAfterStoreChange()
    }

    private func removeBindings(forPaths paths: Set<String>) {
        guard !paths.isEmpty else { return }
        var regions = store.regions
        var changed = false
        for index in regions.indices {
            let oldCount = regions[index].itemBindings.count
            regions[index].itemBindings.removeAll { paths.contains($0.path) }
            if oldCount != regions[index].itemBindings.count {
                changed = true
                if regions[index].allowsGridOverflow { normalizeBindings(in: &regions[index]) }
            }
        }
        guard changed else { return }
        store.replace(with: regions)
        syncRegionsAfterStoreChange()
    }

    private func normalizeBindings(in region: inout Region) {
        let capacity = region.bindingCapacity
        var usedSlots = Set<Int>()
        var seenPaths = Set<String>()
        var normalized: [RegionItemBinding] = []
        for binding in region.itemBindings where binding.isExplicit {
            guard !seenPaths.contains(binding.path) else { continue }
            let slot: Int?
            if (0..<capacity).contains(binding.slotIndex), !usedSlots.contains(binding.slotIndex) {
                slot = binding.slotIndex
            } else {
                slot = (0..<capacity).first(where: { !usedSlots.contains($0) })
            }
            guard let slot else { break }
            seenPaths.insert(binding.path)
            usedSlots.insert(slot)
            normalized.append(
                RegionItemBinding(
                    path: binding.path,
                    slotIndex: slot,
                    isExplicit: binding.isExplicit
                )
            )
        }
        region.itemBindings = normalized
    }

    private func syncRegionsAfterStoreChange(reportErrors: Bool = true) {
        for region in store.regions {
            regionWindows[region.id]?.update(with: region)
            settingsWindow?.updateRegionRow(region)
            settingsWindow?.updateAdvancedEditor(region)
        }
        _ = synchronizeFilePresentation(reportErrors: reportErrors)
        refreshAvailableSlots()
    }

    func watchDesktopChanges() {
        guard desktopChanges == nil else { return }
        let fd = open(desktopVisibility.desktopURL.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename, .revoke], queue: .main
        )
        desktopChanges = source
        source.setEventHandler { [weak self] in
            guard let self, let watcher = self.desktopChanges else { return }
            if !watcher.data.intersection([.delete, .rename, .revoke]).isEmpty {
                watcher.cancel()
                self.desktopChanges = nil
            }
            self.reconcileDesktopBindings()
        }
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    private func reconcileDesktopBindings(refreshPresentation: Bool = true) {
        guard !isPreparingToQuit, !fileMoveInProgress else { return }
        // Finder omits hidden files from some snapshots and can return stale
        // positions. Reconcile ownership from the desktop directory itself.
        let relocated = desktopVisibility.relocatedEntries
        let desktopAvailable = !FolderFileOperations.entryIsMissing(at: desktopVisibility.desktopURL)
        var regions = store.regions
        for index in regions.indices where !regions[index].isMapped {
            let bindings = regions[index].itemBindings.compactMap { binding -> RegionItemBinding? in
                let path = relocated[binding.path] ?? binding.path
                let url = URL(fileURLWithPath: path)
                guard isDesktopURL(url),
                      !desktopAvailable || !FolderFileOperations.entryIsMissing(at: url) else { return nil }
                return RegionItemBinding(path: path, slotIndex: binding.slotIndex, isExplicit: binding.isExplicit)
            }
            let capacity = regions[index].bindingCapacity
            regions[index].itemBindings = RegionBindingPolicy.validBindings(
                bindings,
                existingPaths: Set(bindings.map(\.path)),
                capacity: capacity
            )
            if regions[index].allowsGridOverflow { normalizeBindings(in: &regions[index]) }
        }
        if regions != store.regions {
            store.replace(with: regions)
            if refreshPresentation { syncRegionsAfterStoreChange(reportErrors: false) }
        } else if refreshPresentation {
            _ = synchronizeFilePresentation(reportErrors: false)
        }
    }

    private func scheduleBoundItemReposition(
        regionID: UUID,
        reason: BoundItemRepositionReason
    ) {
        repositionWorkItems[regionID]?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.repositionWorkItems.removeValue(forKey: regionID)
            self?.lastRepositionDates[regionID] = Date()
            self?.repositionBoundItems(regionID: regionID, reason: reason)
        }
        repositionWorkItems[regionID] = workItem
        let elapsed = Date().timeIntervalSince(lastRepositionDates[regionID] ?? .distantPast)
        let delay = max(0, 0.14 - elapsed)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func repositionBoundItems(
        regionID: UUID,
        reason: BoundItemRepositionReason
    ) {
        guard !isPreparingToQuit,
              let region = store.region(id: regionID),
              !region.itemBindings.isEmpty,
              !region.hidesDesktopItems, !region.isMapped,
              let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let finderPositions = RegionLayout.finderIconPositions(in: region, screenFrame: screen.frame, count: Int.max)
        let currentByPath = Dictionary(uniqueKeysWithValues: finderDesktopMonitor.currentItems.map {
            ($0.url.standardizedFileURL.path, $0.position)
        })
        let validBindings = region.itemBindings.filter {
            $0.isExplicit &&
            finderPositions.indices.contains($0.slotIndex) &&
            FolderFileOperations.entryExists(at: URL(fileURLWithPath: $0.path)) &&
            !dragAvailabilityState.excludedPaths(
                selectedPaths: finderDesktopMonitor.currentSelectedPaths
            ).contains($0.path)
        }
        let bindingsToMove: [RegionItemBinding]
        if reason.canSkipItemsMatchingFinderSnapshot {
            bindingsToMove = validBindings.filter { binding in
                FinderBindingDriftPolicy.hasDrift(current: currentByPath[binding.path],
                    target: finderPositions[binding.slotIndex], isSelected: false)
            }
        } else {
            bindingsToMove = validBindings
        }
        guard !bindingsToMove.isEmpty else { return }
        let urls = bindingsToMove.map { URL(fileURLWithPath: $0.path) }
        let slots = bindingsToMove.map(\.slotIndex)
        if let error = moveDesktopItemsProgrammatically(
            urls,
            toSlotIndices: slots,
            in: region,
            screen: screen,
            ignoringMissingItems: true
        ) {
            settingsWindow?.setStatus(error.localizedDescription)
        }
    }

    private func moveDesktopItemsProgrammatically(
        _ urls: [URL],
        toSlotIndices slotIndices: [Int],
        in region: Region,
        screen: NSScreen,
        ignoringMissingItems: Bool = false
    ) -> Error? {
        // Managed file layers move their cached cells immediately. Finder
        // positioning is only needed for a region displaying native icons.
        guard !region.ownsFileSurface, !slotIndices.contains(where: { $0 >= region.gridCapacity }) else { return nil }
        let targets = RegionLayout.finderIconPositions(
            in: region,
            screenFrame: screen.frame,
            count: Int.max
        )
        let expectedPositions = zip(urls, slotIndices).compactMap { url, slotIndex -> DesktopIconPosition? in
            guard targets.indices.contains(slotIndex) else { return nil }
            let target = targets[slotIndex]
            return DesktopIconPosition(
                path: url.standardizedFileURL.path,
                position: NSPoint(x: target.x, y: target.y)
            )
        }
        finderDesktopMonitor.expectProgrammaticMoves(expectedPositions)
        let error = DesktopArranger.moveDesktopItems(
            urls,
            toSlotIndices: slotIndices,
            in: region,
            screen: screen,
            ignoringMissingItems: ignoringMissingItems
        )
        if error != nil {
            finderDesktopMonitor.cancelExpectedProgrammaticMoves(
                for: Set(expectedPositions.map(\.path))
            )
        }
        return error
    }

    private func restoreDesktopIconPositionsProgrammatically(
        _ positions: [DesktopIconPosition]
    ) -> Error? {
        finderDesktopMonitor.expectProgrammaticMoves(positions)
        let error = DesktopArranger.restoreDesktopIconPositions(positions)
        if error != nil {
            finderDesktopMonitor.cancelExpectedProgrammaticMoves(
                for: Set(positions.map(\.path))
            )
        }
        return error
    }

    private func uniqueDesktopURLs(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.compactMap { url in
            let standardized = url.standardizedFileURL
            guard seen.insert(standardized.path).inserted else { return nil }
            return standardized
        }
    }

    private func isDesktopURL(_ url: URL) -> Bool {
        desktopVisibility.contains(url)
    }

    private func globalPoint(forFinderPosition position: NSPoint, screen: NSScreen) -> NSPoint {
        NSPoint(
            x: screen.frame.minX + position.x,
            y: screen.frame.maxY - position.y
        )
    }

    private func slotsForDrop(in region: Region, near points: [NSPoint], excludingPaths: Set<String>) -> [Int]? {
        var occupied = occupiedSlotIndices(in: region, excludingPaths: excludingPaths)
        let capacity = region.gridCapacity
        var nextOverflowSlot = capacity
        let releasedOverflowCount = region.itemBindings.filter {
            $0.isExplicit && $0.slotIndex >= capacity && excludingPaths.contains($0.path)
        }.count
        var overflowCount = 0
        let slots = points.map { point in
            if let slot = RegionLayout.nearestAvailableSlot(to: point, in: region, excluding: occupied) {
                occupied.insert(slot)
                return slot
            }
            while occupied.contains(nextOverflowSlot) { nextOverflowSlot += 1 }
            let slot = nextOverflowSlot
            nextOverflowSlot += 1
            overflowCount += 1
            return slot
        }
        let extra = overflowCount - releasedOverflowCount
        if extra > 0 {
            let title = "“\(region.name)”的可见位置已满"
            let message = "继续放入后，\(extra) 个项目会排在分区下方，向下滚动即可查看。"
            guard confirmGridOverflow(title, message: message), store.region(id: region.id) == region else { return nil }
        }
        return slots
    }

    private func confirmGridOverflow(_ title: String, message: String) -> Bool {
        guard !isConfirmingOverflow else { return false }
        isConfirmingOverflow = true
        defer { isConfirmingOverflow = false }
        if let overflowConfirmation { return overflowConfirmation(title, message) }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "没问题")
        alert.addButton(withTitle: "那我再想想").keyEquivalent = "\u{1b}"
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    func requestFolderMapping(for id: UUID, from view: NSView) {
        guard let region = store.region(id: id) else { return }
        if !region.isMapped { chooseFolder(for: id); return }
        let menu = NSMenu()
        for (title, action) in [("更换映射文件夹…", #selector(selectFolderFromMenu(_:))),
                                ("在访达中打开", #selector(revealMappedFolder(_:))),
                                ("解除映射", #selector(clearFolderMapping(_:)))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self; item.representedObject = id; menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.maxY), in: view)
    }

    private func chooseFolder(for id: UUID) {
        let panel = NSOpenPanel()
        panel.title = "选择映射文件夹"
        panel.message = "分区将实时显示该文件夹；拖入分区的文件会真正移到此文件夹。"
        panel.prompt = "映射文件夹"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.resolvesAliases = true
        if let path = store.region(id: id)?.mappedFolderPath { panel.directoryURL = URL(fileURLWithPath: path) }
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            // Verify actual directory access before saving a relationship.
            _ = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            let bookmark = try MappedFolderSession.bookmark(for: url)
            mutateRegion(id: id, actionName: "映射文件夹") {
                $0.mappedFolderPath = url.standardizedFileURL.path
                $0.mappedFolderBookmark = bookmark
                $0.itemBindings = []
            }
            settingsWindow?.setStatus("已映射到“\(url.lastPathComponent)”；拖入文件会移动到该目录")
        } catch { showError(error) }
    }

    @objc private func addRegionFromMenu() { addRegion(); openSettings() }
    @objc private func selectFolderFromMenu(_ item: NSMenuItem) {
        if let id = item.representedObject as? UUID { chooseFolder(for: id) }
    }
    @objc private func revealMappedFolder(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID, let url = folderSessions[id]?.folderURL else { return }
        NSWorkspace.shared.open(url)
    }
    @objc private func clearFolderMapping(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID else { return }
        mutateRegion(id: id, actionName: "解除文件夹映射") {
            $0.mappedFolderPath = nil; $0.mappedFolderBookmark = nil
        }
    }
    @objc private func collapseRegionFromMenu(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID else { return }
        mutateRegion(id: id, actionName: "展开或收起分区") {
            if $0.allowsCollapse { $0.isCollapsed.toggle() }
        }
    }
    @objc private func displayModeFromMenu(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID else { return }
        mutateRegion(id: id, actionName: "切换图标显示方式") { $0.displayMode = item.tag == 0 ? .icons : .list }
    }

    @discardableResult
    private func synchronizeFilePresentation(reportErrors: Bool = true) -> Bool {
        guard !isPreparingToQuit else { return true }
        finderDesktopMonitor.boundDesktopPaths = Set(store.regions.filter { !$0.isMapped }.flatMap {
            $0.itemBindings.filter(\.isExplicit).map(\.path)
        })
        do { try desktopVisibility.synchronize(regions: store.regions) }
        catch {
            if reportErrors { showError(error) }
            else { settingsWindow?.setStatus(error.localizedDescription) }
            return false
        }
        for (id, session) in folderSessions {
            let region = store.region(id: id)
            if region?.mappedFolderPath != session.savedPath || region?.mappedFolderBookmark != session.bookmark {
                folderSessions.removeValue(forKey: id)
            }
        }
        for region in store.regions {
            if let session = folderSessions[region.id] { session.sortOptions = region.fileSort }
            guard let path = region.mappedFolderPath, folderSessions[region.id] == nil else { continue }
            let session = MappedFolderSession(path: path, bookmark: region.mappedFolderBookmark, sortOptions: region.fileSort)
            session.onChange = { [weak self, weak session] urls, error in
                guard let self, let session, self.folderSessions[region.id] === session else { return }
                self.regionWindows[region.id]?.setFiles(urls, message: error)
                if error == nil, self.store.region(id: region.id)?.mappedFolderPath != session.folderURL.path {
                    let renewedBookmark = (try? MappedFolderSession.bookmark(for: session.folderURL)) ?? session.bookmark
                    self.store.mutate(id: region.id) {
                        $0.mappedFolderPath = session.folderURL.path
                        $0.mappedFolderBookmark = renewedBookmark
                    }
                    if let updated = self.store.region(id: region.id) { self.settingsWindow?.updateRegionRow(updated) }
                }
            }
            folderSessions[region.id] = session
            regionWindows[region.id]?.setFiles([], message: "正在读取文件夹…")
            session.start()
        }
        return true
    }

    @discardableResult
    func trashFiles(_ urls: [URL], in regionID: UUID) -> Bool {
        guard !urls.isEmpty, urls.allSatisfy(\.isFileURL), canChangeWorkspace(),
              let region = store.region(id: regionID) else { return false }
        let sources = FolderFileOperations.topLevelSources(urls)
        let paths = Set(sources.map(\.path))
        let session = folderSessions[regionID]
        if region.isMapped {
            guard let folder = session?.folderURL.standardizedFileURL,
                  sources.allSatisfy({ $0.deletingLastPathComponent().path == folder.path }) else { return false }
        } else {
            let boundPaths = Set(region.itemBindings.lazy.filter(\.isExplicit).map(\.path))
            guard paths.isSubset(of: boundPaths), sources.allSatisfy(isDesktopURL) else { return false }
        }

        let snapshot = makeWorkspaceSnapshot(finderItems: [])
        desktopVisibility.temporarilyVisiblePaths.formUnion(paths)
        do { try desktopVisibility.restore(paths: paths) }
        catch {
            desktopVisibility.temporarilyVisiblePaths.subtract(paths)
            _ = synchronizeFilePresentation(reportErrors: false)
            showError(error)
            return false
        }

        fileMoveInProgress = true
        fileTransferProtectedPaths.formUnion(paths)
        rebuildStatusMenu()
        fileOperationQueue.async { [weak self, session] in
            let result = withExtendedLifetime(session) { FolderFileOperations.trash(sources) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.fileMoveInProgress = false
                self.fileTransferProtectedPaths.subtract(paths)
                self.desktopVisibility.temporarilyVisiblePaths.subtract(paths)
                self.removeBindings(forPaths: result.movedPaths)
                if !result.moves.isEmpty, result.moves.count == result.movedPaths.count {
                    self.recordUndoStep(title: "移到废纸篓", snapshot: snapshot, fileMoves: result.moves)
                }
                if !result.movedPaths.isEmpty {
                    self.settingsWindow?.setStatus("已将 \(result.movedPaths.count) 个项目移到废纸篓")
                }
                self.folderSessions.values.forEach { $0.reload(discardInFlight: true) }
                self.rebuildStatusMenu()
                self.finishPendingTermination()
                if !result.failures.isEmpty, !self.isPreparingToQuit {
                    let details = result.failures.joined(separator: "\n")
                    self.showError(FolderFileOperations.error("以下项目未能移到废纸篓。\n\(details)"))
                }
            }
        }
        return true
    }

    private func renameFile(_ url: URL, to name: String, in regionID: UUID) {
        guard !fileMoveInProgress else {
            showError(FolderFileOperations.error("正在处理其他文件，请稍后再试。"))
            return
        }
        guard let region = store.region(id: regionID) else { return }
        let source = url.standardizedFileURL
        let session = folderSessions[regionID]
        if region.isMapped {
            guard source.deletingLastPathComponent().path == session?.folderURL.standardizedFileURL.path else { return }
        } else {
            guard region.itemBindings.contains(where: { $0.isExplicit && $0.path == source.path }) else { return }
        }
        let snapshot = makeWorkspaceSnapshot()
        fileMoveInProgress = true
        fileTransferProtectedPaths.insert(source.path)
        rebuildStatusMenu()
        fileOperationQueue.async { [weak self, session] in
            let result = Result { try FolderFileOperations.rename(source, to: name) }
            DispatchQueue.main.async { [weak self, session] in
                _ = session // Keep access to the mapped directory through the rename.
                guard let self else { return }
                self.fileMoveInProgress = false
                self.fileTransferProtectedPaths.remove(source.path)
                switch result {
                case .success(let move):
                    let destination = URL(fileURLWithPath: move.destination)
                    var regions = self.store.regions
                    for index in regions.indices {
                        for binding in regions[index].itemBindings.indices
                            where regions[index].itemBindings[binding].path == move.source {
                            regions[index].itemBindings[binding].path = move.destination
                        }
                    }
                    if regions != self.store.regions { self.store.replace(with: regions) }
                    self.regionWindows.values.forEach { $0.followFileRename(from: source, to: destination) }
                    self.syncRegionsAfterStoreChange()
                    self.folderSessions.values.forEach { $0.reload(discardInFlight: true) }
                    self.recordUndoStep(title: "重新命名", snapshot: snapshot, fileMoves: [move])
                case .failure(let error):
                    self.showError(error)
                }
                self.rebuildStatusMenu()
                self.finishPendingTermination()
            }
        }
    }

    @discardableResult
    private func transferFiles(_ urls: [URL], regionID: UUID, target: FileMoveTarget = .mappedRoot,
                               copying: Bool = false, plan: [FileMove]? = nil) -> Bool {
        let verb = copying ? "拷贝" : "移动"
        guard !fileMoveInProgress else {
            settingsWindow?.setStatus("正在移动文件，请稍候再拖入")
            return false
        }
        let destination: URL
        let snapshot: WorkspaceSnapshot
        let sourcePaths = Set(urls.map { $0.standardizedFileURL.path })
        var protectedPaths = sourcePaths
        switch target {
        case .desktop(let placement):
            destination = desktopVisibility.desktopURL
            // Only existing desktop items in a mixed selection had a Finder
            // position before this drop. New arrivals return to their folders.
            let finalPaths = Set(placement.urls.map(\.path))
            let incomingPaths = Set(urls.map { destination.appendingPathComponent($0.lastPathComponent).path })
            let existingPaths: Set<String> = copying ? [] : finalPaths.subtracting(incomingPaths)
            let previousItems = existingPaths.isEmpty ? [] :
                finderDesktopMonitor.itemsForWorkspaceSnapshot().filter { existingPaths.contains($0.url.path) }
            snapshot = makeWorkspaceSnapshot(finderItems: previousItems)
            protectedPaths.formUnion(finalPaths)
        case .folder(let folder):
            destination = folder
            snapshot = copying ? makeWorkspaceSnapshot(finderItems: []) : makeWorkspaceSnapshot()
        case .mappedRoot:
            guard let root = folderSessions[regionID]?.folderURL else { return false }
            destination = root
            snapshot = copying ? makeWorkspaceSnapshot(finderItems: []) : makeWorkspaceSnapshot()
        }
        let accessSessions = Array(folderSessions.values)
        desktopVisibility.temporarilyVisiblePaths.formUnion(sourcePaths)
        do { try desktopVisibility.restore(paths: sourcePaths) }
        catch {
            desktopVisibility.temporarilyVisiblePaths.subtract(sourcePaths)
            _ = synchronizeFilePresentation(reportErrors: false)
            showError(error)
            return false
        }
        if case .desktop(let placement) = target { pendingDesktopPlacement = placement }
        fileTransferProtectedPaths.formUnion(protectedPaths)
        fileMoveInProgress = true
        rebuildStatusMenu()
        settingsWindow?.setStatus("正在\(verb) \(urls.count) 个文件…")
        fileOperationQueue.async { [weak self, accessSessions, protectedPaths] in
            let result: Result<[FileMove], Error> = Result {
                if case .folder = target, !FolderFileOperations.isDropFolder(URL(fileURLWithPath: destination.path)) {
                    throw FolderFileOperations.error("目标文件夹已更改，请重新选择。")
                }
                let moves = try plan ?? FolderFileOperations.planMove(urls, into: destination, copying: copying)
                if copying { return try FolderFileOperations.copy(moves, into: destination) }
                try FolderFileOperations.execute(moves)
                return moves
            }
            DispatchQueue.main.async { [weak self, accessSessions, protectedPaths] in
                _ = accessSessions
                guard let self else { return }
                self.fileMoveInProgress = false
                self.pendingDesktopPlacement = nil
                self.fileTransferProtectedPaths.subtract(protectedPaths)
                self.desktopVisibility.temporarilyVisiblePaths.subtract(sourcePaths)
                switch result {
                case .success(let moves):
                    if case .desktop(let placement) = target {
                        self.finishDesktopDrop(placement, snapshot: snapshot, moves: moves)
                    } else {
                        if !copying { self.removeBindings(forPaths: Set(moves.map(\.source))) }
                        if !moves.isEmpty { self.recordUndoStep(title: "\(verb)文件到“\(destination.lastPathComponent)”", snapshot: snapshot, fileMoves: moves) }
                        self.regionWindows[regionID]?.showDropFeedback()
                        self.settingsWindow?.setStatus("已\(verb) \(moves.count) 个文件到“\(destination.lastPathComponent)”")
                        _ = self.synchronizeFilePresentation()
                    }
                case .failure(let error):
                    _ = self.synchronizeFilePresentation(reportErrors: false)
                    self.showError(error)
                }
                self.folderSessions.values.forEach { $0.reload(discardInFlight: true) }
                self.rebuildStatusMenu()
                self.finishPendingTermination()
            }
        }
        return true
    }

    private func canChangeWorkspace() -> Bool {
        guard !isConfirmingOverflow else { return false }
        guard fileMoveInProgress else { return true }
        settingsWindow?.setStatus("正在移动文件，完成后即可继续修改分区")
        settingsWindow?.refresh()
        return false
    }

    private func finishPendingTermination() {
        guard terminateAfterFileOperation else { reconcileDesktopBindings(); return }
        terminateAfterFileOperation = false
        NSApp.reply(toApplicationShouldTerminate: prepareForTermination())
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if fileMoveInProgress {
            terminateAfterFileOperation = true
            return .terminateLater
        }
        return prepareForTermination() ? .terminateNow : .terminateCancel
    }

    private func prepareForTermination() -> Bool {
        guard !isPreparingToQuit else { return true }
        reconcileDesktopBindings(refreshPresentation: false)
        isPreparingToQuit = true
        let openSnapshot = openRecoveryOnQuit
        openRecoveryOnQuit = false
        let snapshot: URL?
        do {
            snapshot = try saveRecoverySnapshot()
        } catch {
            if openSnapshot {
                isPreparingToQuit = false
                syncRegionsAfterStoreChange(reportErrors: false)
                showError(error)
                return false
            }
            NSLog("无法保存分区备份：%@", error.localizedDescription)
            snapshot = nil
        }
        do {
            try desktopVisibility.restoreAll()
        } catch {
            isPreparingToQuit = false
            syncRegionsAfterStoreChange(reportErrors: false)
            showError(error)
            return false
        }
        if openSnapshot, let snapshot {
            NSWorkspace.shared.open(snapshot)
        }
        return true
    }

    private func saveRecoverySnapshot() throws -> URL {
        try workspaceRecovery.save(regions: store.regions, usesMacDefaultGrid: usesMacDefaultGrid,
                                   mappedFolders: folderSessions.mapValues(\.folderURL))
    }

    var recoveryFolderURL: URL { workspaceRecovery.folderURL }

    @objc func openRecoveryFolder() {
        guard canChangeWorkspace() else { return }
        reconcileDesktopBindings()
        do { NSWorkspace.shared.open(try saveRecoverySnapshot()) }
        catch { showError(error) }
    }

    @objc func chooseRecoveryFolder() {
        let panel = NSOpenPanel()
        panel.title = "选择分区备份保存位置"
        panel.prompt = "选择"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = workspaceRecovery.folderURL
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        workspaceRecovery.setFolder(folder)
        settingsWindow?.setStatus("分区备份将保存到 \(folder.path)")
    }

    @objc func resetRecoveryFolder() {
        workspaceRecovery.setFolder(nil)
        settingsWindow?.setStatus("分区备份将保存到 \(workspaceRecovery.folderURL.path)")
    }

    @objc private func quitAndOpenRecoveryFolder() {
        openRecoveryOnQuit = true
        NSApp.terminate(nil)
    }

    @objc private func screenParametersChanged() {
        for region in store.regions {
            regionWindows[region.id]?.show()
        }
    }

    private func makeWorkspaceSnapshot(
        finderItems: [FinderDesktopItem]? = nil
    ) -> WorkspaceSnapshot {
        let items = finderItems ?? finderDesktopMonitor.itemsForWorkspaceSnapshot()
        return WorkspaceSnapshot(
            regions: store.regions,
            desktopIconPositions: items.map(DesktopIconPosition.init(item:)),
            usesMacDefaultGrid: usesMacDefaultGrid
        )
    }

    private func recordUndoStep(title: String, snapshot: WorkspaceSnapshot, fileMoves: [FileMove] = []) {
        guard !isApplyingUndo else { return }
        undoHistory.record(title: title, snapshot: snapshot, fileMoves: fileMoves)
        rebuildStatusMenu()
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = StatusBarIconFactory.makeRiceBowlIcon()
        statusItem.button?.imagePosition = .imageOnly
        statusItem.button?.imageScaling = .scaleProportionallyDown
        statusItem.button?.toolTip = "饭格"
        rebuildStatusMenu()
    }

    private func rebuildStatusMenu() {
        guard statusItem != nil else { return }
        let menu = NSMenu()
        let header = NSMenuItem(title: "饭格", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let countItem = NSMenuItem(title: "文件仍由 Finder 管理", action: nil, keyEquivalent: "")
        countItem.isEnabled = false
        menu.addItem(countItem)
        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "打开设置…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        let addItem = NSMenuItem(title: "新建分区", action: #selector(addRegionFromMenu), keyEquivalent: "n")
        addItem.target = self
        menu.addItem(addItem)
        let regionsItem = NSMenuItem(title: "分区", action: nil, keyEquivalent: "")
        let regionsMenu = NSMenu()
        for region in store.regions {
            let item = NSMenuItem(title: region.name, action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            let map = NSMenuItem(title: region.isMapped ? "更换映射文件夹…" : "选择映射文件夹…", action: #selector(selectFolderFromMenu(_:)), keyEquivalent: "")
            map.target = self; map.representedObject = region.id
            map.image = NSImage(systemSymbolName: region.isMapped ? "folder.fill" : "folder", accessibilityDescription: nil)
            submenu.addItem(map)
            if region.isMapped {
                for (title, action) in [("在访达中打开", #selector(revealMappedFolder(_:))), ("解除映射", #selector(clearFolderMapping(_:)))] {
                    let command = NSMenuItem(title: title, action: action, keyEquivalent: "")
                    command.target = self; command.representedObject = region.id; submenu.addItem(command)
                }
            }
            let collapse = NSMenuItem(title: region.isCollapsed ? "展开分区" : "收起分区", action: #selector(collapseRegionFromMenu(_:)), keyEquivalent: "")
            collapse.target = self; collapse.representedObject = region.id; collapse.isEnabled = region.allowsCollapse
            submenu.addItem(collapse)
            for mode in RegionDisplayMode.allCases {
                let view = NSMenuItem(title: mode.displayName, action: #selector(displayModeFromMenu(_:)), keyEquivalent: "")
                view.target = self; view.representedObject = region.id; view.tag = mode == .icons ? 0 : 1
                view.state = region.displayMode == mode ? .on : .off; submenu.addItem(view)
            }
            if region.presentsOwnFiles {
                let sort = NSMenuItem(title: "排序方式", action: nil, keyEquivalent: "")
                sort.submenu = RegionSortMenu.make(options: region.fileSort) { [weak self] options in
                    self?.mutateRegion(id: region.id, actionName: "修改文件排序") { $0.fileSort = options }
                }
                submenu.addItem(sort)
            }
            item.submenu = submenu; regionsMenu.addItem(item)
        }
        regionsItem.submenu = regionsMenu
        menu.addItem(regionsItem)

        let undoTitle = undoHistory.nextStep.map { "撤销：\($0.title)" } ?? "撤销"
        let undoItem = NSMenuItem(
            title: undoTitle,
            action: #selector(undoLastAction),
            keyEquivalent: "z"
        )
        undoItem.target = self
        undoItem.isEnabled = !fileMoveInProgress && undoHistory.nextStep != nil
        undoItem.image = NSImage(
            systemSymbolName: "arrow.uturn.backward",
            accessibilityDescription: "撤销上一步"
        )
        menu.addItem(undoItem)

        let editMenuPresentation = EditModeMenuPresentation(editMode: editMode)
        let editItem = NSMenuItem(title: editMenuPresentation.title, action: #selector(toggleEditMode), keyEquivalent: "e")
        editItem.target = self
        editItem.state = editMenuPresentation.state
        editMenuItem = editItem
        menu.addItem(editItem)

        menu.addItem(.separator())
        let updateItem = NSMenuItem(title: "检查更新…", action: #selector(checkForUpdates), keyEquivalent: "")
        updateItem.target = self
        updateItem.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: "检查更新")
        menu.addItem(updateItem)
        let quitItem = NSMenuItem(title: "退出饭格", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)
        let recoveryItem = NSMenuItem(title: "退出并打开恢复文件夹", action: #selector(quitAndOpenRecoveryFolder), keyEquivalent: "")
        recoveryItem.target = self
        menu.addItem(recoveryItem)
        statusItem.menu = menu
    }

    private func showError(_ error: Error) {
        let alert = NSAlert(error: error)
        alert.runModal()
    }
}
