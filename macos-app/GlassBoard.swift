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
    private let connectionPreference = "boardConnection"
    private var boardURL: URL?
    private var boardNavigation: WKNavigation?
    private var retry: DispatchWorkItem?

    private var isHostMode = false
    private var isTakingOver = false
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
        setupStatusBar()
        setupPanel()
        if let saved = UserDefaults.standard.string(forKey: connectionPreference), !saved.isEmpty {
            applyConnection(saved)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.showAttached() }
        } else {
            DispatchQueue.main.async { [weak self] in self?.menuConnectionSettings() }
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

    private func fetchLocalHealth() -> [String: Any]? {
        guard let url = URL(string: "http://127.0.0.1:8765/health") else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var result: [String: Any]?
        var req = URLRequest(url: url)
        req.timeoutInterval = 0.6
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse, http.statusCode == 200,
               let data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               json["ok"] as? Bool == true,
               json["service"] as? String == "lan-paste-board" {
                result = json
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 0.8)
        return result
    }

    private func isBackendAlive() -> Bool {
        guard let health = fetchLocalHealth() else { return false }
        let bindHost = health["bind_host"] as? String ?? "0.0.0.0"
        return bindHost == "0.0.0.0"
    }

    private func stopLocalBackend() {
        if let proc = backendProcess, proc.isRunning {
            proc.terminate()
        }
        backendProcess = nil
        // Also gracefully stop an externally launched local server.py if running on 127.0.0.1:8765
        guard fetchLocalHealth() != nil,
              let url = URL(string: "http://127.0.0.1:8765/api/shutdown") else { return }
        let key = readPasscode()
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 1.0
        if !key.isEmpty {
            req.setValue(key, forHTTPHeaderField: "X-Board-Key")
        }
        let sem = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { _, _, _ in sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + 1.2)
    }

    private func ensureBackendRunning() {
        if isBackendAlive() { return }
        let serverScript = projectDir.appendingPathComponent("server.py")
        guard FileManager.default.fileExists(atPath: serverScript.path) else { return }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [serverScript.path]
        proc.currentDirectoryURL = projectDir
        var environment = ProcessInfo.processInfo.environment
        environment["PASTE_BOARD_HOST"] = "0.0.0.0"
        environment["PASTE_BOARD_PORT"] = "8765"
        environment.removeValue(forKey: "PASTE_BOARD_PASSCODE")
        proc.environment = environment
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            backendProcess = proc
            for _ in 0..<20 {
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

    private func fetchLocalShareURL() -> String? {
        let key = readPasscode()
        var parts = URLComponents(string: "http://127.0.0.1:8765/api/whoami")!
        if !key.isEmpty { parts.queryItems = [URLQueryItem(name: "key", value: key)] }
        guard let url = parts.url else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var shareURL: String?
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.5
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse, http.statusCode == 200,
               let data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let lanIP = json["lan_ip"] as? String, lanIP != "127.0.0.1",
               let winURL = json["windows_url"] as? String, !winURL.isEmpty {
                shareURL = winURL
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 1.8)
        return shareURL
    }

    private func runServerHelper(_ args: [String], extraEnv: [String: String] = [:]) -> String? {
        let serverScript = projectDir.appendingPathComponent("server.py")
        guard FileManager.default.fileExists(atPath: serverScript.path) else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [serverScript.path] + args
        proc.currentDirectoryURL = projectDir
        var env = ProcessInfo.processInfo.environment
        for (k, v) in extraEnv { env[k] = v }
        proc.environment = env
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    private func discoverLanPeers() -> [[String: Any]] {
        guard let out = runServerHelper(["--discover", "--timeout", "1.0"]),
              let data = out.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let peers = json["peers"] as? [[String: Any]] else {
            return []
        }
        return peers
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

        rootContainer.layer?.borderWidth = 1
        rootContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        panel.contentView = rootContainer
    }

    private func parseAddress(_ input: String) -> URL? {
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasScheme = address.contains("://")
        guard var parts = URLComponents(string: hasScheme ? address : "http://\(address)"),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil else { return nil }
        if !hasScheme && parts.port == nil { parts.port = 8765 }
        return parts.url
    }

    private func applyConnection(_ setting: String, stopOldLocal: Bool = true) {
        if setting == "host" {
            ensureBackendRunning()
            var parts = URLComponents(string: "http://127.0.0.1:8765/")!
            let key = readPasscode()
            if !key.isEmpty { parts.queryItems = [URLQueryItem(name: "key", value: key)] }
            boardURL = parts.url
            isHostMode = true
        } else {
            guard let url = parseAddress(setting) else { return }
            if stopOldLocal {
                stopLocalBackend()
            }
            boardURL = url
            isHostMode = false
        }
        UserDefaults.standard.set(setting, forKey: connectionPreference)
        loadBoardURL()
    }

    private func takeoverHost(sourceUrl: String?, sourceKey: String?) {
        if isTakingOver { return }
        isTakingOver = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            // 1. Sync messages & attachments from current remote host if reachable
            if let src = sourceUrl, !src.isEmpty,
               let parsed = URL(string: src),
               parsed.host != "127.0.0.1", parsed.host != "localhost" {
                var args = ["--sync-from", src]
                if let k = sourceKey, !k.isEmpty { args += ["--key", k] }
                _ = self.runServerHelper(args)
            }
            // 2. Start local host server
            self.ensureBackendRunning()
            // 3. Notify old host so all other clients & browsers auto-follow to this Mac
            if let src = sourceUrl, !src.isEmpty,
               let parsed = URL(string: src),
               parsed.host != "127.0.0.1", parsed.host != "localhost",
               let newShareURL = self.fetchLocalShareURL() {
                var args = ["--handoff-to", newShareURL]
                if let k = sourceKey, !k.isEmpty { args += ["--key", k] }
                _ = self.runServerHelper(args, extraEnv: ["PASTE_BOARD_HANDOFF_SOURCE": src])
            }
            DispatchQueue.main.async {
                self.isTakingOver = false
                self.applyConnection("host", stopOldLocal: false)
                if self.boardURL != nil {
                    self.isDetached ? self.showDetached() : self.showAttached()
                }
            }
        }
    }

    private func loadBoardURL() {
        retry?.cancel()
        guard let boardURL, var parts = URLComponents(url: boardURL, resolvingAgainstBaseURL: false) else { return }
        parts.queryItems = (parts.queryItems ?? []).filter { $0.name != "native" } + [URLQueryItem(name: "native", value: "1")]
        if let url = parts.url {
            boardNavigation = webView.load(URLRequest(url: url, timeoutInterval: 8))
        }
    }

    private func retryConnection(_ navigation: WKNavigation?) {
        guard let navigation, navigation === boardNavigation else { return }
        boardNavigation = nil
        webView.loadHTMLString("""
            <!doctype html><meta charset="utf-8"><style>body{font:15px -apple-system,sans-serif;padding:32px;color:CanvasText;background:Canvas;color-scheme:light dark}</style>
            <p>主机暂时离线，正在自动重连。</p><p>可从菜单栏圆环图标打开「连接设置…」切换主机。</p>
            """, baseURL: nil)
        let work = DispatchWorkItem { [weak self] in self?.loadBoardURL() }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        retryConnection(navigation)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        retryConnection(navigation)
    }

    private func syncNativeStateToJS() {
        let role = isHostMode ? "host" : "client"
        let js = "window.setNativeState && window.setNativeState({detached: \(isDetached ? "true" : "false"), alwaysOnTop: \(isAlwaysOnTop ? "true" : "false"), role: \"\(role)\"});"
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
        let connectionItem = NSMenuItem(
            title: isHostMode ? "连接设置…（当前：主机）" : "连接设置…（当前：客户端）",
            action: #selector(menuConnectionSettings),
            keyEquivalent: ""
        )
        let quitItem = NSMenuItem(
            title: "退出 I’s hole",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        [toggleItem, modeItem, pinItem, .separator(), connectionItem, browserItem, .separator(), quitItem].forEach {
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
        if let boardURL { NSWorkspace.shared.open(boardURL) }
    }

    @objc private func menuConnectionSettings() {
        NSApp.activate(ignoringOtherApps: true)
        let settings = NSAlert()
        settings.messageText = "连接设置"
        settings.informativeText = isHostMode
            ? "当前本机作为主机运行。切为连接主机后将停止本机服务。"
            : "选「作为主机」会自动同步当前主机记录并通知其他设备自动切换。"
        settings.addButton(withTitle: isHostMode ? "保持为主机" : "接管为主机")
        settings.addButton(withTitle: "连接主机")
        settings.addButton(withTitle: "取消")
        switch settings.runModal() {
        case .alertFirstButtonReturn:
            if !isHostMode, let current = boardURL {
                let comps = URLComponents(url: current, resolvingAgainstBaseURL: false)
                let key = comps?.queryItems?.first(where: { $0.name == "key" })?.value
                takeoverHost(sourceUrl: current.absoluteString, sourceKey: key)
                return
            } else {
                applyConnection("host", stopOldLocal: false)
            }
        case .alertSecondButtonReturn:
            let peers = discoverLanPeers()
            let join = NSAlert()
            join.messageText = "连接主机"
            if !peers.isEmpty {
                let summary = peers.prefix(3).compactMap { p -> String? in
                    guard let host = p["host"] as? String, let ip = p["ip"] as? String else { return nil }
                    let plat = p["platform"] as? String ?? "Host"
                    return "\(plat) · \(host) (\(ip))"
                }.joined(separator: "\n")
                join.informativeText = "已发现局域网主机（可直接连接或粘贴含口令链接）：\n\(summary)"
            } else {
                join.informativeText = "粘贴主机分享的完整连接地址，或填写局域网 IP。"
            }
            join.addButton(withTitle: "连接")
            join.addButton(withTitle: "取消")
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
            field.placeholderString = "192.168.1.20:8765"
            if let current = UserDefaults.standard.string(forKey: connectionPreference), current != "host" {
                field.stringValue = current
            } else if let firstURL = peers.first?["url"] as? String {
                field.stringValue = firstURL
            }
            join.accessoryView = field
            join.window.initialFirstResponder = field
            while join.runModal() == .alertFirstButtonReturn {
                if let address = parseAddress(field.stringValue) {
                    applyConnection(address.absoluteString)
                    break
                }
                join.informativeText = "请输入有效的主机地址，例如 192.168.1.20:8765。"
            }
        default:
            return
        }
        if boardURL != nil { isDetached ? showDetached() : showAttached() }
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
        let origin = message.frameInfo.securityOrigin
        guard message.frameInfo.isMainFrame, let boardURL,
              origin.protocol == boardURL.scheme, origin.host.lowercased() == boardURL.host?.lowercased() else { return }
        let expectedPort = boardURL.port ?? (boardURL.scheme == "https" ? 443 : 80)
        guard origin.port == expectedPort || (origin.port == 0 && boardURL.port == nil),
              let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }
        switch action {
        case "toggleMode":
            toggleMode()
        case "toggleFloat":
            toggleFloat()
        case "startDrag":
            if !isDetached {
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
        case "openSettings":
            menuConnectionSettings()
        case "switchHost":
            if let target = body["url"] as? String, let parsed = parseAddress(target) {
                applyConnection(parsed.absoluteString)
            }
        case "takeoverHost":
            let srcUrl = body["sourceUrl"] as? String ?? boardURL.absoluteString
            let srcKey = body["sourceKey"] as? String
            takeoverHost(sourceUrl: srcUrl, sourceKey: srcKey)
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
