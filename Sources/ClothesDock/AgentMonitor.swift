import AppKit
import Darwin
import Foundation
import SwiftUI

enum AgentState: String, Codable, CaseIterable {
    case waiting
    case error
    case running
    case done
    case idle

    var priority: Int {
        switch self {
        case .waiting: return 5
        case .error: return 4
        case .running: return 3
        case .done: return 2
        case .idle: return 1
        }
    }

    var label: String {
        switch self {
        case .waiting: return "等待确认"
        case .error: return "出错"
        case .running: return "运行中"
        case .done: return "已完成"
        case .idle: return "待机"
        }
    }

    var symbol: String {
        switch self {
        case .waiting: return "exclamationmark.bubble.fill"
        case .error: return "exclamationmark.triangle.fill"
        case .running: return "bolt.fill"
        case .done: return "checkmark.circle.fill"
        case .idle: return "moon.zzz.fill"
        }
    }

    var color: Color {
        switch self {
        case .waiting: return .orange
        case .error: return .red
        case .running: return .blue
        case .done: return .green
        case .idle: return .secondary
        }
    }

    var isActive: Bool {
        self == .running || self == .waiting
    }

    var needsAttention: Bool {
        self == .waiting || self == .error
    }
}

struct AgentSession: Codable, Identifiable, Equatable {
    var id: String
    var agent: String
    var name: String
    var state: AgentState
    var summary: String
    var cwd: String?
    var modelName: String?
    var pid: Int32?
    var hostPid: Int32? = nil
    var hostBundleId: String?
    var hostAppPath: String? = nil
    var transcriptPath: String? = nil
    var tty: String? = nil
    var tmuxPane: String? = nil
    var tmuxSocket: String? = nil
    var termProgram: String? = nil
    var termSessionId: String? = nil
    var weztermPane: String? = nil
    var weztermSocket: String? = nil
    var kittyWindowId: String? = nil
    var kittyListenOn: String? = nil
    var warpFocusURL: String? = nil
    var cmuxWorkspaceId: String? = nil
    var cmuxSurfaceId: String? = nil
    var cmuxSocketPath: String? = nil
    var conversationId: String? = nil
    var conversationTitle: String? = nil
    var surface: String? = nil
    var pendingTool: String? = nil
    var pendingDetail: String? = nil
    var tuiTracked: Bool? = nil
    var updatedAt: Date
    var source: String

    /// Sorting tier: 3 = needs user attention (.waiting / .error), 2 = active or recently completed real conversation, 1 = idle or fallback process scan.
    var sortTier: Int {
        if state.needsAttention { return 3 }
        if source != "process" && (state == .running || state == .done) { return 2 }
        return 1
    }

    var projectName: String {
        guard let cwd, !cwd.isEmpty else { return "全局会话" }
        let name = URL(fileURLWithPath: cwd).lastPathComponent
        return name.isEmpty ? cwd : name
    }

    var shortModel: String? {
        guard let modelName, !modelName.isEmpty else { return nil }
        return modelName
    }

    var hostDisplayName: String? {
        if let hostAppPath, !hostAppPath.isEmpty {
            return URL(fileURLWithPath: hostAppPath).deletingPathExtension().lastPathComponent
        }
        if let hostBundleId, !hostBundleId.isEmpty {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: hostBundleId) {
                return url.deletingPathExtension().lastPathComponent
            }
        }
        if let termProgram, !termProgram.isEmpty {
            return termProgram
        }
        return nil
    }
}

protocol AgentProvider: Sendable {
    var id: String { get }
    var displayName: String { get }
    var shortLabel: String { get }
    var symbol: String { get }
    var processNames: Set<String> { get }
    var appSearchHints: [String] { get }
    var integrationSummary: String { get }

    func isInstalled() -> Bool
    func install(statusDir: URL) throws
    func uninstall() throws
    func syncIfInstalled(statusDir: URL)
}

enum AgentPaths {
    static var defaultStatusDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ClothesDock/agents", isDirectory: true)
    }

    static var defaultHooksDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ClothesDock/hooks", isDirectory: true)
    }
}

// MARK: - Antigravity (agy) Provider

struct AgyHookEvent: Decodable {
    struct ToolCall: Decodable {
        var id: String?
        var name: String?
    }

    var hookEventName: String?
    var conversationId: String?
    var rootConversationId: String?
    var cwd: String?
    var workspacePaths: [String]?
    var transcriptPath: String?
    var modelName: String?
    var lastUserInput: String?
    var toolCall: ToolCall?
    var error: String?
    var terminationReason: String?
    var fullyIdle: Bool?
}

enum AgyEventMapper {
    static func map(_ event: AgyHookEvent, pid: Int32? = nil, hostBundleId: String? = nil, now: Date = Date()) -> AgentSession? {
        let rawId = nonEmpty(event.rootConversationId) ?? nonEmpty(event.conversationId)
        guard let sessionId = rawId else { return nil }
        let cwd = nonEmpty(event.cwd) ?? event.workspacePaths?.first(where: { !$0.isEmpty })
        let eventName = event.hookEventName ?? ""
        let (state, summary) = classify(eventName: eventName, event: event)
        return AgentSession(
            id: "agy-\(sessionId)",
            agent: "agy",
            name: "Antigravity (agy)",
            state: state,
            summary: summary,
            cwd: cwd,
            modelName: nonEmpty(event.modelName),
            pid: pid,
            hostBundleId: hostBundleId,
            transcriptPath: nonEmpty(event.transcriptPath),
            conversationId: sessionId,
            conversationTitle: truncated(event.lastUserInput, limit: 36),
            surface: AgentNavigator.detectAntigravitySurface(transcriptPath: event.transcriptPath),
            updatedAt: now,
            source: "hook"
        )
    }

    private static func classify(eventName: String, event: AgyHookEvent) -> (AgentState, String) {
        switch eventName {
        case "SessionStart":
            return (.idle, "会话已启动")
        case "PreInvocation":
            if let prompt = truncated(event.lastUserInput, limit: 42) {
                return (.running, "思考中：\(prompt)")
            }
            return (.running, "思考中…")
        case "PreToolUse":
            let tool = nonEmpty(event.toolCall?.name) ?? "tool"
            if tool == "ask_question" {
                return (.waiting, "等待你回答问题")
            }
            return (.running, "调用 \(tool)")
        case "PostToolUse":
            let tool = nonEmpty(event.toolCall?.name) ?? "tool"
            if let err = truncated(event.error, limit: 36) {
                return (.running, "\(tool) 报错：\(err)")
            }
            return (.running, "已完成 \(tool)")
        case "PostInvocation":
            return (.running, "整理回复中…")
        case "Stop":
            if event.terminationReason == "ERROR" || nonEmpty(event.error) != nil {
                return (.error, truncated(event.error, limit: 42) ?? "运行出错")
            }
            if event.fullyIdle == false {
                return (.running, "后台任务运行中…")
            }
            if event.terminationReason == "USER_CANCELED" {
                return (.idle, "已取消")
            }
            return (.done, "任务已完成")
        default:
            return (.running, eventName.isEmpty ? "运行中" : eventName)
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func truncated(_ value: String?, limit: Int) -> String? {
        guard let text = nonEmpty(value)?.replacingOccurrences(of: "\n", with: " ") else { return nil }
        if text.count <= limit { return text }
        return String(text.prefix(limit)) + "…"
    }
}

enum AgyHookInstaller {
    static let hookKey = "clothesdock-status"

    static var defaultStatusDir: URL { AgentPaths.defaultStatusDir }
    static var defaultScriptURL: URL { AgentPaths.defaultHooksDir.appendingPathComponent("agy-status.py") }
    static var defaultPrevTitleBackupURL: URL { AgentPaths.defaultHooksDir.appendingPathComponent("agy-prev-title.json") }
    static var defaultHooksConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/config/hooks.json")
    }
    static var defaultCliSettingsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/settings.json")
    }

