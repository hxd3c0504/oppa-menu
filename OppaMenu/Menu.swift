import AppKit
import SwiftUI
import ApplicationServices
import Network

@main
@MainActor
final class MenuController: NSObject, NSApplicationDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let nodeList = NodeList()
    private let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
    private var outsideClick: Any?
    private let launcher = OppaWindow()
    private let pathMonitor = NWPathMonitor()
    private var monitorTask: Task<Void, Never>?
    private var shown = false
    private var observer: NSObjectProtocol?

    static func main() {
        let delegate = MenuController()
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let button = item.button else { return }
        let icon = Bundle.main.image(forResource: "StatusTemplate")
        icon?.isTemplate = true
        icon?.size = NSSize(width: 18, height: 18)
        button.image = icon
        let dot = ConnectionDot(frame: button.bounds)
        dot.autoresizingMask = [.width, .height]
        dot.isHidden = true
        button.addSubview(dot)
        pathMonitor.start(queue: DispatchQueue(label: "OppaMenu.networkPath"))
        monitorTask = Task { @MainActor in
            while !Task.isCancelled {
                let connected = await Task.detached(priority: .utility) { TunnelStatus.connected() }.value
                if nodeList.tunnelConnected != connected { nodeList.tunnelConnected = connected }
                dot.isHidden = !(connected && pathMonitor.currentPath.status == .satisfied)
                button.setAccessibilityValue(dot.isHidden ? "连接未确认" : "已连接")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        button.setAccessibilityLabel("Oppa 节点面板")
        button.toolTip = "Oppa 节点面板 · 右键打开菜单"
        button.target = self
        button.action = #selector(toggle)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        if CommandLine.arguments.contains("--test-permission") {
            NSLog("OppaMenu AX trusted: %@", AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt" as CFString: true] as CFDictionary) ? "yes" : "no")
        }
        if CommandLine.arguments.contains("--verify-window"), let anchor = button.window {
            Task { @MainActor in
                guard AXIsProcessTrusted() else { NSLog("Window test: permission required"); return }
                do {
                    try await launcher.show(below: anchor)
                    launcher.hide()
                    try await launcher.show(below: anchor)
                    launcher.restore()
                    NSLog("Window test: open, hide, reopen passed")
                } catch { NSLog("Window test failed: %@", error.localizedDescription) }
            }
        }
        if CommandLine.arguments.contains("--show-nodes") { DispatchQueue.main.async { self.toggle() } }
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
            guard let self, self.shown, let active = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  active.bundleIdentifier != OppaWindow.id, active.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            self.launcher.hide()
            self.shown = false
            }
        }
    }

    @objc private func toggle() {
        guard let button = item.button else { return }
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            menu.addItem(withTitle: "退出菜单栏助手", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
            menu.popUp(positioning: nil, at: .zero, in: button)
            return
        }
        if panel.isVisible { closePanel(); return }
        if shown { launcher.hide(); shown = false }
        guard let window = button.window, let screen = window.screen else { return }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen.visibleFrame.insetBy(dx: 4, dy: 4)
        let top = min(anchor.minY - 4, visible.maxY)
        let width = min(320, visible.width)
        let height = min(440, top - visible.minY)
        guard height > 0, width > 0 else { return }
        let left = min(max(anchor.midX - width / 2, visible.minX), visible.maxX - width)
        let frame = NSRect(x: left, y: top - height, width: width, height: height)
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        let content = NodePanel(model: nodeList) { [weak self] in
            self?.closePanel()
            self?.openOriginal()
        }
        let hosting = NSHostingView(rootView: content.frame(width: width, height: height)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)))
        hosting.sizingOptions = []
        panel.contentView = hosting
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        nodeList.appear()
        outsideClick = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.closePanel() }
        }
        if CommandLine.arguments.contains("--show-nodes") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let panel = self?.panel else { return }
                NSLog("Panel visible=%d contained=%d belowButton=%d frame=%@",
                      panel.isVisible, visible.contains(panel.frame), panel.frame.maxY <= anchor.minY,
                      NSStringFromRect(panel.frame))
            }
        }
    }

    private func closePanel() {
        if let outsideClick { NSEvent.removeMonitor(outsideClick); self.outsideClick = nil }
        panel.orderOut(nil)
        nodeList.disappear()
    }

    private func openOriginal() {
        guard let button=item.button else {return}
        guard AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt" as CFString: true] as CFDictionary) else {
            button.toolTip = "请在系统设置 → 隐私与安全性 → 辅助功能中允许 OppaMenu，然后再点一次"
            return
        }
        guard let anchor = button.window else { return }
        button.isEnabled = false
        Task { @MainActor in
            defer { button.isEnabled = true }
            do {
                try await launcher.show(below: anchor)
                shown = true
            } catch {
                let alert = NSAlert()
                alert.messageText = "无法展开 Oppa"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) { monitorTask?.cancel(); pathMonitor.cancel(); launcher.restore() }
}

private final class ConnectionDot: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        // Same 18-point canvas and terminal-circle geometry as StatusTemplate.
        let angle = CGFloat.pi * 47 / 180
        let center = CGPoint(x: bounds.midX + 6.642 * cos(angle),
                             y: bounds.midY + (isFlipped ? -1 : 1) * 6.642 * sin(angle))
        NSColor(srgbRed: 0.16, green: 0.95, blue: 0.70, alpha: 1).setFill()
        NSBezierPath(ovalIn: CGRect(x: center.x - 1.42, y: center.y - 1.42,
                                    width: 2.84, height: 2.84)).fill()
    }
}
