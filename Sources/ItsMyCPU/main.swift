import AppKit
import SwiftUI
import Combine
import ServiceManagement

actor SamplerBox {
    private var sampler = Sampler()

    func read(includeProcesses: Bool) throws -> Sample {
        try sampler.read(includeProcesses: includeProcesses)
    }
}

@MainActor
final class MonitorStore: ObservableObject {
    @Published private(set) var rows: [Row] = []
    @Published private(set) var report = Report()
    @Published private(set) var busy: Double?
    @Published private(set) var lastError: String?
    @Published private(set) var durableErrors: [String] = []
    @Published var settings: Settings {
        didSet {
            guard settings != oldValue else { return }
            normalizeThresholds()
            persistSettings()
            if settings.mode == .off, oldValue.mode != .off, !restoring {
                Task { await restoreAll() }
            }
        }
    }
    @Published var search = "" { didSet { invalidateRowsCache() } }
    @Published var selectedID: Identity?
    // Average is the default sort because it remains stable while a process has a
    // short burst of activity. The instantaneous CPU column is still available.
    @Published var sortKey: ProcessSortKey = .average { didSet { invalidateRowsCache() } }
    @Published var sortAscending = false { didSet { invalidateRowsCache() } }
    @Published var freezeList = false
    @Published var windowShown = false
    @Published var showLoginPrompt = false
    @Published var loginAtLaunch = false
    @Published var pendingService: Service?
    @Published var showDisableConfirmation = false
    @Published var message: String?
    @Published private(set) var automationReport = AutomationReport()

    let sampler: SamplerBox
    let governor: Governor
    private let automationEngine: AutomationEngine
    var onStatusChange: (() -> Void)?

    private var sampleTask: Task<Void, Never>?
    private var forceFullSample = true
    private var askedLogin = false
    private var restoring = false
    private var rowsRevision = 0
    private var cachedRowsRevision = -1
    private var cachedSearch = ""
    private var cachedSortKey: ProcessSortKey?
    private var cachedSortAscending = false
    private var cachedFilteredRows: [Row] = []
    private let settingsKey = "ItsMyCPU.settings.v1"
    private let askedLoginKey = "ItsMyCPU.loginConsentShown.v1"

    init(sampler: SamplerBox = SamplerBox(), governor: Governor = Governor(), automationEngine: AutomationEngine = AutomationEngine()) {
        self.sampler = sampler
        self.governor = governor
        self.automationEngine = automationEngine
        self.settings = Self.loadSettings()
        normalizeThresholds()
        self.askedLogin = UserDefaults.standard.bool(forKey: askedLoginKey)
        refreshLoginStatus()
    }

    deinit {
        sampleTask?.cancel()
    }

    var filteredRows: [Row] {
        if cachedRowsRevision == rowsRevision,
           cachedSearch == search,
           cachedSortKey == sortKey,
           cachedSortAscending == sortAscending {
            return cachedFilteredRows
        }
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = needle.isEmpty ? rows : rows.filter {
            $0.name.lowercased().contains(needle) ||
            $0.id.path.lowercased().contains(needle) ||
            String($0.id.pid).contains(needle)
        }
        cachedFilteredRows = filtered.sorted { lhs, rhs in
            let comparison: ComparisonResult
            switch sortKey {
            case .name: comparison = lhs.name.localizedStandardCompare(rhs.name)
            case .pid: comparison = lhs.id.pid == rhs.id.pid ? .orderedSame : (lhs.id.pid < rhs.id.pid ? .orderedAscending : .orderedDescending)
            case .cpu: comparison = lhs.cpu == rhs.cpu ? .orderedSame : (lhs.cpu < rhs.cpu ? .orderedAscending : .orderedDescending)
            case .average: comparison = lhs.average == rhs.average ? .orderedSame : (lhs.average < rhs.average ? .orderedAscending : .orderedDescending)
            case .system: comparison = lhs.system == rhs.system ? .orderedSame : (lhs.system ? .orderedDescending : .orderedAscending)
            case .important: comparison = lhs.important == rhs.important ? .orderedSame : (lhs.important ? .orderedDescending : .orderedAscending)
            }
            let tieBreak: ComparisonResult = lhs.id.pid == rhs.id.pid ? .orderedSame : (lhs.id.pid < rhs.id.pid ? .orderedAscending : .orderedDescending)
            let finalComparison = comparison == .orderedSame ? tieBreak : comparison
            if finalComparison == .orderedSame { return false }
            return sortAscending ? finalComparison == .orderedAscending : finalComparison == .orderedDescending
        }
        cachedRowsRevision = rowsRevision
        cachedSearch = search
        cachedSortKey = sortKey
        cachedSortAscending = sortAscending
        return cachedFilteredRows
    }

