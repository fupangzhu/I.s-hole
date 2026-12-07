import AppKit
import WebKit

final class GlassPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class AppDelegate: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem!
    private var panel: GlassPanel!
    private var webView: WKWebView!
    private var backendProcess: Process?

    private var isDetached = false
    private var isAlwaysOnTop = false
    private var savedDetachedFrame: NSRect?
    private let defaultSize = NSSize(width: 410, height: 600)

    private var projectDir: URL {
        // The application bundle sits next to server.py.
        let bundleURL = Bundle.main.bundleURL
        if bundleURL.pathExtension == "app" {
            return bundleURL.deletingLastPathComponent()
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupEditMenu()
        ensureBackendRunning()
        setupStatusBar()
        setupPanel()
        loadBoardURL()
        // Show immediately attached to status bar on launch
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.showAttached()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let proc = backendProcess, proc.isRunning {
            proc.terminate()
        }
    }

    // Standard macOS Edit menu so Cmd+C / Cmd+V / Cmd+A / Cmd+Z work inside WKWebView
    private func setupEditMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit I’s hole", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
    }

    private func isBackendAlive() -> Bool {
        guard let url = URL(string: "http://127.0.0.1:8765/health") else { return false }
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        var req = URLRequest(url: url)
        req.timeoutInterval = 0.6
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                ok = true
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 0.8)
        return ok
    }

    private func ensureBackendRunning() {
        if isBackendAlive() { return }
        let serverScript = projectDir.appendingPathComponent("server.py")
        guard FileManager.default.fileExists(atPath: serverScript.path) else { return }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [serverScript.path]
        proc.currentDirectoryURL = projectDir
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            backendProcess = proc
            for _ in 0..<15 {
                if isBackendAlive() { break }
                Thread.sleep(forTimeInterval: 0.12)
            }
        } catch {
            NSLog("Failed to launch server.py: \(error)")
        }
    }

    private func readPasscode() -> String {
        let cfgURL = projectDir.appendingPathComponent("data/config.json")
        guard let data = try? Data(contentsOf: cfgURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = json["passcode"] as? String else {
            return ""
        }
        return code
    }

    private func makeRingStatusImage() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            let ringRect = rect.insetBy(dx: 3.0, dy: 3.0)
            let path = NSBezierPath(ovalIn: ringRect)
            path.lineWidth = 2.6
            NSColor.labelColor.setStroke()
            path.stroke()
            return true
        }
        img.isTemplate = true
        return img
    }

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = statusItem.button {
            btn.image = makeRingStatusImage()
            btn.image?.accessibilityDescription = "I’s hole"
            btn.toolTip = "I’s hole"
            btn.target = self
            btn.action = #selector(handleStatusClick(_:))
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    private func setupPanel() {
        let frame = NSRect(origin: .zero, size: defaultSize)
        panel = GlassPanel(
            contentRect: frame,
            styleMask: [.borderless, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.minSize = NSSize(width: 340, height: 440)
        panel.maxSize = NSSize(width: 900, height: 1100)
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.level = .popUpMenu
        panel.delegate = self

        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "nativeApp")
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")

        webView = WKWebView(frame: frame, configuration: config)
        webView.autoresizingMask = [.width, .height]
        webView.setValue(false, forKey: "drawsBackground")
        webView.navigationDelegate = self
        webView.uiDelegate = self

        let rootContainer = NSView(frame: frame)
        rootContainer.wantsLayer = true
        rootContainer.layer?.cornerRadius = 26
        rootContainer.layer?.masksToBounds = true

        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: frame)
            glass.autoresizingMask = [.width, .height]
            glass.cornerRadius = 26
            glass.contentView = webView
            rootContainer.addSubview(glass)
        } else {
            let visual = NSVisualEffectView(frame: frame)
            visual.autoresizingMask = [.width, .height]
            visual.material = .hudWindow
            visual.blendingMode = .behindWindow
            visual.state = .active
            visual.wantsLayer = true
            visual.layer?.cornerRadius = 26
            visual.layer?.masksToBounds = true
            visual.addSubview(webView)
            rootContainer.addSubview(visual)
        }

        // Subtle refractive rim border
        let borderOverlay = NSView(frame: frame)
        borderOverlay.autoresizingMask = [.width, .height]
        borderOverlay.wantsLayer = true
        borderOverlay.layer?.cornerRadius = 26
        borderOverlay.layer?.borderWidth = 1
        borderOverlay.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        rootContainer.addSubview(borderOverlay)
        // Make borderOverlay non-interactive so clicks pass through
        borderOverlay.removeFromSuperview()
        rootContainer.layer?.borderWidth = 1
        rootContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor

        panel.contentView = rootContainer
    }

    private func loadBoardURL() {
        let key = readPasscode()
        let urlStr = key.isEmpty
            ? "http://127.0.0.1:8765/?native=1"
            : "http://127.0.0.1:8765/?native=1&key=\(key)"
        if let url = URL(string: urlStr) {
            webView.load(URLRequest(url: url))
        }
    }

    private func syncNativeStateToJS() {
        let js = "window.setNativeState && window.setNativeState({detached: \(isDetached ? "true" : "false"), alwaysOnTop: \(isAlwaysOnTop ? "true" : "false")});"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        syncNativeStateToJS()
    }

    @objc private func handleStatusClick(_ sender: NSStatusBarButton) {
        if let event = NSApp.currentEvent, event.type == .rightMouseUp {
            showContextMenu()
            return
        }
        if panel.isVisible && panel.isKeyWindow {
            panel.orderOut(nil)
        } else if isDetached {
            showDetached()
        } else {
            showAttached()
        }
    }

    private func showContextMenu() {
        let menu = NSMenu()
        let toggleItem = NSMenuItem(
            title: panel.isVisible ? "隐藏窗口" : "显示窗口",
            action: #selector(menuToggleVisible),
            keyEquivalent: ""
        )
        let modeItem = NSMenuItem(
            title: isDetached ? "吸附回状态栏" : "弹出为独立窗口",
            action: #selector(menuToggleMode),
            keyEquivalent: ""
        )
        let pinItem = NSMenuItem(
            title: isAlwaysOnTop ? "取消悬浮置顶" : "始终悬浮置顶",
            action: #selector(menuToggleFloat),
            keyEquivalent: ""
        )
        let browserItem = NSMenuItem(
            title: "在浏览器打开",
            action: #selector(menuOpenBrowser),
            keyEquivalent: ""
        )
        let quitItem = NSMenuItem(
            title: "退出 I’s hole",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        [toggleItem, modeItem, pinItem, .separator(), browserItem, .separator(), quitItem].forEach {
            $0.target = $0.action == #selector(NSApplication.terminate(_:)) ? NSApp : self
            menu.addItem($0)
        }
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func menuToggleVisible() {
        if panel.isVisible {
            panel.orderOut(nil)
        } else if isDetached {
            showDetached()
        } else {
            showAttached()
        }
    }

    @objc private func menuToggleMode() {
        toggleMode()
    }

    @objc private func menuToggleFloat() {
        toggleFloat()
    }

    @objc private func menuOpenBrowser() {
        let key = readPasscode()
        let urlStr = key.isEmpty ? "http://127.0.0.1:8765/" : "http://127.0.0.1:8765/?key=\(key)"
        if let url = URL(string: urlStr) {
            NSWorkspace.shared.open(url)
        }
    }

    private func attachedFrame() -> NSRect {
        let size = defaultSize
        guard let button = statusItem.button,
              let btnWin = button.window,
              let screen = btnWin.screen ?? NSScreen.main else {
            let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            return NSRect(
                x: screenFrame.maxX - size.width - 14,
                y: screenFrame.maxY - size.height - 8,
                width: size.width,
                height: size.height
            )
        }
        let btnRect = btnWin.convertToScreen(button.convert(button.bounds, to: nil))
        let visible = screen.visibleFrame
        var x = btnRect.midX - size.width / 2
        x = max(visible.minX + 10, min(x, visible.maxX - size.width - 10))
        let y = min(btnRect.minY - size.height - 6, visible.maxY - size.height - 6)
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func showAttached() {
        isDetached = false
        panel.level = isAlwaysOnTop ? .floating : .popUpMenu
        let target = attachedFrame()
        panel.setFrame(target, display: true, animate: panel.isVisible)
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            panel.animator().alphaValue = 1
        }
        syncNativeStateToJS()
    }

    private func showDetached() {
        isDetached = true
        panel.level = isAlwaysOnTop ? .floating : .normal
        let target: NSRect
        if let saved = savedDetachedFrame {
            target = saved
        } else {
            let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let w: CGFloat = 460
            let h: CGFloat = 660
            target = NSRect(
                x: visible.maxX - w - 36,
                y: visible.midY - h / 2,
                width: w,
                height: h
            )
        }
        panel.setFrame(target, display: true, animate: panel.isVisible)
        panel.alphaValue = 1
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        syncNativeStateToJS()
    }

    private func toggleMode() {
        if isDetached {
            savedDetachedFrame = panel.frame
            showAttached()
        } else {
            showDetached()
        }
    }

    private func toggleFloat() {
        isAlwaysOnTop.toggle()
        if isDetached {
            panel.level = isAlwaysOnTop ? .floating : .normal
        } else {
            panel.level = isAlwaysOnTop ? .floating : .popUpMenu
        }
        syncNativeStateToJS()
    }

    // Auto-dismiss attached popover when user clicks outside (unless pinned or detached)
    func windowDidResignKey(_ notification: Notification) {
        if !isDetached && !isAlwaysOnTop {
            panel.orderOut(nil)
        }
    }

    func windowDidMove(_ notification: Notification) {
        if isDetached {
            savedDetachedFrame = panel.frame
        }
    }

    func windowDidResize(_ notification: Notification) {
        if isDetached {
            savedDetachedFrame = panel.frame
        }
    }

    // JS -> Native bridge
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }
        switch action {
        case "toggleMode":
            toggleMode()
        case "toggleFloat":
            toggleFloat()
        case "startDrag":
            if !isDetached {
                // Dragging from top bar smoothly detaches into a free floating window
                isDetached = true
                panel.level = isAlwaysOnTop ? .floating : .normal
                syncNativeStateToJS()
            }
            if let event = NSApp.currentEvent {
                panel.performDrag(with: event)
            }
        case "copy":
            if let text = body["text"] as? String {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
            }
        default:
            break
        }
    }

    // Native open panel for file upload button inside WKWebView
    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping ([URL]?) -> Void
    ) {
        let openPanel = NSOpenPanel()
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = false
        openPanel.allowsMultipleSelection = parameters.allowsMultipleSelection
        openPanel.beginSheetModal(for: panel) { response in
            completionHandler(response == .OK ? openPanel.urls : nil)
        }
    }

    // Native confirm alert for JS confirm()
    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        completionHandler(alert.runModal() == .alertFirstButtonReturn)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
