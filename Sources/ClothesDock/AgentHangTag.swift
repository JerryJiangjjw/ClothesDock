import AppKit
import SwiftUI

struct HangingAgentTag: View {
    @ObservedObject var model: DockModel
    @ObservedObject var motion: ClotheslineMotion
    @ObservedObject var monitor: AgentMonitor
    let date: Date
    let enabled: Bool
    @ViewState private var hovered = false
    @ViewState private var showingPopover = false
    @ViewState private var autoOpened = false
    var vertical: Bool { model.config.edge.isVertical }

    var body: some View {
        let activeMotion = enabled && !showingPopover
        GeometryReader { geometry in
            let local = geometry.frame(in: .named("clothesline"))
            let t = motion.position(local: vertical ? local.midY : local.midX)
            let cross = 14 + motion.displacement(at: t, date: date, enabled: activeMotion)
            let right = model.config.edge == .right
            AgentHangTagTile(
                model: model,
                monitor: monitor,
                hover: hovered,
                angle: motion.angle(at: t, date: date, enabled: activeMotion),
                clipAngle: motion.clipAngle(at: t, date: date, enabled: activeMotion),
                showingPopover: $showingPopover,
                onManualToggle: { autoOpened = false },
                interaction: { launch in
                    if activeMotion { motion.trigger(at: t, launch: launch) }
                }
            )
            .position(
                x: vertical ? (right ? geometry.size.width - cross + 12 - (model.config.iconSize + 32) / 2 : cross - 12 + (model.config.iconSize + 32) / 2) : geometry.size.width / 2,
                y: vertical ? geometry.size.height / 2 : cross - 12 + (model.config.iconSize + 32) / 2
            )
            .frame(width: geometry.size.width, height: geometry.size.height)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                let inside: Bool
                switch phase {
                case .active(let point):
                    let region = ClotheslineLayout.iconHoverRect(slot: geometry.size, iconSize: model.config.iconSize, position: t, edge: model.config.edge)
                    inside = region.contains(point)
                case .ended:
                    inside = false
                }
                if hovered != inside { hovered = inside }
            }
            .onChange(of: monitor.alertRevision) { _, _ in
                if activeMotion { motion.trigger(at: t, launch: true) }
            }
        }
        .frame(
            width: vertical ? model.config.iconSize + 112 : model.config.iconSize + 8,
            height: vertical ? model.config.iconSize + 8 : model.config.iconSize + 112
        )
        .onAppear {
            if motion.requestAutoPopover {
                motion.requestAutoPopover = false
                autoOpened = true
                showingPopover = true
            }
        }
        .onChange(of: motion.requestAutoPopover) { _, requested in
            guard requested else { return }
            motion.requestAutoPopover = false
            autoOpened = true
            showingPopover = true
        }
        .onChange(of: monitor.hasWaitingSession) { _, waiting in
            if !waiting && autoOpened {
                autoOpened = false
                showingPopover = false
            }
        }
        .onChange(of: showingPopover) { _, open in
            model.agentPopoverOpen = open
            if !open { autoOpened = false }
        }
    }
}

private struct AgentHangTagTile: View {
    @ObservedObject var model: DockModel
    @ObservedObject var monitor: AgentMonitor
    let hover: Bool
    let angle: Double
    let clipAngle: Double
    @Binding var showingPopover: Bool
    let onManualToggle: () -> Void
    let interaction: (Bool) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var primaryState: AgentState { monitor.primaryState }
    private var preferredRectEdge: NSRectEdge {
        switch model.config.edge {
        case .bottom: return .maxY
        case .top: return .minY
        case .left: return .maxX
        case .right: return .minX
        }
    }

    private var tooltip: String {
        if monitor.sessions.isEmpty {
            return "本地 Agent · 当前无活跃任务"
        }
        let first = monitor.sessions[0]
        if monitor.sessions.count == 1 {
            return "\(first.name) · \(first.state.label)：\(first.summary)"
        }
        return "\(monitor.sessions.count) 个本地 Agent · \(primaryState.label)"
    }

