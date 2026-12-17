import AppKit
import Combine
import FinderSync
import Foundation

@MainActor
final class ClipDiffController: ObservableObject {
    @Published private(set) var activeDiff: DiffDocument?
    @Published private(set) var lastError: String?
    @Published private(set) var isGlobalShortcutAvailable = false
    @Published private(set) var globalShortcut: GlobalShortcut
    @Published private(set) var externalDiffTools: [ExternalDiffToolChoice]
    @Published var viewMode: DiffViewMode = .sideBySide
    @Published var ignoreSpacing = false {
        didSet {
            guard ignoreSpacing != oldValue, let document = activeDiff else { return }
            activeDiff = DiffEngine.recompare(document, ignoreSpacing: ignoreSpacing)
        }
    }

    let loginItemManager = LoginItemManager()
    let updateChecker = UpdateChecker(
        releaseTag: Bundle.main.object(forInfoDictionaryKey: "ClipDiffReleaseTag") as? String
    )

    private let clipboard: ClipboardStore
    private let fileReader: CopiedFileTextReader
    private let history: ClipboardHistory
    private let globalShortcutSettingsStore: GlobalShortcutSettingsStore
    private let globalShortcutValidator = GlobalShortcutValidator()
    private let externalDiffSettingsStore: ExternalDiffSettingsStore
    private let externalDiffLauncher: ExternalDiffLauncher
    private var externalDiffSettings: ExternalDiffSettings
    private var lastRequestedChangeCount: Int
    private var pendingFileReadChangeCount: Int?
    private var pendingFileRead: Task<Void, Never>?
    private var pendingSelectedFileRead: Task<Void, Never>?
    private var singleFileRequestState = FinderSingleFileRequestState()
    private var timer: Timer?
    private var diffWindowController: DiffWindowController?
    private var diagnosticLogWindowController: DiagnosticLogWindowController?
    private var shortcutSettingsWindowController: ShortcutSettingsWindowController?
    private var hotKeyController: HotKeyController?
    private var applicationWillTerminateObserver: NSObjectProtocol?
    private var systemSettingsStatusObserver: AnyCancellable?
    private let finderCaptureSessionID = UUID()
    private var finderCaptureRevision: UInt64 = 0
    private var finderCaptureIdentityObserver: NSObjectProtocol?

    convenience init() {
        self.init(clipboard: SystemClipboardStore())
    }

    init(
        clipboard: ClipboardStore,
        fileReader: CopiedFileTextReader = CopiedFileTextReader()
    ) {
        self.clipboard = clipboard
        self.fileReader = fileReader
        globalShortcutSettingsStore = GlobalShortcutSettingsStore()
        globalShortcut = globalShortcutSettingsStore.load()
        externalDiffSettingsStore = ExternalDiffSettingsStore()
        externalDiffSettings = externalDiffSettingsStore.load()
        externalDiffLauncher = ExternalDiffLauncher()
        externalDiffTools = ExternalDiffToolDiscovery.findInstalled(
            selectedExecutablePath: externalDiffSettings.selectedExecutablePath
        )
        history = ClipboardHistory(startupChangeCount: clipboard.changeCount)
        lastRequestedChangeCount = clipboard.changeCount

        finderCaptureIdentityObserver = DistributedNotificationCenter.default().addObserver(
            forName: FinderCaptureIdentity.requestNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.readPasteboardIfNeeded()
                self?.publishFinderCaptureIdentity()
            }
        }
        publishFinderCaptureIdentity()

        startMonitoring()