    static func isInstalled(hooksConfigURL: URL = defaultHooksConfigURL, scriptURL: URL = defaultScriptURL) -> Bool {
        guard FileManager.default.fileExists(atPath: scriptURL.path),
              let data = try? Data(contentsOf: hooksConfigURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entry = root[hookKey] as? [String: Any] else { return false }
        return (entry["enabled"] as? Bool) ?? true
    }

    static func install(
        hooksConfigURL: URL = defaultHooksConfigURL,
        scriptURL: URL = defaultScriptURL,
        statusDir: URL = defaultStatusDir,
        cliSettingsURL: URL = defaultCliSettingsURL,
        prevTitleBackupURL: URL = defaultPrevTitleBackupURL
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: statusDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: scriptURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: hooksConfigURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let script = hookScript(statusDir: statusDir, prevTitleBackupURL: prevTitleBackupURL)
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        var root: [String: Any] = [:]
        if fm.fileExists(atPath: hooksConfigURL.path) {
            let existingData = try Data(contentsOf: hooksConfigURL)
            if !existingData.isEmpty {
                guard let parsed = try JSONSerialization.jsonObject(with: existingData) as? [String: Any] else {
                    throw NSError(domain: "ClothesDock.AgyHook", code: 1, userInfo: [NSLocalizedDescriptionKey: "现有 ~/.gemini/config/hooks.json 不是合法的 JSON 对象，未覆盖。"])
                }
                root = parsed
            }
        }

        let command = "/usr/bin/python3 \"\(scriptURL.path)\""
        let handler: [String: Any] = ["type": "command", "command": command, "timeout": 5]
        let toolEntry: [String: Any] = ["matcher": "*", "hooks": [handler]]
        root[hookKey] = [
            "enabled": true,
            "SessionStart": [handler],
            "PreInvocation": [handler],
            "PostInvocation": [handler],
            "PreToolUse": [toolEntry],
            "PostToolUse": [toolEntry],
            "Stop": [handler]
        ]

        let output = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        try output.write(to: hooksConfigURL, options: .atomic)
        installCliTitleSetting(cliSettingsURL: cliSettingsURL, prevTitleBackupURL: prevTitleBackupURL, scriptURL: scriptURL)
    }

    static func uninstall(
        hooksConfigURL: URL = defaultHooksConfigURL,
        scriptURL: URL = defaultScriptURL,
        cliSettingsURL: URL = defaultCliSettingsURL,
        prevTitleBackupURL: URL = defaultPrevTitleBackupURL
    ) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: hooksConfigURL.path) {
            let existingData = try Data(contentsOf: hooksConfigURL)
            if !existingData.isEmpty, var root = try JSONSerialization.jsonObject(with: existingData) as? [String: Any] {
                root.removeValue(forKey: hookKey)
                let output = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
                try output.write(to: hooksConfigURL, options: .atomic)
            }
        }
        uninstallCliTitleSetting(cliSettingsURL: cliSettingsURL, prevTitleBackupURL: prevTitleBackupURL)
        if fm.fileExists(atPath: scriptURL.path) {
            try? fm.removeItem(at: scriptURL)
        }
    }

    static func syncScriptIfInstalled(
        hooksConfigURL: URL = defaultHooksConfigURL,
        scriptURL: URL = defaultScriptURL,
        statusDir: URL = defaultStatusDir,
        cliSettingsURL: URL = defaultCliSettingsURL,
        prevTitleBackupURL: URL = defaultPrevTitleBackupURL
    ) {
        guard isInstalled(hooksConfigURL: hooksConfigURL, scriptURL: scriptURL) else { return }
        let desired = hookScript(statusDir: statusDir, prevTitleBackupURL: prevTitleBackupURL)
        if (try? String(contentsOf: scriptURL, encoding: .utf8)) != desired {
            try? desired.write(to: scriptURL, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        }
        installCliTitleSetting(cliSettingsURL: cliSettingsURL, prevTitleBackupURL: prevTitleBackupURL, scriptURL: scriptURL)
    }

    private static func installCliTitleSetting(
        cliSettingsURL: URL,
        prevTitleBackupURL: URL,
        scriptURL: URL
    ) {
        let fm = FileManager.default
        var settings: [String: Any] = [:]
        if fm.fileExists(atPath: cliSettingsURL.path) {
            guard let data = try? Data(contentsOf: cliSettingsURL) else { return }
            if !data.isEmpty {
                guard let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
                settings = parsed
            }
        }
        let desiredCommand = "/usr/bin/python3 \"\(scriptURL.path)\" --cli-title"
        if let existingTitle = settings["title"] as? [String: Any] {
            let existingCommand = (existingTitle["command"] as? String) ?? ""
            if existingCommand == desiredCommand {
                return
            }
            if !existingCommand.contains("agy-status.py"),
               !fm.fileExists(atPath: prevTitleBackupURL.path),
               let backupData = try? JSONSerialization.data(withJSONObject: existingTitle, options: [.prettyPrinted, .sortedKeys]) {
                try? fm.createDirectory(at: prevTitleBackupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? backupData.write(to: prevTitleBackupURL, options: .atomic)
            }
            if (existingTitle["enabled"] as? Bool) == false && existingCommand.contains("agy-status.py") {
                return
            }
        }
        settings["title"] = [
            "type": "command",
            "command": desiredCommand
        ]
        try? fm.createDirectory(at: cliSettingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let out = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]) {
            try? out.write(to: cliSettingsURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cliSettingsURL.path)
        }
    }

    private static func uninstallCliTitleSetting(
        cliSettingsURL: URL,
        prevTitleBackupURL: URL
    ) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: cliSettingsURL.path),
              let data = try? Data(contentsOf: cliSettingsURL),
              !data.isEmpty,
              var settings = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            try? fm.removeItem(at: prevTitleBackupURL)
            return
        }
        if let existingTitle = settings["title"] as? [String: Any],
           let cmd = existingTitle["command"] as? String,
           cmd.contains("agy-status.py") {
            if fm.fileExists(atPath: prevTitleBackupURL.path),
               let backupData = try? Data(contentsOf: prevTitleBackupURL),
               let prevTitle = (try? JSONSerialization.jsonObject(with: backupData)) as? [String: Any] {
                settings["title"] = prevTitle
            } else {
                settings.removeValue(forKey: "title")
            }
            if let out = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]) {
                try? out.write(to: cliSettingsURL, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cliSettingsURL.path)
            }
        }
        try? fm.removeItem(at: prevTitleBackupURL)
    }

    static func hookScript(statusDir: URL, prevTitleBackupURL: URL = defaultPrevTitleBackupURL) -> String {
        let escapedDir = statusDir.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let escapedBackup = prevTitleBackupURL.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let bsdInfoSize = MemoryLayout<proc_bsdinfo>.size
        let ppidOffset = MemoryLayout<proc_bsdinfo>.offset(of: \.pbi_ppid) ?? 16
        let tdevOffset = MemoryLayout<proc_bsdinfo>.offset(of: \.e_tdev) ?? 108
        return """
        #!/usr/bin/env python3
        import ctypes
        import json
        import os
        import struct
        import subprocess
        import sys
        import time

        STATUS_DIR = "\(escapedDir)"
        PREV_TITLE_BACKUP = "\(escapedBackup)"

        TERM_BUNDLE_MAP = {
            "Apple_Terminal": "com.apple.Terminal",
            "iTerm.app": "com.googlecode.iterm2",
            "ghostty": "com.mitchellh.ghostty",
            "Ghostty": "com.mitchellh.ghostty",
            "WezTerm": "com.github.wez.wezterm",
            "WarpTerminal": "dev.warp.Warp-Stable",
            "kitty": "net.kovidgoyal.kitty",
        }

        PROC_PIDTBSDINFO = 3
        PROC_BSDINFO_SIZE = \(bsdInfoSize)
        PPID_OFFSET = \(ppidOffset)
        TDEV_OFFSET = \(tdevOffset)
        S_IFCHR = 0o020000
        SHELL_WRAPPERS = {"sh", "bash", "zsh", "dash", "ksh", "fish"}

        try:
            _libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
            _libc.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
            _libc.proc_pidpath.restype = ctypes.c_int
            _libc.proc_pidinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int]
            _libc.proc_pidinfo.restype = ctypes.c_int
            _libc.devname.argtypes = [ctypes.c_int32, ctypes.c_uint16]
            _libc.devname.restype = ctypes.c_char_p
        except Exception:
            _libc = None

        def pid_path(pid):
            if _libc is None:
                return ""
            try:
                buf = ctypes.create_string_buffer(4096)
                res = _libc.proc_pidpath(int(pid), buf, 4096)
                return buf.value.decode("utf-8", errors="replace") if res > 0 else ""
            except Exception:
                return ""

        def pid_bsdinfo(pid):
            if _libc is None:
                return 0, None
            try:
                buf = ctypes.create_string_buffer(PROC_BSDINFO_SIZE)
                res = _libc.proc_pidinfo(int(pid), PROC_PIDTBSDINFO, 0, buf, PROC_BSDINFO_SIZE)
                if res != PROC_BSDINFO_SIZE:
                    return 0, None
                raw = buf.raw
                ppid = struct.unpack_from("<I", raw, PPID_OFFSET)[0]
                tdev = struct.unpack_from("<i", raw, TDEV_OFFSET)[0]
                tty = None
                if tdev not in (0, -1):
                    name_bytes = _libc.devname(tdev, S_IFCHR)
                    if name_bytes:
                        tname = name_bytes.decode("utf-8", errors="replace")
                        if tname and tname != "??":
                            tty = tname if tname.startswith("/dev/") else f"/dev/{tname}"
                return ppid, tty
            except Exception:
                return 0, None

        def clean_text(val, limit=42):
            if not isinstance(val, str):
                return None
            text = " ".join(val.strip().split())
            if not text:
                return None
            return text if len(text) <= limit else text[:limit] + "…"

        def extract_app_path(raw_path):
            if not raw_path:
                return None
            idx = raw_path.find(".app/")
            if idx == -1:
                return None
            candidate = raw_path[: idx + 4]
            return candidate if os.path.isdir(candidate) else None

        def inspect_ancestors():
            # Use in-process libSystem proc_pidinfo/proc_pidpath so this works even when /bin/ps is blocked by Seatbelt sandbox!
            agent_pid = None
            matched_agent_exe = False
            host_app = None
            host_pid = None
            host_bundle = None
            in_tmux = False
            tty = None
            cur = os.getppid()
            direct_parent = cur

            for depth in range(18):
                if not cur or cur <= 1:
                    break
                exe = pid_path(cur)
                ppid, cur_tty = pid_bsdinfo(cur)
                if tty is None and cur_tty:
                    tty = cur_tty
                base = os.path.basename(exe).lower() if exe else ""

                # Skip transient shell wrapper `sh -c` that Antigravity spawns around hooks.
                if depth == 0 and base in SHELL_WRAPPERS and ppid > 1:
                    direct_parent = ppid
                elif agent_pid is None and base and base not in SHELL_WRAPPERS:
                    agent_pid = cur

                if not matched_agent_exe and ("agy" in base or "antigravity" in base or base.startswith("language_server_macos")):
                    agent_pid = cur
                    matched_agent_exe = True

                if base == "tmux" or base.startswith("tmux:"):
                    in_tmux = True
                if base.startswith("itermserver") and host_bundle is None:
                    host_bundle = "com.googlecode.iterm2"

                app_candidate = extract_app_path(exe)
                if app_candidate:
                    if host_app is None:
                        host_app = app_candidate
                        host_pid = cur
                    elif host_app == app_candidate:
                        host_pid = cur

                if ppid <= 1 or ppid == cur:
                    break
                cur = ppid

            if host_app is None:
                for env_key in ("VSCODE_GIT_ASKPASS_NODE", "VSCODE_GIT_ASKPASS_MAIN"):
                    app_candidate = extract_app_path(os.environ.get(env_key, ""))
                    if app_candidate:
                        host_app = app_candidate
                        break

            return {
                "pid": agent_pid or host_pid or direct_parent,
                "hostAppPath": host_app,
                "hostPid": host_pid,
                "hostBundleId": host_bundle,
                "tty": tty,
                "inTmux": in_tmux,
            }

        def detect_surface(transcript_path):
            if not isinstance(transcript_path, str) or not transcript_path:
                return None
            if "/antigravity-ide/" in transcript_path:
                return "antigravity-ide"
            if "/antigravity-cli/" in transcript_path:
                return "antigravity-cli"
            if "/antigravity/" in transcript_path:
                return "antigravity-app"
            return None

        def extract_tool_detail(tool_name, args):
            if not isinstance(args, dict):
                return None
            if tool_name == "run_command":
                return clean_text(args.get("CommandLine") or args.get("command"), 38)
            if tool_name in ("write_file", "edit_file", "read_file"):
                raw_p = args.get("Path") or args.get("file_path")
                if isinstance(raw_p, str) and raw_p.strip():
                    return clean_text(os.path.basename(raw_p.strip().rstrip("/")) or raw_p.strip(), 34)
            if tool_name == "ask_question":
                qs = args.get("questions")
                if isinstance(qs, list) and qs and isinstance(qs[0], dict):
                    return clean_text(qs[0].get("question"), 36)
            return None

        def classify_hook(event_name, payload):
            tool_obj = payload.get("toolCall") if isinstance(payload.get("toolCall"), dict) else {}
            tool = tool_obj.get("name") or "tool"
            detail = extract_tool_detail(tool, tool_obj.get("args"))
            if event_name == "SessionStart":
                return "idle", "会话已启动", None, None
            if event_name == "PreInvocation":
                prompt = clean_text(payload.get("lastUserInput"))
                return "running", (f"思考中：{prompt}" if prompt else "思考中…"), None, None
            if event_name == "PreToolUse":
                if tool == "ask_question":
                    return "waiting", (f"等待回答：{detail}" if detail else "等待你回答问题"), tool, detail
                return "running", (f"调用 {tool}：{detail}" if detail else f"调用 {tool}"), tool, detail
            if event_name == "PostToolUse":
                err = clean_text(payload.get("error"), 36)
                if err:
                    return "running", f"{tool} 报错：{err}", None, None
                return "running", f"已完成 {tool}", None, None
            if event_name == "PostInvocation":
                return "running", "整理回复中…", None, None
            if event_name == "Stop":
                reason = payload.get("terminationReason") or ""
                err = clean_text(payload.get("error"))
                if reason == "ERROR" or err:
                    return "error", err or "运行出错", None, None
                if payload.get("fullyIdle") is False:
                    return "running", "后台任务运行中…", None, None
                if reason == "USER_CANCELED":
                    return "idle", "已取消", None, None
                return "done", "任务已完成", None, None
            return "running", event_name or "运行中", None, None

        def write_record(target, record):
            try:
                os.makedirs(STATUS_DIR, exist_ok=True)
                tmp = f"{target}.{os.getpid()}.tmp"
                with open(tmp, "w", encoding="utf-8") as f:
                    json.dump(record, f, ensure_ascii=False)
                os.replace(tmp, target)
            except Exception:
                pass

        def load_prev(target):
            if os.path.isfile(target):
                try:
                    with open(target, "r", encoding="utf-8") as pf:
                        return json.load(pf) or {}
                except Exception:
                    return {}
            return {}

        def build_env_record(anc, prev, base_fields):
            term_program = os.environ.get("TERM_PROGRAM") or ("tmux" if anc["inTmux"] else None)
            cf_bundle = os.environ.get("__CFBundleIdentifier")
            bundle_id = cf_bundle or anc["hostBundleId"] or (None if anc["hostAppPath"] else TERM_BUNDLE_MAP.get(term_program or ""))
            tmux_env = os.environ.get("TMUX") or ""
            tmux_socket = tmux_env.split(",", 1)[0] if tmux_env else None
            rec = {
                "agent": "agy",
                "name": "Antigravity (agy)",
                "pid": anc["pid"] or prev.get("pid"),
                "hostPid": anc["hostPid"] or prev.get("hostPid"),
                "hostBundleId": bundle_id or prev.get("hostBundleId"),
                "hostAppPath": anc["hostAppPath"] or prev.get("hostAppPath"),
                "tty": anc["tty"] or prev.get("tty"),
                "tmuxPane": os.environ.get("TMUX_PANE") or prev.get("tmuxPane"),
                "tmuxSocket": tmux_socket or prev.get("tmuxSocket"),
                "termProgram": term_program or prev.get("termProgram"),
                "termSessionId": os.environ.get("ITERM_SESSION_ID") or os.environ.get("TERM_SESSION_ID") or prev.get("termSessionId"),
                "weztermPane": os.environ.get("WEZTERM_PANE") or prev.get("weztermPane"),
                "weztermSocket": os.environ.get("WEZTERM_UNIX_SOCKET") or prev.get("weztermSocket"),
                "kittyWindowId": os.environ.get("KITTY_WINDOW_ID") or prev.get("kittyWindowId"),
                "kittyListenOn": os.environ.get("KITTY_LISTEN_ON") or prev.get("kittyListenOn"),
                "warpFocusURL": os.environ.get("WARP_FOCUS_URL") or prev.get("warpFocusURL"),
                "cmuxWorkspaceId": os.environ.get("CMUX_WORKSPACE_ID") or prev.get("cmuxWorkspaceId"),
                "cmuxSurfaceId": os.environ.get("CMUX_SURFACE_ID") or prev.get("cmuxSurfaceId"),
                "cmuxSocketPath": os.environ.get("CMUX_SOCKET_PATH") or prev.get("cmuxSocketPath"),
                "source": "hook",
            }
            rec.update(base_fields)
            return rec

        def handle_cli_title(payload, raw):
            anc = inspect_ancestors()
            raw_conv = payload.get("conversation_id") or payload.get("session_id") or ""
            pid_key = f"pid-{anc['pid'] or os.getppid()}"
            conv_id = raw_conv if raw_conv else pid_key
            safe_id = "".join(c if c.isalnum() or c in "-_" else "_" for c in str(conv_id))
            target = os.path.join(STATUS_DIR, f"agy-{safe_id}.json")

            if raw_conv:
                safe_pid_key = "".join(c if c.isalnum() or c in "-_" else "_" for c in pid_key)
                placeholder = os.path.join(STATUS_DIR, f"agy-{safe_pid_key}.json")
                if placeholder != target and os.path.isfile(placeholder):
                    try:
                        os.remove(placeholder)
                    except Exception:
                        pass

            prev = load_prev(target)
            agent_state = payload.get("agent_state") or ""
            confirm_pending = bool(payload.get("tool_confirmation_pending"))
            pending_tool = prev.get("pendingTool")
            pending_detail = prev.get("pendingDetail")

            if confirm_pending:
                state = "waiting"
                if pending_tool == "run_command" and pending_detail:
                    summary = f"等待确认执行：{pending_detail}"
                elif pending_detail:
                    summary = f"等待确认 {pending_tool or '操作'}：{pending_detail}"
                elif pending_tool:
                    summary = f"等待确认调用 {pending_tool}"
                else:
                    summary = "等待你确认命令或权限"
            elif agent_state == "reviewing":
                state = "waiting"
                summary = "等待你审阅计划或变更"
            elif agent_state == "authenticating":
                state = "waiting"
                summary = "等待登录认证"
            elif pending_tool == "ask_question" and agent_state in ("tool_use", "working"):
                state = "waiting"
                summary = prev.get("summary") or "等待你回答问题"
            elif agent_state == "error":
                state = "error"
                summary = prev.get("summary") if prev.get("state") == "error" else "运行出错"
                pending_tool, pending_detail = None, None
            elif agent_state in ("working", "tool_use", "initializing"):
                state = "running"
                if prev.get("state") == "waiting":
                    if pending_detail:
                        summary = f"正在执行：{pending_detail}"
                    elif pending_tool:
                        summary = f"调用 {pending_tool}"
                    else:
                        summary = "继续执行中…"
                else:
                    summary = prev.get("summary") if (prev.get("state") == "running" and prev.get("summary")) else ("调用工具中…" if agent_state == "tool_use" else "思考中…")
            else:
                pending_tool, pending_detail = None, None
                if prev.get("state") == "error":
                    state = "error"
                    summary = prev.get("summary") or "运行出错"
                elif raw_conv and prev.get("state") in ("running", "waiting", "done"):
                    state = "done"
                    summary = "任务已完成"
                else:
                    state = "idle"
                    summary = "会话已启动"

            ws_obj = payload.get("workspace") if isinstance(payload.get("workspace"), dict) else {}
            cwd = ws_obj.get("project_dir") or ws_obj.get("current_dir") or payload.get("cwd") or prev.get("cwd")
            model_obj = payload.get("model") if isinstance(payload.get("model"), dict) else {}
            model_name = model_obj.get("display_name") or model_obj.get("id") or prev.get("modelName")
            transcript_path = payload.get("transcript_path") or prev.get("transcriptPath")
            title = clean_text(payload.get("conversation_title"), 36) or prev.get("conversationTitle")

            same_quiet = state in ("idle", "done") and prev.get("state") == state and prev.get("summary") == summary
            updated_at = prev.get("updatedAt", time.time()) if same_quiet else time.time()

            record = build_env_record(anc, prev, {
                "id": f"agy-{safe_id}",
                "state": state,
                "summary": summary,
                "cwd": cwd,
                "modelName": model_name,
                "transcriptPath": transcript_path,
                "conversationId": str(raw_conv) if raw_conv else prev.get("conversationId"),
                "conversationTitle": title,
                "surface": detect_surface(transcript_path) or prev.get("surface") or "antigravity-cli",
                "pendingTool": pending_tool,
                "pendingDetail": pending_detail,
                "tuiTracked": True,
                "updatedAt": updated_at,
            })
            write_record(target, record)

            if os.path.isfile(PREV_TITLE_BACKUP):
                try:
                    with open(PREV_TITLE_BACKUP, "r", encoding="utf-8") as bf:
                        prev_cfg = json.load(bf) or {}
                    prev_cmd = prev_cfg.get("command")
                    if isinstance(prev_cmd, str) and prev_cmd.strip() and "agy-status.py" not in prev_cmd:
                        proc = subprocess.run(prev_cmd, input=raw, shell=True, text=True, capture_output=True, timeout=3)
                        if proc.returncode == 0 and proc.stdout.strip():
                            sys.stdout.write(proc.stdout.splitlines()[0].strip() + "\n")
                            return
                except Exception:
                    pass

            folder = os.path.basename((cwd or "").rstrip("/")) or "agy"
            badge = "⚠ " if state in ("waiting", "error") else ("● " if state == "running" else "")
            sys.stdout.write(f"{badge}agy · {title or folder}\n")

        def handle_hook(payload):
            event_name = payload.get("hookEventName") or ""
            anc = inspect_ancestors()
            raw_conv = payload.get("rootConversationId") or payload.get("conversationId")
            conv_id = raw_conv or f"pid-{anc['pid'] or os.getppid()}"
            safe_id = "".join(c if c.isalnum() or c in "-_" else "_" for c in str(conv_id))
            state, summary, pending_tool, pending_detail = classify_hook(event_name, payload)
            cwd = payload.get("cwd") or ((payload.get("workspacePaths") or [None])[0])
            transcript_path = payload.get("transcriptPath")
            target = os.path.join(STATUS_DIR, f"agy-{safe_id}.json")
            prev = load_prev(target)
            title = clean_text(payload.get("lastUserInput"), 36) or prev.get("conversationTitle")

            record = build_env_record(anc, prev, {
                "id": f"agy-{safe_id}",
                "state": state,
                "summary": summary,
                "cwd": cwd or prev.get("cwd"),
                "modelName": payload.get("modelName") or prev.get("modelName"),
                "transcriptPath": transcript_path or prev.get("transcriptPath"),
                "conversationId": str(raw_conv) if raw_conv else prev.get("conversationId"),
                "conversationTitle": title,
                "surface": detect_surface(transcript_path) or prev.get("surface"),
                "pendingTool": pending_tool,
                "pendingDetail": pending_detail,
                "tuiTracked": prev.get("tuiTracked"),
                "updatedAt": time.time(),
            })
            write_record(target, record)

            if event_name == "Stop":
                sys.stdout.write(json.dumps({"decision": "allow"}))
            else:
                sys.stdout.write("{}")

        def main():
            try:
                raw = sys.stdin.read()
                payload = json.loads(raw) if raw.strip() else {}
            except Exception:
                raw = ""
                payload = {}

            if "--cli-title" in sys.argv:
                handle_cli_title(payload, raw)
            else:
                handle_hook(payload)

        if __name__ == "__main__":
            main()
        """
    }
}