    private var badgeText: String {
        if monitor.sessions.isEmpty { return "AI" }
        if monitor.sessions.count > 1 { return "\(monitor.sessions.count)" }
        return monitor.sessions[0].agent
    }

    var body: some View {
        Button {
            interaction(true)
            onManualToggle()
            monitor.refresh()
            showingPopover.toggle()
        } label: {
            let size = model.config.iconSize
            let vertical = model.config.edge.isVertical
            let right = model.config.edge == .right
            let width = vertical ? size + 32 : size + 8
            let height = vertical ? size + 8 : size + 32
            let ropeAnchor: UnitPoint = vertical
                ? (right ? UnitPoint(x: 1 - 12 / width, y: 0.5) : UnitPoint(x: 12 / width, y: 0.5))
                : UnitPoint(x: 0.5, y: 12 / height)
            let tug: Double = (hover && model.config.magnify && !reduceMotion) ? 2.2 : 0
            ZStack(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    tagCard(size: size)
                        .background(
                            NativeAgentPopoverAnchor(
                                isPresented: $showingPopover,
                                preferredEdge: preferredRectEdge,
                                model: model,
                                monitor: monitor
                            )
                        )
                        .position(
                            x: vertical ? (right ? width - 16 - size / 2 - tug : 16 + size / 2 + tug) : width / 2,
                            y: vertical ? height / 2 : 16 + size / 2 + tug
                        )
                    AgentStatusDot(state: primaryState, active: !monitor.sessions.isEmpty)
                        .position(
                            x: vertical ? (right ? 8 - tug : width - 8 + tug) : width / 2,
                            y: vertical ? height / 2 : 16 + size + 6 + tug
                        )
                }
                .frame(width: width, height: height)
                .rotationEffect(.degrees(angle), anchor: ropeAnchor)

                clip.rotationEffect(.degrees(vertical ? (right ? -90 : 90) : -5))
                    .position(
                        x: vertical ? (right ? width - 12 : 12) : width / 2,
                        y: vertical ? height / 2 : 12
                    )
                    .frame(width: width, height: height)
                    .rotationEffect(.degrees(clipAngle), anchor: ropeAnchor)
                    .zIndex(1)
            }
            .frame(width: width, height: height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(tooltip)
        .accessibilityLabel(tooltip)
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.72, blendDuration: 0.08), value: hover)
        .onChange(of: hover) { _, inside in
            if inside { interaction(false) }
        }
        .contextMenu {
            Button("刷新状态") { monitor.refresh() }
            Button("打开状态目录") { monitor.openStatusDirectory() }
            if !monitor.sessions.isEmpty {
                Button("清除已完成项") { monitor.clearFinished() }
            }
            Divider()
            Button("打开 Agent 设置…") { model.settingsAction() }
        }
    }

    private func tagCard(size: Double) -> some View {
        let corner = max(10, size * 0.22)
        return ZStack {
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(.regularMaterial)
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(primaryState.color.opacity(monitor.sessions.isEmpty ? 0.06 : 0.16))
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .strokeBorder(
                    monitor.sessions.isEmpty ? Color.primary.opacity(0.18) : primaryState.color.opacity(0.6),
                    lineWidth: 1.2
                )
            VStack(spacing: max(1, size * 0.04)) {
                Image(systemName: monitor.sessions.isEmpty ? "sparkles" : primaryState.symbol)
                    .font(.system(size: max(13, size * 0.32), weight: .semibold))
                    .foregroundStyle(monitor.sessions.isEmpty ? Color.secondary : primaryState.color)
                Text(badgeText)
                    .font(.system(size: max(9, size * 0.19), weight: .semibold, design: .rounded))
                    .foregroundStyle(monitor.sessions.isEmpty ? Color.secondary : Color.primary)
                    .lineLimit(1)
            }
            .padding(.top, 2)
        }
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(hover ? 0.24 : 0.16), radius: hover ? 5.5 : 3, x: -sin(angle * .pi / 180) * 2.5, y: 2)
        .scaleEffect(
            hover && model.config.magnify ? 1.20 : 1,
            anchor: model.config.edge.isVertical ? (model.config.edge == .right ? .trailing : .leading) : .top
        )
    }

    private var clip: some View {
        RoundedRectangle(cornerRadius: 2.5)
            .fill(Color(red: 0.95, green: 0.93, blue: 0.87))
            .overlay(RoundedRectangle(cornerRadius: 2.5).stroke(.black.opacity(0.35), lineWidth: 0.7))
            .overlay {
                Capsule().fill(Color(white: 0.45)).frame(width: 11, height: 2)
                    .overlay(Circle().stroke(Color(white: 0.35), lineWidth: 1).frame(width: 4, height: 4))
            }
            .frame(width: 9, height: 26)
            .shadow(color: .black.opacity(0.2), radius: 1, x: 1, y: 1)
            .allowsHitTesting(false)
    }
}