    var selectedRow: Row? {
        guard let selectedID else { return nil }
        return rows.first(where: { $0.id == selectedID })
    }

    var statusText: String {
        let cpu = busy.map { String(format: "%.0f%%", $0) } ?? "—"
        let state: String
        switch settings.mode {
        case .off: state = "Off"
        case .always: state = report.active ? "Active" : "Always"
        case .auto: state = report.active ? "Active" : "Auto"
        }
        return "CPU \(cpu) · \(state)"
    }

    var statusSymbolName: String {
        report.active ? "bolt.fill" : (settings.mode == .off ? "pause.fill" : "chart.line.uptrend.xyaxis")
    }

    var loginStatusText: String {
        guard #available(macOS 13.0, *) else { return "Unavailable on this macOS" }
        switch SMAppService.mainApp.status {
        case .enabled: return "Enabled"
        case .requiresApproval: return "Requires approval in System Settings"
        case .notRegistered: return "Not registered"
        case .notFound: return "App not found"
        @unknown default: return "Unknown"
        }
    }

    func isSaved(_ row: Row) -> Bool { settings.paths.contains(row.id.path) }
    func isApplied(_ row: Row) -> Bool { report.applied.contains(row.id) }

    func policyLabel(for row: Row) -> String {
        if isApplied(row) { return "Applied" }
        if isSaved(row) { return row.eligible ? "Saved · waiting" : "Saved · read-only" }
        return row.eligible ? "Eligible" : "Read-only"
    }

    func policyExplanation(for row: Row) -> String {
        if isApplied(row) { return "Background priority is currently lowered for this instance." }
        if isSaved(row) { return row.eligible ? "Saved for every matching path. Waiting for the policy to apply." : "Saved, but this instance cannot be changed." }
        return row.eligible ? "Available for a saved lower-priority rule." : "This process is read-only and cannot be changed."
    }

