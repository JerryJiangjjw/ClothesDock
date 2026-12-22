import AppKit
import ApplicationServices
import Foundation

enum AgentNavigator {
    private static let workspaceFolderEditors: Set<String> = [
        "com.microsoft.vscode",
        "com.microsoft.vscodeinsiders",
        "com.vscodium",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.exafunction.windsurf",
        "dev.zed.zed",
        "dev.zed.zed-preview",
        "com.google.antigravity-ide"
    ]

    struct ResolvedTarget: Equatable {
        var appURL: URL?
        var bundleId: String?
        var appPid: Int32?
        var tty: String?
        var isWorkspaceEditor: Bool
    }

    static func extractOutermostAppPath(from executablePath: String) -> String? {
        guard let range = executablePath.range(of: ".app/") else { return nil }
        let candidate = String(executablePath[..<range.upperBound].dropLast())
        return candidate.isEmpty ? nil : candidate
    }

    static func parseITermGUID(from rawSessionId: String?) -> String? {
        guard let raw = rawSessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if let colon = raw.lastIndex(of: ":") {
            let guid = String(raw[raw.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return guid.isEmpty ? nil : guid
        }
        return raw
    }

    static func detectAntigravitySurface(transcriptPath: String?) -> String? {
        guard let path = transcriptPath, !path.isEmpty else { return nil }
        if path.contains("/antigravity-ide/") { return "antigravity-ide" }
        if path.contains("/antigravity-cli/") { return "antigravity-cli" }
        if path.contains("/antigravity/") { return "antigravity-app" }
        return nil
    }

    @MainActor
    static func activate(_ rawSession: AgentSession, providers: [any AgentProvider]) {
        let enriched = LocalProcessScanner.enrich(rawSession)
        Task.detached(priority: .userInitiated) {
            await performJump(for: enriched, providers: providers)
        }
    }

    private static func performJump(for session: AgentSession, providers: [any AgentProvider]) async {
        var working = session

        // 1. If the session runs inside tmux, switch tmux window/pane first and recover the attached client's outer terminal & TTY.
        if let tmuxOutcome = focusTmuxAndResolveOuterClient(for: working) {
            if let outerTTY = tmuxOutcome.clientTTY {
                working.tty = outerTTY
            }
            if let clientPid = tmuxOutcome.clientPid {
                let outerInfo = LocalProcessScanner.inspectAncestors(startingAt: clientPid)
                if let outerAppPath = outerInfo.hostAppPath {
                    working.hostAppPath = outerAppPath
                    working.hostBundleId = Bundle(url: URL(fileURLWithPath: outerAppPath))?.bundleIdentifier ?? outerInfo.hostBundleId
                } else if let outerBundleId = outerInfo.hostBundleId {
                    working.hostBundleId = outerBundleId
                }
                if let outerHostPid = outerInfo.hostPid {
                    working.hostPid = outerHostPid
                }
            }
        }

        // 2. Direct deep link for Warp panes if available.
        if let warpRaw = nonEmpty(working.warpFocusURL), let warpURL = URL(string: warpRaw) {
            let opened = await MainActor.run { NSWorkspace.shared.open(warpURL) }
            if opened { return }
        }

        let resolvedSession = working
        let target = await MainActor.run { resolveTarget(for: resolvedSession, providers: providers) }
        let lowerBundle = (target.bundleId ?? "").lowercased()

        // 3. Terminal-specific exact tab / split / surface focusing.
        if nonEmpty(working.cmuxWorkspaceId) != nil || nonEmpty(working.cmuxSurfaceId) != nil || lowerBundle.contains("cmux") {
            _ = focusCmux(session: working)
            await activateApplication(target: target, session: working)
            return
        }

        if let wezPane = nonEmpty(working.weztermPane) {
            _ = focusWezTerm(paneId: wezPane, socket: nonEmpty(working.weztermSocket), appURL: target.appURL)
            await activateApplication(target: target, session: working)
            return
        }

        if let kittyId = nonEmpty(working.kittyWindowId) {
            _ = focusKitty(windowId: kittyId, listenOn: nonEmpty(working.kittyListenOn), appURL: target.appURL)
            await activateApplication(target: target, session: working)
            return
        }

        if lowerBundle == "com.googlecode.iterm2" {
            let matched = focusITerm2(sessionGUID: parseITermGUID(from: working.termSessionId), tty: nonEmpty(target.tty))
            if !matched {
                await activateApplication(target: target, session: working)
            } else {
                await yieldAndActivateRunning(target: target)
            }
            return
        }

        if lowerBundle == "com.apple.terminal" {
            let matched = focusAppleTerminal(tty: nonEmpty(target.tty))
            if !matched {
                await activateApplication(target: target, session: working)
            } else {
                await yieldAndActivateRunning(target: target)
            }
            return
        }

        if lowerBundle == "com.mitchellh.ghostty" {
            let matched = focusGhostty(session: working, tty: nonEmpty(target.tty))
            await yieldAndActivateRunning(target: target)
            if !matched {
                await activateApplication(target: target, session: working)
            }
            return
        }

        // 4. If host app is still unknown (e.g. legacy status file after process exited), probe running terminals by TTY or cwd before falling back.
        if target.appURL == nil {
            let runningIds = await MainActor.run {
                Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier?.lowercased() })
            }
            if probeRunningTerminals(for: working, tty: nonEmpty(target.tty), runningBundleIds: runningIds) {
                return
            }
        }

        // 5. Workspace editors (VS Code, Cursor, Windsurf, Zed, Antigravity IDE) & Desktop Apps (Antigravity App, etc.).
        await activateApplication(target: target, session: working)
    }

