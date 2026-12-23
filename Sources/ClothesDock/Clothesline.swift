import AppKit
import SwiftUI

extension Edge {
    var isVertical: Bool { self == .left || self == .right }
}

/// Screen coordinates remain in AppKit's bottom-left coordinate system.
enum ClotheslineLayout {
    static func visibilityFrame(_ frame: CGRect, edge: Edge, visible: Bool, reduceMotion: Bool) -> CGRect {
        guard !visible && !reduceMotion else { return frame }
        switch edge {
        case .bottom: return frame.offsetBy(dx: 0, dy: -18)
        case .top: return frame.offsetBy(dx: 0, dy: 18)
        case .left: return frame.offsetBy(dx: -18, dy: 0)
        case .right: return frame.offsetBy(dx: 18, dy: 0)
        }
    }
    static func dockFrame(screen: CGRect, menuBarTop: CGFloat, edge: Edge, iconSize: CGFloat, offset: CGFloat, length: CGFloat) -> CGRect {
        let thickness = iconSize + 112
        if !edge.isVertical {
            let width = min(length, screen.width - 24)
            let y = edge == .top ? menuBarTop - thickness - offset : screen.minY + offset
            return CGRect(x: screen.midX - width / 2, y: y, width: width, height: thickness)
        }
        let height = min(length, menuBarTop - screen.minY - 24)
        let x = edge == .left ? screen.minX + offset : screen.maxX - thickness - offset
        return CGRect(x: x, y: (menuBarTop + screen.minY - height) / 2, width: thickness, height: height)
    }
    static func ropeFrame(screen: CGRect, menuBarTop: CGFloat, dock: CGRect, edge: Edge) -> CGRect {
        if edge.isVertical { return CGRect(x: dock.minX, y: screen.minY, width: dock.width, height: menuBarTop - screen.minY) }
        return CGRect(x: screen.minX, y: dock.minY, width: screen.width, height: dock.height)
    }
    static func iconHoverRect(slot: CGSize, iconSize: CGFloat, position: Double, edge: Edge) -> CGRect {
        let cross = 14 + sag(at: position)
        if edge.isVertical {
            let x = edge == .right ? slot.width - cross - 4 - iconSize : cross + 4
            return CGRect(x: x, y: (slot.height - iconSize) / 2, width: iconSize, height: iconSize)
        }
        return CGRect(x: (slot.width - iconSize) / 2, y: cross + 4, width: iconSize, height: iconSize)
    }
    static func nearEdge(mouse: CGPoint, screen: CGRect, edge: Edge, distance: Double) -> Bool {
        guard mouse.x >= screen.minX, mouse.x <= screen.maxX, mouse.y >= screen.minY, mouse.y <= screen.maxY else { return false }
        let threshold = max(0, distance)
        switch edge {
        case .bottom: return mouse.y - screen.minY <= threshold
        case .top: return screen.maxY - mouse.y <= threshold
        case .left: return mouse.x - screen.minX <= threshold
        case .right: return screen.maxX - mouse.x <= threshold
        }
    }
    static func sag(at position: Double) -> Double {
        let t = min(1, max(0, position))
        return 42 * 4 * t * (1 - t)
    }
}

struct WaveImpulse: Equatable {
    let focus: Double
    let start: Date
    let strength: Double
    let sweepSign: Double
    let polarity: Double
    let isPluck: Bool
}

@MainActor final class ClotheslineMotion: ObservableObject {
    nonisolated static let impulseLifetime: TimeInterval = 5.2
    nonisolated static let waveSpeed: Double = 1.65

    @Published private(set) var pulse = Date.distantPast
    @Published private(set) var isSimulatingWave = false
    @Published var isVisible = true
    @Published var requestAutoPopover = false
    @Published var butterfly: ButterflyFlight?
    @Published var gust = GustState()
    @Published var iconDrops: [IconDropFlight] = []
    private(set) var focus = 0.5
    private(set) var strength = 1.0
    private var impulses: [WaveImpulse] = []
    private var lastTriggerPosition: Double?
    private var lastTriggerDate = Date.distantPast
    private var settleTask: Task<Void, Never>?
    private var ambienceTask: Task<Void, Never>?
    private var pendingButterflyReveal = false
    @Published var dockFrame = CGRect.zero
    @Published var ropeFrame = CGRect.zero
    @Published var ambienceFrame = CGRect.zero
    var edge: Edge = .bottom
    var iconFrames: [CGRect] = []
    var namedIconFrames: [String: CGRect] = [:]

    /// Native display refresh (60/120Hz ProMotion) while waves or gusts are active; gentle 24fps when settled.
    var timelineInterval: Double? {
        isSimulatingWave ? nil : (1.0 / 24.0)
    }

