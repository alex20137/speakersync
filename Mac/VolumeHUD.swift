import AppKit
import SwiftUI

/// Native-feeling floating macOS On-Screen Display (OSD) volume HUD.
/// Uses a borderless, non-activating `NSPanel` at `.statusBar` level so it appears smoothly
/// across all Spaces and full-screen video without ever stealing window focus.
@MainActor
final class VolumeHUD {
    static let shared = VolumeHUD()

    fileprivate final class HUDState: ObservableObject {
        @Published var fraction: Double = 0
        @Published var db: Double = -3
        @Published var muted = false
        @Published var badge: String?
    }

    private let state = HUDState()
    private var panel: NSPanel?
    private var hideWorkItem: DispatchWorkItem?
    private let size = NSSize(width: 204, height: 204)

    init() {}

    /// Shows or refreshes the HUD with the latest master volume, mute state, and optional mode badge (`3D`, `Atmos`, `Stereo`, `Bypass`).
    func show(
        db: Double,
        minDB: Double = -40,
        maxDB: Double = 0,
        muted: Bool,
        badge: String? = nil
    ) {
        let clampedFraction = max(0, min(1, (db - minDB) / max(1e-6, maxDB - minDB)))
        state.db = db
        state.muted = muted
        state.fraction = muted ? 0 : clampedFraction
        state.badge = badge

        let panel = ensurePanel()
        position(panel)

        hideWorkItem?.cancel()
        if !panel.isVisible || panel.alphaValue < 0.99 {
            if !panel.isVisible {
                panel.alphaValue = 0
                panel.orderFrontRegardless()
            }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.08
                panel.animator().alphaValue = 1
            }
        }

        let item = DispatchWorkItem { [weak self] in
            self?.fadeOut()
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1, execute: item)
    }

    /// Immediately hides the HUD.
    func hide() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        panel?.orderOut(nil)
    }

    private func fadeOut() {
        guard let panel, panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.28
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, let p = self.panel, p.alphaValue <= 0.01 else { return }
                p.orderOut(nil)
            }
        })
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let p = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.contentView = NSHostingView(rootView: VolumeHUDView(state: state))
        panel = p
        return p
    }

    private func position(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else { return }
        let frame = screen.visibleFrame
        let x = frame.midX - size.width / 2
        let y = frame.minY + max(90, min(160, frame.height * 0.14))
        panel.setFrameOrigin(NSPoint(x: x.rounded(), y: y.rounded()))
    }
}

private struct VolumeHUDView: View {
    @ObservedObject var state: VolumeHUD.HUDState
    private let segments = 16

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(.white.opacity(0.18), lineWidth: 1)
                )

            VStack(spacing: 12) {
                HStack {
                    Spacer()
                    if let badge = state.badge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(Capsule().fill(.primary.opacity(0.10)))
                    }
                }
                .frame(height: 18)

                Spacer(minLength: 0)

                Image(systemName: speakerSymbol)
                    .font(.system(size: 56, weight: .light))
                    .foregroundStyle(state.muted ? .secondary : .primary)
                    .frame(height: 62)

                Text(readoutText)
                    .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(state.muted ? .secondary : .primary)

                Spacer(minLength: 0)

                segmentBar
                    .padding(.bottom, 4)
            }
            .padding(16)
        }
        .frame(width: 204, height: 204)
    }

    private var speakerSymbol: String {
        if state.muted || state.fraction <= 0.001 {
            return "speaker.slash.fill"
        }
        switch state.fraction {
        case ..<0.33: return "speaker.wave.1.fill"
        case ..<0.67: return "speaker.wave.2.fill"
        default: return "speaker.wave.3.fill"
        }
    }

    private var readoutText: String {
        if state.muted { return "Muted" }
        let roundedHalf = (state.db * 2).rounded() / 2
        if abs(roundedHalf - roundedHalf.rounded()) < 0.05 {
            return String(format: "%+.0f dB", roundedHalf)
        }
        return String(format: "%+.1f dB", roundedHalf)
    }

    private var segmentBar: some View {
        let scaled = state.fraction * Double(segments)
        return HStack(spacing: 3) {
            ForEach(0..<segments, id: \.self) { idx in
                let fill = max(0, min(1, scaled - Double(idx)))
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(.primary.opacity(0.16))
                        if fill > 0.01 {
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(.primary.opacity(0.92))
                                .frame(width: g.size.width * fill)
                        }
                    }
                }
                .frame(height: 7)
            }
        }
    }
}
