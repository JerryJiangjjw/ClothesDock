import AppKit
import SwiftUI
import Combine
import Carbon
import QuartzCore

final class DockPanel: NSPanel {
    var targetVisible = false
    var visibilityRevision = 0
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
final class RopePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
final class DockHostingView: NSHostingView<DockView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: DockModel!
    private var status: NSStatusItem!
    private var panels: [DockPanel] = []
    private var ropes: [RopePanel] = []
    private var ambiencePanels: [RopePanel] = []
    private var motions: [ClotheslineMotion] = []
    private var screens: [NSScreen] = []
    private var settingsWindow: NSWindow?
    private var subscriptions = Set<AnyCancellable>()
    private var timer: Timer?
    private var manualHidden = false
    private var hotkeys: [EventHotKeyRef] = []
    private var eventHandler: EventHandlerRef?
    func applicationDidFinishLaunching(_ notification: Notification) {
        if NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "local.clothesdock").contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) { NSApp.terminate(nil); return }
        NSApp.setActivationPolicy(.accessory)
        let firstLaunch = ConfigurationStore().load() == nil
        model = DockModel()
        model.settingsAction = { [weak self] in self?.showSettings() }
        model.onUnpinnedQuit = { [weak self] item, image in self?.playUnpinnedQuitDrop(item: item, image: image) }
        setupStatus(); rebuildPanels(); registerShortcuts()
        model.$config.dropFirst().debounce(for: .milliseconds(100), scheduler: RunLoop.main).sink { [weak self] _ in self?.rebuildPanels() }.store(in: &subscriptions)
        model.$running.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.layoutPanels() }.store(in: &subscriptions)
        model.agentMonitor.$sessions.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.layoutPanels() }.store(in: &subscriptions)
        model.agentMonitor.$waitingRevision.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in self?.presentWaitingAgentPopover() }.store(in: &subscriptions)
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in Task { @MainActor in self?.updateVisibility() } }
        if model.agentMonitor.hasWaitingSession {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.presentWaitingAgentPopover()
            }
        }
        if firstLaunch || CommandLine.arguments.contains("--settings") { showSettings() }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showSettings(); return true }
    func applicationWillTerminate(_ notification: Notification) {
        model?.agentMonitor.setEnabled(false)
        model?.systemDock.restore(); timer?.invalidate()
        hotkeys.forEach { UnregisterEventHotKey($0) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
    }
    private func setupStatus() {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = NSImage(systemSymbolName: "hanger", accessibilityDescription: "晾晾")
        let menu = NSMenu()
        for (title, action, key) in [("设置…", #selector(showSettings), ","), ("显示 / 隐藏晾衣绳", #selector(toggleDock), "d"), ("恢复系统 Dock", #selector(restoreDock), ""), ("退出晾晾", #selector(quit), "q")] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key); item.target = self; menu.addItem(item)
        }
        status.menu = menu
    }
    @objc private func screenChanged() { rebuildPanels() }
    private func rebuildPanels() {
        motions.forEach { $0.stopAmbience() }
        panels.forEach { $0.orderOut(nil) }; ropes.forEach { $0.orderOut(nil) }; ambiencePanels.forEach { $0.orderOut(nil) }
        panels = []; ropes = []; motions = []; ambiencePanels = []
        screens = model.config.allDisplays ? NSScreen.screens : Array(NSScreen.screens.prefix(1))
        for _ in screens {
            let motion = ClotheslineMotion(); motion.edge = model.config.edge; motion.isVisible = false
            let rope = RopePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            rope.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1)
            rope.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            rope.backgroundColor = .clear; rope.isOpaque = false; rope.hasShadow = false
            rope.ignoresMouseEvents = true; rope.hidesOnDeactivate = false; rope.isReleasedWhenClosed = false
            rope.contentView = NSHostingView(rootView: ClotheslineView(model: model, motion: motion))
            ropes.append(rope); motions.append(motion)
            let panel = DockPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isFloatingPanel = true; panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            panel.backgroundColor = .clear; panel.isOpaque = false; panel.hasShadow = false; panel.hidesOnDeactivate = false; panel.isReleasedWhenClosed = false
            panel.alphaValue = 0; rope.alphaValue = 0; panel.ignoresMouseEvents = true
            panel.contentView = DockHostingView(rootView: DockView(model: model, motion: motion))
            panels.append(panel)
            let ambience = RopePanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            ambience.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            ambience.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            ambience.backgroundColor = .clear; ambience.isOpaque = false; ambience.hasShadow = false
            ambience.alphaValue = 0
            ambience.ignoresMouseEvents = true; ambience.hidesOnDeactivate = false; ambience.isReleasedWhenClosed = false
            ambience.contentView = NSHostingView(rootView: AmbienceView(motion: motion))
            ambiencePanels.append(ambience)
        }
        layoutPanels(); updateVisibility()
        ropes.forEach { $0.orderFrontRegardless() }; panels.forEach { $0.orderFrontRegardless() }; ambiencePanels.forEach { $0.orderFrontRegardless() }
    }
    private func layoutPanels() {
        guard let model else { return }
        let config = model.config
        let recentCount = config.showRecent ? model.recent.filter { !model.items.contains($0) }.count : 0
        let agentCount = model.showsAgentTag ? 1 : 0
        let count = model.items.count + recentCount + agentCount
        let length = max(48, CGFloat(count) * (config.iconSize + 16) + 16 + (recentCount > 0 ? 18 : 0))
        for (index, screen) in screens.enumerated() {
            let panel = panels[index]
            let frame = ClotheslineLayout.dockFrame(screen: screen.frame, menuBarTop: screen.visibleFrame.maxY, edge: config.edge, iconSize: config.iconSize, offset: config.offset, length: length)
            let ropeFrame = ClotheslineLayout.ropeFrame(screen: screen.frame, menuBarTop: screen.visibleFrame.maxY, dock: frame, edge: config.edge)
            motions[index].dockFrame = frame; motions[index].ropeFrame = ropeFrame
            motions[index].ambienceFrame = screen.frame
            ambiencePanels[index].setFrame(screen.frame, display: true)
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            panel.setFrame(ClotheslineLayout.visibilityFrame(frame, edge: config.edge, visible: panel.targetVisible, reduceMotion: reduceMotion), display: true)
            ropes[index].setFrame(ClotheslineLayout.visibilityFrame(ropeFrame, edge: config.edge, visible: panel.targetVisible, reduceMotion: reduceMotion), display: true)
            if panel.targetVisible { motions[index].scheduleAmbience(effect: config.openAnimation, dockSize: frame.size) }
        }
    }
    private func updateVisibility() {
        guard let model else { return }
        let mouse = NSEvent.mouseLocation
        for (index, screen) in screens.enumerated() {
            let panel = panels[index]
            let nearEdge = ClotheslineLayout.nearEdge(mouse: mouse, screen: screen.frame, edge: model.config.edge, distance: model.config.revealDistance)
            // Use the resting frame and requested visibility, not intermediate
            // animation values, to avoid retriggering while the panel moves.
            let within = motions[index].dockFrame.insetBy(dx: -14, dy: -14).contains(mouse)
            let show = !manualHidden && (!model.config.autoHide || nearEdge || model.agentPopoverOpen || (panel.targetVisible && within))
            if !show && !panel.targetVisible && motions[index].iconDrops.isEmpty && ambiencePanels[index].alphaValue > 0 {
                ambiencePanels[index].alphaValue = 0
            }
            guard panel.targetVisible != show else { continue }
            panel.targetVisible = show; panel.visibilityRevision += 1
            let revision = panel.visibilityRevision
            let motion = motions[index], rope = ropes[index], ambience = ambiencePanels[index]
            panel.ignoresMouseEvents = !show
            if show {
                motion.isVisible = true
                // Start together with the reveal; wait only for icon layout if needed.
                let effect = model.config.openAnimation
                let dockSize = motion.dockFrame.size
                motion.scheduleAmbience(effect: effect, dockSize: dockSize)
                motion.playRevealAmbience(effect: effect)
            } else {
                // Stop new effects now; keep the current frame until the fade completes.
                motion.stopSchedulingAmbience()
            }
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let keepAmbienceForDrop = !motion.iconDrops.isEmpty
            NSAnimationContext.runAnimationGroup { context in
                context.duration = reduceMotion ? 0.12 : (show ? 0.28 : 0.22)
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().alphaValue = show ? 1 : 0
                rope.animator().alphaValue = show ? 1 : 0
                ambience.animator().alphaValue = (show || keepAmbienceForDrop) ? 1 : 0
                panel.animator().setFrame(ClotheslineLayout.visibilityFrame(motion.dockFrame, edge: model.config.edge, visible: show, reduceMotion: reduceMotion), display: true)
                rope.animator().setFrame(ClotheslineLayout.visibilityFrame(motion.ropeFrame, edge: model.config.edge, visible: show, reduceMotion: reduceMotion), display: true)
            } completionHandler: {
                Task { @MainActor in
                    // An interrupted hide must not pause the next reveal.
                    if panel.visibilityRevision == revision && !panel.targetVisible {
                        motion.stopAmbience()
                        motion.isVisible = false
                    }
                }
            }
        }
    }
    @objc func showSettings() {
        if settingsWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 640), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = "晾晾 · 设置"; window.isReleasedWhenClosed = false
            window.minSize = NSSize(width: 740, height: 580)
            window.setFrameAutosaveName("ClothesDockSettings")
            window.contentView = NSHostingView(rootView: SettingsView(model: model, systemDock: model.systemDock, agentMonitor: model.agentMonitor)); window.center(); settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true); settingsWindow?.makeKeyAndOrderFront(nil)
    }
    private func presentWaitingAgentPopover() {
        guard let model, model.config.showAgentStatus, model.config.autoPopupOnWaiting, model.showsAgentTag, !motions.isEmpty else { return }
        let mouse = NSEvent.mouseLocation
        let index = screens.firstIndex(where: { $0.frame.contains(mouse) }) ?? 0
        guard index < motions.count, index < panels.count else { return }
        let wasVisible = panels[index].targetVisible
        manualHidden = false
        model.agentPopoverOpen = true
        layoutPanels()
        updateVisibility()
        let motion = motions[index]
        if wasVisible {
            motion.requestAutoPopover = true
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) { [weak motion] in
                motion?.requestAutoPopover = true
            }
        }
    }
    private func playUnpinnedQuitDrop(item: PinnedItem, image: NSImage) {
        guard let model, model.config.quitDropAnimation, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        for (index, motion) in motions.enumerated() where motion.isVisible {
            if index < ambiencePanels.count {
                ambiencePanels[index].alphaValue = 1
            }
            motion.spawnIconDrop(itemPath: item.path, image: image, iconSize: model.config.iconSize)
        }
    }
    @objc func toggleDock() { manualHidden.toggle(); updateVisibility() }
    @objc private func restoreDock() { model.systemDock.restore() }
    @objc private func quit() { NSApp.terminate(nil) }
    private func registerShortcuts() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let delegate = Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue()
            let keyID = id.id
            Task { @MainActor in if keyID == 1 { delegate.toggleDock() } }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
        for (key, id) in [(UInt32(kVK_ANSI_D), UInt32(1))] {
            var ref: EventHotKeyRef?
            let result = RegisterEventHotKey(key, UInt32(controlKey | optionKey), EventHotKeyID(signature: 0x434C444B, id: id), GetApplicationEventTarget(), 0, &ref)
            if result == noErr, let ref { hotkeys.append(ref) }
            else { model.error = "全局快捷键被其他应用占用，可使用菜单栏控制。" }
        }
    }
}
