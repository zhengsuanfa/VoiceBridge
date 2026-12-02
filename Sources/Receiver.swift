// VoiceBridge 接收端：运行在「被远程」的 Mac 上。
// 监听 TCP 端口，收到「配对码\n文字」后把文字放进剪贴板并模拟 ⌘V，
// 粘贴到这台 Mac 当前光标所在的位置，然后恢复原来的剪贴板。
import AppKit
import ApplicationServices


let listenPort: UInt16 = 7788
let maxBytes = 1_000_000

final class Receiver: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var acceptSource: DispatchSourceRead?
    private var listening = false
    private var token = ""
    private let statusLine = NSMenuItem(title: "启动中…", action: nil, keyEquivalent: "")
    private let tokenLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let axLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let lastLine = NSMenuItem(title: "还没有收到文字", action: nil, keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        token = loadOrCreateToken()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: "VoiceBridge 接收端")
        let menu = NSMenu()
        menu.delegate = self
        tokenLine.title = "配对码：\(token)（点击复制）"
        tokenLine.target = self
        tokenLine.action = #selector(copyToken)
        axLine.target = self
        axLine.action = #selector(openAccessibility)
        statusLine.target = self
        statusLine.action = #selector(copyAddress)
        for item in [statusLine, tokenLine, axLine, lastLine] { menu.addItem(item) }
        menu.addItem(.separator())
        let regen = NSMenuItem(title: "重新生成配对码", action: #selector(regenerateToken), keyEquivalent: "")
        regen.target = self
        menu.addItem(regen)
        menu.addItem(NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu

        refreshAccessibility(prompt: true)
        startListener()
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshAccessibility(prompt: false)
        if listening { statusLine.title = readyTitle() }
    }

    // MARK: 配对码

    private func loadOrCreateToken() -> String {
        if let t = UserDefaults.standard.string(forKey: "token"), !t.isEmpty { return t }
        return makeToken()
    }

    private func makeToken() -> String {
        let chars = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let t = String((0..<8).map { _ in chars.randomElement()! })
        UserDefaults.standard.set(t, forKey: "token")
        return t
    }

    @objc private func regenerateToken() {
        token = makeToken()
        tokenLine.title = "配对码：\(token)（点击复制）"
    }

    @objc private func copyToken() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(token, forType: .string)
        tokenLine.title = "配对码：\(token)（已复制 ✓）"
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self else { return }
            self.tokenLine.title = "配对码：\(self.token)（点击复制）"
        }
    }

    // MARK: 权限

    private func refreshAccessibility(prompt: Bool) {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        let ok = AXIsProcessTrustedWithOptions(opts)
        axLine.title = ok ? "辅助功能权限：已开启 ✓" : "辅助功能权限：未开启（点此打开设置）"
    }

    @objc private func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    // MARK: 网络

    // 用 BSD socket 而不是 NWListener：实测 NWListener 收不到 Tailscale 网卡上的连接。
    private func startListener() {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { statusLine.title = "无法创建 socket"; return }
        var off: Int32 = 0, on: Int32 = 1
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size)) // 同时接收 IPv4
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = listenPort.bigEndian
        addr.sin6_addr = in6addr_any
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            statusLine.title = "无法监听端口 \(listenPort)（可能已有一个接收端在运行）"
            close(fd); return
        }
        listening = true
        statusLine.title = readyTitle()
        let queue = DispatchQueue(label: "voicebridge.accept")
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            DispatchQueue.global().async { self?.handle(client) }
        }
        source.resume()
        acceptSource = source
    }

    // 在后台线程读完整个请求（对方发完会关闭写端），再回主线程处理。
    private func handle(_ fd: Int32) {
        var tv = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        var tooLarge = false
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(chunk, count: n)
            if buffer.count > maxBytes { tooLarge = true; break }
        }
        DispatchQueue.main.async {
            let reply = tooLarge ? "ERR 文字太长" : self.process(buffer)
            DispatchQueue.global().async {
                let bytes = Array((reply + "\n").utf8)
                _ = bytes.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
                close(fd)
            }
        }
    }

    /// 优先用 Tailscale 地址（100.x），没有就用局域网地址
    private func preferredAddress() -> String {
        let ips = localIPv4Addresses()
        return ips.first { $0.hasPrefix("100.") } ?? ips.first ?? "?"
    }

    private func readyTitle() -> String {
        "正在接收 · 地址 \(preferredAddress())（点击复制）"
    }

    @objc private func copyAddress() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(preferredAddress(), forType: .string)
        statusLine.title = "正在接收 · 地址 \(preferredAddress())（已复制 ✓）"
    }

    private func process(_ data: Data) -> String {
        guard let raw = String(data: data, encoding: .utf8), let nl = raw.firstIndex(of: "\n") else {
            return "ERR 请求格式不对"
        }
        let given = raw[..<nl].trimmingCharacters(in: .whitespacesAndNewlines)
        let text = String(raw[raw.index(after: nl)...])
        guard given.uppercased() == token else { return "ERR 配对码不对" }

        let trusted = AXIsProcessTrusted()
        refreshAccessibility(prompt: false)
        if text.isEmpty {   // 空文字 = 测试连接
            return trusted ? "OK 连接正常" : "ERR 接收端未开启辅助功能权限"
        }
        guard trusted else { return "ERR 接收端未开启辅助功能权限" }

        paste(text)
        let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        lastLine.title = "最近收到 \(text.count) 字 · \(time)"
        return "OK \(text.count)"
    }

    // MARK: 粘贴

    private func paste(_ text: String) {
        let pb = NSPasteboard.general
        let saved: [NSPasteboardItem] = (pb.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let d = item.data(forType: type) { copy.setData(d, forType: type) }
            }
            return copy
        }
        pb.clearContents()
        pb.setString(text, forType: .string)
        let ourChange = pb.changeCount

        let src = CGEventSource(stateID: .combinedSessionState)
        let vKey: CGKeyCode = 9
        let down = CGEvent(keyboardEventSource: src, virtualKey: vKey, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: vKey, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        // 直接投递给最前面的应用：ToDesk 等远控软件被控时会拦截 HID 层的合成按键。
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            down?.postToPid(pid)
            up?.postToPid(pid)
        } else {
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)
        }

        // 粘贴完成后恢复原来的剪贴板（期间如果剪贴板又被改过就不动）。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            guard pb.changeCount == ourChange else { return }
            pb.clearContents()
            if !saved.isEmpty { pb.writeObjects(saved) }
        }
    }
}

func localIPv4Addresses() -> [String] {
    var result: [String] = []
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return result }
    defer { freeifaddrs(ifaddr) }
    for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
        guard let addr = ptr.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
            let ip = String(cString: host)
            if ip != "127.0.0.1" { result.append(ip) }
        }
    }
    return result
}

let app = NSApplication.shared
let delegate = Receiver()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