// MARK: - Native AppKit NSPopover Bridge (isolates popover from 30fps TimelineView & enables first-mouse clicks)

private final class FirstMousePopoverHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class PopoverAnchorNSView: NSView {
    var onReady: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            onReady?()
        }
    }

    override func layout() {
        super.layout()
        if window != nil {
            onReady?()
        }
    }
}

private struct NativeAgentPopoverAnchor: NSViewRepresentable {
    @Binding var isPresented: Bool
    let preferredEdge: NSRectEdge
    let model: DockModel
    let monitor: AgentMonitor

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> PopoverAnchorNSView {
        let view = PopoverAnchorNSView(frame: .zero)
        let coordinator = context.coordinator
        coordinator.anchorView = view
        view.onReady = { [weak coordinator] in
            coordinator?.syncPresentation()
        }
        return view
    }

    func updateNSView(_ nsView: PopoverAnchorNSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.anchorView = nsView
        nsView.onReady = { [weak coordinator] in
            coordinator?.syncPresentation()
        }
        coordinator.syncPresentation()
    }

    @MainActor
    final class Coordinator: NSObject, NSPopoverDelegate {
        var parent: NativeAgentPopoverAnchor
        weak var anchorView: NSView?
        private var popover: NSPopover?

        init(parent: NativeAgentPopoverAnchor) {
            self.parent = parent
        }

        func syncPresentation() {
            if parent.isPresented {
                guard let anchorView, anchorView.window != nil else { return }
                if let popover, popover.isShown { return }
                let pop = NSPopover()
                pop.behavior = .transient
                pop.animates = true
                pop.delegate = self

                let controller = NSViewController()
                let root = AgentPopoverView(
                    model: parent.model,
                    monitor: parent.monitor,
                    closeImmediate: { [weak self] in
                        self?.closeImmediately()
                    }
                )
                let hosting = FirstMousePopoverHostingView(rootView: root)
                hosting.sizingOptions = [.intrinsicContentSize]
                controller.view = hosting
                pop.contentViewController = controller
                self.popover = pop
                pop.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: parent.preferredEdge)
            } else if let popover, popover.isShown {
                popover.close()
                self.popover = nil
            }
        }

        func closeImmediately() {
            if let popover, popover.isShown {
                popover.close()
            }
            popover = nil
            if parent.isPresented {
                parent.isPresented = false
            }
            parent.model.agentPopoverOpen = false
        }

        func popoverDidClose(_ notification: Notification) {
            popover = nil
            if parent.isPresented {
                parent.isPresented = false
            }
            parent.model.agentPopoverOpen = false
        }
    }
}

