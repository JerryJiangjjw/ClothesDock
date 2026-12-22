import AppKit
import Combine
import Darwin
import ServiceManagement

enum LaunchServicesAppState {
    private typealias ASNCreateFn = @convention(c) (CFAllocator?, pid_t) -> Unmanaged<CFTypeRef>?
    private typealias CopyInfoFn = @convention(c) (Int32, CFTypeRef, CFArray?) -> Unmanaged<CFDictionary>?

    private static let symbols: (createASN: ASNCreateFn, copyInfo: CopyInfoFn)? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY),
              let pCreate = dlsym(handle, "_LSASNCreateWithPid"),
              let pCopy = dlsym(handle, "_LSCopyApplicationInformation") else {
            return nil
        }
        return (
            unsafeBitCast(pCreate, to: ASNCreateFn.self),
            unsafeBitCast(pCopy, to: CopyInfoFn.self)
        )
    }()

    private static let queryKeys: CFArray = [
        "LSIsProxiedForTAL" as CFString,
        "LSApplicationWasTerminatedByTALKey" as CFString
    ] as CFArray

    /// Detects apps (such as Calendar, Preview, TextEdit, Reminders, Contacts) that macOS Transparent App
    /// Lifecycle (Automatic Termination) has logically quit and hidden from the system Dock while keeping
    /// their warm Unix process alive in memory for fast relaunch.
    static func isTerminatedByTAL(pid: pid_t) -> Bool {
        guard pid > 0, let symbols,
              let asn = symbols.createASN(kCFAllocatorDefault, pid)?.takeRetainedValue(),
              let rawInfo = symbols.copyInfo(-2, asn, queryKeys)?.takeRetainedValue() as? [String: Any] else {
            return false
        }
        return isTerminatedByTAL(info: rawInfo)
    }

    static func isTerminatedByTAL(info: [String: Any]) -> Bool {
        let proxied = (info["LSIsProxiedForTAL"] as? Bool) ?? ((info["LSIsProxiedForTAL"] as? NSNumber)?.boolValue ?? false)
        let wasTerminated = (info["LSApplicationWasTerminatedByTALKey"] as? Bool) ?? ((info["LSApplicationWasTerminatedByTALKey"] as? NSNumber)?.boolValue ?? false)
        return proxied || wasTerminated
    }
}

