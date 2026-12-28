import AppKit
import SwiftUI

final class HistoryPanel: NSPanel, NSWindowDelegate {
    private let measureContent: () -> NSSize
    private var outsideClickMonitor: Any?
    private var localClickMonitor: Any?

    init<Content: View>(content: Content) {
        let hosting = NSHostingController(rootView: content.ignoresSafeArea())
        if #available(macOS 13.3, *) {
            hosting.safeAreaRegions = []
        }
        measureContent = { hosting.sizeThatFits(in: NSSize(width: CGFloat.infinity, height: CGFloat.infinity)) }

        super.init(contentRect: .zero, styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        delegate = self
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        isMovable = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isFloatingPanel = true
        level = .popUpMenu
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        backgroundColor = .controlBackgroundColor
        contentViewController = hosting
    }

    func show(below anchor: NSView) {
        guard let anchorWindow = anchor.window, let screen = anchorWindow.screen else { return }

        let size = measureContent()
        let anchorFrame = anchorWindow.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let visibleFrame = screen.visibleFrame
        let x = max(visibleFrame.minX, min(anchorFrame.midX - size.width / 2, visibleFrame.maxX - size.width))
        let y = max(visibleFrame.minY, min(anchorFrame.minY, visibleFrame.maxY) - size.height)
        setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), display: false)

        startClickMonitoring(anchorWindow: anchorWindow)
        if #available(macOS 14, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        makeKeyAndOrderFront(nil)
    }

    private func startClickMonitoring(anchorWindow: NSWindow) {
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        // The accessory app can stay inactive when its panel first opens.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            self?.orderOut(nil)
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self, weak anchorWindow] event in
            if event.window !== self, event.window !== anchorWindow {
                self?.orderOut(nil)
            }
            return event
        }
    }

    override func orderOut(_ sender: Any?) {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        if let localClickMonitor {
            NSEvent.removeMonitor(localClickMonitor)
            self.localClickMonitor = nil
        }
        super.orderOut(sender)
    }

    override func cancelOperation(_ sender: Any?) {
        orderOut(sender)
    }

    func windowDidResignKey(_ notification: Notification) {
        orderOut(nil)
    }
}
