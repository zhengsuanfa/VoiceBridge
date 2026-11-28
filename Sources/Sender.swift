// VoiceBridge 发送端：运行在你「本地操作」的 Mac 上。
//
// 用法和平时用豆包一样：UU 远程窗口在前台时，
//   · 轻按右 Option        → 开始听写；再轻按一次 → 结束
//   · 或 长按左 Fn 说话     → 松开结束
// 结束后文字自动发到远端 Mac 的光标处，焦点自动回到 UU 窗口。不需要按回车。
//
// 原理：UU 窗口不是文本框，豆包没法把字写进去。所以在 UU 前台时，本程序接管豆包的快捷键，
// 先弹出一个本地小浮条拿到输入焦点，再通过输入法菜单的「语音输入」启动豆包；
// 豆包把识别结果写进浮条，结束后程序把文字经 Tailscale 发给远端的接收端。
import AppKit
import ApplicationServices
import Carbon
import IOKit.hid
import Network

let defaultHost = ""   // 被控 Mac 的地址（Tailscale IP），首次运行时在设置里填写
let defaultPort = 7788
let syntheticMarker: Int64 = 0x5642_5247 // 本程序自己发出的按键带这个标记，监听时跳过
let remoteBundlePrefixes = ["com.netease.uuremote"]
let doubaoPrefix = "com.bytedance.inputmethod.doubaoime"

// MARK: - 辅助功能（AX）小工具

func axValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
    return value
}
func axChildren(_ element: AXUIElement) -> [AXUIElement] { axValue(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
func axString(_ element: AXUIElement, _ attribute: String) -> String { axValue(element, attribute) as? String ?? "" }

func postKey(_ code: CGKeyCode) {
    for down in [true, false] {
        guard let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { continue }
        e.flags = []
        e.setIntegerValueField(.eventSourceUserData, value: syntheticMarker)
        e.post(tap: .cghidEventTap)
    }
}

// MARK: - 豆包：选中输入法、启动语音、判断是否还在录音
// 启动方式参考 Remote VoiceIME（MIT）：不模拟快捷键，而是点输入法菜单里的「语音输入」。

enum Doubao {
    private static let worker = DispatchQueue(label: "voicebridge.doubao", qos: .userInitiated)

    static func selectInputSource() -> Bool {
        if let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(), sourceID(current).hasPrefix(doubaoPrefix) { return true }
        let filter = [kTISPropertyInputSourceIsEnabled as String: true] as CFDictionary
        guard let sources = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource] else { return false }
        for s in sources where sourceID(s).hasPrefix(doubaoPrefix) {
            if TISSelectInputSource(s) == noErr { return true }
        }
        return false
    }

    private static func sourceID(_ s: TISInputSource) -> String {
        guard let raw = TISGetInputSourceProperty(s, kTISPropertyInputSourceID) else { return "" }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }

    private static func weAreFront() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() }

    /// 在本程序已在前台、浮条已拿到焦点后调用。依次尝试：
    ///  1. 在菜单栏图标（豆包自己的、系统输入法菜单、控制中心）里找「语音输入」并点击；
    ///  2. 模拟轻按一下右 Option，让豆包按自己的快捷键开始听写，再确认它真的在录音。
    static func start(isCancelled: @escaping () -> Bool, completion: @escaping (String?) -> Void) {
        guard selectInputSource() else { completion("没找到已启用的豆包输入法"); return }
        let owners = ["TextInputMenuAgent", "DoubaoIme", "SystemUIServer", "ControlCenter"]
        let apps = NSWorkspace.shared.runningApplications.filter {
            owners.contains($0.executableURL?.lastPathComponent ?? "") || $0.bundleIdentifier?.hasPrefix(doubaoPrefix) == true
        }
        // 豆包和输入法菜单优先
        let pids = apps.sorted { rank($0) < rank($1) }.map(\.processIdentifier)
        worker.asyncAfter(deadline: .now() + 0.12) {
            let deadline = ProcessInfo.processInfo.systemUptime + 1.0
            while !isCancelled(), !weAreFront(), ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.02) }
            var seen: [String] = []
            if pressVoiceMenu(pids: pids, isCancelled: isCancelled, seen: &seen) {
                DispatchQueue.main.async { completion(nil) }; return
            }
            if isCancelled() { DispatchQueue.main.async { completion("已取消") }; return }
            // 方案 2：模拟右 Option 轻按
            tapRightOption()
            let until = ProcessInfo.processInfo.systemUptime + 1.2
            while ProcessInfo.processInfo.systemUptime < until {
                Thread.sleep(forTimeInterval: 0.1)
                if recordingNow() == true { DispatchQueue.main.async { completion(nil) }; return }
            }
            let found = seen.isEmpty ? "没读到任何菜单栏图标（辅助功能权限？）" : "找到的菜单：" + seen.prefix(8).joined(separator: "、")
            DispatchQueue.main.async { completion("没能启动豆包语音。\(found)") }
        }
    }

    private static func rank(_ app: NSRunningApplication) -> Int {
        if app.bundleIdentifier?.hasPrefix(doubaoPrefix) == true { return 0 }
        return app.executableURL?.lastPathComponent == "TextInputMenuAgent" ? 1 : 2
    }

    private static func tapRightOption() {
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: 61, keyDown: down) else { continue }
            e.type = .flagsChanged
            e.flags = down ? CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x40 | 0x100) : CGEventFlags(rawValue: 0x100)
            e.setIntegerValueField(.eventSourceUserData, value: syntheticMarker)
            e.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.06)
        }
    }

    private static func findVoiceItem(_ element: AXUIElement, depth: Int = 0) -> AXUIElement? {
        guard depth < 6 else { return nil }
        let title = axString(element, kAXTitleAttribute)
        if axString(element, kAXRoleAttribute) == kAXMenuItemRole, title.contains("语音输入") || title.contains("Voice Input") { return element }
        for child in axChildren(element) { if let f = findVoiceItem(child, depth: depth + 1) { return f } }
        return nil
    }

    private static func label(_ item: AXUIElement) -> String {
        for attr in [kAXTitleAttribute, kAXDescriptionAttribute, "AXIdentifier", kAXHelpAttribute] {
            let v = axString(item, attr)
            if !v.isEmpty { return v }
        }
        return "?"
    }

    private static func pressVoiceMenu(pids: [pid_t], isCancelled: () -> Bool, seen: inout [String]) -> Bool {
        for pid in pids {
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root, 0.7)
            guard let raw = axValue(root, "AXExtrasMenuBar"), CFGetTypeID(raw) == AXUIElementGetTypeID() else { continue }
            let bar = unsafeBitCast(raw, to: AXUIElement.self)
            let owner = NSRunningApplication(processIdentifier: pid)?.executableURL?.lastPathComponent ?? "?"
            for item in axChildren(bar) {
                let name = label(item)
                seen.append("\(owner):\(name)")
                // 控制中心 / SystemUIServer 里只看名字像输入法或豆包的图标，别乱点别的
                if owner == "ControlCenter" || owner == "SystemUIServer" {
                    let n = name.lowercased()
                    guard n.contains("豆包") || n.contains("input") || n.contains("输入") || n.contains("textinput") else { continue }
                }
                if isCancelled() || !weAreFront() { return false }
                if axChildren(item).isEmpty {   // 打开菜单的 AXPress 可能阻塞到菜单关闭，放到别的线程
                    DispatchQueue.global(qos: .userInitiated).async { _ = AXUIElementPerformAction(item, kAXPressAction as CFString) }
                }
                let deadline = ProcessInfo.processInfo.systemUptime + 1.0
                repeat {
                    if isCancelled() { _ = AXUIElementPerformAction(item, kAXCancelAction as CFString); return false }
                    if let voice = findVoiceItem(item) {
                        if let enabled = axValue(voice, kAXEnabledAttribute) as? Bool, !enabled { break }
                        if AXUIElementPerformAction(voice, kAXPressAction as CFString) == .success { return true }
                        break
                    }
                    Thread.sleep(forTimeInterval: 0.025)
                } while ProcessInfo.processInfo.systemUptime < deadline
                _ = AXUIElementPerformAction(item, kAXCancelAction as CFString)
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        return false
    }

    /// 同步版：在 worker 线程里用
    private static func recordingNow() -> Bool? {
        let pids = NSWorkspace.shared.runningApplications
            .filter { $0.bundleIdentifier?.hasPrefix(doubaoPrefix) == true }.map(\.processIdentifier)
        var unknown = pids.isEmpty, visible = false
        for pid in pids {
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root, 0.15)
            guard let windows = axValue(root, kAXWindowsAttribute) as? [AXUIElement] else { unknown = true; continue }
            for w in windows where axString(w, kAXRoleAttribute) == "AXSystemDialog" || axString(w, kAXSubroleAttribute) == "AXSystemDialog" {
                visible = true
            }
        }
        return visible ? true : (unknown ? nil : false)
    }

    /// 豆包录音时会显示一个 AXSystemDialog 窗口。返回 nil 表示判断不了。
    static func probeRecording(completion: @escaping (Bool?) -> Void) {
        let pids = NSWorkspace.shared.runningApplications
            .filter { $0.bundleIdentifier?.hasPrefix(doubaoPrefix) == true }.map(\.processIdentifier)
        worker.async {
            var unknown = pids.isEmpty, visible = false
            for pid in pids {
                let root = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(root, 0.15)
                guard let windows = axValue(root, kAXWindowsAttribute) as? [AXUIElement] else { unknown = true; continue }
                for w in windows where axString(w, kAXRoleAttribute) == "AXSystemDialog" || axString(w, kAXSubroleAttribute) == "AXSystemDialog" {
                    visible = true
                }
            }
            DispatchQueue.main.async { completion(visible ? true : (unknown ? nil : false)) }
        }
    }
}