struct AgyAgentProvider: AgentProvider {
    let id = "agy"
    let displayName = "Antigravity (agy)"
    let shortLabel = "agy"
    let symbol = "sparkles"
    let processNames: Set<String> = ["agy", "antigravity-cli", "agy-darwin-arm64", "agy-darwin-x64"]
    let appSearchHints = ["antigravity"]
    let integrationSummary = "写入 ~/.gemini/config/hooks.json 与 CLI 状态监听（支持命令确认弹窗实时感知）。"

    func isInstalled() -> Bool {
        AgyHookInstaller.isInstalled()
    }

    func install(statusDir: URL) throws {
        try AgyHookInstaller.install(statusDir: statusDir)
    }

    func uninstall() throws {
        try AgyHookInstaller.uninstall()
    }

    func syncIfInstalled(statusDir: URL) {
        AgyHookInstaller.syncScriptIfInstalled(statusDir: statusDir)
    }
}

// MARK: - Pi Coding Agent (pi) Provider

enum PiExtensionInstaller {
    static var defaultExtensionURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".pi/agent/extensions/clothesdock-status.js")
    }

    static func isInstalled(extensionURL: URL = defaultExtensionURL) -> Bool {
        FileManager.default.fileExists(atPath: extensionURL.path)
    }

    static func install(extensionURL: URL = defaultExtensionURL, statusDir: URL = AgentPaths.defaultStatusDir) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: statusDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: extensionURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let content = extensionScript(statusDir: statusDir)
        try content.write(to: extensionURL, atomically: true, encoding: .utf8)
    }

    static func uninstall(extensionURL: URL = defaultExtensionURL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: extensionURL.path) {
            try fm.removeItem(at: extensionURL)
        }
    }

    static func syncIfInstalled(extensionURL: URL = defaultExtensionURL, statusDir: URL = AgentPaths.defaultStatusDir) {
        guard isInstalled(extensionURL: extensionURL) else { return }
        let desired = extensionScript(statusDir: statusDir)
        if (try? String(contentsOf: extensionURL, encoding: .utf8)) != desired {
            try? desired.write(to: extensionURL, atomically: true, encoding: .utf8)
        }
    }

    static func extensionScript(statusDir: URL) -> String {
        let escapedDir = statusDir.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return """
        import fs from "node:fs";
        import path from "node:path";
        import { execFileSync } from "node:child_process";

        const STATUS_DIR = "\(escapedDir)";

        const TERM_BUNDLE_MAP = {
          Apple_Terminal: "com.apple.Terminal",
          "iTerm.app": "com.googlecode.iterm2",
          ghostty: "com.mitchellh.ghostty",
          Ghostty: "com.mitchellh.ghostty",
          WezTerm: "com.github.wez.wezterm",
          WarpTerminal: "dev.warp.Warp-Stable",
          kitty: "net.kovidgoyal.kitty",
        };

        function extractAppPath(rawPath) {
          if (!rawPath || typeof rawPath !== "string") return null;
          const idx = rawPath.indexOf(".app/");
          if (idx === -1) return null;
          const candidate = rawPath.slice(0, idx + 4);
          return fs.existsSync(candidate) ? candidate : null;
        }

        function inspectAncestors() {
          let hostAppPath = null;
          let hostPid = null;
          let tty = null;
          let cur = process.pid;
          for (let i = 0; i < 16; i++) {
            if (!cur || cur <= 1) break;
            try {
              const out = execFileSync("/bin/ps", ["-o", "ppid=,tty=,comm=", "-p", String(cur)], {
                encoding: "utf8",
                stdio: ["ignore", "pipe", "ignore"],
                timeout: 1000,
              }).trim();
              if (!out) break;
              const match = out.match(/^(\\d+)\\s+(\\S+)\\s+(.*)$/);
              if (!match) break;
              const ppid = Number(match[1]);
              const rawTty = match[2];
              const comm = match[3].trim();
              if (!tty && rawTty && rawTty !== "??" && rawTty !== "-") {
                tty = rawTty.startsWith("/dev/") ? rawTty : `/dev/${rawTty}`;
              }
              const candidate = extractAppPath(comm);
              if (candidate) {
                if (!hostAppPath) {
                  hostAppPath = candidate;
                  hostPid = cur;
                } else if (hostAppPath === candidate) {
                  hostPid = cur;
                }
              }
              if (ppid <= 1 || ppid === cur) break;
              cur = ppid;
            } catch {
              break;
            }
          }
          if (!hostAppPath) {
            for (const key of ["VSCODE_GIT_ASKPASS_NODE", "VSCODE_GIT_ASKPASS_MAIN"]) {
              const candidate = extractAppPath(process.env[key]);
              if (candidate) {
                hostAppPath = candidate;
                break;
              }
            }
          }
          return { hostAppPath, hostPid, tty };
        }

        function cleanText(val, limit = 42) {
          if (typeof val !== "string") return null;
          const text = val.trim().replace(/\\s+/g, " ");
          if (!text) return null;
          return text.length <= limit ? text : `${text.slice(0, limit)}…`;
        }

        function extractModelName(ctx) {
          const model = ctx?.model;
          if (!model) return null;
          if (typeof model === "string") return model;
          return model.id || model.name || null;
        }

        function extractRawSessionId(ctx) {
          return (
            ctx?.sessionManager?.getSessionId?.() ||
            ctx?.sessionManager?.sessionId ||
            ctx?.sessionId ||
            `pid-${process.pid}`
          );
        }

        export default function clothesDockStatusExtension(pi) {
          const anc = inspectAncestors();
          const termProgram = process.env.TERM_PROGRAM || null;
          const cfBundle = process.env.__CFBundleIdentifier || null;
          const hostBundleId =
            cfBundle || (anc.hostAppPath ? null : TERM_BUNDLE_MAP[termProgram || ""] || null);
          const tmuxEnv = process.env.TMUX || "";
          const tmuxSocket = tmuxEnv ? tmuxEnv.split(",", 1)[0] : null;
          let currentFile = null;
          let latestTitle = null;

          const writeStatus = (state, summary, ctx, titleCandidate = null) => {
            try {
              if (titleCandidate) latestTitle = titleCandidate;
              const sessionName = cleanText(ctx?.sessionManager?.getSessionName?.(), 36);
              const rawId = extractRawSessionId(ctx);
              const sessionId = String(rawId).replace(/[^a-zA-Z0-9_-]/g, "_");
              const target = path.join(STATUS_DIR, `pi-${sessionId}.json`);
              currentFile = target;
              const record = {
                id: `pi-${sessionId}`,
                agent: "pi",
                name: "Pi Agent (pi)",
                state,
                summary,
                cwd: ctx?.cwd || process.cwd(),
                modelName: extractModelName(ctx),
                pid: process.pid,
                hostPid: anc.hostPid,
                hostBundleId,
                hostAppPath: anc.hostAppPath,
                tty: anc.tty,
                tmuxPane: process.env.TMUX_PANE || null,
                tmuxSocket,
                termProgram,
                termSessionId: process.env.ITERM_SESSION_ID || process.env.TERM_SESSION_ID || null,
                weztermPane: process.env.WEZTERM_PANE || null,
                weztermSocket: process.env.WEZTERM_UNIX_SOCKET || null,
                kittyWindowId: process.env.KITTY_WINDOW_ID || null,
                kittyListenOn: process.env.KITTY_LISTEN_ON || null,
                warpFocusURL: process.env.WARP_FOCUS_URL || null,
                cmuxWorkspaceId: process.env.CMUX_WORKSPACE_ID || null,
                cmuxSurfaceId: process.env.CMUX_SURFACE_ID || null,
                cmuxSocketPath: process.env.CMUX_SOCKET_PATH || null,
                conversationId: String(rawId),
                conversationTitle: sessionName || latestTitle,
                updatedAt: Date.now() / 1000,
                source: "hook",
              };
              fs.mkdirSync(STATUS_DIR, { recursive: true });
              const tmp = `${target}.${process.pid}.tmp`;
              fs.writeFileSync(tmp, JSON.stringify(record), "utf8");
              fs.renameSync(tmp, target);
            } catch {
              // Never interfere with Pi execution.
            }
          };

          const cleanupStatus = () => {
            if (!currentFile) return;
            try {
              fs.unlinkSync(currentFile);
            } catch {
              // Ignore missing file.
            }
          };

          const safeOn = (eventName, handler) => {
            try {
              pi.on(eventName, handler);
            } catch {
              // Ignore unsupported events across Pi versions.
            }
          };

          safeOn("session_start", (_event, ctx) => {
            writeStatus("idle", "会话已启动", ctx);
          });

          safeOn("before_agent_start", (event, ctx) => {
            const prompt = cleanText(event?.prompt || event?.text, 36);
            writeStatus("running", prompt ? `思考中：${prompt}` : "思考中…", ctx, prompt);
          });

          safeOn("agent_start", (_event, ctx) => {
            writeStatus("running", "开始执行任务…", ctx);
          });

          safeOn("turn_start", (_event, ctx) => {
            writeStatus("running", "模型思考中…", ctx);
          });

          safeOn("tool_execution_start", (event, ctx) => {
            const tool = event?.toolName || event?.name || "tool";
            writeStatus("running", `调用 ${tool}`, ctx);
          });

          safeOn("tool_call", (event, ctx) => {
            const tool = event?.toolName || event?.name || "tool";
            writeStatus("running", `调用 ${tool}`, ctx);
          });

          safeOn("tool_result", (event, ctx) => {
            const tool = event?.toolName || event?.name || "tool";
            if (event?.isError) {
              writeStatus("running", `${tool} 执行报错`, ctx);
            } else {
              writeStatus("running", `已完成 ${tool}`, ctx);
            }
          });

          safeOn("ui_prompt_start", (_event, ctx) => {
            writeStatus("waiting", "等待你确认或输入", ctx);
          });

          safeOn("ui_prompt_end", (_event, ctx) => {
            writeStatus("running", "继续执行中…", ctx);
          });

          safeOn("agent_end", (event, ctx) => {
            if (event?.error) {
              writeStatus("error", cleanText(String(event.error)) || "运行出错", ctx);
            } else {
              writeStatus("done", "任务已完成", ctx);
            }
          });

          safeOn("agent_settled", (_event, ctx) => {
            writeStatus("done", "任务已完成", ctx);
          });

          safeOn("session_shutdown", () => {
            cleanupStatus();
          });
        }
        """
    }
}