    func position(local coordinate: Double) -> Double {
        let value: Double
        if edge.isVertical { value = (ropeFrame.maxY - dockFrame.maxY + coordinate) / max(1, ropeFrame.height) }
        else { value = (dockFrame.minX - ropeFrame.minX + coordinate) / max(1, ropeFrame.width) }
        return min(1, max(0, value))
    }

    func trigger(at position: Double, launch: Bool = false, date: Date = Date()) {
        let clamped = min(1, max(0, position))
        // Crossing neighboring slots rapidly should continue the wave, rather than reset its phase.
        if !launch && date.timeIntervalSince(pulse) < 0.35 && abs(clamped - focus) < 0.15 { return }

        let dt = date.timeIntervalSince(lastTriggerDate)
        let sweepSign: Double
        if !launch, let prev = lastTriggerPosition, dt > 0.005, dt < 1.1, abs(clamped - prev) > 0.015 {
            sweepSign = clamped > prev ? 1.0 : -1.0
        } else {
            sweepSign = 0
        }
        lastTriggerPosition = clamped
        lastTriggerDate = date

        focus = clamped
        strength = launch ? 1.4 : 1.0
        pulse = date
        appendImpulse(
            WaveImpulse(
                focus: clamped,
                start: date,
                strength: strength,
                sweepSign: sweepSign,
                polarity: 1.0,
                isPluck: launch
            ),
            now: date
        )
    }

    func triggerRecoil(at position: Double, sweepSign: Double = 0, date: Date = Date()) {
        let clamped = min(1, max(0, position))
        focus = clamped
        strength = 1.0
        pulse = date
        appendImpulse(
            WaveImpulse(
                focus: clamped,
                start: date,
                strength: 1.05,
                sweepSign: sweepSign,
                polarity: -1.0,
                isPluck: true
            ),
            now: date
        )
    }

    private func appendImpulse(_ impulse: WaveImpulse, now: Date) {
        impulses.removeAll { now.timeIntervalSince($0.start) >= Self.impulseLifetime }
        if impulses.count >= 6 {
            impulses.removeFirst(impulses.count - 5)
        }
        impulses.append(impulse)
        bumpSimulationWindow()
    }

