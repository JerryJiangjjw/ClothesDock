import Foundation
import Testing
@testable import ClothesDock

struct AgentMonitorTests {
    @Test func oldConfigurationDefaultsAgentStatusOff() throws {
        let json = """
        {"items":[],"iconSize":52,"edge":"bottom"}
        """
        let decoded = try JSONDecoder().decode(Configuration.self, from: Data(json.utf8))
        #expect(decoded.showAgentStatus == false)
        #expect(decoded.hideAgentTagWhenIdle == false)
        #expect(decoded.autoPopupOnWaiting == true)
    }

    @Test func agyEventMapperClassifiesLifecycleEvents() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let preTool = AgyHookEvent(
            hookEventName: "PreToolUse",
            conversationId: "conv-1",
            rootConversationId: "root-1",
            cwd: "/Users/jerry/Documents/code/clothesdock",
            workspacePaths: nil,
            transcriptPath: "/Users/jerry/.gemini/antigravity-cli/brain/root-1/.system_generated/logs/transcript.jsonl",
            modelName: "gemini-3.6-flash-medium",
            lastUserInput: "修复跳转问题",
            toolCall: .init(id: "t1", name: "run_command"),
            error: nil,
            terminationReason: nil,
            fullyIdle: nil
        )
        let running = try #require(AgyEventMapper.map(preTool, pid: 123, now: now))
        #expect(running.id == "agy-root-1")
        #expect(running.state == .running)
        #expect(running.projectName == "clothesdock")
        #expect(running.surface == "antigravity-cli")
        #expect(running.conversationTitle == "修复跳转问题")
        #expect(running.summary.contains("run_command"))

        let ask = AgyHookEvent(
            hookEventName: "PreToolUse",
            conversationId: "conv-1",
            rootConversationId: "root-1",
            cwd: "/Users/jerry/Documents/code/clothesdock",
            workspacePaths: nil,
            transcriptPath: nil,
            modelName: nil,
            lastUserInput: nil,
            toolCall: .init(id: "t2", name: "ask_question"),
            error: nil,
            terminationReason: nil,
            fullyIdle: nil
        )
        let waiting = try #require(AgyEventMapper.map(ask, pid: 123, now: now))
        #expect(waiting.state == .waiting)

        let stopDone = AgyHookEvent(
            hookEventName: "Stop",
            conversationId: "conv-1",
            rootConversationId: "root-1",
            cwd: "/Users/jerry/Documents/code/clothesdock",
            workspacePaths: nil,
            transcriptPath: nil,
            modelName: nil,
            lastUserInput: nil,
            toolCall: nil,
            error: "",
            terminationReason: "NO_TOOL_CALL",
            fullyIdle: true
        )
        let done = try #require(AgyEventMapper.map(stopDone, pid: 123, now: now))
        #expect(done.state == .done)

