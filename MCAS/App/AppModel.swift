// AppModel.swift
//
// What: the app's "brain" — owns the watchers, the store and the paste service,
//       and holds the state the UI shows (pinned items, recent items, count…).
// Why:  SwiftUI views read from one place. @Observable makes any view that
//       reads `recentItems` refresh automatically when it changes.
//
// Flow of a copy:  watcher.onCapture → save(_:) → store.save → reload() → UI updates
//
// Housekeeping (every 15 s): delete one-time codes whose 60 s are up, and once
// an hour remove items older than your retention setting (pinned ones are kept).

import AppKit
import ApplicationServices
import Observation

@MainActor
@Observable
final class AppModel {
    /// The one model used by the running app.
    static let shared = AppModel.makeForLaunch()

    private(set) var pinnedItems: [ClipItem] = []
    private(set) var recentItems: [ClipItem] = []
    private(set) var totalCount = 0
    private(set) var isPaused = false
    /// Save new screenshot files (⇧⌘3/4/5) into history. Remembered between launches.
    private(set) var savesScreenshots = UserDefaults.standard.object(forKey: "savesScreenshots") as? Bool ?? true
    /// True after a paste couldn't press ⌘V because Accessibility is off.
    private(set) var needsAccessibility = false
    /// Shown in the shelf if the database could not be opened.
    private(set) var startupProblem: String?
    /// The running "Paste as queue", if any.
    private(set) var queue: PasteQueue?
    /// Bumped to ask the shelf to put the cursor in the search box (⌥⌘V).
    private(set) var searchFocusRequest = 0

    @ObservationIgnored let store: HistoryStore
    /// The ranked search engine, rebuilt only after history changes.
    @ObservationIgnored let searchService = SearchService()
    /// Goes up whenever history changes, so an open search refreshes its results.
    private(set) var dataVersion = 0
    @ObservationIgnored let settings: AppSettings
    @ObservationIgnored private let watcher: PasteboardWatcher
    @ObservationIgnored private let pasteService: PasteService
    @ObservationIgnored private let screenshotWatcher = ScreenshotWatcher()
    @ObservationIgnored private var maintenanceTimer: Timer?
    @ObservationIgnored private var lastRetentionRun = Date.distantPast
    @ObservationIgnored private var settingsObserver: NSObjectProtocol?
    @ObservationIgnored private var queueMonitor: Any?
    /// Called after each copy is saved (the notch shows a small "Saved" flash).
    @ObservationIgnored var onSaved: ((CapturedClip) -> Void)?

    init(store: HistoryStore, watcher: PasteboardWatcher, pasteService: PasteService, settings: AppSettings) {
        self.store = store
        self.watcher = watcher
        self.pasteService = pasteService
        self.settings = settings
        watcher.onCapture = { [weak self] clip in
            self?.save(clip)
        }
        screenshotWatcher.onCapture = { [weak self] clip in
            self?.save(clip)
        }
        applySettings()
        reload()
    }

    private static func makeForLaunch() -> AppModel {
        if AppEnvironment.isRunningTests {
            // Tests build their own objects. Give the host app a harmless setup
            // that never touches your real clipboard, history or settings.
            let store = try! HistoryStore.inMemory()
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.izaz.mcas.test-host"))
            let defaults = UserDefaults(suiteName: "com.izaz.mcas.test-host") ?? .standard
            return AppModel(
                store: store,
                watcher: PasteboardWatcher(pasteboard: pasteboard),
                pasteService: PasteService(store: store, pasteboard: pasteboard),
                settings: AppSettings(defaults: defaults)
            )
        }

        var problem: String?
        let store: HistoryStore
        do {
            store = try HistoryStore.onDisk()
        } catch {
            Log.storage.fault("Could not open history: \(error.localizedDescription, privacy: .public)")
            problem = "History could not be opened, so nothing will be kept after quitting."
            store = try! HistoryStore.inMemory()
        }
        let model = AppModel(
            store: store,
            watcher: PasteboardWatcher(),
            pasteService: PasteService(store: store),
            settings: .shared
        )
        model.startupProblem = problem
        model.watcher.start()
        if model.savesScreenshots { model.screenshotWatcher.start() }
        model.startMaintenance()
        model.catchUpOnTextInImages()
        model.settingsObserver = NotificationCenter.default.addObserver(
            forName: .mcasSettingsChanged, object: nil, queue: .main
        ) { [weak model] _ in
            MainActor.assumeIsolated {
                model?.applySettings()
                model?.runMaintenance(forceRetention: true)
            }
        }
        Log.app.info("MCAS started with \(model.totalCount) saved items")
        return model
    }

    // MARK: - Settings and housekeeping