    private func bumpSimulationWindow(duration: TimeInterval = impulseLifetime + 0.25) {
        if !isSimulatingWave {
            isSimulatingWave = true
        }
        settleTask?.cancel()
        settleTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            let now = Date()
            self.impulses.removeAll { now.timeIntervalSince($0.start) >= Self.impulseLifetime }
            if self.impulses.isEmpty && !self.gust.isActive(at: now) {
                self.isSimulatingWave = false
            }
        }
    }

    private func dynamicDisplacement(at position: Double, date: Date) -> Double {
        let x = min(1, max(0, position))
        let envelope = sin(.pi * x)
        guard envelope > 0 else { return 0 }

        let t = date.timeIntervalSinceReferenceDate
        // Calm dual-harmonic ambient micro-breeze (~2px slow breathing drift).
        let breeze = 1.45 * sin(t * 0.85 + x * 3.2) + 0.65 * sin(t * 1.42 - x * 5.1 + 1.1)

        var waveSum = 0.0
        for impulse in impulses {
            let age = date.timeIntervalSince(impulse.start)
            guard age > 0, age < Self.impulseLifetime else { continue }
            let dist = abs(x - impulse.focus)
            let localAge = age - dist / Self.waveSpeed
            guard localAge > 0 else { continue }

            let onset = 1 - exp(-localAge * 18)
            let spatial = exp(-dist * 3.4)
            let amp = (impulse.isPluck ? 10.5 : 6.8) * impulse.strength * impulse.polarity
            let primary = exp(-localAge * 1.35) * sin(localAge * 7.6)
            let overtone = impulse.isPluck ? (0.22 * exp(-localAge * 2.4) * sin(localAge * 14.8)) : 0
            waveSum += amp * onset * spatial * (primary + overtone)
        }

        return envelope * (breeze + waveSum + gust.displacement(at: x, date: date))
    }

    func displacement(at position: Double, date: Date, enabled: Bool) -> Double {
        guard enabled else { return ClotheslineLayout.sag(at: position) }
        return ClotheslineLayout.sag(at: position) + dynamicDisplacement(at: position, date: date)
    }

    func ropeTiltAngle(at position: Double, date: Date, enabled: Bool) -> Double {
        guard enabled else { return 0 }
        let delta = 0.015
        let x0 = max(0, position - delta)
        let x1 = min(1, position + delta)
        let span = max(0.001, x1 - x0)
        let dy = dynamicDisplacement(at: x1, date: date) - dynamicDisplacement(at: x0, date: date)
        let spanLength = Double(max(480, edge.isVertical ? ropeFrame.height : ropeFrame.width))
        let slope = dy / (span * spanLength)
        let degrees = atan(slope) * 180 / .pi
        return edge == .right ? -degrees : degrees
    }

    func angle(at position: Double, date: Date, enabled: Bool) -> Double {
        guard enabled else { return 0 }
        let x = min(1, max(0, position))
        let t = date.timeIntervalSinceReferenceDate
        let breeze = 1.35 * sin(t * 0.92 + x * 4.1 + 0.6) + 0.55 * sin(t * 1.63 - x * 6.4)

        var pendulumSum = 0.0
        let omega = 7.4 * (1 + 0.035 * sin(x * 19.0))

        for impulse in impulses {
            let age = date.timeIntervalSince(impulse.start)
            guard age > 0, age < Self.impulseLifetime else { continue }
            let signedDist = x - impulse.focus
            let dist = abs(signedDist)
            let localAge = age - dist / Self.waveSpeed
            guard localAge > 0 else { continue }

            let directionalSign: Double
            if abs(impulse.sweepSign) > 0.01 {
                directionalSign = edge == .right ? impulse.sweepSign : -impulse.sweepSign
            } else if dist > 0.02 {
                directionalSign = (signedDist > 0 ? -1.0 : 1.0) * impulse.polarity
            } else {
                directionalSign = impulse.polarity
            }

            let onset = 1 - exp(-localAge * 22)
            let damping = exp(-localAge * 1.12)
            let spatial = exp(-dist * 5.2)
            let baseAmp = (impulse.isPluck ? 15.5 : 17.8) * impulse.strength
            let swing = sin(localAge * omega) + 0.12 * exp(-localAge * 2.6) * sin(localAge * omega * 2.05)
            pendulumSum += directionalSign * baseAmp * onset * damping * spatial * swing
        }

        let raw = breeze + pendulumSum + ropeTiltAngle(at: x, date: date, enabled: true) * 0.45 + gust.angle(at: x, date: date)
        return 28.0 * tanh(raw / 28.0)
    }

    func clipAngle(at position: Double, date: Date, enabled: Bool) -> Double {
        guard enabled else { return 0 }
        let iconTheta = angle(at: position, date: date, enabled: true)
        let ropeTheta = ropeTiltAngle(at: position, date: date, enabled: true)
        return ropeTheta * 0.85 + iconTheta * 0.48
    }

    /// Report tile frames (in the dock panel's coordinate space) for the butterfly to land on.
    func updateIconFrames(_ frames: [CGRect]) {
        guard frames != iconFrames else { return }
        iconFrames = frames
        if pendingButterflyReveal && frames.contains(where: { CGRect(origin: .zero, size: dockFrame.size).contains($0) }) {
            pendingButterflyReveal = false
            playAmbience(effect: .butterfly, dockSize: dockFrame.size)
        }
    }

    func updateNamedIconFrames(_ frames: [String: CGRect]) {
        if frames != namedIconFrames {
            namedIconFrames = frames
        }
    }

    func spawnIconDrop(itemPath: String, image: NSImage, iconSize: Double) {
        guard isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        guard ambienceFrame.width > 0, ambienceFrame.height > 0 else { return }
        let now = Date()
        let fallbackLocal = CGRect(
            x: max(0, (dockFrame.width - iconSize) / 2),
            y: max(0, (dockFrame.height - iconSize) / 2),
            width: iconSize,
            height: iconSize
        )
        let localRect = namedIconFrames[itemPath] ?? fallbackLocal
        let ropePos = position(local: edge.isVertical ? localRect.midY : localRect.midX)
        let screenRect = AmbienceLayout.iconOnScreen(localRect, dock: dockFrame, screen: ambienceFrame)
        let activeGustSign: Double? = gust.isActive(at: now) ? (gust.fromStart ? 1.0 : -1.0) : nil
        let drop = IconDropFlight(
            itemPath: itemPath,
            image: image,
            start: now,
            iconFrame: screenRect,
            screenSize: ambienceFrame.size,
            edge: edge,
            preferredWindSign: activeGustSign
        )
        triggerRecoil(at: ropePos, sweepSign: drop.ropeSweepSign, date: now)
        iconDrops.append(drop)
    }

    func removeIconDrop(id: UUID) {
        iconDrops.removeAll { $0.id == id }
    }

    func playRevealAmbience(effect: AnimationEffect) {
        pendingButterflyReveal = false
        guard isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        if effect == .butterfly && !iconFrames.contains(where: { CGRect(origin: .zero, size: dockFrame.size).contains($0) }) {
            // The first SwiftUI layout can arrive after the visibility transition.
            pendingButterflyReveal = true
            return
        }
        playAmbience(effect: effect, dockSize: dockFrame.size)
    }

    /// Randomly replay the configured ambience effect while the dock is visible.
    func scheduleAmbience(effect: AnimationEffect, dockSize: CGSize) {
        stopSchedulingAmbience()
        guard effect != .none else { return }
        ambienceTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                let delay = Double.random(in: 20...90)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                if Task.isCancelled { return }
                if self.butterfly == nil && !self.gust.isActive(at: Date()) { self.playAmbience(effect: effect, dockSize: dockSize) }
            }
        }
    }

    func playAmbience(effect: AnimationEffect, dockSize: CGSize) {
        guard isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        switch effect {
        case .butterfly:
            guard !iconFrames.isEmpty else { return }
            guard butterfly == nil, ambienceFrame.width > 0, ambienceFrame.height > 0 else { return }
            let visible = iconFrames.filter { CGRect(origin: .zero, size: dockFrame.size).contains($0) }
            guard let frame = visible.randomElement() else { return }
            let icon = AmbienceLayout.iconOnScreen(frame, dock: dockFrame, screen: ambienceFrame)
            butterfly = ButterflyFlight(start: Date(), iconFrame: icon, screenSize: ambienceFrame.size, edge: edge)
        case .wind:
            guard !gust.isActive(at: Date()) else { return }
            gust = GustState(start: Date(), fromStart: Bool.random())
            bumpSimulationWindow(duration: GustState.duration + 0.25)
        case .none: break
        }
    }

    func stopSchedulingAmbience() {
        pendingButterflyReveal = false
        ambienceTask?.cancel(); ambienceTask = nil
    }
    func stopAmbience() {
        stopSchedulingAmbience()
        settleTask?.cancel(); settleTask = nil
        isSimulatingWave = false
        impulses.removeAll()
        butterfly = nil; gust = GustState()
    }
}