struct PiAgentProvider: AgentProvider {
    let id = "pi"
    let displayName = "Pi Agent (pi)"
    let shortLabel = "pi"
    let symbol = "terminal"
    let processNames: Set<String> = ["pi"]
    let appSearchHints: [String] = []
    let integrationSummary = "写入 ~/.pi/agent/extensions/clothesdock-status.js（全局自动加载，支持 /reload）。"

    func isInstalled() -> Bool {
        PiExtensionInstaller.isInstalled()
    }

    func install(statusDir: URL) throws {
        try PiExtensionInstaller.install(statusDir: statusDir)
    }

    func uninstall() throws {
        try PiExtensionInstaller.uninstall()
    }

    func syncIfInstalled(statusDir: URL) {
        PiExtensionInstaller.syncIfInstalled(statusDir: statusDir)
    }
}

// MARK: - Generic Process Discovery & Kernel-Level Live Enrichment

enum LocalProcessScanner {
    private static let termBundleMap: [String: String] = [
        "Apple_Terminal": "com.apple.Terminal",
        "iTerm.app": "com.googlecode.iterm2",
        "ghostty": "com.mitchellh.ghostty",
        "Ghostty": "com.mitchellh.ghostty",
        "WezTerm": "com.github.wez.wezterm",
        "WarpTerminal": "dev.warp.Warp-Stable",
        "kitty": "net.kovidgoyal.kitty"
    ]