private struct AgentStatusDot: View {
    let state: AgentState
    let active: Bool
    @ViewState private var pulsing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if active && state.isActive && !reduceMotion {
                Circle()
                    .fill(state.color.opacity(pulsing ? 0.05 : 0.45))
                    .frame(width: pulsing ? 11 : 5, height: pulsing ? 11 : 5)
                    .animation(.easeOut(duration: 1.2).repeatForever(autoreverses: false), value: pulsing)
            }
            Circle()
                .fill(active ? state.color : Color.primary.opacity(0.3))
                .frame(width: 5, height: 5)
        }
        .onAppear { pulsing = true }
    }
}

private struct SessionCardButtonStyle: ButtonStyle {
    let hovered: Bool
    let attentionColor: Color?

    func makeBody(configuration: SwiftUI.ButtonStyleConfiguration) -> some View {
        let fillStyle: Color = if let attentionColor {
            attentionColor.opacity(configuration.isPressed ? 0.20 : (hovered ? 0.15 : 0.10))
        } else {
            Color.primary.opacity(configuration.isPressed ? 0.14 : (hovered ? 0.09 : 0.05))
        }
        return configuration.label
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(9)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(fillStyle)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(attentionColor?.opacity(hovered ? 0.55 : 0.38) ?? .clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
    }
}

private struct AgentSessionRowView: View {
    let session: AgentSession
    let onSelect: () -> Void
    let onDismiss: () -> Void
    @ViewState private var rowHovered = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Button(action: onSelect) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: session.state.symbol)
                        .foregroundStyle(session.state.color)
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 18, height: 18)
                        .padding(.top, 2)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(session.projectName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(session.state.label)
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(session.state.color.opacity(0.15), in: Capsule())
                                .foregroundStyle(session.state.color)
                            Spacer(minLength: 0)
                            if session.state == .waiting {
                                Label("前往处理", systemImage: "arrow.up.forward")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.orange)
                            } else if session.state == .error {
                                Label("查看错误", systemImage: "arrow.up.forward")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.red)
                            }
                        }
                        .padding(.trailing, session.state.isActive ? 0 : 18)
                        Text(session.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .padding(.trailing, session.state.isActive ? 0 : 18)
                        HStack(spacing: 5) {
                            Text(session.name)
                            if let host = session.hostDisplayName {
                                Text("· \(host)")
                            } else if let modelName = session.shortModel {
                                Text("· \(modelName)")
                            }
                            Spacer(minLength: 0)
                            Text(session.updatedAt, style: .relative)
                        }
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                    }
                }
            }
            .buttonStyle(
                SessionCardButtonStyle(
                    hovered: rowHovered,
                    attentionColor: session.state.needsAttention ? session.state.color : nil
                )
            )
            .onHover { rowHovered = $0 }

            if !session.state.isActive {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .padding(.top, 6)
                .padding(.trailing, 6)
                .help("移除此条记录")
            }
        }
    }
}

private struct AgentPopoverView: View {
    @ObservedObject var model: DockModel
    @ObservedObject var monitor: AgentMonitor
    let closeImmediate: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("本地 Agent 状态", systemImage: "sparkles")
                    .font(.headline)
                Spacer()
                Button {
                    monitor.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("立即刷新")
            }

            if monitor.sessions.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("当前没有运行中的本地 Agent")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if !monitor.hasAnyInstalledProvider {
                        Text("在「设置 → Agent」一键接入 agy、pi 等本地 Agent，或将状态 JSON 写入状态目录。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(monitor.sessions) { session in
                            AgentSessionRowView(
                                session: session,
                                onSelect: {
                                    closeImmediate()
                                    monitor.activate(session)
                                },
                                onDismiss: {
                                    monitor.dismiss(session)
                                }
                            )
                        }
                    }
                }
                .frame(maxHeight: 260)
            }

            Divider()

            HStack {
                if monitor.sessions.contains(where: { !$0.state.isActive }) {
                    Button("清除已完成") { monitor.clearFinished() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                Spacer()
                Button("设置…") {
                    closeImmediate()
                    model.settingsAction()
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
        }
        .padding(14)
        .frame(width: 318)
    }
}
