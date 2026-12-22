import SwiftUI
import ServiceManagement

private enum SettingsSection: String, CaseIterable, Identifiable {
    case appearance, behavior, agent, systemDock, about
    var id: Self { self }
    var title: String {
        switch self { case .appearance: return "外观"; case .behavior: return "行为"; case .agent: return "Agent"; case .systemDock: return "系统 Dock"; case .about: return "关于" }
    }
    var symbol: String {
        switch self { case .appearance: return "paintpalette"; case .behavior: return "cursorarrow.motionlines"; case .agent: return "sparkles"; case .systemDock: return "dock.rectangle"; case .about: return "info.circle" }
    }
    var subtitle: String {
        switch self {
        case .appearance: return "调整位置、图标和晾衣绳。"
        case .behavior: return "让晾晾配合你的使用习惯。"
        case .agent: return "实时查看本机运行中的 Agent 状态。"
        case .systemDock: return "管理系统 Dock 的隐藏与恢复。"
        case .about: return "把熟悉的应用挂起来。"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: DockModel
    @ObservedObject var systemDock: SystemDock
    @ObservedObject var agentMonitor: AgentMonitor
    @ViewState private var login = SMAppService.mainApp.status == .enabled
    @ViewState private var selection: SettingsSection? = .appearance
    private var section: SettingsSection { selection ?? .appearance }
    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版" }
    private var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—" }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 190, ideal: 205, max: 240)
        } detail: {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(section.title).font(.title2.weight(.semibold))
                    Text(section.subtitle).font(.subheadline).foregroundStyle(.secondary)
                }.padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 8)
                detail
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .navigationSplitViewStyle(.balanced)
        .navigationTitle("晾晾 · 设置")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                SettingsActionButton(title: "添加应用 / 文件夹", symbol: "plus", prominent: true, action: choose)
                    .help("将应用或文件夹固定到晾衣绳")
            }
        }
        .frame(minWidth: 740, minHeight: 550)
        .alert("晾晾", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("好") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "hanger").font(.system(size: 23, weight: .medium))
                    .foregroundStyle(Color.accentColor).frame(width: 48, height: 48)
                    .modifier(SettingsNavigationGlass())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("晾晾").font(.title3.weight(.semibold))
                    Text("ClothesDock").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }.padding(.horizontal, 16).padding(.top, 18).padding(.bottom, 18)
            List(SettingsSection.allCases, selection: $selection) { item in
                Label(item.title, systemImage: item.symbol).tag(item)
                    .padding(.vertical, 4)
            }.listStyle(.sidebar)
            VStack(alignment: .leading, spacing: 7) {
                Text("显示 / 隐藏晾衣绳").font(.caption).foregroundStyle(.secondary)
                Text("⌃ ⌥ D").font(.system(.callout, design: .monospaced).weight(.medium))
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .modifier(SettingsNavigationGlass())
                    .accessibilityLabel("Control Option D")
            }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
        }
    }

    @ViewBuilder private var detail: some View {
        switch section {
        case .appearance: appearance
        case .behavior: behavior
        case .agent: agentSettings
        case .systemDock: systemSettings
        case .about: about
        }
    }

    private var appearance: some View {
        Form {
            Section("位置与尺寸") {
                Picker("屏幕位置", selection: $model.config.edge) {
                    Text("顶部").tag(Edge.top); Text("底部").tag(Edge.bottom)
                    Text("左侧").tag(Edge.left); Text("右侧").tag(Edge.right)
                }.pickerStyle(.segmented)
                SettingsSlider(title: "图标大小", value: $model.config.iconSize, range: 32...80, step: 1, unit: "px")
                SettingsSlider(title: "边缘距离", value: $model.config.offset, range: 0...80, step: 1, unit: "px")
                Text("顶部位置会避开菜单栏。").font(.caption).foregroundStyle(.secondary)
            }
            Section("晾衣绳") {
                Picker("绳子颜色", selection: $model.config.ropeColor) {
                    ForEach(RopeColor.allCases, id: \.self) { color in Text(color.label).tag(color) }
                }.pickerStyle(.segmented)
                SettingsSlider(title: "绳子粗细", value: $model.config.ropeWidth, range: 0.5...6, step: 0.1, unit: "px", fractionDigits: 1)
            }
        }.formStyle(.grouped)
    }

    private var behavior: some View {
        Form {
            Section("交互") {
                Toggle(isOn: $model.config.magnify) {
                    settingLabel("悬停放大与摆动", detail: "鼠标靠近图标时放大，并带动晾衣绳。")
                }
                Picker("开启动画", selection: $model.config.openAnimation) {
                    ForEach(AnimationEffect.allCases, id: \.self) { effect in Text(effect.label).tag(effect) }
                }.pickerStyle(.segmented)
                Toggle(isOn: $model.config.quitDropAnimation) {
                    settingLabel("退出时图标脱落动效", detail: "未固定到晾衣绳的应用退出后，图标从木夹脱落到屏幕底部反弹一下后消失。")
                }
                .onChange(of: model.config.quitDropAnimation) { _, enabled in
                    if enabled && model.config.showRecent {
                        model.config.showRecent = false
                    }
                }
                Toggle(isOn: $model.config.autoHide) {
                    settingLabel("自动隐藏", detail: "靠近所选屏幕边缘时显示晾衣绳。")
                }
                if model.config.autoHide {
                    SettingsSlider(title: "显示触发距离", value: $model.config.revealDistance, range: 1...80, step: 1, unit: "px")
                    Text("鼠标进入此距离才显示；移入应用区后保持展开。").font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("显示与启动") {
                Toggle("在所有显示器显示", isOn: $model.config.allDisplays)
                Toggle(isOn: $model.config.showRecent) {
                    settingLabel("显示最近退出的应用", detail: "关闭后，未固定的应用退出即从晾衣绳消失。")
                }
                Toggle("登录时启动", isOn: $login).onChange(of: login) { _, value in
                    model.login(value)
                    login = SMAppService.mainApp.status == .enabled
                }
            }
        }.formStyle(.grouped).toggleStyle(.switch)
    }

    private var agentSettings: some View {
        Form {
            Section("独立 Agent 吊牌") {
                Toggle(isOn: $model.config.showAgentStatus) {
                    settingLabel("显示本地 Agent 状态吊牌", detail: "在晾衣绳上挂一个独立吊牌，实时展示本机运行中的 Agent 状态。")
                }
                if model.config.showAgentStatus {
                    Toggle(isOn: $model.config.autoPopupOnWaiting) {
                        settingLabel("需要批准或选择时自动弹出", detail: "当本地 Agent 等待你确认权限或回答选择时，自动展开吊牌并弹出提醒。")
                    }
                    Toggle(isOn: $model.config.hideAgentTagWhenIdle) {
                        settingLabel("无活跃 Agent 时隐藏吊牌", detail: "本机没有运行中的会话时自动收起吊牌，不占晾衣绳位置。")
                    }
                }
            }
            Section("已支持的本地 Agent") {
                ForEach(agentMonitor.providers, id: \.id) { provider in
                    let installed = agentMonitor.isInstalled(provider.id)
                    let active = agentMonitor.sessionCount(for: provider.id)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            Label(provider.displayName, systemImage: provider.symbol)
                                .font(.body.weight(.medium))
                            Text(installed ? "已接入" : "未接入")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background((installed ? Color.green : Color.secondary).opacity(0.15), in: Capsule())
                                .foregroundStyle(installed ? Color.green : Color.secondary)
                            if active > 0 {
                                Text("\(active) 个会话")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            if installed {
                                SettingsActionButton(title: "移除", symbol: "trash") {
                                    do { try agentMonitor.uninstallProvider(provider.id) }
                                    catch { model.error = "移除 \(provider.displayName) 失败：\(error.localizedDescription)" }
                                }
                            } else {
                                SettingsActionButton(title: "一键接入", symbol: "link", prominent: true) {
                                    do { try agentMonitor.installProvider(provider.id) }
                                    catch { model.error = "接入 \(provider.displayName) 失败：\(error.localizedDescription)" }
                                }
                            }
                        }
                        Text(provider.integrationSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 4)
                }
            }
            Section("通用状态协议") {
                LabeledContent("当前检测到会话", value: "\(agentMonitor.sessions.count) 个")
                SettingsActionButton(title: "打开状态目录", symbol: "folder") {
                    agentMonitor.openStatusDirectory()
                }
                Text("任何自定义本地 Agent 只要向该目录原子写入 JSON（id、agent、name、state、summary、cwd、pid、updatedAt），都会自动出现在吊牌中。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped).toggleStyle(.switch)
        .onAppear { agentMonitor.refreshProviderStatuses() }
    }

    private var replacementMode: Binding<Bool> {
        Binding(get: { systemDock.hidden }, set: { enable in
            if enable { do { try systemDock.enable() } catch { model.error = error.localizedDescription } }
            else { systemDock.restore() }
        })
    }
    private var systemSettings: some View {
        Form {
            Section("替代模式") {
                Toggle("隐藏系统 Dock", isOn: replacementMode).toggleStyle(.switch)
                Label(systemDock.hidden ? "替代模式已开启" : "系统 Dock 正常显示", systemImage: systemDock.hidden ? "checkmark.circle.fill" : "dock.rectangle")
                    .foregroundStyle(systemDock.hidden ? Color.green : Color.secondary)
                Text("仅延迟普通桌面的 Dock 弹出。App Exposé 和 Mission Control 仍可能显示系统 Dock；退出晾晾或异常退出后会恢复原设置。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let error = systemDock.recoveryError {
                    Label(error, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                SettingsActionButton(title: "恢复系统 Dock", symbol: "arrow.counterclockwise") { systemDock.restore() }
                    .disabled(!systemDock.hidden && systemDock.recoveryError == nil)
            }
            Section("应用与文件夹") {
                LabeledContent("已固定项目", value: "\(model.config.items.count) 项")
                SettingsActionButton(title: "重新导入系统 Dock", symbol: "square.and.arrow.down") { model.importDock() }
                Text("重新导入会用系统 Dock 的列表替换当前固定项目。").font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
    }

    private var about: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 16) {
                        appIcon.frame(width: 64, height: 64)
                        VStack(alignment: .leading, spacing: 5) {
                            Text("晾晾 · ClothesDock").font(.title3.weight(.semibold))
                            Text("版本 \(version) · 构建 \(build)").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    Text("采用晾衣绳设计的原生 macOS Dock 应用。将应用与文件夹挂在屏幕边缘，让桌面保持轻盈。")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(.vertical, 8)
            }
            Section("快捷键") {
                LabeledContent("显示 / 隐藏晾衣绳", value: "⌃⌥D")
                Text("快捷键被其他应用占用时，也可使用菜单栏衣架。").font(.caption).foregroundStyle(.secondary)
            }
            Section("项目") {
                Link(destination: URL(string: "https://github.com/JerryJiangjjw/ClothesDock")!) {
                    Label("GitHub 项目主页", systemImage: "arrow.up.right.square")
                }
            }
        }.formStyle(.grouped)
    }

    @ViewBuilder private var appIcon: some View {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"), let image = NSImage(contentsOf: url) {
            Image(nsImage: image).resizable().interpolation(.high)
        } else {
            Image(systemName: "hanger").resizable().scaledToFit().padding(12).foregroundStyle(Color.accentColor)
        }
    }
    private func settingLabel(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }
    private func choose() {
        let panel = NSOpenPanel(); panel.canChooseFiles = true; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        panel.prompt = "添加"; panel.message = "选择要挂到晾衣绳上的应用或文件夹。"
        if panel.runModal() == .OK { model.pin(panel.urls) }
    }
}

private struct SettingsSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let unit: String
    var fractionDigits = 0
    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 12) {
                Slider(value: $value, in: range, step: step).frame(minWidth: 110, idealWidth: 180, maxWidth: 240)
                    .accessibilityLabel(title)
                Text("\(value.formatted(.number.precision(.fractionLength(fractionDigits)))) \(unit)")
                    .monospacedDigit().foregroundStyle(.secondary).frame(width: 58, alignment: .trailing)
            }
        }
    }
}

/// Native Liquid Glass is confined to navigation and actions, above the content.
private struct SettingsNavigationGlass: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14))
        } else {
            content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        }
    }
}
private struct SettingsActionButton: View {
    let title: String
    let symbol: String
    var prominent = false
    let action: () -> Void
    @ViewBuilder var body: some View {
        if #available(macOS 26.0, *) {
            if prominent {
                Button(action: action) { Label(title, systemImage: symbol) }.buttonStyle(.glassProminent)
            } else {
                Button(action: action) { Label(title, systemImage: symbol) }.buttonStyle(.glass)
            }
        } else {
            if prominent {
                Button(action: action) { Label(title, systemImage: symbol) }.buttonStyle(.borderedProminent)
            } else {
                Button(action: action) { Label(title, systemImage: symbol) }.buttonStyle(.bordered)
            }
        }
    }
}