@MainActor final class DockModel: ObservableObject {
    @Published var config: Configuration {
        didSet {
            agentMonitor.setEnabled(config.showAgentStatus)
            persist()
        }
    }
    @Published var running: [NSRunningApplication] = []
    @Published var recent: [PinnedItem] = []
    @Published var error: String?
    @Published var agentPopoverOpen = false
    let systemDock = SystemDock()
    let agentMonitor = AgentMonitor()
    let store = ConfigurationStore()
    private var icons: [String: NSImage] = [:]
    var settingsAction: () -> Void = {}
    var onUnpinnedQuit: (PinnedItem, NSImage) -> Void = { _, _ in }
    private var observers: [NSObjectProtocol] = []
    private var talPollTimer: Timer?
    init() {
        config = store.load() ?? Configuration(items: ConfigurationStore.importDock())
        agentMonitor.setEnabled(config.showAgentStatus)
        persist()
        refresh()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification, NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.refresh() } })
        }
        // TAL transitions do not emit NSWorkspace.didTerminateApplicationNotification because the cached Unix PID stays alive.
        talPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh(onlyPublishChanges: true) }
        }
    }
    deinit {
        talPollTimer?.invalidate()
        let center = NSWorkspace.shared.notificationCenter
        for observer in observers {
            center.removeObserver(observer)
        }
    }
    var showsAgentTag: Bool {
        config.showAgentStatus && (!config.hideAgentTagWhenIdle || !agentMonitor.sessions.isEmpty)
    }
    private func persist() { do { try store.save(config) } catch { self.error = "保存设置失败：\(error.localizedDescription)" } }
    func refresh(onlyPublishChanges: Bool = false) {
        let selfPid = ProcessInfo.processInfo.processIdentifier
        let next = NSWorkspace.shared.runningApplications.filter { app in
            app.activationPolicy == .regular &&
            !app.isTerminated &&
            app.processIdentifier != selfPid &&
            !LaunchServicesAppState.isTerminatedByTAL(pid: app.processIdentifier)
        }
        if onlyPublishChanges && next.map(\.processIdentifier) == running.map(\.processIdentifier) {
            return
        }
        var dropping: [(PinnedItem, NSImage)] = []
        if !running.isEmpty {
            for previous in running where !next.contains(where: { $0.bundleURL?.standardizedFileURL == previous.bundleURL?.standardizedFileURL }) {
                if let url = previous.bundleURL {
                    let item = PinnedItem(path: url.standardizedFileURL.path)
                    recent.removeAll { $0.path == item.path }
                    recent.insert(item, at: 0)
                    let isPinned = config.items.contains(where: { $0.path == item.path })
                    if !isPinned && !config.showRecent {
                        dropping.append((item, icon(item)))
                    }
                }
            }
        }
        recent = Array(recent.prefix(5))
        for (item, image) in dropping {
            onUnpinnedQuit(item, image)
        }
        running = next
    }
    var items: [PinnedItem] {
        var items = config.items.filter { !$0.isTrash }
        for app in running {
            if let url = app.bundleURL {
                let normalized = url.standardizedFileURL.path
                if !items.contains(where: { $0.path == normalized }) {
                    items.append(PinnedItem(path: normalized))
                }
            }
        }
        return items + [.trash]
    }
    func icon(_ item: PinnedItem) -> NSImage {
        if let cached = icons[item.path] { return cached }
        let image = item.isTrash
            ? (NSImage(contentsOfFile: "/System/Library/CoreServices/Dock.app/Contents/Resources/trashempty@2x.png") ?? NSImage(systemSymbolName: "trash", accessibilityDescription: "废纸篓") ?? NSWorkspace.shared.icon(forFile: item.path))
            : NSWorkspace.shared.icon(forFile: item.path)
        icons[item.path] = image
        return image
    }
    func app(_ item: PinnedItem) -> NSRunningApplication? { running.first { $0.bundleURL?.standardizedFileURL.path == item.path } }
    func open(_ item: PinnedItem) {
        if item.isTrash { NSWorkspace.shared.open(item.url); return }
        guard FileManager.default.fileExists(atPath: item.path) else { error = "找不到 \(item.path)，可从右键菜单移除。"; return }
        if item.isApp {
            // Opening a running app also sends its reopen event, so apps can restore
            // a closed main window. Activation alone cannot do that.
            app(item)?.unhide()
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.createsNewApplicationInstance = false
            NSWorkspace.shared.openApplication(at: item.url, configuration: configuration) { [weak self] _, error in
                if let error { Task { @MainActor in self?.error = "打开 \(item.name) 失败：\(error.localizedDescription)" } }
            }
        } else { NSWorkspace.shared.open(item.url) }
    }
    func pin(_ urls: [URL]) { for url in urls where FileManager.default.fileExists(atPath: url.path) { config.pin(url) } }
    func unpin(_ item: PinnedItem) { config.items.removeAll { $0.id == item.id } }
    func importDock() { config.items = ConfigurationStore.importDock() }
    func send(_ urls: [URL], to item: PinnedItem) {
        if item.isApp {
            NSWorkspace.shared.open(urls, withApplicationAt: item.url, configuration: .init()) { [weak self] _, error in
                if let error { Task { @MainActor in self?.error = error.localizedDescription } }
            }
        } else { pin(urls) }
    }
    func trash(_ urls: [URL]) {
        NSWorkspace.shared.recycle(urls) { [weak self] _, error in
            if let error { Task { @MainActor in self?.error = error.localizedDescription } }
        }
    }
    func emptyTrash() {
        let alert = NSAlert(); alert.messageText = "永久清倒废纸篓？"; alert.informativeText = "这将由 Finder 清倒所有磁盘上的废纸篓，操作不能撤销。"; alert.addButton(withTitle: "取消"); alert.addButton(withTitle: "清倒")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        var details: NSDictionary?
        NSAppleScript(source: "tell application \"Finder\" to empty trash")?.executeAndReturnError(&details)
        if let details { error = "清倒失败：\(details[NSAppleScript.errorMessage] ?? details)。请允许自动化控制 Finder，或在 Finder 中操作。" }
    }
    func login(_ enable: Bool) {
        do { if enable { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        catch { self.error = "登录启动设置失败：\(error.localizedDescription)" }
    }
}