        // The status menu refreshes this independently when opened.
        systemSettingsStatusObserver = NotificationCenter.default
            .publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.loginItemManager.refreshStatus()
            }

        applicationWillTerminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.publishFinderCaptureIdentity(isTerminating: true)
                self?.externalDiffLauncher.cleanupAll()
            }
        }

    }

    deinit {
        timer?.invalidate()
        pendingFileRead?.cancel()
        pendingSelectedFileRead?.cancel()
        if let applicationWillTerminateObserver {
            NotificationCenter.default.removeObserver(applicationWillTerminateObserver)
        }
        if let finderCaptureIdentityObserver {
            DistributedNotificationCenter.default().removeObserver(finderCaptureIdentityObserver)
        }
    }

    var currentEntry: ClipboardEntry? {
        history.currentEntry
    }

    var previousEntry: ClipboardEntry? {
        history.previousEntry
    }

    var canDiff: Bool {
        history.canDiff
    }

    var selectedExternalDiffTool: ExternalDiffToolChoice? {
        guard let selectedPath = externalDiffSettings.selectedExecutablePath else {
            return nil
        }
        return externalDiffTools.first { choice in
            choice.executableURL.path == selectedPath
        }
    }

    var diffViewerName: String {
        selectedExternalDiffTool?.displayName ?? "Built-in viewer"
    }

    var shouldRecommendMacDiff: Bool {
        externalDiffSettings.shouldRecommendMacDiff(among: externalDiffTools)
    }

    func refreshExternalDiffTools() {
        externalDiffSettings = externalDiffSettingsStore.load()
        externalDiffTools = ExternalDiffToolDiscovery.findInstalled(
            selectedExecutablePath: externalDiffSettings.selectedExecutablePath
        )
    }

    func showDiff() {
        guard let previousEntry, let currentEntry else {
            lastError = "Copy two text values or files first."
            NSSound.beep()
            return
        }

        var fallbackError: String?
        if let selectedExternalDiffTool,
           confirmExternalDiffRisk() {
            let labels = DiffEngine.makeLabels(
                previous: previousEntry,
                current: currentEntry
            )
            if externalDiffLauncher.tryLaunch(
                selectedExternalDiffTool,
                previous: previousEntry,
                current: currentEntry,
                labels: labels
            ) {
                lastError = nil
                return
            }
            fallbackError = "Could not open \(selectedExternalDiffTool.displayName). Showing the built-in viewer."
        }

        activeDiff = DiffEngine.makeDocument(
            previous: previousEntry, current: currentEntry, ignoreSpacing: ignoreSpacing
        )
        lastError = fallbackError

        if diffWindowController == nil {
            diffWindowController = DiffWindowController(controller: self)
        }
        diffWindowController?.show()
    }

    func selectExternalDiffTool(_ choice: ExternalDiffToolChoice?) {
        objectWillChange.send()
        externalDiffSettings.selectedExecutablePath = choice?.executableURL.path
        externalDiffSettingsStore.save(externalDiffSettings)
        lastError = nil
    }

    func showShortcutSettings() {
        if shortcutSettingsWindowController == nil {
            shortcutSettingsWindowController = ShortcutSettingsWindowController(controller: self)
        }
        shortcutSettingsWindowController?.show()
    }

    // The app's menus must exist before we validate a saved shortcut against them.
    func startGlobalShortcut() {
        guard hotKeyController == nil else { return }
        let hotKeyController = HotKeyController(
            shortcut: globalShortcut,
            validate: { [globalShortcutValidator] in globalShortcutValidator.error(for: $0) }
        ) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.shortcutSettingsWindowController?.captureRegisteredShortcut(self.globalShortcut) == true {
                    return
                }
                self.showDiff()
            }
        }
        self.hotKeyController = hotKeyController
        isGlobalShortcutAvailable = hotKeyController.isRegistered
        lastError = hotKeyController.lastError?.message
    }

    @discardableResult
    func setGlobalShortcut(_ shortcut: GlobalShortcut) -> GlobalShortcutError? {
        guard hotKeyController?.updateShortcut(shortcut) == true else {
            isGlobalShortcutAvailable = hotKeyController?.isRegistered ?? false
            let error = hotKeyController?.lastError ?? .unavailable
            lastError = error.message
            NSSound.beep()
            return error
        }

        globalShortcut = shortcut
        globalShortcutSettingsStore.save(shortcut)
        isGlobalShortcutAvailable = true
        lastError = nil
        return nil
    }

    func shortcutValidationError(_ shortcut: GlobalShortcut) -> GlobalShortcutError? {
        globalShortcutValidator.error(for: shortcut)
    }

    func showFinderIntegrationSettings() {
        FIFinderSyncController.showExtensionManagementInterface()
    }

    func compareSelectedFiles(_ fileURLs: [URL]) {
        guard fileURLs.count == 2 else {
            lastError = "Choose exactly two files to compare."
            NSSound.beep()
            return
        }

        cancelPendingFileRead()
        cancelPendingFinderRead()
        lastRequestedChangeCount = clipboard.changeCount
        let fileReader = self.fileReader

        pendingSelectedFileRead = Task { [weak self] in
            let values = await fileReader.readValues(from: fileURLs)
            guard !Task.isCancelled else { return }
            self?.finishSelectedFileRead(values)
        }
    }

    func compareWithCurrentCapture(_ fileURL: URL) {
        // Finder can invoke this before the polling timer sees Copy as Pathname,
        // or while its file contents are still being decoded. Finish that capture
        // before deciding which entry to compare (and whether it is the same path).
        readPasteboardIfNeeded()
        guard let pendingFileRead else {
            beginComparisonWithCurrentCapture(fileURL)
            return
        }

        cancelPendingFinderRead()
        let changeCount = clipboard.changeCount
        pendingSelectedFileRead = Task { [weak self] in
            await pendingFileRead.value
            guard !Task.isCancelled, let self,
                  self.clipboard.changeCount == changeCount else { return }
            self.pendingSelectedFileRead = nil
            self.beginComparisonWithCurrentCapture(fileURL)
        }
    }

    private func beginComparisonWithCurrentCapture(_ fileURL: URL) {
        guard let capturedEntry = currentEntry else {
            presentNoCurrentCaptureMessage()
            return
        }
        guard Self.isRegularFile(fileURL) else {
            lastError = "Choose one regular file to compare."
            NSSound.beep()
            return
        }
        // Recheck in the app as the extension's notification may still be in flight.
        guard !FinderCaptureIdentity.isSamePath(fileURL, sourceFilePath: capturedEntry.sourceFilePath) else {
            return
        }

        cancelPendingFileRead()
        cancelPendingFinderRead()
        lastRequestedChangeCount = clipboard.changeCount
        let token = singleFileRequestState.begin(
            currentEntryID: capturedEntry.id,
            pasteboardChangeCount: lastRequestedChangeCount
        )
        let fileReader = self.fileReader

        pendingSelectedFileRead = Task { [weak self] in
            let values = await fileReader.readValues(from: [fileURL])
            guard !Task.isCancelled else { return }
            self?.finishSingleSelectedFileRead(values, token: token)
        }
    }

    func chooseExternalDiffTool() {
        let panel = NSOpenPanel()
        panel.title = "Choose a diff application"
        panel.message = "Choose a diff application that accepts two file paths as command-line arguments."
        panel.prompt = "Choose"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false

        guard panel.runModal() == .OK,
              let selectedURL = panel.url else {
            return
        }

        guard let choice = ExternalDiffToolDiscovery.choice(forSelectedURL: selectedURL) else {
            lastError = "That item is not an executable diff application."
            NSSound.beep()
            return
        }

        if !externalDiffTools.contains(where: { $0.id == choice.id }) {
            externalDiffTools.append(choice)
        }
        selectExternalDiffTool(choice)
    }

    func copyActiveDiff() {
        cancelPendingFinderRead()
        guard let activeDiff else {
            NSSound.beep()
            return
        }

        cancelPendingFileRead()
        clipboard.replaceText(DiffEngine.copyableDiff(for: activeDiff))
        lastRequestedChangeCount = clipboard.changeCount
        _ = history.apply(
            ClipboardObservation(
                changeCount: lastRequestedChangeCount,
                observedAt: Date(),
                content: .ownWrite
            )
        )
    }

    func showAbout() {
        AppAbout.show()
    }

    func showDiagnosticLog() {
        if diagnosticLogWindowController == nil {
            diagnosticLogWindowController = DiagnosticLogWindowController()
        }
        diagnosticLogWindowController?.show()
    }

    private func confirmExternalDiffRisk() -> Bool {
        guard !externalDiffSettings.plaintextWarningAcknowledged else {
            return true
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "External diff privacy notice"
        alert.informativeText = """
        External diff applications require ClipDiff to write the previous and current text to read-only plaintext files in its temporary folder. Clipboard text may contain passwords, tokens, or other secrets.

        ClipDiff attempts to delete these files after the comparison application closes, when ClipDiff quits, and on its next launch. Files may remain after a crash or power loss, and the chosen application may retain its own copies.
        """
        let continueButton = alert.addButton(withTitle: "Continue")
        let builtInButton = alert.addButton(withTitle: "Use Built-in Viewer")
        continueButton.keyEquivalent = ""
        builtInButton.keyEquivalent = "\r"

        NSApplication.shared.activate(ignoringOtherApps: true)

        guard alert.runModal() == .alertFirstButtonReturn else {
            return false
        }

        externalDiffSettings.plaintextWarningAcknowledged = true
        externalDiffSettingsStore.save(externalDiffSettings)
        return true
    }

    private func startMonitoring() {
        guard timer == nil else { return }

        timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            guard let self else { return }

            Task { @MainActor in
                self.readPasteboardIfNeeded()
            }
        }
        timer?.tolerance = 0.15
    }

    private func readPasteboardIfNeeded() {
        let changeCount = clipboard.changeCount
        guard changeCount != lastRequestedChangeCount else { return }

        let observedAt = Date()
        cancelPendingFinderRead()
        supersedePendingFileRead(observedAt: observedAt)
        lastRequestedChangeCount = changeCount

        switch clipboard.readSnapshot() {
        case .text(let text):
            beginTextRead(text, changeCount: changeCount, observedAt: observedAt)

        case .fileURLs(let fileURLs):
            guard (1...2).contains(fileURLs.count) else {
                apply(
                    ClipboardObservation(
                        changeCount: changeCount,
                        observedAt: observedAt,
                        content: .nonText
                    )
                )
                return
            }
            beginFileRead(fileURLs, changeCount: changeCount, observedAt: observedAt)

        case .explicitClear:
            apply(
                ClipboardObservation(
                    changeCount: changeCount,
                    observedAt: observedAt,
                    content: .explicitClear
                )
            )

        case .nonText:
            apply(
                ClipboardObservation(
                    changeCount: changeCount,
                    observedAt: observedAt,
                    content: .nonText
                )
            )
        }
    }

    private func beginTextRead(
        _ text: String,
        changeCount: Int,
        observedAt: Date
    ) {
        pendingFileReadChangeCount = changeCount
        let fileReader = self.fileReader

        pendingFileRead = Task { [weak self] in
            let content = await fileReader.readClipboardText(text)
            guard !Task.isCancelled else { return }
            self?.finishTextRead(
                content,
                changeCount: changeCount,
                observedAt: observedAt
            )
        }
    }

    private func finishTextRead(
        _ content: ClipboardObservationContent,
        changeCount: Int,
        observedAt: Date
    ) {
        guard pendingFileReadChangeCount == changeCount,
              lastRequestedChangeCount == changeCount,
              clipboard.changeCount == changeCount else {
            return
        }

        pendingFileRead = nil
        pendingFileReadChangeCount = nil
        apply(
            ClipboardObservation(
                changeCount: changeCount,
                observedAt: observedAt,
                content: content
            )
        )
    }

    private func beginFileRead(
        _ fileURLs: [URL],
        changeCount: Int,
        observedAt: Date
    ) {
        pendingFileReadChangeCount = changeCount
        let fileReader = self.fileReader

        pendingFileRead = Task { [weak self] in
            let values = await fileReader.readValues(from: fileURLs)
            guard !Task.isCancelled else { return }
            self?.finishFileRead(
                values,
                changeCount: changeCount,
                observedAt: observedAt
            )
        }
    }

    private func finishFileRead(
        _ values: [CopiedFileText],
        changeCount: Int,
        observedAt: Date
    ) {
        guard pendingFileReadChangeCount == changeCount,
              lastRequestedChangeCount == changeCount,
              clipboard.changeCount == changeCount else {
            return
        }

        pendingFileRead = nil
        pendingFileReadChangeCount = nil

        let content: ClipboardObservationContent
        switch values.count {
        case 1:
            content = .value(values[0].capturedValue)
        case 2:
            content = .pair(
                previous: values[0].capturedValue,
                current: values[1].capturedValue
            )
        default:
            content = .nonText
        }

        apply(
            ClipboardObservation(
                changeCount: changeCount,
                observedAt: observedAt,
                content: content
            )
        )
    }

    private func finishSelectedFileRead(_ values: [CopiedFileText]) {
        pendingSelectedFileRead = nil

        guard values.count == 2 else {
            ClipDiffLog.app.error("Finder comparison could not read both selected files")
            lastError = "The selected files could not be read."
            NSSound.beep()
            return
        }

        history.replaceComparisonPair(
            previous: values[0].capturedValue,
            current: values[1].capturedValue,
            capturedAt: Date()
        )
        publishFinderCaptureIdentity()
        activeDiff = nil
        lastError = nil
        objectWillChange.send()
        showDiff()
    }

    private func finishSingleSelectedFileRead(
        _ values: [CopiedFileText],
        token: FinderSingleFileRequestState.Token
    ) {
        pendingSelectedFileRead = nil
        guard values.count == 1,
              singleFileRequestState.consumeIfValid(
                token,
                currentEntryID: currentEntry?.id,
                pasteboardChangeCount: clipboard.changeCount
              ),
              history.compareCurrentEntry(
                expectedID: token.expectedCurrentEntryID,
                with: values[0].capturedValue,
                capturedAt: Date()
              ) else {
            return
        }

        publishFinderCaptureIdentity()
        activeDiff = nil
        lastError = nil
        objectWillChange.send()
        showDiff()
    }

    private func apply(_ observation: ClipboardObservation) {
        let change = history.apply(observation)

        switch change {
        case .accepted:
            lastError = nil
            publishFinderCaptureIdentity()
            objectWillChange.send()

        case .removedByRecentClear:
            activeDiff = nil
            lastError = nil
            publishFinderCaptureIdentity()
            objectWillChange.send()

        case .none:
            break
        }
    }

    private func publishFinderCaptureIdentity(isTerminating: Bool = false) {
        finderCaptureRevision += 1
        let identity = FinderCaptureIdentity(
            sourceFilePath: isTerminating ? nil : currentEntry?.sourceFilePath,
            processIdentifier: ProcessInfo.processInfo.processIdentifier,
            sessionID: finderCaptureSessionID,
            revision: finderCaptureRevision,
            pasteboardChangeCount: history.lastChangeCount
        )
        // The sandboxed extension uses object strings, never userInfo dictionaries.
        DistributedNotificationCenter.default().postNotificationName(
            FinderCaptureIdentity.changedNotification,
            object: identity.notificationObject,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    private func cancelPendingFileRead() {
        pendingFileRead?.cancel()
        pendingFileRead = nil
        pendingFileReadChangeCount = nil
    }

    private func cancelPendingFinderRead() {
        pendingSelectedFileRead?.cancel()
        pendingSelectedFileRead = nil
        singleFileRequestState.cancel()
    }

    private func presentNoCurrentCaptureMessage() {
        cancelPendingFinderRead()
        let message = "Copy some text or a file while ClipDiff is running, then try again."
        lastError = message
        NSApplication.shared.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
              let isRegularFile = values.isRegularFile else {
            // Let the bounded reader produce its normal "file not found" or
            // "file unreadable" fallback when a selected file vanishes.
            return true
        }
        return isRegularFile
    }

    private func supersedePendingFileRead(observedAt: Date) {
        guard let pendingChangeCount = pendingFileReadChangeCount else { return }

        cancelPendingFileRead()
        _ = history.apply(
            ClipboardObservation(
                changeCount: pendingChangeCount,
                observedAt: observedAt,
                content: .nonText
            )
        )
    }
}