// MARK: - 监听豆包快捷键（右 Option 轻按 / 左 Fn 长按）
//
// 两层：
//  1. IOHID（键盘硬件层）负责「识别」按键。UU 远程在前台时可能自己截走键盘事件或打开「安全输入」，
//     那时普通的事件监听收不到，但硬件层仍然能读到。
//  2. CGEventTap 负责「吞掉」这两个键（能吞就吞），免得 UU 把它们转发给远端、或豆包在 UU 里自己启动。

final class KeyWatcher {
    enum Trigger { case optionTap, fnHoldStart, fnHoldEnd }
    var onTrigger: (Trigger) -> Void = { _ in }
    /// 主线程上调用，判断现在是否该接管（UU 在前台或浮条在用）。
    var isEligible: () -> Bool = { false }
    private(set) var lastKeyNote = "还没检测到右 Option / Fn"

    // ---- 硬件层识别（主线程） ----
    private var hid: IOHIDManager?
    private var optHeld = false, optCombo = false, optDownAt: CFAbsoluteTime = 0
    private var fnHeld = false, fnCombo = false, fnStarted = false, fnGeneration = 0
    private(set) var hidReady = false
    private(set) var hidStatus = "未启动"
    private(set) var tapStatus = "未启动"

    func startHID() -> Bool {
        if hidReady { return true }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching = [[kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard],
                        [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Keypad]] as CFArray
        IOHIDManagerSetDeviceMatchingMultiple(m, matching)
        IOHIDManagerRegisterInputValueCallback(m, { context, _, _, value in
            let me = Unmanaged<KeyWatcher>.fromOpaque(context!).takeUnretainedValue()
            let element = IOHIDValueGetElement(value)
            me.hidValue(page: IOHIDElementGetUsagePage(element), usage: IOHIDElementGetUsage(element),
                        pressed: IOHIDValueGetIntegerValue(value) != 0)
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let result = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        let devices = (IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice>)?.count ?? 0
        // 有的虚拟键盘打不开时整体会返回错误，但其它键盘照样能读，所以只要有设备就算成功。
        guard result == kIOReturnSuccess || devices > 0 else {
            hidStatus = String(format: "失败 0x%08x", UInt32(bitPattern: result))
            IOHIDManagerUnscheduleFromRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            return false
        }
        hid = m
        hidReady = true
        hidStatus = result == kIOReturnSuccess ? "✓ \(devices) 个键盘" : String(format: "✓ \(devices) 个键盘（部分打不开 0x%08x）", UInt32(bitPattern: result))
        return true
    }

    private func hidValue(page: UInt32, usage: UInt32, pressed: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        let isRightOption = page == 0x07 && usage == 0xE6
        let isFn = (page == 0xFF || page == 0xFF00) && usage == 0x03
        if !isRightOption && !isFn {
            // 其它真实按键：说明是组合键，不算轻按/长按
            if page == 0x07 && usage >= 0x04 && usage <= 0xE7 && pressed {
                if optHeld { optCombo = true }
                if fnHeld { fnCombo = true }
            }
            return
        }
        let eligible = isEligible()
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
        let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        lastKeyNote = "最近按键：\(isFn ? "Fn" : "右 Option") \(time) · 前台 \(front) · \(eligible ? "接管" : "不接管")"

        if isRightOption {
            if pressed {
                guard !optHeld else { return }   // 同一次按下可能报两次
                optHeld = true; optCombo = false; optDownAt = now
            } else {
                guard optHeld else { return }
                optHeld = false
                if !optCombo && now - optDownAt < 0.8 && eligible { onTrigger(.optionTap) }
            }
            return
        }
        if pressed {
            guard !fnHeld else { return }
            fnHeld = true; fnCombo = false; fnStarted = false; fnGeneration += 1
            let generation = fnGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard self.fnHeld, !self.fnCombo, self.fnGeneration == generation, self.isEligible() else { return }
                self.fnStarted = true
                self.onTrigger(.fnHoldStart)
            }
        } else {
            guard fnHeld else { return }
            fnHeld = false
            if fnStarted { fnStarted = false; onTrigger(.fnHoldEnd) }
        }
    }

    // ---- 事件层吞键（独立线程） ----
    private let lock = NSLock()
    private var _swallow = false
    /// 由主线程同步：现在是否吞掉右 Option / Fn。
    var swallow: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _swallow }
        set { lock.lock(); _swallow = newValue; lock.unlock() }
    }
    private var tapOptHeld = false, tapOptSwallowed = false, tapFnSwallowed = false
    private(set) var tap: CFMachPort?
    private var thread: Thread?

    func startTap() -> Bool {
        if tap != nil { return true }
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
        guard let created = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                              eventsOfInterest: CGEventMask(mask), callback: { _, type, event, info in
            Unmanaged<KeyWatcher>.fromOpaque(info!).takeUnretainedValue().tapHandle(type, event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { tapStatus = "失败（不能吞键，不影响识别）"; return false }
        tap = created
        tapStatus = "✓"
        let source = CFMachPortCreateRunLoopSource(nil, created, 0)
        let t = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: created, enable: true)
            CFRunLoopRun()
        }
        t.name = "voicebridge.keys"
        t.qualityOfService = .userInteractive
        t.start()
        thread = t
        return true
    }

    private func tapHandle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        }
        if event.getIntegerValueField(.eventSourceUserData) == syntheticMarker { return pass }
        if type == .keyDown {
            if tapOptHeld && tapOptSwallowed {   // 原来是组合键：把吞掉的右 Option 按下补发出去
                tapOptSwallowed = false
                if let down = CGEvent(source: nil) {
                    down.type = .flagsChanged
                    down.setIntegerValueField(.keyboardEventKeycode, value: 61)
                    down.flags = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x40)
                    down.setIntegerValueField(.eventSourceUserData, value: syntheticMarker)
                    down.post(tap: .cghidEventTap)
                }
            }
            return pass
        }
        guard type == .flagsChanged else { return pass }
        switch event.getIntegerValueField(.keyboardEventKeycode) {
        case 61:
            let isDown = event.flags.contains(.maskAlternate) && (event.flags.rawValue & 0x40) != 0
            if isDown {
                tapOptHeld = true
                tapOptSwallowed = swallow
                return tapOptSwallowed ? nil : pass
            }
            tapOptHeld = false
            if tapOptSwallowed { tapOptSwallowed = false; return nil }
            return pass
        case 63, 179:
            if event.flags.contains(.maskSecondaryFn) {
                tapFnSwallowed = swallow
                return tapFnSwallowed ? nil : pass
            }
            if tapFnSwallowed { tapFnSwallowed = false; return nil }
            return pass
        default:
            return pass
        }
    }
}