        let stopError = AgyHookEvent(
            hookEventName: "Stop",
            conversationId: "conv-1",
            rootConversationId: "root-1",
            cwd: nil,
            workspacePaths: nil,
            transcriptPath: nil,
            modelName: nil,
            lastUserInput: nil,
            toolCall: nil,
            error: "tool failed",
            terminationReason: "ERROR",
            fullyIdle: true
        )
        let errored = try #require(AgyEventMapper.map(stopError, pid: 123, now: now))
        #expect(errored.state == .error)
        #expect(errored.summary.contains("tool failed"))
    }

    @Test func agyHookInstallerPreservesExistingHooksAndUninstallsCleanly() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clothesdock-agy-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let hooksURL = dir.appendingPathComponent("hooks.json")
        let cliSettingsURL = dir.appendingPathComponent("settings.json")
        let prevTitleURL = dir.appendingPathComponent("agy-prev-title.json")
        let scriptURL = dir.appendingPathComponent("agy-status.py")
        let statusDir = dir.appendingPathComponent("agents")

        let existing = """
        {
          "user-custom-hook": {
            "enabled": true,
            "Stop": [{ "type": "command", "command": "/bin/echo ok" }]
          }
        }
        """
        try existing.write(to: hooksURL, atomically: true, encoding: .utf8)

        let existingCliSettings = """
        {
          "showThinking": true,
          "title": {
            "type": "command",
            "command": "/bin/echo my-title"
          }
        }
        """
        try existingCliSettings.write(to: cliSettingsURL, atomically: true, encoding: .utf8)

        #expect(AgyHookInstaller.isInstalled(hooksConfigURL: hooksURL, scriptURL: scriptURL) == false)

        try AgyHookInstaller.install(
            hooksConfigURL: hooksURL,
            scriptURL: scriptURL,
            statusDir: statusDir,
            cliSettingsURL: cliSettingsURL,
            prevTitleBackupURL: prevTitleURL
        )
        #expect(AgyHookInstaller.isInstalled(hooksConfigURL: hooksURL, scriptURL: scriptURL) == true)

        let scriptContent = try String(contentsOf: scriptURL, encoding: .utf8)
        #expect(scriptContent.contains("proc_pidpath"))
        #expect(scriptContent.contains("tool_confirmation_pending"))
        #expect(scriptContent.contains("--cli-title"))
        #expect(scriptContent.contains("TMUX_PANE"))
        #expect(scriptContent.contains("ITERM_SESSION_ID"))

        let installedRoot = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: hooksURL)) as? [String: Any])
        #expect(installedRoot["user-custom-hook"] != nil)
        #expect(installedRoot[AgyHookInstaller.hookKey] != nil)

        let installedCli = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: cliSettingsURL)) as? [String: Any])
        #expect(installedCli["showThinking"] as? Bool == true)
        let installedTitle = try #require(installedCli["title"] as? [String: Any])
        #expect((installedTitle["command"] as? String)?.contains("--cli-title") == true)

        try AgyHookInstaller.uninstall(
            hooksConfigURL: hooksURL,
            scriptURL: scriptURL,
            cliSettingsURL: cliSettingsURL,
            prevTitleBackupURL: prevTitleURL
        )
        #expect(AgyHookInstaller.isInstalled(hooksConfigURL: hooksURL, scriptURL: scriptURL) == false)

        let remainingRoot = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: hooksURL)) as? [String: Any])
        #expect(remainingRoot["user-custom-hook"] != nil)
        #expect(remainingRoot[AgyHookInstaller.hookKey] == nil)

        // Restores user's original CLI title setting cleanly on uninstall.
        let restoredCli = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: cliSettingsURL)) as? [String: Any])
        let restoredTitle = try #require(restoredCli["title"] as? [String: Any])
        #expect(restoredTitle["command"] as? String == "/bin/echo my-title")
    }

    @Test func sessionMergerPrioritizesAndDeduplicatesByPid() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let hookRunning = AgentSession(
            id: "agy-1",
            agent: "agy",
            name: "Antigravity (agy)",
            state: .running,
            summary: "调用 edit_file",
            cwd: "/tmp/proj-a",
            modelName: nil,
            pid: 500,
            hostBundleId: nil,
            updatedAt: now.addingTimeInterval(-5),
            source: "hook"
        )
        let hookWaiting = AgentSession(
            id: "agy-2",
            agent: "agy",
            name: "Antigravity (agy)",
            state: .waiting,
            summary: "等待你回答问题",
            cwd: "/tmp/proj-b",
            modelName: nil,
            pid: 501,
            hostBundleId: nil,
            updatedAt: now.addingTimeInterval(-10),
            source: "hook"
        )
        let hookDead = AgentSession(
            id: "agy-dead",
            agent: "agy",
            name: "Antigravity (agy)",
            state: .running,
            summary: "已崩溃进程",
            cwd: "/tmp/proj-c",
            modelName: nil,
            pid: 999,
            hostBundleId: nil,
            updatedAt: now.addingTimeInterval(-2),
            source: "hook"
        )
        let procDup = AgentSession(
            id: "agy-proc-500",
            agent: "agy",
            name: "Antigravity (agy)",
            state: .running,
            summary: "本地 agy 进程运行中",
            cwd: "/tmp/proj-a",
            modelName: nil,
            pid: 500,
            hostBundleId: "com.mitchellh.ghostty",
            hostAppPath: "/Applications/Ghostty.app",
            tty: "/dev/ttys004",
            updatedAt: now,
            source: "process"
        )
        let procOther = AgentSession(
            id: "agy-proc-600",
            agent: "agy",
            name: "Antigravity (agy)",
            state: .running,
            summary: "本地 agy 进程运行中",
            cwd: "/tmp/proj-d",
            modelName: nil,
            pid: 600,
            hostBundleId: nil,
            updatedAt: now,
            source: "process"
        )

        let merged = AgentSessionMerger.merge(
            hookSessions: [hookRunning, hookWaiting, hookDead],
            processSessions: [procDup, procOther],
            now: now,
            isAlive: { pid in pid != 999 },
            hasToolSubprocess: { _, _ in true }
        )

        // Needs-attention (.waiting) first, then active hook conversations, then fallback process scans at the bottom.
        #expect(merged.map(\.id) == ["agy-2", "agy-1", "agy-proc-600"])
        // Legacy hook session in /tmp/proj-a borrows missing tty & hostAppPath from matching process session.
        let enrichedAgy1 = merged.first { $0.id == "agy-1" }
        #expect(enrichedAgy1?.tty == "/dev/ttys004")
        #expect(enrichedAgy1?.hostAppPath == "/Applications/Ghostty.app")
    }

    @Test func sessionMergerPinsAttentionSessionsAndOrdersConversationsNewestFirst() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        func makeSession(
            id: String,
            state: AgentState,
            age: TimeInterval,
            pid: Int32,
            cwd: String,
            source: String = "hook"
        ) -> AgentSession {
            AgentSession(
                id: id,
                agent: "pi",
                name: "Pi Agent (pi)",
                state: state,
                summary: id,
                cwd: cwd,
                modelName: nil,
                pid: pid,
                hostBundleId: nil,
                updatedAt: now.addingTimeInterval(-age),
                source: source
            )
        }

        let waitingOlder = makeSession(id: "waiting-older", state: .waiting, age: 40, pid: 101, cwd: "/tmp/w1")
        let waitingNewer = makeSession(id: "waiting-newer", state: .waiting, age: 5, pid: 102, cwd: "/tmp/w2")
        let errorRecent = makeSession(id: "error-recent", state: .error, age: 2, pid: 103, cwd: "/tmp/e1")
        let doneJustNow = makeSession(id: "done-just-now", state: .done, age: 3, pid: 104, cwd: "/tmp/d1")
        let runningRecent = makeSession(id: "running-recent", state: .running, age: 12, pid: 105, cwd: "/tmp/r1")
        let doneMinuteAgo = makeSession(id: "done-minute-ago", state: .done, age: 60, pid: 106, cwd: "/tmp/d2")
        let runningLong = makeSession(id: "running-long", state: .running, age: 150, pid: 107, cwd: "/tmp/r2")
        let idleRecent = makeSession(id: "idle-recent", state: .idle, age: 8, pid: 108, cwd: "/tmp/i1")
        let expiredDoneStillOpen = makeSession(id: "done-expired", state: .done, age: 420, pid: 109, cwd: "/tmp/d-expired")

        let procFallback = makeSession(id: "pi-proc-201", state: .running, age: 20, pid: 201, cwd: "/tmp/p1", source: "process")
        let procForExpiredHook = makeSession(id: "pi-proc-109", state: .running, age: 1, pid: 109, cwd: "/tmp/d-expired", source: "process")

        let merged = AgentSessionMerger.merge(
            hookSessions: [
                runningLong,
                idleRecent,
                doneMinuteAgo,
                waitingOlder,
                doneJustNow,
                errorRecent,
                runningRecent,
                waitingNewer,
                expiredDoneStillOpen
            ],
            processSessions: [procFallback, procForExpiredHook],
            now: now,
            isAlive: { _ in true }
        )

        #expect(
            merged.map(\.id) == [
                "waiting-newer",
                "waiting-older",
                "error-recent",
                "done-just-now",
                "running-recent",
                "done-minute-ago",
                "running-long",
                "idle-recent",
                "pi-proc-201"
            ]
        )
    }

    @Test func agyCommandPermissionPromptPromotesToWaitingWhenNoChildProcessSpawned() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let blockedRunCmd = AgentSession(
            id: "agy-cmd-wait",
            agent: "agy",
            name: "Antigravity (agy)",
            state: .running,
            summary: "调用 run_command：ping -c 4 baidu.com",
            cwd: "/Users/jerry/Documents/code/clothesdock",
            modelName: "Gemini Helium (Medium)",
            pid: 58093,
            hostBundleId: nil,
            pendingTool: "run_command",
            pendingDetail: "ping -c 4 baidu.com",
            updatedAt: now.addingTimeInterval(-1.5),
            source: "hook"
        )
        let activeRunCmd = AgentSession(
            id: "agy-cmd-running",
            agent: "agy",
            name: "Antigravity (agy)",
            state: .running,
            summary: "调用 run_command：ping -c 4 baidu.com",
            cwd: "/Users/jerry/Documents/code/other",
            modelName: "Gemini Helium (Medium)",
            pid: 58099,
            hostBundleId: nil,
            pendingTool: "run_command",
            pendingDetail: "ping -c 4 baidu.com",
            updatedAt: now.addingTimeInterval(-1.5),
            source: "hook"
        )

        let merged = AgentSessionMerger.merge(
            hookSessions: [activeRunCmd, blockedRunCmd],
            processSessions: [],
            now: now,
            isAlive: { _ in true },
            hasToolSubprocess: { pid, _ in pid == 58099 }
        )

        #expect(merged.map(\.id) == ["agy-cmd-wait", "agy-cmd-running"])
        #expect(merged[0].state == .waiting)
        #expect(merged[0].summary == "等待确认执行：ping -c 4 baidu.com")
        #expect(merged[1].state == .running)
    }

    @Test func piExtensionInstallerInstallsSyncsAndUninstalls() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clothesdock-pi-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let extURL = dir.appendingPathComponent("extensions/clothesdock-status.js")
        let statusDir = dir.appendingPathComponent("agents")

        #expect(PiExtensionInstaller.isInstalled(extensionURL: extURL) == false)

        try PiExtensionInstaller.install(extensionURL: extURL, statusDir: statusDir)
        #expect(PiExtensionInstaller.isInstalled(extensionURL: extURL) == true)

        let content = try String(contentsOf: extURL, encoding: .utf8)
        #expect(content.contains("export default function clothesDockStatusExtension"))
        #expect(content.contains("ui_prompt_start"))
        #expect(content.contains("session_shutdown"))
        #expect(content.contains("TMUX_PANE"))
        #expect(content.contains("CMUX_SURFACE_ID"))
        #expect(content.contains(statusDir.path))

        try PiExtensionInstaller.uninstall(extensionURL: extURL)
        #expect(PiExtensionInstaller.isInstalled(extensionURL: extURL) == false)
    }

    @Test func navigatorHelpersParseOutermostAppAndSessionIdentifiers() {
        let helperPath = "/Applications/Antigravity.app/Contents/Frameworks/Antigravity Helper (Plugin).app/Contents/MacOS/Antigravity Helper (Plugin)"
        #expect(AgentNavigator.extractOutermostAppPath(from: helperPath) == "/Applications/Antigravity.app")
        #expect(AgentNavigator.extractOutermostAppPath(from: "/usr/local/bin/agy") == nil)

        #expect(AgentNavigator.parseITermGUID(from: "w0t1p0:3F2504E0-4F89-11D3-9A0C-0305E82C3301") == "3F2504E0-4F89-11D3-9A0C-0305E82C3301")
        #expect(AgentNavigator.parseITermGUID(from: "plain-guid") == "plain-guid")
        #expect(AgentNavigator.parseITermGUID(from: "") == nil)

        #expect(AgentNavigator.detectAntigravitySurface(transcriptPath: "/Users/jerry/.gemini/antigravity/brain/abc/transcript.jsonl") == "antigravity-app")
        #expect(AgentNavigator.detectAntigravitySurface(transcriptPath: "/Users/jerry/.gemini/antigravity-ide/brain/abc/transcript.jsonl") == "antigravity-ide")
        #expect(AgentNavigator.detectAntigravitySurface(transcriptPath: "/Users/jerry/.gemini/antigravity-cli/brain/abc/transcript.jsonl") == "antigravity-cli")
    }

    @Test func procBsdinfoOffsetsAndKernProcargsReaderMatchDarwinABI() {
        #expect(MemoryLayout<proc_bsdinfo>.size == 136)
        #expect(MemoryLayout<proc_bsdinfo>.offset(of: \.pbi_ppid) == 16)
        #expect(MemoryLayout<proc_bsdinfo>.offset(of: \.e_tdev) == 108)

        let script = AgyHookInstaller.hookScript(statusDir: URL(fileURLWithPath: "/tmp/agents"))
        #expect(script.contains("TDEV_OFFSET = 108"))

        let selfInfo = LocalProcessScanner.processArgsAndEnv(for: ProcessInfo.processInfo.processIdentifier)
        #expect(selfInfo != nil)
        #expect(selfInfo?.args.isEmpty == false)
    }

    @Test func agyHookScriptExecutesHookAndCliTitleConfirmationFlow() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("clothesdock-agy-exec-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let scriptURL = dir.appendingPathComponent("agy-status.py")
        let statusDir = dir.appendingPathComponent("agents")
        let backupURL = dir.appendingPathComponent("agy-prev-title.json")

        let script = AgyHookInstaller.hookScript(statusDir: statusDir, prevTitleBackupURL: backupURL)
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)

        func runScript(args: [String] = [], stdinJSON: String) throws -> String {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = [scriptURL.path] + args
            let inPipe = Pipe()
            let outPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            try proc.run()
            inPipe.fileHandleForWriting.write(Data(stdinJSON.utf8))
            try inPipe.fileHandleForWriting.close()
            proc.waitUntilExit()
            #expect(proc.terminationStatus == 0)
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: outData, encoding: .utf8) ?? ""
        }

        // 1. PreToolUse runs before Antigravity's permission dialog and records pendingTool + pendingDetail.
        _ = try runScript(stdinJSON: """
        {
          "hookEventName": "PreToolUse",
          "conversationId": "conv-ping-1",
          "cwd": "/Users/jerry/Documents/code/clothesdock",
          "modelName": "Gemini Helium (Medium)",
          "toolCall": {
            "id": "t-ping",
            "name": "run_command",
            "args": { "CommandLine": "ping -c 4 baidu.com" }
          }
        }
        """)

        var loaded = AgentSessionMerger.loadFromDirectory(statusDir)
        let afterPreTool = try #require(loaded.first { $0.id == "agy-conv-ping-1" })
        #expect(afterPreTool.state == .running)
        #expect(afterPreTool.pendingTool == "run_command")
        #expect(afterPreTool.pendingDetail == "ping -c 4 baidu.com")

        // 2. Antigravity CLI displays "Requesting permission for: ping -c 4 baidu.com / Run this command?" and fires title script with tool_confirmation_pending=true.
        let titleOut = try runScript(args: ["--cli-title"], stdinJSON: """
        {
          "conversation_id": "conv-ping-1",
          "cwd": "/Users/jerry/Documents/code/clothesdock",
          "agent_state": "tool_use",
          "tool_confirmation_pending": true,
          "model": { "display_name": "Gemini Helium (Medium)" }
        }
        """)
        #expect(titleOut.contains("⚠ agy ·"))

        loaded = AgentSessionMerger.loadFromDirectory(statusDir)
        let duringConfirm = try #require(loaded.first { $0.id == "agy-conv-ping-1" })
        #expect(duringConfirm.state == .waiting)
        #expect(duringConfirm.summary == "等待确认执行：ping -c 4 baidu.com")
        #expect(duringConfirm.tuiTracked == true)

        // 3. User selects "1. Yes, run command" -> tool_confirmation_pending clears while agent_state stays tool_use.
        _ = try runScript(args: ["--cli-title"], stdinJSON: """
        {
          "conversation_id": "conv-ping-1",
          "cwd": "/Users/jerry/Documents/code/clothesdock",
          "agent_state": "tool_use"
        }
        """)

        loaded = AgentSessionMerger.loadFromDirectory(statusDir)
        let afterApprove = try #require(loaded.first { $0.id == "agy-conv-ping-1" })
        #expect(afterApprove.state == .running)
        #expect(afterApprove.summary == "正在执行：ping -c 4 baidu.com")
    }
}