struct ClotheslineShape: Shape {
    let vertical: Bool
    let right: Bool
    let displacements: [Double]
    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard !displacements.isEmpty else { return path }
        let lastIndex = displacements.count - 1
        func point(at step: Int) -> CGPoint {
            let t = Double(step) / Double(max(1, lastIndex))
            let cross = 14 + displacements[step]
            return vertical
                ? CGPoint(x: right ? rect.width - cross : cross, y: rect.height * t)
                : CGPoint(x: rect.width * t, y: cross)
        }
        let first = point(at: 0)
        path.move(to: first)
        if lastIndex <= 1 {
            if lastIndex == 1 { path.addLine(to: point(at: 1)) }
            return path
        }
        var previous = first
        for step in 1..<lastIndex {
            let current = point(at: step)
            let mid = CGPoint(x: (previous.x + current.x) * 0.5, y: (previous.y + current.y) * 0.5)
            if step == 1 {
                path.addLine(to: mid)
            } else {
                path.addQuadCurve(to: mid, control: previous)
            }
            previous = current
        }
        path.addQuadCurve(to: point(at: lastIndex), control: previous)
        return path
    }
}

struct ClotheslineView: View {
    @ObservedObject var model: DockModel
    @ObservedObject var motion: ClotheslineMotion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var enabled: Bool { model.config.magnify && !reduceMotion && motion.isVisible }
    var body: some View {
        let vertical = model.config.edge.isVertical
        let right = model.config.edge == .right
        let width = model.config.ropeWidth
        TimelineView(.animation(minimumInterval: motion.timelineInterval, paused: !enabled)) { timeline in
            let shape = ClotheslineShape(
                vertical: vertical,
                right: right,
                displacements: (0...80).map { motion.displacement(at: Double($0) / 80, date: timeline.date, enabled: enabled) }
            )
            ZStack {
                shape
                    .stroke(Color.black.opacity(0.18), style: StrokeStyle(lineWidth: width + 0.8, lineCap: .round, lineJoin: .round))
                    .offset(x: vertical ? (right ? -1.2 : 1.2) : 0, y: vertical ? 0 : 1.4)
                    .blur(radius: 0.7)
                shape
                    .stroke(model.config.ropeColor.color, style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
                shape
                    .stroke(
                        Color.white.opacity(model.config.ropeColor == .white ? 0.35 : 0.18),
                        style: StrokeStyle(lineWidth: max(0.5, width * 0.34), lineCap: .round, lineJoin: .round)
                    )
                    .offset(x: vertical ? (right ? 0.35 : -0.35) : 0, y: vertical ? 0 : -0.35)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}


extension RopeColor {
    var color: Color {
        switch self { case .black: return .black; case .white: return .white; case .gray: return Color(white: 0.5); case .brown: return Color(red: 0.48, green: 0.31, blue: 0.18) }
    }
    var label: String {
        switch self { case .black: return "黑色"; case .white: return "白色"; case .gray: return "灰色"; case .brown: return "棕色" }
    }
}