// MARK: - 小提示条（静默模式下显示状态和识别中的文字，像豆包的小条）

final class StatusPill {
    private let panel: NSPanel
    private let label: NSTextField
    private let box: NSVisualEffectView
    private var hideWork: DispatchWorkItem?
    private var anchor = NSPoint.zero

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 30),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        box = NSVisualEffectView(frame: panel.contentView!.bounds)
        box.material = .hudWindow
        box.blendingMode = .behindWindow
        box.state = .active
        box.wantsLayer = true
        box.layer?.cornerRadius = 15
        box.layer?.masksToBounds = true
        box.autoresizingMask = [.width, .height]

        label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingHead   // 文字太长时只显示最新的部分
        label.maximumNumberOfLines = 1
        box.addSubview(label)
        panel.contentView = box
    }

    /// 记住位置：鼠标（也就是你刚点的远端输入框）上方一点
    func setAnchor(_ point: NSPoint) { anchor = point }

    func show(_ text: String) {
        hideWork?.cancel()
        label.stringValue = text
        let width = min(max(label.intrinsicContentSize.width + 28, 120), 460)
        let height: CGFloat = 30
        var origin = NSPoint(x: anchor.x - width / 2, y: anchor.y + 28)
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(anchor, $0.frame, false) }) ?? NSScreen.main {
            let f = screen.visibleFrame
            origin.x = min(max(origin.x, f.minX + 8), f.maxX - width - 8)
            origin.y = min(max(origin.y, f.minY + 8), f.maxY - height - 8)
        }
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
        label.frame = NSRect(x: 14, y: (height - 18) / 2, width: width - 28, height: 18)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
    }

    /// 显示一下就淡出
    func flash(_ text: String, seconds: Double = 1.2) {
        show(text)
        let work = DispatchWorkItem { [weak self] in self?.fadeOut() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func hide() {
        hideWork?.cancel()
        panel.orderOut(nil)
    }

    private func fadeOut() {
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in self?.panel.orderOut(nil) })
    }
}

// MARK: - 主程序

final class Sender: NSObject, NSApplicationDelegate, NSTextViewDelegate, NSMenuDelegate {
    private enum Phase { case idle, starting, recording, settling, sending, failed }