    @MainActor
    static func resolveTarget(for session: AgentSession, providers: [any AgentProvider]) -> ResolvedTarget {
        var appURL: URL?
        var bundleId: String?
        var appPid: Int32? = session.hostPid

        // Priority 1: Explicit .app bundle path discovered from process hierarchy.
        if let appPath = nonEmpty(session.hostAppPath), FileManager.default.fileExists(atPath: appPath) {
            let url = URL(fileURLWithPath: appPath)
            appURL = url
            bundleId = Bundle(url: url)?.bundleIdentifier
        }

        // Priority 2: Running host PID.
        if appURL == nil, let hostPid = session.hostPid,
           let running = NSRunningApplication(processIdentifier: hostPid),
           let url = running.bundleURL {
            appURL = url
            bundleId = running.bundleIdentifier ?? Bundle(url: url)?.bundleIdentifier
        }

        // Priority 3: Explicit bundle identifier (only when hostAppPath didn't already resolve a more specific bundle).
        if bundleId == nil, let rawBundle = nonEmpty(session.hostBundleId) {
            bundleId = rawBundle
        }
        if appURL == nil, let bid = bundleId {
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first {
                appURL = running.bundleURL
                appPid = appPid ?? running.processIdentifier
            } else if let installedURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
                appURL = installedURL
            }
        }

        // Priority 4: Provider desktop app hint (also used as fallback before Finder when no terminal TTY was found).
        let surface = session.surface ?? detectAntigravitySurface(transcriptPath: session.transcriptPath)
        if appURL == nil, (surface != "antigravity-cli" || nonEmpty(session.tty) == nil),
           let provider = providers.first(where: { $0.id == session.agent }), !provider.appSearchHints.isEmpty {
            if let matched = NSWorkspace.shared.runningApplications.first(where: { app in
                guard app.activationPolicy == .regular else { return false }
                let id = (app.bundleIdentifier ?? "").lowercased()
                let name = (app.localizedName ?? "").lowercased()
                return provider.appSearchHints.contains { id.contains($0) || name.contains($0) }
            }) {
                appURL = matched.bundleURL
                bundleId = bundleId ?? matched.bundleIdentifier
                appPid = appPid ?? matched.processIdentifier
            }
        }

        // Fill in running PID if we resolved by bundleId / appURL.
        if appPid == nil {
            if let bid = bundleId, let running = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first {
                appPid = running.processIdentifier
            } else if let url = appURL,
                      let running = NSWorkspace.shared.runningApplications.first(where: { $0.bundleURL?.standardizedFileURL == url.standardizedFileURL }) {
                appPid = running.processIdentifier
            }
        }

        let lowerBid = (bundleId ?? "").lowercased()
        let isEditor = workspaceFolderEditors.contains(lowerBid)
            || (lowerBid == "com.google.antigravity" && surface == "antigravity-ide")