    func startSampling() {
        guard sampleTask == nil else { return }
        sampleTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.readAndApply()
                try? await Task.sleep(for: .seconds(2.5))
            }
        }
    }

    func stopSampling() {
        sampleTask?.cancel()
        sampleTask = nil
    }

    func setWindowShown(_ shown: Bool) {
        windowShown = shown
        if shown && !askedLogin {
            askedLogin = true
            UserDefaults.standard.set(true, forKey: askedLoginKey)
            DispatchQueue.main.async { [weak self] in self?.showLoginPrompt = true }
        }
    }

    func readAndApply() async {
        let includeProcesses = forceFullSample || windowShown ||
            (settings.mode != .off && !settings.paths.isEmpty) || !report.applied.isEmpty ||
            !settings.automationRules.isEmpty
        do {
            let sample = try await sampler.read(includeProcesses: includeProcesses)
            guard !Task.isCancelled else { return }
            forceFullSample = false
            busy = sample.busy
            // Freezing only affects presentation. Sampling and automation continue
            // to receive fresh process rows in the background.
            if includeProcesses && !freezeList {
                rows = sample.rows
                rowsRevision &+= 1
                invalidateRowsCache()
            }
            automationReport = automationEngine.update(rows: sample.rows, rules: settings.automationRules)
            report = await governor.update(sample, settings: settings)
            guard !Task.isCancelled else { return }
            lastError = report.errors.last
            recordErrors(report.errors)
        } catch {
            guard !Task.isCancelled else { return }
            lastError = error.localizedDescription
            recordErrors([error.localizedDescription])
        }
        onStatusChange?()
    }

    func restoreAll() async {
        restoring = true
        if settings.mode != .off { settings.mode = .off }
        restoring = false
        let restored = await governor.restoreAll()
        guard !Task.isCancelled else { return }
        report = restored
        lastError = restored.errors.last
        recordErrors(restored.errors)
        onStatusChange?()
    }

    func setMode(_ mode: Mode) {
        settings.mode = mode
    }

    func toggleRule(for row: Row) {
        let path = row.id.path
        guard !path.isEmpty else { return }
        if settings.paths.contains(path) { settings.paths.remove(path) }
        else { settings.paths.insert(path) }
    }

    func removeRule(_ path: String) {
        settings.paths.remove(path)
    }

    func lookupService(for row: Row) {
        selectedService = nil
        guard row.eligible else { return }
        Task { [weak self] in
            guard let self else { return }
            let service = await governor.service(for: row)
            guard !Task.isCancelled else { return }
            guard selectedID == row.id else { return }
            selectedService = service
        }
    }

    @Published private(set) var selectedService: Service?

    func prepareDisable() {
        guard let service = selectedService else { return }
        pendingService = service
        showDisableConfirmation = true
    }

    func confirmDisable() async {
        guard let service = pendingService else { return }
        do {
            try await governor.setDisabled(true, service: service)
            message = "Future launches disabled for \(service.target)."
        } catch {
            lastError = error.localizedDescription
            recordErrors([error.localizedDescription])
        }
        pendingService = nil
        showDisableConfirmation = false
    }

    func reenable(_ service: Service) {
        Task { [weak self] in
            guard let self else { return }
            do {
                try await governor.setDisabled(false, service: service)
                message = "Future launches re-enabled for \(service.target)."
            } catch {
                lastError = error.localizedDescription
                recordErrors([error.localizedDescription])
            }
        }
    }

    func setLoginItem(_ enabled: Bool) {
        guard #available(macOS 13.0, *) else { return }
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            refreshLoginStatus()
        } catch {
            refreshLoginStatus()
            let message = "Login item: \(error.localizedDescription)"
            lastError = message
            recordErrors([message])
        }
    }

    func dismissLoginPrompt() {
        showLoginPrompt = false
    }

    private func persistSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: settingsKey)
        }
    }

    private static func loadSettings() -> Settings {
        guard let data = UserDefaults.standard.data(forKey: "ItsMyCPU.settings.v1"),
              let value = try? JSONDecoder().decode(Settings.self, from: data) else { return Settings() }
        return value
    }

    private func normalizeThresholds() {
        let high = min(100, max(50, settings.high))
        let low = min(high - 1, max(0, settings.low))
        if settings.high != high { settings.high = high }
        if settings.low != low { settings.low = low }
    }

    func setHighThreshold(_ value: Int) {
        settings.high = max(settings.low + 1, min(100, max(50, value)))
    }

    func setLowThreshold(_ value: Int) {
        settings.low = min(settings.high - 1, max(0, value))
    }

    func addAutomationRule(_ rule: AutomationRule) {
        settings.automationRules.append(rule)
    }

    func removeAutomationRule(_ rule: AutomationRule) {
        settings.automationRules.removeAll { $0.id == rule.id }
    }

    func setAutomationRuleEnabled(_ rule: AutomationRule, enabled: Bool) {
        guard let index = settings.automationRules.firstIndex(where: { $0.id == rule.id }) else { return }
        settings.automationRules[index].enabled = enabled
    }

    func exportConfigurationData() -> Data? {
        try? ConfigurationExportService.export(settings: settings)
    }

    func importConfigurationData(_ data: Data) {
        do {
            let configuration = try ConfigurationExportService.import(data: data)
            var imported = configuration.settings
            imported.paths = configuration.savedExecutablePaths
            imported.automationRules = configuration.automationRules
            settings = imported
            message = "Configuration imported."
        } catch {
            let text = "Configuration import failed: \(error.localizedDescription)"
            lastError = text
            recordErrors([text])
        }
    }

    func clearErrors() {
        durableErrors.removeAll()
        lastError = nil
    }

    private func recordErrors(_ errors: [String]) {
        for error in errors where !error.isEmpty && !durableErrors.contains(error) {
            durableErrors.append(error)
        }
        if durableErrors.count > 8 { durableErrors.removeFirst(durableErrors.count - 8) }
    }

    private func invalidateRowsCache() {
        cachedRowsRevision = -1
    }

    private func refreshLoginStatus() {
        if #available(macOS 13.0, *) { loginAtLaunch = SMAppService.mainApp.status == .enabled }
        else { loginAtLaunch = false }
    }
}

