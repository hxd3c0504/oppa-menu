import AppKit
import ApplicationServices

@MainActor
final class OppaWindow {
    static let id = "com.oppavpn.desktop"
    private var original: (AXUIElement, AXValue)?
    private var app: NSRunningApplication?

    func restore() {
        if let (window, position) = original {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position)
        }
        original = nil
    }
    func hide() { app?.hide(); restore() }

    func show(below anchor: NSWindow) async throws {
        let path = URL(fileURLWithPath: "/Applications/Oppa.app")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let executable = path.appendingPathComponent("Contents/MacOS/Oppa").resolvingSymlinksInPath()
        func mainProcess() -> NSRunningApplication? {
            NSRunningApplication.runningApplications(withBundleIdentifier: Self.id).first {
                !$0.isTerminated && $0.executableURL?.resolvingSymlinksInPath().path == executable.path
            }
        }
        if mainProcess() == nil {
            _ = try await NSWorkspace.shared.openApplication(at: path, configuration: config)
            for _ in 0..<40 {
                if mainProcess() != nil { break }
                try await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        guard let running = mainProcess() else { throw failure("未找到 Oppa 主程序") }
        running.activate(options: [])
        app = running
        running.unhide()
        let target = AXUIElementCreateApplication(running.processIdentifier)
        // Electron enables its native accessibility tree on request.
        AXUIElementSetAttributeValue(target, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var lastStatus = AXError.success
        for attempt in 0..<80 {
            var result: CFTypeRef?
            lastStatus = AXUIElementCopyAttributeValue(target, kAXWindowsAttribute as CFString, &result)
            if lastStatus == .apiDisabled { throw failure("请在辅助功能设置中允许当前版本的 OppaMenu") }
            if let windows = result as? [AXUIElement], let window = windows.first, let screen = anchor.screen,
               let primary = NSScreen.screens.first {
                var pos: CFTypeRef?
                var size: CFTypeRef?
                AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &size)
                AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &pos)
                guard let pos, let size, CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { throw failure("无法读取窗口位置") }
                var extent = CGSize.zero
                guard AXValueGetValue(size as! AXValue, .cgSize, &extent) else { throw failure("无法读取窗口尺寸") }
                let frame = screen.visibleFrame
                var point = CGPoint(x: max(frame.minX, min(frame.maxX - extent.width, anchor.frame.midX - extent.width / 2)), y: primary.frame.maxY - frame.maxY + 2)
                guard let value = AXValueCreate(.cgPoint, &point), AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value) == .success else { throw failure("系统未允许移动 Oppa 窗口") }
                original = (window, pos as! AXValue)
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                return
            }
            if attempt == 5 {
                // Oppa handles second-instance by restoring and showing its hidden BrowserWindow.
                let wake = NSWorkspace.OpenConfiguration()
                wake.createsNewApplicationInstance = true
                _ = try await NSWorkspace.shared.openApplication(at: path, configuration: wake)
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        throw failure("Oppa 未返回主窗口（进程 \(running.processIdentifier)，辅助功能状态 \(lastStatus.rawValue)）。请从 Oppa 原图标选择 Open Oppa 后重试。")
    }
    private func failure(_ message: String) -> NSError {
        NSError(domain: "OppaMenu", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