    private static let interactiveShells: Set<String> = ["zsh", "-zsh", "bash", "-bash", "fish", "-fish", "nu"]
    private static let wrapperRuntimes: Set<String> = ["node", "bun", "deno", "python", "python3"]

    struct AncestorInfo: Equatable {
        var hostAppPath: String?
        var hostBundleId: String?
        var hostPid: Int32?
        var tty: String?
        var inTmux = false
        var env: [String: String] = [:]
    }

    static func allUserPids() -> [pid_t] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let bytes = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard bytes > 0 else { return [] }
        let actualCount = Int(bytes) / MemoryLayout<pid_t>.size
        let selfPid = ProcessInfo.processInfo.processIdentifier
        let uid = getuid()
        var result: [pid_t] = []
        result.reserveCapacity(actualCount)
        for index in 0..<actualCount {
            let pid = pids[index]
            guard pid > 1, pid != selfPid else { continue }
            if let info = bsdInfo(for: pid), info.pbi_uid == uid {
                result.append(pid)
            }
        }
        return result
    }

    static func scanProcesses(providers: [any AgentProvider], now: Date = Date()) -> [AgentSession] {
        var lookup: [String: any AgentProvider] = [:]
        for provider in providers {
            for processName in provider.processNames {
                lookup[processName.lowercased()] = provider
            }
        }
        guard !lookup.isEmpty else { return [] }

        var results: [AgentSession] = []
        for pid in allUserPids() {
            guard let path = executablePath(for: pid) else { continue }
            let base = URL(fileURLWithPath: path).lastPathComponent.lowercased()
            var matchedProvider = lookup[base]

            // Also match Node/wrapper-based CLIs (e.g. `node .../agy` or `node .../pi`) only when attached to a TTY.
            if matchedProvider == nil, wrapperRuntimes.contains(base), controllingTTY(for: pid) != nil,
               let (args, _) = processArgsAndEnv(for: pid) {
                for arg in args.prefix(3) {
                    let argBase = URL(fileURLWithPath: arg).lastPathComponent.lowercased()
                    if let p = lookup[argBase] {
                        matchedProvider = p
                        break
                    }
                }
            }

            guard let provider = matchedProvider else { continue }
            // Ignore background daemons without a TTY or GUI app parent during fallback process scanning.
            let anc = inspectAncestors(startingAt: pid)
            guard anc.tty != nil || anc.hostAppPath != nil || anc.hostBundleId != nil || anc.inTmux else { continue }

            let cwd = workingDirectory(for: pid)
            let startSec = bsdInfo(for: pid)?.pbi_start_tvsec ?? 0
            let startedAt = startSec > 0 ? Date(timeIntervalSince1970: TimeInterval(startSec)) : now
            var session = AgentSession(
                id: "\(provider.id)-proc-\(pid)",
                agent: provider.id,
                name: provider.displayName,
                state: .running,
                summary: "本地 \(provider.shortLabel) 进程运行中",
                cwd: cwd,
                modelName: nil,
                pid: pid,
                updatedAt: startedAt,
                source: "process"
            )
            applyAncestorInfo(anc, to: &session)
            results.append(session)
        }
        return results
    }

    static func enrich(_ session: AgentSession) -> AgentSession {
        var updated = session
        if updated.surface == nil {
            updated.surface = AgentNavigator.detectAntigravitySurface(transcriptPath: updated.transcriptPath)
        }

        if let pid = updated.pid, isProcessAlive(pid) {
            let anc = inspectAncestors(startingAt: pid)
            applyAncestorInfo(anc, to: &updated)
        }

        // If `session.pid` was a short-lived hook shell wrapper (now dead) or a detached background daemon (ppid == 1, no TTY/app),
        // locate the live agent or interactive terminal shell in the same working directory to recover the exact terminal tab!
        let lacksTarget = (updated.tty ?? "").isEmpty && (updated.hostAppPath ?? "").isEmpty && (updated.hostBundleId ?? "").isEmpty && (updated.tmuxPane ?? "").isEmpty
        if lacksTarget, let recoveredPid = findLiveTerminalProcess(agent: updated.agent, cwd: updated.cwd) {
            if updated.pid == nil || !isProcessAlive(updated.pid ?? 0) {
                updated.pid = recoveredPid
            }
            let anc = inspectAncestors(startingAt: recoveredPid)
            applyAncestorInfo(anc, to: &updated)
        }

        return updated
    }

    private static func applyAncestorInfo(_ anc: AncestorInfo, to session: inout AgentSession) {
        if (session.tty ?? "").isEmpty, let tty = anc.tty {
            session.tty = tty
        }
        if (session.hostAppPath ?? "").isEmpty, let hostAppPath = anc.hostAppPath {
            session.hostAppPath = hostAppPath
            if let resolvedBundle = Bundle(url: URL(fileURLWithPath: hostAppPath))?.bundleIdentifier {
                session.hostBundleId = resolvedBundle
            }
        }
        if session.hostPid == nil, let hostPid = anc.hostPid {
            session.hostPid = hostPid
        }

        let env = anc.env
        if (session.tmuxPane ?? "").isEmpty, let pane = nonEmpty(env["TMUX_PANE"]) {
            session.tmuxPane = pane
        }
        if (session.tmuxSocket ?? "").isEmpty, let rawTmux = nonEmpty(env["TMUX"]) {
            session.tmuxSocket = String(rawTmux.split(separator: ",", maxSplits: 1).first ?? "")
        }
        if (session.termProgram ?? "").isEmpty {
            session.termProgram = nonEmpty(env["TERM_PROGRAM"]) ?? (anc.inTmux ? "tmux" : nil)
        }
        if (session.termSessionId ?? "").isEmpty {
            session.termSessionId = nonEmpty(env["ITERM_SESSION_ID"]) ?? nonEmpty(env["TERM_SESSION_ID"])
        }
        if (session.weztermPane ?? "").isEmpty {
            session.weztermPane = nonEmpty(env["WEZTERM_PANE"])
        }
        if (session.weztermSocket ?? "").isEmpty {
            session.weztermSocket = nonEmpty(env["WEZTERM_UNIX_SOCKET"])
        }
        if (session.kittyWindowId ?? "").isEmpty {
            session.kittyWindowId = nonEmpty(env["KITTY_WINDOW_ID"])
        }
        if (session.kittyListenOn ?? "").isEmpty {
            session.kittyListenOn = nonEmpty(env["KITTY_LISTEN_ON"])
        }
        if (session.warpFocusURL ?? "").isEmpty {
            session.warpFocusURL = nonEmpty(env["WARP_FOCUS_URL"])
        }
        if (session.cmuxWorkspaceId ?? "").isEmpty {
            session.cmuxWorkspaceId = nonEmpty(env["CMUX_WORKSPACE_ID"])
        }
        if (session.cmuxSurfaceId ?? "").isEmpty {
            session.cmuxSurfaceId = nonEmpty(env["CMUX_SURFACE_ID"])
        }
        if (session.cmuxSocketPath ?? "").isEmpty {
            session.cmuxSocketPath = nonEmpty(env["CMUX_SOCKET_PATH"])
        }

        if (session.hostAppPath ?? "").isEmpty {
            for key in ["VSCODE_GIT_ASKPASS_NODE", "VSCODE_GIT_ASKPASS_MAIN"] {
                if let val = env[key],
                   let outerApp = AgentNavigator.extractOutermostAppPath(from: val),
                   FileManager.default.fileExists(atPath: outerApp) {
                    session.hostAppPath = outerApp
                    session.hostBundleId = Bundle(url: URL(fileURLWithPath: outerApp))?.bundleIdentifier
                    break
                }
            }
        }

        if (session.hostBundleId ?? "").isEmpty {
            if let ancBundle = anc.hostBundleId {
                session.hostBundleId = ancBundle
            } else if let cfBundle = nonEmpty(env["__CFBundleIdentifier"]) {
                session.hostBundleId = cfBundle
            } else if (session.hostAppPath ?? "").isEmpty,
                      let tp = session.termProgram,
                      let mapped = termBundleMap[tp] {
                session.hostBundleId = mapped
            }
        }
    }

    private static func findLiveTerminalProcess(agent: String, cwd: String?) -> pid_t? {
        let targetCwd = standardizedPath(cwd)
        let agentNeedle = agent.lowercased()
        var singleAgentCandidate: pid_t?
        var agentCandidateCount = 0
        var shellMatchInCwd: pid_t?

        for pid in allUserPids() {
            guard controllingTTY(for: pid) != nil else { continue }
            guard let exe = executablePath(for: pid) else { continue }
            let base = URL(fileURLWithPath: exe).lastPathComponent.lowercased()
            let procCwd = standardizedPath(workingDirectory(for: pid))
            let sameCwd = !targetCwd.isEmpty && procCwd == targetCwd

            var isAgentProcess = base == agentNeedle || base.hasPrefix("\(agentNeedle)-") || (agentNeedle == "agy" && base.contains("antigravity"))
            if !isAgentProcess, wrapperRuntimes.contains(base), let (args, _) = processArgsAndEnv(for: pid) {
                isAgentProcess = args.prefix(3).contains { arg in
                    let b = URL(fileURLWithPath: arg).lastPathComponent.lowercased()
                    return b == agentNeedle || (agentNeedle == "agy" && b.contains("antigravity"))
                }
            }

            if isAgentProcess {
                if sameCwd { return pid }
                singleAgentCandidate = pid
                agentCandidateCount += 1
            } else if sameCwd, shellMatchInCwd == nil, interactiveShells.contains(base) {
                shellMatchInCwd = pid
            }
        }

        if let shellMatchInCwd {
            return shellMatchInCwd
        }
        if agentCandidateCount == 1 {
            return singleAgentCandidate
        }
        return nil
    }

    static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    /// Checks whether an agent PID currently has a live tool child subprocess (such as a running shell command)
    /// spawned at or after `since`. When `run_command` fired `PreToolUse` >1.2s ago without `PostToolUse` and
    /// has zero tool subprocesses, the agent is waiting on the user's permission prompt (`Run this command?`).
    static func hasActiveToolSubprocess(rootPid: Int32, since: Date) -> Bool {
        guard rootPid > 1 else { return false }
        let allPids = allUserPids()
        var childrenByParent: [pid_t: [pid_t]] = [:]
        for pid in allPids {
            if let ppid = parentPid(of: pid), ppid > 1 {
                childrenByParent[ppid, default: []].append(pid)
            }
        }
        let minStartSec = max(0, Int64(since.timeIntervalSince1970) - 2)
        var queue: [pid_t] = childrenByParent[rootPid] ?? []
        var visited = Set<pid_t>([rootPid])

        while !queue.isEmpty {
            let child = queue.removeFirst()
            guard visited.insert(child).inserted else { continue }
            if let grandChildren = childrenByParent[child] {
                queue.append(contentsOf: grandChildren)
            }
            guard let exe = executablePath(for: child) else { continue }
            let base = URL(fileURLWithPath: exe).lastPathComponent.lowercased()
            // Nested agent binaries (e.g. launcher `agy` -> worker `agy`) are part of the agent runtime, not a spawned command.
            if base.contains("agy") || base.contains("antigravity") || base.hasPrefix("language_server_macos") {
                continue
            }
            // Ignore our own short-lived status hook runner.
            if (base == "python3" || base == "python" || base == "sh"),
               let (args, _) = processArgsAndEnv(for: child),
               args.contains(where: { $0.contains("agy-status.py") }) {
                continue
            }
            let startSec = Int64(bsdInfo(for: child)?.pbi_start_tvsec ?? 0)
            if startSec == 0 || startSec >= minStartSec {
                return true
            }
        }
        return false
    }

    static func inspectAncestors(startingAt pid: Int32) -> AncestorInfo {
        var info = AncestorInfo()
        var current = pid
        for depth in 0..<18 {
            guard current > 1 else { break }
            if info.tty == nil, let tty = controllingTTY(for: current) {
                info.tty = tty
            }
            if let exe = executablePath(for: current) {
                let base = URL(fileURLWithPath: exe).lastPathComponent.lowercased()
                if base == "tmux" || base.hasPrefix("tmux:") {
                    info.inTmux = true
                }
                if base.hasPrefix("itermserver") && info.hostBundleId == nil {
                    info.hostBundleId = "com.googlecode.iterm2"
                }
                if let outerApp = AgentNavigator.extractOutermostAppPath(from: exe),
                   FileManager.default.fileExists(atPath: outerApp) {
                    if info.hostAppPath == nil {
                        info.hostAppPath = outerApp
                        info.hostPid = current
                        info.hostBundleId = Bundle(url: URL(fileURLWithPath: outerApp))?.bundleIdentifier
                    } else if info.hostAppPath == outerApp {
                        info.hostPid = current
                    }
                }
                // Harvest terminal environment variables from the target process and its parent shell(s) via KERN_PROCARGS2.
                if depth <= 4 || interactiveShells.contains(base) {
                    if let (_, procEnv) = processArgsAndEnv(for: current) {
                        for (k, v) in procEnv where info.env[k] == nil && !v.isEmpty {
                            info.env[k] = v
                        }
                    }
                }
            }
            if let running = NSRunningApplication(processIdentifier: current), running.activationPolicy == .regular {
                if info.hostAppPath == nil, let url = running.bundleURL {
                    info.hostAppPath = url.path
                }
                if info.hostBundleId == nil {
                    info.hostBundleId = running.bundleIdentifier
                }
                info.hostPid = current
            }
            guard let parent = parentPid(of: current), parent > 1, parent != current else { break }
            current = parent
        }
        return info
    }

    static func findHostAppBundleId(startingAt pid: Int32) -> String? {
        inspectAncestors(startingAt: pid).hostBundleId
    }

    static func processArgsAndEnv(for pid: pid_t) -> (args: [String], env: [String: String])? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: Int = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size <= 1_048_576 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return nil }

        let argc: Int32 = buffer.withUnsafeBytes { raw in
            raw.loadUnaligned(as: Int32.self)
        }
        guard argc >= 0 else { return nil }

        var index = 4
        // Skip saved exec_path and trailing NUL padding.
        while index < size && buffer[index] != 0 { index += 1 }
        while index < size && buffer[index] == 0 { index += 1 }

        var args: [String] = []
        var env: [String: String] = [:]

        while index < size && args.count < Int(argc) {
            let start = index
            while index < size && buffer[index] != 0 { index += 1 }
            if let str = String(bytes: buffer[start..<index], encoding: .utf8) {
                args.append(str)
            }
            index += 1
        }

        while index < size {
            while index < size && buffer[index] == 0 { index += 1 }
            if index >= size { break }
            let start = index
            while index < size && buffer[index] != 0 { index += 1 }
            if index > start, let entry = String(bytes: buffer[start..<index], encoding: .utf8),
               let eq = entry.firstIndex(of: "=") {
                let key = String(entry[..<eq])
                let val = String(entry[entry.index(after: eq)...])
                if !key.isEmpty {
                    env[key] = val
                }
            }
            index += 1
        }

        return (args, env)
    }

    private static func bsdInfo(for pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let result = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard result == size else { return nil }
        return info
    }

    private static func executablePath(for pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    private static func workingDirectory(for pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let result = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size)
        guard result == size else { return nil }
        return withUnsafePointer(to: &info.pvi_cdir.vip_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    private static func controllingTTY(for pid: pid_t) -> String? {
        guard let info = bsdInfo(for: pid) else { return nil }
        let tdev = Int32(bitPattern: info.e_tdev)
        guard tdev != 0, tdev != -1 else { return nil }
        guard let rawName = devname(dev_t(tdev), S_IFCHR) else { return nil }
        let name = String(cString: rawName)
        guard !name.isEmpty, name != "??" else { return nil }
        return name.hasPrefix("/dev/") ? name : "/dev/\(name)"
    }

    private static func parentPid(of pid: pid_t) -> pid_t? {
        guard let info = bsdInfo(for: pid) else { return nil }
        return pid_t(info.pbi_ppid)
    }

    private static func standardizedPath(_ raw: String?) -> String {
        guard let trimmed = nonEmpty(raw) else { return "" }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.path
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

enum AgentSessionMerger {
    static let doneRetention: TimeInterval = 300
    static let activeStaleThreshold: TimeInterval = 180

    static func loadFromDirectory(_ directory: URL) -> [AgentSession] {
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        var sessions: [AgentSession] = []
        for url in urls where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let session = try? decoder.decode(AgentSession.self, from: data) else { continue }
            sessions.append(session)
        }
        return sessions
    }

    static func merge(
        hookSessions: [AgentSession],
        processSessions: [AgentSession],
        dismissedIds: Set<String> = [],
        now: Date = Date(),
        isAlive: (Int32) -> Bool = LocalProcessScanner.isProcessAlive,
        hasToolSubprocess: (Int32, Date) -> Bool = LocalProcessScanner.hasActiveToolSubprocess
    ) -> [AgentSession] {
        var merged: [AgentSession] = []
        var hookPids = Set<Int32>()

        for rawSession in hookSessions {
            var session = rawSession
            let age = now.timeIntervalSince(session.updatedAt)
            var pidAlive = false
            if let pid = session.pid {
                pidAlive = isAlive(pid)
                if pidAlive {
                    hookPids.insert(pid)
                }
            }
            let matchingProc = session.cwd.flatMap { cwd in
                processSessions.first { $0.agent == session.agent && $0.cwd == cwd }
            }
            if let procPid = matchingProc?.pid {
                hookPids.insert(procPid)
            }

            if dismissedIds.contains(session.id) { continue }
            if session.pid != nil && !pidAlive && (session.state == .running || session.state == .waiting || session.state == .idle) {
                continue
            }
            if (session.state == .done || session.state == .error || session.state == .idle) && age > doneRetention {
                continue
            }
            if (session.state == .running || session.state == .waiting) && session.pid == nil && age > activeStaleThreshold {
                continue
            }

            // Borrow missing tty/hostAppPath from an exact-cwd matching process session first before broader fallback enrichment.
            if ((session.tty ?? "").isEmpty || (session.hostAppPath ?? "").isEmpty), let matchingProc {
                if (session.tty ?? "").isEmpty { session.tty = matchingProc.tty }
                if (session.hostAppPath ?? "").isEmpty { session.hostAppPath = matchingProc.hostAppPath }
                if (session.hostBundleId ?? "").isEmpty { session.hostBundleId = matchingProc.hostBundleId }
                if session.hostPid == nil { session.hostPid = matchingProc.hostPid }
            }
            session = LocalProcessScanner.enrich(session)
            if let enrichedPid = session.pid, isAlive(enrichedPid) {
                hookPids.insert(enrichedPid)
            }
            inferBlockedPermissionWait(&session, age: age, hasToolSubprocess: hasToolSubprocess)
            merged.append(session)
        }

        for proc in processSessions {
            if dismissedIds.contains(proc.id) { continue }
            if let pid = proc.pid, hookPids.contains(pid) { continue }
            merged.append(proc)
        }

        return merged.sorted(by: shouldPrecede)
    }

    private static func inferBlockedPermissionWait(
        _ session: inout AgentSession,
        age: TimeInterval,
        hasToolSubprocess: (Int32, Date) -> Bool
    ) {
        // When CLI TUI title tracking is active (`tuiTracked == true`), `tool_confirmation_pending` already pushes
        // exact confirmation state immediately. This fallback covers already-open CLI sessions and App/IDE surfaces.
        guard session.agent == "agy", session.state == .running, session.tuiTracked != true else { return }
        var tool = session.pendingTool
        var detail = session.pendingDetail
        if tool == nil, session.summary.hasPrefix("调用 ") {
            let rest = String(session.summary.dropFirst(3))
            let parts = rest.split(separator: "：", maxSplits: 1).map(String.init)
            tool = parts.first?.trimmingCharacters(in: .whitespaces)
            if detail == nil, parts.count > 1 {
                detail = parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        guard let tool, !tool.isEmpty else { return }
        if tool == "run_command", age >= 1.2, let pid = session.pid, !hasToolSubprocess(pid, session.updatedAt) {
            session.state = .waiting
            session.summary = (detail?.isEmpty == false) ? "等待确认执行：\(detail!)" : "等待你确认执行命令"
        } else if ["write_file", "edit_file", "read_file"].contains(tool), age >= 1.5 {
            session.state = .waiting
            session.summary = (detail?.isEmpty == false) ? "等待确认文件权限：\(detail!)" : "等待你确认文件权限"
        }
    }

    static func shouldPrecede(_ lhs: AgentSession, _ rhs: AgentSession) -> Bool {
        if lhs.sortTier != rhs.sortTier {
            return lhs.sortTier > rhs.sortTier
        }
        // Within the top "Needs Attention" tier, live prompts waiting on user choice (.waiting) rank above stopped errors (.error).
        if lhs.sortTier == 3 && lhs.state.priority != rhs.state.priority {
            return lhs.state.priority > rhs.state.priority
        }
        // Otherwise sort newest activity first so the latest active or just-finished conversation stays on top.
        let delta = lhs.updatedAt.timeIntervalSince(rhs.updatedAt)
        if abs(delta) >= 0.5 {
            return delta > 0
        }
        if lhs.state.priority != rhs.state.priority {
            return lhs.state.priority > rhs.state.priority
        }
        return lhs.id < rhs.id
    }
}

@MainActor final class AgentMonitor: ObservableObject {
    @Published private(set) var sessions: [AgentSession] = []
    @Published private(set) var alertRevision = 0
    @Published private(set) var waitingRevision = 0
    @Published private(set) var installedProviderIds = Set<String>()

    let statusDirectory: URL
    let providers: [any AgentProvider]
    private var enabled = false
    private var directoryDescriptor: CInt = -1
    private var directorySource: DispatchSourceFileSystemObject?
    private var pollTimer: Timer?
    private var previousStates: [String: AgentState] = [:]
    private var dismissedIds = Set<String>()

    init(
        statusDirectory: URL = AgentPaths.defaultStatusDir,
        providers: [any AgentProvider] = [AgyAgentProvider(), PiAgentProvider()]
    ) {
        self.statusDirectory = statusDirectory
        self.providers = providers
        refreshProviderStatuses()
    }

    deinit {
        directorySource?.cancel()
        pollTimer?.invalidate()
    }

    var primaryState: AgentState {
        sessions.max(by: { $0.state.priority < $1.state.priority })?.state ?? .idle
    }

    var activeCount: Int {
        sessions.filter { $0.state.isActive }.count
    }

    var hasWaitingSession: Bool {
        sessions.contains { $0.state == .waiting }
    }

    var hasAnyInstalledProvider: Bool {
        !installedProviderIds.isEmpty
    }

    func isInstalled(_ providerId: String) -> Bool {
        installedProviderIds.contains(providerId)
    }

    func sessionCount(for providerId: String) -> Int {
        sessions.filter { $0.agent == providerId }.count
    }

    func setEnabled(_ enable: Bool) {
        guard enabled != enable else { return }
        enabled = enable
        if enable {
            start()
        } else {
            stop()
        }
    }

    func refreshProviderStatuses() {
        installedProviderIds = Set(providers.filter { $0.isInstalled() }.map(\.id))
    }

    func installProvider(_ providerId: String) throws {
        guard let provider = providers.first(where: { $0.id == providerId }) else { return }
        try provider.install(statusDir: statusDirectory)
        refreshProviderStatuses()
        if enabled { refresh() }
    }

    func uninstallProvider(_ providerId: String) throws {
        guard let provider = providers.first(where: { $0.id == providerId }) else { return }
        try provider.uninstall()
        refreshProviderStatuses()
    }

    func openStatusDirectory() {
        try? FileManager.default.createDirectory(at: statusDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(statusDirectory)
    }

    func dismiss(_ session: AgentSession) {
        dismissedIds.insert(session.id)
        if let pid = session.pid {
            dismissedIds.insert("\(session.agent)-proc-\(pid)")
        }
        let file = statusDirectory.appendingPathComponent("\(session.id).json")
        try? FileManager.default.removeItem(at: file)
        sessions.removeAll { $0.id == session.id }
    }

    func clearFinished() {
        for session in sessions where session.state == .done || session.state == .error || session.state == .idle {
            dismiss(session)
        }
    }

    func activate(_ session: AgentSession) {
        AgentNavigator.activate(session, providers: providers)
    }

    func refresh() {
        guard enabled else { return }
        let hookSessions = AgentSessionMerger.loadFromDirectory(statusDirectory)
        let processSessions = LocalProcessScanner.scanProcesses(providers: providers)
        for session in hookSessions where dismissedIds.contains(session.id) {
            if Date().timeIntervalSince(session.updatedAt) < 3 {
                dismissedIds.remove(session.id)
            }
        }
        let next = AgentSessionMerger.merge(hookSessions: hookSessions, processSessions: processSessions, dismissedIds: dismissedIds)

        var shouldAlert = false
        var shouldPopupForWaiting = false
        for session in next where session.state == .waiting || session.state == .error {
            if previousStates[session.id] != session.state {
                shouldAlert = true
                if session.state == .waiting {
                    shouldPopupForWaiting = true
                }
            }
        }
        previousStates = Dictionary(uniqueKeysWithValues: next.map { ($0.id, $0.state) })
        if sessions != next {
            sessions = next
        }
        if shouldAlert {
            alertRevision += 1
        }
        if shouldPopupForWaiting {
            waitingRevision += 1
        }
    }

    private func start() {
        try? FileManager.default.createDirectory(at: statusDirectory, withIntermediateDirectories: true)
        for provider in providers {
            provider.syncIfInstalled(statusDir: statusDirectory)
        }
        refreshProviderStatuses()
        startWatchingDirectory()
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    private func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        directorySource?.cancel()
        directorySource = nil
        sessions = []
        previousStates = [:]
    }

    private func startWatchingDirectory() {
        directorySource?.cancel()
        directorySource = nil
        let fd = open(statusDirectory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        directoryDescriptor = fd
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename, .extend], queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        directorySource = source
    }
}