enum ProcessSortKey: String, CaseIterable {
    case name = "Name"
    case pid = "PID"
    case cpu = "CPU"
    case average = "Average"
    case system = "System"
    case important = "Important"
}

@MainActor
final class ItsMyCPUApplication: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var window: NSWindow?
    private var store: MonitorStore!
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        store = MonitorStore()
        store.onStatusChange = { [weak self] in self?.updateStatusItem() }
        store.startSampling()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusItemClicked(_:))
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        updateStatusItem()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        store.stopSampling()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let _ = await store.governor.restoreAll()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        guard let event = NSApp.currentEvent else { openWindow(); return }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showMenu()
        } else {
            openWindow()
        }
    }

    private func openWindow() {
        if let window {
            store.setWindowShown(true)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let root = MonitorView(store: store)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "ItsMyCPU"
        window.subtitle = "Lower priority for selected processes"
        window.minSize = NSSize(width: 1080, height: 560)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.center()
        window.delegate = self
        self.window = window
        store.setWindowShown(true)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showMenu() {
        let menu = NSMenu()
        let title = NSMenuItem(title: store.statusText, action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        menu.addItem(.separator())
        for mode in Mode.allCases {
            let item = NSMenuItem(title: mode.rawValue, action: #selector(selectMode(_:)), keyEquivalent: "")
            item.representedObject = mode.rawValue
            item.state = store.settings.mode == mode ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Open ItsMyCPU…", action: #selector(openFromMenu), keyEquivalent: "o"))
        menu.addItem(NSMenuItem(title: "Quit ItsMyCPU", action: #selector(quitFromMenu), keyEquivalent: "q"))
        menu.items.forEach { $0.target = self }
        if let button = statusItem.button {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY), in: button)
        }
    }

    @objc private func selectMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = Mode(rawValue: raw) else { return }
        store.setMode(mode)
    }

    @objc private func openFromMenu() { openWindow() }
    @objc private func quitFromMenu() { NSApp.terminate(nil) }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        // Keep the menu-bar item icon-only. Status text remains in the tooltip and
        // right-click menu, so the item does not consume menu-bar space.
        button.title = ""
        button.image = NSImage(systemSymbolName: store?.statusSymbolName ?? "chart.line.uptrend.xyaxis", accessibilityDescription: "ItsMyCPU")
        button.imagePosition = .imageOnly
        button.toolTip = "ItsMyCPU · process monitor"
    }
}

extension ItsMyCPUApplication: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        store.setWindowShown(false)
    }
}

private let itsMyCPUApplication = NSApplication.shared
private let itsMyCPUDelegate = ItsMyCPUApplication()
itsMyCPUApplication.delegate = itsMyCPUDelegate
itsMyCPUApplication.run()
