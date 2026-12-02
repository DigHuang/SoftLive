import AppKit
import SwiftUI

/// Transient non-activating Liquid Glass toast pill for Shot feedback (color copy, OCR, save).
final class ShotToastWindow: NSPanel {
    init(message: ShotToastMessage) {
        let host = NSHostingView(rootView: ShotToastView(message: message))
        let fitting = host.fittingSize
        host.sizingOptions = []
        let size = NSSize(width: max(180, ceil(fitting.width) + 4), height: max(42, ceil(fitting.height) + 4))

        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Stay above the full-screen `.screenSaver` selection overlay so on-screen Live Text copy feedback is always visible.
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false

        host.frame = NSRect(origin: .zero, size: size)
        contentView = host

        positionOnActiveScreen(size: size)
    }

    private func positionOnActiveScreen(size: NSSize) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        let origin = NSPoint(
            x: round(visible.midX - size.width / 2),
            y: round(visible.minY + 64)
        )
        setFrameOrigin(origin)
    }
}

private struct ShotToastView: View {
    let message: ShotToastMessage

    var body: some View {
        HStack(spacing: 10) {
            if let swatch = message.swatchColor {
                Circle()
                    .fill(Color(nsColor: swatch.nsColor))
                    .frame(width: 16, height: 16)
                    .overlay {
                        Circle()
                            .strokeBorder(Color.white.opacity(0.75), lineWidth: 1)
                    }
            } else {
                Image(systemName: message.symbolName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(SoftLiveTheme.accent)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(message.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let subtitle = message.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: Capsule())
        .shadow(color: Color.black.opacity(0.18), radius: 14, y: 6)
        .padding(14)
    }
}