    private func applySettings() {
        watcher.ignoredBundleIDs = settings.allIgnoredBundleIDs
        watcher.secretGuardEnabled = settings.secretGuardEnabled
        watcher.cleansLinks = settings.cleansLinks
    }

    private func startMaintenance() {
        runMaintenance(forceRetention: true)
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.runMaintenance(forceRetention: false) }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        maintenanceTimer = timer
    }

    func runMaintenance(forceRetention: Bool) {
        do {
            var removed = try store.deleteExpired()
            if forceRetention || Date.now.timeIntervalSince(lastRetentionRun) > 3600 {
                removed += try store.applyRetention(days: settings.retentionDays)
                lastRetentionRun = .now
            }
            if removed > 0 { reload() }
        } catch {
            Log.storage.error("Housekeeping failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - History

    func save(_ clip: CapturedClip) {
        do {
            let item = try store.save(clip)
            reload()
            if settings.showsSaveFlash { onSaved?(clip) }
            if clip.kind == .image, let id = item.id,
               let image = TextRecognizer.imageData(in: clip.representations.map { (type: $0.type, data: $0.data) }) {
                readText(in: image, itemID: id)
            }
        } catch {
            Log.storage.error("Saving failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func reload() {
        do {
            pinnedItems = try store.pinned()
            recentItems = try store.recent(limit: 500)
            totalCount = try store.count()
            searchService.invalidate()
            dataVersion += 1
        } catch {
            Log.storage.error("Loading failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Search across all history (F9), ranked best first; see SearchEngine.
    /// Runs in the background so typing never stutters. Empty query → no results.
    func search(_ query: String) async -> [ClipItem] {
        let store = self.store
        let service = searchService
        let ids = await Task.detached(priority: .userInitiated) {
            service.search(query, store: store)
        }.value
        do {
            return try store.items(withIDs: ids)
        } catch {
            Log.storage.error("Search failed: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    func togglePin(_ item: ClipItem) {
        guard let id = item.id else { return }
        do {
            try store.setPinned(id: id, !item.isPinned)
            reload()
        } catch {
            Log.storage.error("Pin failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func delete(_ item: ClipItem) {
        guard let id = item.id else { return }
        do {
            try store.delete(id: id)
            reload()
        } catch {
            Log.storage.error("Delete failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Clears history but keeps pinned items.
    func clearHistory() {
        do {
            try store.deleteAll(includingPinned: false)
            reload()
        } catch {
            Log.storage.error("Clearing failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func setPaused(_ paused: Bool) {
        isPaused = paused
        watcher.isPaused = paused
        screenshotWatcher.isPaused = paused
        Log.capture.info("Capture \(paused ? "paused" : "resumed", privacy: .public)")
    }

    func setSavesScreenshots(_ enabled: Bool) {
        savesScreenshots = enabled
        UserDefaults.standard.set(enabled, forKey: "savesScreenshots")
        if enabled { screenshotWatcher.start() } else { screenshotWatcher.stop() }
    }

    // MARK: - Pasting

    func copyToClipboard(_ item: ClipItem) {
        do {
            try pasteService.copyToClipboard(item)
            reload()
        } catch {
            Log.paste.error("Copy back failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Puts the item on the clipboard and pastes it into the app you were using.
    func paste(_ item: ClipItem) {
        // Per-app rule (Settings → Paste): plain text for apps like Terminal.
        if settings.shouldPastePlainText(kind: item.kind, targetBundleID: pasteTargetBundleID) {
            pastePlainText(item)
            return
        }
        stopQueue()
        do {
            handle(try pasteService.paste(item))
            reload()
        } catch {
            Log.paste.error("Paste failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Pastes only the words, without fonts, colors or links (F11).
    func pastePlainText(_ item: ClipItem) {
        stopQueue()
        do {
            handle(try pasteService.pastePlainText(item))
            reload()
        } catch {
            Log.paste.error("Plain paste failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Joins several items (in the order given) and pastes them at once.
    func pasteTogether(_ items: [ClipItem], separator: PasteSeparator) {
        stopQueue()
        do {
            handle(try pasteService.pasteTogether(items, separator: separator.string))
        } catch {
            Log.paste.error("Paste together failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func handle(_ result: PasteService.Result) {
        if result == .copiedNeedsAccessibility {
            needsAccessibility = true
            requestAccessibility()
        }
    }

    /// Pastes the item's text after changing it (UPPERCASE, JSON, Base64…).
    func pasteTransformed(_ item: ClipItem, _ transform: TextTransform) {
        stopQueue()
        do {
            guard let text = try pasteService.text(of: item), let result = transform.apply(text) else {
                Log.paste.notice("\(transform.rawValue, privacy: .public) doesn't fit this item")
                NSSound.beep()
                return
            }
            handle(pasteService.pasteText(result))
        } catch {
            Log.paste.error("Transform failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The app the next paste goes into: the one you were in when the shelf
    /// opened (set by the notch), or else the app in front.
    @ObservationIgnored var pasteTarget: NSRunningApplication?

    private var pasteTargetBundleID: String? {
        if let id = pasteTarget?.bundleIdentifier { return id }
        let front = NSWorkspace.shared.frontmostApplication
        return front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front?.bundleIdentifier
    }

    // MARK: - Text in images (on-device OCR, in the background)

    private func readText(in imageData: Data, itemID: Int64) {
        guard settings.readsTextInImages else { return }
        let store = self.store
        let service = searchService
        Task.detached(priority: .utility) {
            let text = TextRecognizer.recognizeText(in: imageData) ?? ""
            try? store.setOCRText(id: itemID, text)
            service.invalidate() // so the words in the image become searchable
            if !text.isEmpty { Log.capture.info("Read \(text.count) characters of text in an image") }
        }
    }

    /// Scans images saved before this feature existed (up to 50, newest first).
    func catchUpOnTextInImages() {
        guard settings.readsTextInImages else { return }
        let store = self.store
        let service = searchService
        Task.detached(priority: .background) {
            guard let pending = try? store.imagesNeedingOCR(limit: 50), !pending.isEmpty else { return }
            for image in pending {
                try? store.setOCRText(id: image.id, TextRecognizer.recognizeText(in: image.data) ?? "")
            }
            service.invalidate()
            Log.capture.info("Scanned \(pending.count) older image(s) for text")
        }
    }

    // MARK: - Paste queue (each ⌘V pastes the next item)

    /// Puts the first item on the clipboard; each ⌘V you press swaps in the next.
    /// Watching for ⌘V in other apps needs the Accessibility permission.
    func startQueue(_ items: [ClipItem]) {
        stopQueue()
        guard let newQueue = PasteQueue(items: items), let first = newQueue.current else { return }
        guard AXIsProcessTrusted() else {
            needsAccessibility = true
            requestAccessibility()
            Log.paste.notice("Paste queue needs Accessibility to notice ⌘V")
            return
        }
        do {
            try pasteService.copyToClipboard(first, bump: false)
        } catch {
            Log.paste.error("Queue start failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        queue = newQueue
        queueMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // Plain ⌘V only (Caps Lock doesn't matter; ⇧⌘V etc. are other commands).
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let isPaste = flags == .command && event.charactersIgnoringModifiers?.lowercased() == "v"
            guard isPaste else { return }
            // Give the app a moment to read the clipboard before swapping in the next item.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                MainActor.assumeIsolated { self?.advanceQueue() }
            }
        }
        Log.paste.info("Paste queue started with \(items.count) items")
    }

    func stopQueue() {
        if let queueMonitor { NSEvent.removeMonitor(queueMonitor) }
        queueMonitor = nil
        if queue != nil { Log.paste.info("Paste queue stopped") }
        queue = nil
    }

    private func advanceQueue() {
        guard var current = queue else { return }
        guard let next = current.advance() else {
            stopQueue() // last item pasted: done
            return
        }
        queue = current
        do {
            try pasteService.copyToClipboard(next, bump: false)
        } catch {
            Log.paste.error("Queue step failed: \(error.localizedDescription, privacy: .public)")
            stopQueue()
        }
    }

    // MARK: - Quick actions (smart types)

    func copyText(_ text: String) {
        pasteService.copyText(text)
    }

    func open(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    func newEmail(to address: String) {
        if let url = URL(string: "mailto:\(address)") { NSWorkspace.shared.open(url) }
    }

    /// Asks the shelf to put the cursor in the search box.
    func requestSearchFocus() {
        searchFocusRequest += 1
    }

    // MARK: - Accessibility (needed only to press ⌘V for you)

    /// Shows macOS's own "allow Accessibility" prompt (macOS shows it only once).
    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        needsAccessibility = !AXIsProcessTrustedWithOptions(options)
    }

    /// Called when the shelf opens, so the hint disappears once permission is granted.
    func refreshAccessibilityStatus() {
        if needsAccessibility { needsAccessibility = !AXIsProcessTrusted() }
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Windows

    func openSettings() {
        SettingsWindowController.shared.show(settings: settings, model: self)
    }

    // MARK: - Debug helpers (used by the Debug menu)

    func debugSimulateCopy() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString("MCAS test copy at \(Date.now.formatted(date: .omitted, time: .standard))", forType: .string)
    }

    func debugOpenDataFolder() {
        NSWorkspace.shared.open(HistoryStore.defaultDirectory)
    }
}