    private var statusItem: NSStatusItem!
    private var panel: NSPanel!
    private var textView: NSTextView!
    private var hint: NSTextField!
    private var remoteApp: NSRunningApplication?
    private var hotKeyRef: EventHotKeyRef?
    private let keys = KeyWatcher()
    private var phase = Phase.idle { didSet { keys.swallow = eligible } }
    private var frontIsRemote = false { didSet { keys.swallow = eligible } }
    private var frontName = "?"
    private var eligible: Bool { phase != .idle || frontIsRemote }
    private var session = 0
    private var stopRequested = false
    private var settleTimer: Timer?
    private let pill = StatusPill()
    private var pillTimer: Timer?
    private var pillStatus = ""
    private let targetLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let permissionLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let quietItem = NSMenuItem(title: "静默模式（不显示浮条，只看豆包自己的提示）", action: nil, keyEquivalent: "")
    /// 静默模式：浮条透明、不挡鼠标，只在出错时显示。默认开启。
    private var quiet: Bool {
        get { UserDefaults.standard.object(forKey: "quiet") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "quiet") }
    }
    private let keyLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let frontLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")

    private var host: String { UserDefaults.standard.string(forKey: "host") ?? defaultHost }
    private var port: Int { let p = UserDefaults.standard.integer(forKey: "port"); return p > 0 ? p : defaultPort }
    private var token: String { UserDefaults.standard.string(forKey: "token") ?? "" }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        buildEditMenu()
        buildPanel()
        registerHotKey()

        keys.onTrigger = { [weak self] t in self?.handle(t) }
        keys.isEligible = { [weak self] in self?.eligible ?? false }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(frontChanged),
                                                          name: NSWorkspace.didActivateApplicationNotification, object: nil)
        frontChanged()

        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if !CGPreflightListenEventAccess() { _ = CGRequestListenEventAccess() }
        startKeyWatcher()

        if token.isEmpty || host.isEmpty { showSettings() }
    }

    /// 权限刚授予时监听可能还建不起来，每 3 秒重试一次。
    private func startKeyWatcher() {
        let hidOK = keys.startHID()
        let tapOK = keys.startTap()
        updatePermissionLine()
        if !(hidOK && tapOK) { DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.startKeyWatcher() } }
    }

    @objc private func frontChanged() {
        let front = NSWorkspace.shared.frontmostApplication
        let id = front?.bundleIdentifier ?? ""
        frontName = "\(front?.localizedName ?? "?")（\(id)）"
        // 认 UU 远程：Bundle ID 含 uuremote，或程序名以 UU 开头
        frontIsRemote = id.lowercased().contains("uuremote") || remoteBundlePrefixes.contains { id.hasPrefix($0) }
            || (front?.localizedName ?? "").hasPrefix("UU")
    }

    // MARK: 菜单栏

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "mic.badge.plus", accessibilityDescription: "VoiceBridge")
        let menu = NSMenu()
        menu.delegate = self
        updateTargetLine()
        menu.addItem(targetLine)
        permissionLine.target = self
        permissionLine.action = #selector(openPrivacySettings)
        menu.addItem(permissionLine)
        menu.addItem(NSMenuItem(title: "在 UU 窗口里：轻按右 Option，或长按左 Fn", action: nil, keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(keyLine)
        menu.addItem(frontLine)
        menu.addItem(.separator())
        for (title, sel) in [("手动打开输入框（⌃⌥V）", #selector(manualOpen)),
                             ("设置远端…", #selector(showSettings)),
                             ("测试连接", #selector(testConnection))] {
            let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        quietItem.target = self
        quietItem.action = #selector(toggleQuiet)
        quietItem.state = quiet ? .on : .off
        menu.addItem(quietItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    private func updateTargetLine() {
        targetLine.title = host.isEmpty || token.isEmpty ? "远端：还没设置（点「设置远端…」）" : "远端：\(host):\(port)"
    }

    private func updatePermissionLine() {
        let ax = AXIsProcessTrusted(), input = CGPreflightListenEventAccess()
        if ax && input && keys.hidReady {
            permissionLine.title = "权限：已就绪 ✓"
        } else {
            var missing: [String] = []
            if !ax { missing.append("辅助功能") }
            if !input { missing.append("输入监控") }
            permissionLine.title = missing.isEmpty ? "权限：已授权，请退出后重新打开" : "权限：缺少 \(missing.joined(separator: "、"))（点此打开设置）"
        }
    }

    @objc private func toggleQuiet() {
        quiet.toggle()
        quietItem.state = quiet ? .on : .off
    }

    // 诊断：打开菜单时显示最近一次按键和刚才的前台程序
    func menuWillOpen(_ menu: NSMenu) {
        updatePermissionLine()
        keyLine.title = "按键监听：硬件层 \(keys.hidStatus) · 事件层 \(keys.tapStatus)\n\(keys.lastKeyNote)"
        let secure = IsSecureEventInputEnabled() ? " · 安全输入已开启" : ""
        frontLine.title = "上一个前台程序：\(frontName)\(secure)"
    }

    @objc private func openPrivacySettings() {
        let pane = AXIsProcessTrusted() ? "Privacy_ListenEvent" : "Privacy_Accessibility"
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }

    // MARK: 备用快捷键 ⌃⌥V：在任何地方手动打开输入框

    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            let me = Unmanaged<Sender>.fromOpaque(userData!).takeUnretainedValue()
            DispatchQueue.main.async { me.manualOpen() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        let id = EventHotKeyID(signature: OSType(0x5642_5247), id: 1)
        RegisterEventHotKey(UInt32(kVK_ANSI_V), UInt32(controlKey | optionKey), id, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    @objc private func manualOpen() {
        if phase != .idle { finishSession(); return }
        beginSession(startVoice: false)
    }

    // MARK: 听写会话

    private func handle(_ trigger: KeyWatcher.Trigger) {
        switch trigger {
        case .optionTap:
            switch phase {
            case .idle: beginSession(startVoice: true)
            case .starting: stopRequested = true
            case .recording: stopRecording()
            case .settling, .failed: submit()
            case .sending: break
            }
        case .fnHoldStart:
            if phase == .idle { beginSession(startVoice: true) }
        case .fnHoldEnd:
            if phase == .starting { stopRequested = true } else if phase == .recording { stopRecording() }
        }
    }

    private func beginSession(startVoice: Bool) {
        guard !token.isEmpty, !host.isEmpty else { showSettings(); return }
        session += 1
        let current = session
        stopRequested = false
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != getpid() { remoteApp = front }
        textView.string = ""
        pill.setAnchor(NSEvent.mouseLocation)
        showPanel(hidden: startVoice && quiet)
        guard startVoice else {
            phase = .failed   // 手动模式：自己输入或手动用豆包，按 Return 发送
            setHint("输入或用豆包说话，Return 发送 · Esc 取消")
            return
        }
        phase = .starting
        setHint("正在启动豆包语音…")
        setPill("🎙 启动豆包…")
        startPillRefresh()
        Doubao.start(isCancelled: { [weak self] in self?.session != current }) { [weak self] error in
            guard let self, self.session == current, self.phase == .starting else { return }
            if let error {
                self.phase = .failed
                self.setHint("\(error) · 也可直接打字，Return 发送", error: true)
                return
            }
            self.phase = .recording
            self.setHint("正在听写… 再按右 Option（或松开 Fn）结束")
            self.setPill("🎙 听写中")
            if self.stopRequested { self.stopRecording() }
        }
    }

    private func stopRecording() {
        guard phase == .recording else { return }
        phase = .settling
        setHint("正在识别…")
        setPill("⏳ 识别中")
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() { postKey(36) } // Return：让豆包结束并上屏
        settle(session: session, since: Date(), lastSnapshot: "", lastChange: Date())
    }

    /// 等豆包结束录音、文字上屏并稳定后自动发送。
    private func settle(session current: Int, since: Date, lastSnapshot: String, lastChange: Date) {
        settleTimer?.invalidate()
        settleTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: false) { [weak self] _ in
            guard let self, self.session == current, self.phase == .settling else { return }
            let snapshot = self.textView.string + "|\(self.textView.markedRange())"
            let changed = snapshot != lastSnapshot
            let changeTime = changed ? Date() : lastChange
            Doubao.probeRecording { recording in
                guard self.session == current, self.phase == .settling else { return }
                let text = self.textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
                let elapsed = Date().timeIntervalSince(since)
                let stable = Date().timeIntervalSince(changeTime) >= 0.2
                if !text.isEmpty, !self.textView.hasMarkedText(), recording != true, stable {
                    self.submit(); return
                }
                if text.isEmpty, recording != true, elapsed > 2.5 {
                    if self.panelHidden { self.finishSession(); self.pill.flash("没有识别到文字"); return }
                    self.setHint("没有识别到文字")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if self.session == current { self.finishSession() } }
                    return
                }
                if elapsed > 12 {
                    self.phase = .failed
                    self.setHint("还没识别完？确认文字后按 Return 发送，Esc 取消", error: true)
                    return
                }
                self.settle(session: current, since: since, lastSnapshot: snapshot, lastChange: changeTime)
            }
        }
    }

    private func submit() {
        guard phase == .settling || phase == .failed, !textView.hasMarkedText() else { return }
        let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let current = session
        phase = .sending
        setHint("发送中…")
        setPill("↗︎ 发送中 \(text.count) 字")
        let wasHidden = panelHidden
        transmit(text) { [weak self] ok, message in
            guard let self, self.session == current else { return }
            if ok {
                self.finishSession()
                if wasHidden { self.pill.flash("✓ 已发送 \(text.count) 字") }
            } else {
                self.phase = .failed
                self.setHint("发送失败：\(message)（Return 重试，Esc 放弃）", error: true)
            }
        }
    }

    private func finishSession() {
        session += 1
        settleTimer?.invalidate()
        pillTimer?.invalidate()
        pill.hide()
        phase = .idle
        panel.orderOut(nil)
        remoteApp?.activate()
    }

    private func cancelSession() {
        if phase == .starting || phase == .recording || phase == .settling,
           NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() {
            postKey(53) // Esc：让豆包停止录音
        }
        finishSession()
    }

    // MARK: 浮条

    private func buildPanel() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 150),
                        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.title = "VoiceBridge → 远端"
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let scroll = NSScrollView(frame: NSRect(x: 12, y: 54, width: 596, height: 86))
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        textView = NSTextView(frame: scroll.contentView.bounds)
        textView.autoresizingMask = [.width]
        textView.font = .systemFont(ofSize: 18)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.delegate = self
        scroll.documentView = textView
        scroll.drawsBackground = false

        hint = NSTextField(wrappingLabelWithString: "")
        hint.isSelectable = true
        hint.maximumNumberOfLines = 3
        hint.frame = NSRect(x: 12, y: 4, width: 596, height: 46)
        hint.autoresizingMask = [.width]

        panel.contentView?.addSubview(scroll)
        panel.contentView?.addSubview(hint)
    }

    private var panelHidden = false

    /// hidden = true（静默模式）：浮条完全透明、不挡鼠标，放在鼠标位置附近，
    /// 这样豆包自己的录音提示会出现在你刚点的远端输入框旁边。
    private func showPanel(hidden: Bool) {
        panelHidden = hidden
        panel.alphaValue = hidden ? 0 : 1
        panel.ignoresMouseEvents = hidden
        let mouse = NSEvent.mouseLocation
        if hidden {
            // 让浮条里的光标落在鼠标附近
            panel.setFrameOrigin(NSPoint(x: mouse.x - 24, y: mouse.y - panel.frame.height + 50))
        } else {
            placeAtBottom()
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(textView)
    }

    private func placeAtBottom() {
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main {
            let f = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: f.midX - panel.frame.width / 2, y: f.minY + 60))
        }
    }

    /// 出错时把静默的浮条显示出来，让你能看到文字、重试或取消。
    private func reveal() {
        guard panelHidden else { return }
        panelHidden = false
        pillTimer?.invalidate()
        pill.hide()
        placeAtBottom()
        panel.alphaValue = 1
        panel.ignoresMouseEvents = false
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    /// 静默模式下更新小提示条的状态；后面会自动接上识别中的最新文字。
    private func setPill(_ status: String) {
        pillStatus = status
        refreshPill()
    }

    private func refreshPill() {
        guard panelHidden, phase != .idle else { return }
        let text = textView.string.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        pill.show(text.isEmpty ? pillStatus : "\(pillStatus) · \(text)")
    }

    private func startPillRefresh() {
        pillTimer?.invalidate()
        guard panelHidden else { return }
        pillTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in self?.refreshPill() }
    }

    private func setHint(_ text: String, error: Bool = false) {
        hint.stringValue = text
        hint.textColor = error ? .systemRed : .secondaryLabelColor
        if error { reveal() }
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        // 本程序为结束豆包而发的 Return 不当作「发送」
        if NSApp.currentEvent?.cgEvent?.getIntegerValueField(.eventSourceUserData) == syntheticMarker { return true }
        if selector == #selector(NSResponder.insertNewline(_:)) {
            if NSEvent.modifierFlags.contains(.shift) { textView.insertNewlineIgnoringFieldEditor(nil) }
            else if phase == .recording { stopRecording() }
            else { if phase == .settling { phase = .failed }; submit() }
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) { cancelSession(); return true }
        return false
    }

    // MARK: 网络发送：一行配对码 + 文字，读回一行结果

    private func transmit(_ text: String, completion: @escaping (Bool, String) -> Void) {
        guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { completion(false, "端口不对"); return }
        // 不走系统代理（Clash / Surge 等）：代理接不通 Tailscale 地址，会直接把连接关掉。
        let params = NWParameters.tcp
        params.preferNoProxies = true
        let conn = NWConnection(host: NWEndpoint.Host(host), port: p, using: params)
        var done = false
        func finish(_ ok: Bool, _ msg: String) {
            guard !done else { return }
            done = true
            conn.cancel()
            completion(ok, msg)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { finish(false, "连接超时，检查 Tailscale 和接收端是否在运行") }
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let payload = Data((self.token + "\n" + text).utf8)
                conn.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { err in
                    if let err { finish(false, err.localizedDescription) }
                })
                // 回复可能被拆成几段到达，读到换行或对方关闭连接为止。
                var replyData = Data()
                func readReply() {
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, isComplete, err in
                        if let data { replyData.append(data) }
                        if !replyData.contains(0x0A) && !isComplete && err == nil { readReply(); return }
                        let reply = String(decoding: replyData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        if reply.hasPrefix("OK") { finish(true, reply) }
                        else if reply.hasPrefix("ERR ") { finish(false, String(reply.dropFirst(4))) }
                        else if let err { finish(false, err.localizedDescription) }
                        else { finish(false, reply.isEmpty ? "接收端没有回应（连接被关闭）" : "接收端回复异常：\(reply)") }
                    }
                }
                readReply()
            case .failed(let e):
                finish(false, e.localizedDescription)
            case .waiting(let e):
                finish(false, "连不上 \(self.host):\(self.port)（\(e.localizedDescription)）")
            default: break
            }
        }
        conn.start(queue: .main)
    }

    // MARK: 设置与测试

    @objc func showSettings() {
        let a = NSAlert()
        a.messageText = "设置远端 Mac"
        a.informativeText = "地址和配对码都在被控 Mac 菜单栏的 VoiceBridge Receiver 图标里（点一下就能复制）。"
        let hostField = NSTextField(string: host)
        let portField = NSTextField(string: String(port))
        let tokenField = NSTextField(string: token)
        hostField.placeholderString = "被控 Mac 的 Tailscale IP，如 100.x.x.x"
        tokenField.placeholderString = "8 位配对码（可 ⌘V 粘贴）"
        // 剪贴板里正好是一个配对码、且还没填过时，自动填上
        if token.isEmpty, let code = Self.pairingCode(in: NSPasteboard.general.string(forType: .string)) {
            tokenField.stringValue = code
        }
        pasteTarget = tokenField
        let pasteButton = NSButton(title: "粘贴", target: self, action: #selector(pasteToken))
        pasteButton.bezelStyle = .rounded
        let tokenRow = labeled("配对码", tokenField, width: 190)
        (tokenRow as? NSStackView)?.addArrangedSubview(pasteButton)
        let stack = NSStackView(views: [labeled("地址", hostField), labeled("端口", portField), tokenRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame = NSRect(x: 0, y: 0, width: 320, height: 96)
        a.accessoryView = stack
        a.addButton(withTitle: "保存并测试")
        a.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        a.window.initialFirstResponder = tokenField.stringValue.isEmpty ? tokenField : hostField
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let d = UserDefaults.standard
        d.set(hostField.stringValue.trimmingCharacters(in: .whitespaces), forKey: "host")
        d.set(Int(portField.stringValue) ?? defaultPort, forKey: "port")
        d.set(tokenField.stringValue.trimmingCharacters(in: .whitespaces).uppercased(), forKey: "token")
        updateTargetLine()
        testConnection()
    }

    private func labeled(_ title: String, _ field: NSTextField, width: CGFloat = 260) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.widthAnchor.constraint(equalToConstant: 50).isActive = true
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
        return NSStackView(views: [label, field])
    }

    private weak var pasteTarget: NSTextField?

    /// 「粘贴」按钮：把剪贴板里的配对码填进去（会自动去掉空格、「配对码：」前缀等）
    @objc private func pasteToken() {
        let raw = NSPasteboard.general.string(forType: .string)
        if let code = Self.pairingCode(in: raw) {
            pasteTarget?.stringValue = code
        } else if let raw, !raw.isEmpty {
            pasteTarget?.stringValue = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            NSSound.beep()
        }
    }

    /// 从一段文字里找出 8 位配对码（大写字母和数字）
    static func pairingCode(in text: String?) -> String? {
        guard let text else { return nil }
        let upper = text.uppercased()
        guard let r = upper.range(of: "(?<![A-Z0-9])[A-Z0-9]{8}(?![A-Z0-9])", options: .regularExpression) else { return nil }
        return String(upper[r])
    }

    /// 本程序没有菜单栏，输入框默认不响应 ⌘V / ⌘C / ⌘A。加一个隐藏的「编辑」菜单让这些快捷键生效。
    private func buildEditMenu() {
        let main = NSMenu()
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    @objc func testConnection() {
        transmit("") { [weak self] ok, message in
            self?.alert(ok ? "连接正常 ✓ 现在在 UU 窗口里按右 Option 或长按 Fn 试试。" : "连接失败：\(message)")
        }
    }

    private func alert(_ text: String) {
        let a = NSAlert()
        a.messageText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}

let app = NSApplication.shared
let delegate = Sender()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