        return ResolvedTarget(
            appURL: appURL,
            bundleId: bundleId,
            appPid: appPid,
            tty: nonEmpty(session.tty),
            isWorkspaceEditor: isEditor
        )
    }

    @MainActor
    private static func yieldAndActivateRunning(target: ResolvedTarget) {
        guard let running = findRunningApp(for: target) else { return }
        running.unhide()
        NSApp.yieldActivation(to: running)
        running.activate()
    }

    @MainActor
    private static func activateApplication(target: ResolvedTarget, session: AgentSession) {
        let running = findRunningApp(for: target)
        if let running {
            running.unhide()
            NSApp.yieldActivation(to: running)
            _ = raiseMatchingAXWindow(pid: running.processIdentifier, session: session)
            running.activate()
        }

        // For folder-based IDEs (VS Code, Cursor, Windsurf, Zed, Antigravity IDE), opening `cwd` with the app focuses that exact project window.
        if target.isWorkspaceEditor,
           let appURL = target.appURL,
           let cwd = nonEmpty(session.cwd),
           FileManager.default.fileExists(atPath: cwd) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            config.createsNewApplicationInstance = false
            NSWorkspace.shared.open([URL(fileURLWithPath: cwd)], withApplicationAt: appURL, configuration: config)
            return
        }

        if let appURL = target.appURL {
            // Also try System Events window raise by project/title when multiple windows exist and AX isn't directly trusted.
            if let running, !AXIsProcessTrusted() {
                let procName = running.localizedName ?? ""
                let needle = nonEmpty(session.conversationTitle) ?? session.projectName
                if !procName.isEmpty, !needle.isEmpty, needle != "全局会话" {
                    Task.detached(priority: .userInitiated) {
                        _ = raiseWindowViaSystemEvents(processName: procName, titleNeedle: needle, fallbackNeedle: session.projectName)
                    }
                }
            }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            config.createsNewApplicationInstance = false
            NSWorkspace.shared.openApplication(at: appURL, configuration: config)
            return
        }

        // Last-resort fallback only when no host application could be determined at all.
        if let cwd = nonEmpty(session.cwd), FileManager.default.fileExists(atPath: cwd) {
            NSWorkspace.shared.open(URL(fileURLWithPath: cwd))
        }
    }

    @MainActor
    private static func findRunningApp(for target: ResolvedTarget) -> NSRunningApplication? {
        if let pid = target.appPid, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
            return app
        }
        if let bid = target.bundleId, let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first {
            return app
        }
        if let url = target.appURL {
            return NSWorkspace.shared.runningApplications.first { $0.bundleURL?.standardizedFileURL == url.standardizedFileURL }
        }
        return nil
    }

    // MARK: - Accessibility & System Events Window Raising

    private static func raiseMatchingAXWindow(pid: Int32, session: AgentSession) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let appElem = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElem, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement], !windows.isEmpty else {
            return false
        }

        let cwdPath = nonEmpty(session.cwd)
        let project = session.projectName
        let convTitle = nonEmpty(session.conversationTitle)

        var bestWindow: AXUIElement?
        var bestScore = 0

        for window in windows {
            var score = 0
            var titleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleRef) == .success,
               let title = titleRef as? String, !title.isEmpty {
                if let convTitle, title.localizedCaseInsensitiveContains(convTitle) {
                    score += 8
                }
                if project != "全局会话", title.localizedCaseInsensitiveContains(project) {
                    score += 5
                }
            }
            var docRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &docRef) == .success,
               let doc = docRef as? String, let cwdPath {
                let decoded = URL(string: doc)?.path ?? doc
                if decoded.hasPrefix(cwdPath) || cwdPath.hasPrefix(decoded) {
                    score += 10
                }
            }
            if score > bestScore {
                bestScore = score
                bestWindow = window
            }
        }

        guard let targetWindow = bestWindow, bestScore > 0 else { return false }
        AXUIElementSetAttributeValue(targetWindow, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        AXUIElementPerformAction(targetWindow, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(targetWindow, kAXMainAttribute as CFString, kCFBooleanTrue)
        return true
    }

    private static func raiseWindowViaSystemEvents(processName: String, titleNeedle: String, fallbackNeedle: String) -> Bool {
        let script = """
        on run argv
            set procName to item 1 of argv
            set needle1 to item 2 of argv
            set needle2 to item 3 of argv
            tell application "System Events"
                if not (exists process procName) then return "no-proc"
                tell process procName
                    repeat with w in windows
                        set wName to ""
                        try
                            set wName to name of w
                        end try
                        if needle1 is not "" and wName contains needle1 then
                            perform action "AXRaise" of w
                            return "matched"
                        end if
                    end repeat
                    if needle2 is not "" and needle2 is not needle1 then
                        repeat with w in windows
                            set wName to ""
                            try
                                set wName to name of w
                            end try
                            if wName contains needle2 then
                                perform action "AXRaise" of w
                                return "matched-fallback"
                            end if
                        end repeat
                    end if
                end tell
            end tell
            return "none"
        end run
        """
        let out = runOsascript(script, args: [processName, titleNeedle, fallbackNeedle], timeout: 1.2)
        return out?.hasPrefix("matched") == true
    }

    // MARK: - tmux

    private struct TmuxOutcome {
        var clientTTY: String?
        var clientPid: Int32?
    }

    private static func focusTmuxAndResolveOuterClient(for session: AgentSession) -> TmuxOutcome? {
        let paneHint = nonEmpty(session.tmuxPane)
        let ttyHint = nonEmpty(session.tty)
        let looksLikeTmux = paneHint != nil || session.termProgram == "tmux"
        guard looksLikeTmux || ttyHint != nil else { return nil }
        guard let tmuxBin = findExecutable(named: "tmux", extraPaths: ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]) else {
            return nil
        }

        var baseArgs: [String] = []
        if let socket = nonEmpty(session.tmuxSocket) {
            baseArgs += ["-S", socket]
        }

        guard let panesOutput = runCommand(tmuxBin, args: baseArgs + ["list-panes", "-a", "-F", "#{pane_id}\t#{pane_tty}\t#{session_name}\t#{window_id}"], timeout: 1.2),
              !panesOutput.isEmpty else {
            return nil
        }

        var matchedPane: String?
        var matchedSession: String?
        var matchedWindow: String?

        for line in panesOutput.split(separator: "\n") {
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard cols.count >= 4 else { continue }
            let paneId = cols[0]
            let paneTTY = cols[1]
            if let paneHint, paneId == paneHint {
                matchedPane = paneId
                matchedSession = cols[2]
                matchedWindow = cols[3]
                break
            }
            if matchedPane == nil, let ttyHint, paneTTY == ttyHint {
                matchedPane = paneId
                matchedSession = cols[2]
                matchedWindow = cols[3]
            }
        }

        guard let targetPane = matchedPane else { return nil }

        if let targetWindow = matchedWindow {
            _ = runCommand(tmuxBin, args: baseArgs + ["select-window", "-t", targetWindow], timeout: 1.0)
        } else {
            _ = runCommand(tmuxBin, args: baseArgs + ["select-window", "-t", targetPane], timeout: 1.0)
        }
        _ = runCommand(tmuxBin, args: baseArgs + ["select-pane", "-t", targetPane], timeout: 1.0)

        var clientTTY: String?
        var clientPid: Int32?
        if let clientsOutput = runCommand(tmuxBin, args: baseArgs + ["list-clients", "-F", "#{client_tty}\t#{client_pid}\t#{session_name}"], timeout: 1.0) {
            var fallbackTTY: String?
            var fallbackPid: Int32?
            for line in clientsOutput.split(separator: "\n") {
                let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard cols.count >= 3 else { continue }
                let cTTY = nonEmpty(cols[0])
                let cPid = Int32(cols[1])
                if fallbackTTY == nil {
                    fallbackTTY = cTTY
                    fallbackPid = cPid
                }
                if let matchedSession, cols[2] == matchedSession {
                    clientTTY = cTTY
                    clientPid = cPid
                    break
                }
            }
            clientTTY = clientTTY ?? fallbackTTY
            clientPid = clientPid ?? fallbackPid
        }

        return TmuxOutcome(clientTTY: clientTTY, clientPid: clientPid)
    }

    // MARK: - Terminal Emulators

    private static func focusITerm2(sessionGUID: String?, tty: String?) -> Bool {
        guard sessionGUID != nil || tty != nil else { return false }
        let script = """
        on run argv
            set targetGUID to item 1 of argv
            set targetTTY to item 2 of argv
            tell application id "com.googlecode.iterm2"
                repeat with w in windows
                    repeat with t in tabs of w
                        repeat with s in sessions of t
                            set sid to ""
                            try
                                set sid to unique id of s
                            end try
                            set stty to ""
                            try
                                set stty to tty of s
                            end try
                            if (targetGUID is not "" and sid contains targetGUID) or (targetTTY is not "" and stty is targetTTY) then
                                select t
                                select s
                                select w
                                activate
                                return "matched"
                            end if
                        end repeat
                    end repeat
                end repeat
                activate
            end tell
            return "fallback"
        end run
        """
        let out = runOsascript(script, args: [sessionGUID ?? "", tty ?? ""], timeout: 2.0)
        return out == "matched"
    }

    private static func focusAppleTerminal(tty: String?) -> Bool {
        guard let tty, !tty.isEmpty else { return false }
        let script = """
        on run argv
            set targetTTY to item 1 of argv
            tell application id "com.apple.Terminal"
                repeat with w in windows
                    repeat with t in tabs of w
                        set ttty to ""
                        try
                            set ttty to tty of t
                        end try
                        if ttty is targetTTY then
                            set selected tab of w to t
                            set index of w to 1
                            activate
                            return "matched"
                        end if
                    end repeat
                end repeat
                activate
            end tell
            return "fallback"
        end run
        """
        let out = runOsascript(script, args: [tty], timeout: 2.0)
        return out == "matched"
    }

    private static func focusGhostty(session: AgentSession, tty: String?) -> Bool {
        let normalizedCwd = normalizePath(session.cwd)
        let titleHint = nonEmpty(session.conversationTitle) ?? (session.projectName == "全局会话" ? "" : session.projectName)

        // Step 1: Match by exact working directory first without touching the TTY.
        let directScript = """
        on run argv
            set targetCwd to item 1 of argv
            set titleHint to item 2 of argv
            tell application id "com.mitchellh.ghostty"
                if targetCwd is not "" then
                    set exactMatches to (every terminal whose working directory is targetCwd)
                    if (count of exactMatches) is 1 then
                        focus (item 1 of exactMatches)
                        activate
                        return "matched"
                    end if
                    if (count of exactMatches) > 1 then
                        if titleHint is not "" then
                            repeat with t in exactMatches
                                if (name of t) contains titleHint then
                                    focus t
                                    activate
                                    return "matched"
                                end if
                            end repeat
                        end if
                        return "ambiguous"
                    end if
                end if
                return "none"
            end tell
        end run
        """
        let firstTry = runOsascript(directScript, args: [normalizedCwd, titleHint], timeout: 1.8)
        if firstTry == "matched" { return true }

        // Step 2: If multiple panes share the same cwd (or the shell cd'd) and we have the exact TTY,
        // briefly stamp an invisible OSC 7 directory marker on that TTY to pinpoint the exact Ghostty split/tab.
        if let tty, session.state != .running || firstTry == "none" {
            let marker = "/tmp/clothesdock-focus-\(UUID().uuidString)"
            if writeOSC7(path: marker, toTTY: tty) {
                usleep(35_000)
                let markerScript = """
                on run argv
                    set markerPath to item 1 of argv
                    tell application id "com.mitchellh.ghostty"
                        set hits to (every terminal whose working directory contains markerPath)
                        if (count of hits) > 0 then
                            focus (item 1 of hits)
                            activate
                            return "matched"
                        end if
                    end tell
                    return "none"
                end run
                """
                let markerOut = runOsascript(markerScript, args: [marker], timeout: 1.5)
                if !normalizedCwd.isEmpty {
                    _ = writeOSC7(path: normalizedCwd, toTTY: tty)
                }
                if markerOut == "matched" { return true }
            }
        }

        // Step 3: Broad fallback by project directory substring or terminal title.
        let project = session.projectName == "全局会话" ? "" : session.projectName
        guard !project.isEmpty || !normalizedCwd.isEmpty else { return false }
        let fallbackScript = """
        on run argv
            set targetCwd to item 1 of argv
            set projName to item 2 of argv
            tell application id "com.mitchellh.ghostty"
                if targetCwd is not "" then
                    set hits to (every terminal whose working directory contains targetCwd)
                    if (count of hits) > 0 then
                        focus (item 1 of hits)
                        activate
                        return "matched"
                    end if
                end if
                if projName is not "" then
                    set hits to (every terminal whose working directory contains projName)
                    if (count of hits) is 0 then
                        set hits to (every terminal whose name contains projName)
                    end if
                    if (count of hits) > 0 then
                        focus (item 1 of hits)
                        activate
                        return "matched"
                    end if
                end if
                activate
            end tell
            return "fallback"
        end run
        """
        return runOsascript(fallbackScript, args: [normalizedCwd, project], timeout: 1.8) == "matched"
    }

    private static func writeOSC7(path: String, toTTY tty: String) -> Bool {
        let fd = open(tty, O_WRONLY | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        let payload = "\u{1B}]7;file://localhost\(encoded)\u{07}"
        return payload.withCString { ptr in
            write(fd, ptr, strlen(ptr)) > 0
        }
    }

    private static func focusCmux(session: AgentSession) -> Bool {
        let extra = [
            "/Applications/cmux.app/Contents/Resources/bin/cmux",
            "/Applications/cmux.app/Contents/MacOS/cmux",
            "/opt/homebrew/bin/cmux",
            "/usr/local/bin/cmux"
        ]
        guard let bin = findExecutable(named: "cmux", extraPaths: extra) else { return false }
        var baseArgs: [String] = []
        if let sock = nonEmpty(session.cmuxSocketPath) {
            baseArgs += ["--socket", sock]
        }
        var didFocus = false
        if let ws = nonEmpty(session.cmuxWorkspaceId) {
            didFocus = runCommand(bin, args: baseArgs + ["select-workspace", "--workspace", ws], timeout: 1.2) != nil || didFocus
        }
        if let surface = nonEmpty(session.cmuxSurfaceId) {
            didFocus = runCommand(bin, args: baseArgs + ["focus-panel", "--panel", surface], timeout: 1.2) != nil || didFocus
        }
        return didFocus
    }

    private static func focusWezTerm(paneId: String, socket: String?, appURL: URL?) -> Bool {
        var extra = ["/Applications/WezTerm.app/Contents/MacOS/wezterm", "/opt/homebrew/bin/wezterm", "/usr/local/bin/wezterm"]
        if let appURL {
            extra.insert(appURL.appendingPathComponent("Contents/MacOS/wezterm").path, at: 0)
        }
        guard let bin = findExecutable(named: "wezterm", extraPaths: extra) else { return false }
        var env = ProcessInfo.processInfo.environment
        if let socket { env["WEZTERM_UNIX_SOCKET"] = socket }
        return runCommand(bin, args: ["cli", "activate-pane", "--pane-id", paneId], environment: env, timeout: 1.5) != nil
    }

    private static func focusKitty(windowId: String, listenOn: String?, appURL: URL?) -> Bool {
        var extra = ["/Applications/kitty.app/Contents/MacOS/kitty", "/opt/homebrew/bin/kitty", "/usr/local/bin/kitty"]
        if let appURL {
            extra.insert(appURL.appendingPathComponent("Contents/MacOS/kitty").path, at: 0)
        }
        guard let bin = findExecutable(named: "kitty", extraPaths: extra) else { return false }
        var args = ["@"]
        if let listenOn { args += ["--to", listenOn] }
        args += ["focus-window", "--match", "id:\(windowId)"]
        return runCommand(bin, args: args, timeout: 1.5) != nil
    }

    private static func probeRunningTerminals(for session: AgentSession, tty: String?, runningBundleIds: Set<String>) -> Bool {
        if let tty {
            if runningBundleIds.contains("com.googlecode.iterm2"), focusITerm2(sessionGUID: parseITermGUID(from: session.termSessionId), tty: tty) {
                return true
            }
            if runningBundleIds.contains("com.apple.terminal"), focusAppleTerminal(tty: tty) {
                return true
            }
        }
        if runningBundleIds.contains("com.mitchellh.ghostty"), focusGhostty(session: session, tty: tty) {
            return true
        }
        return false
    }

    // MARK: - Subprocess Helpers

    private static func runOsascript(_ source: String, args: [String], timeout: TimeInterval) -> String? {
        runCommand("/usr/bin/osascript", args: ["-e", source] + args, timeout: timeout)
    }

    private static func runCommand(
        _ executable: String,
        args: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval
    ) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        if let environment { process.environment = environment }
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            usleep(15_000)
        }
        if process.isRunning {
            process.terminate()
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func findExecutable(named name: String, extraPaths: [String]) -> String? {
        let fm = FileManager.default
        for path in extraPaths where fm.isExecutableFile(atPath: path) {
            return path
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = String(dir) + "/" + name
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    private static func normalizePath(_ raw: String?) -> String {
        guard let path = nonEmpty(raw) else { return "" }
        if path.count > 1 && path.hasSuffix("/") {
            return String(path.dropLast())
        }
        return path
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
