// VoiceBridge 发送端：运行在你「本地操作」的 Mac 上。
//
// 用法和平时用豆包一样：远控软件（UU 远程、RustDesk、ToDesk 等）的窗口在前台时，
//   · 轻按右 Option        → 开始听写；再轻按一次 → 结束
//   · 或 长按左 Fn 说话     → 松开结束
// 结束后文字自动发到远端 Mac 的光标处，焦点自动回到远控窗口。不需要按回车。
//
// 原理：远控窗口不是文本框，豆包没法把字写进去。所以在远控窗口前台时，本程序接管豆包的快捷键，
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
// MARK: - 远控软件识别：内置常见软件 + 用户在菜单里一键添加 / 排除（不用改代码）

enum RemoteClients {
    /// 内置：程序标识（Bundle ID，转小写后）包含这段字样就算远控软件
    static let builtIn: [(name: String, token: String)] = [
        ("UU远程", "uuremote"),
        ("RustDesk", "rustdesk"),
        ("ToDesk", "todesk"),
        ("向日葵", "com.oray."),
        ("TeamViewer", "teamviewer"),
        ("AnyDesk", "anydesk"),
        ("Parsec", "parsec"),
        ("微软远程桌面 / Windows App", "com.microsoft.rdc"),
        ("屏幕共享", "com.apple.screensharing"),
        ("VNC Viewer", "vncviewer"),
        ("Jump Desktop", "jump.mac"),
        ("Splashtop", "splashtop"),
        ("Moonlight", "moonlight"),
        ("NoMachine", "nomachine"), ("CrossDesk", "crossdesk"),
    ]

    /// 内置名单的显示名（去重）
    static var builtInNames: [String] {
        var seen = Set<String>()
        return builtIn.map(\.name).filter { seen.insert($0).inserted }
    }

    /// 用户手动加入的程序（Bundle ID）
    static var custom: [String] {
        get { UserDefaults.standard.stringArray(forKey: "customRemoteApps") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "customRemoteApps") }
    }

    /// 用户手动排除的程序（误判时用）
    static var excluded: [String] {
        get { UserDefaults.standard.stringArray(forKey: "excludedRemoteApps") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "excludedRemoteApps") }
    }

    static func builtInName(for bundleID: String) -> String? {
        let id = bundleID.lowercased()
        return builtIn.first { id.contains($0.token) }?.name
    }

    /// 这个程序是不是远控软件：排除名单 > 自定义名单 > 内置名单
    static func isRemote(bundleID: String, custom: [String], excluded: [String]) -> Bool {
        guard !bundleID.isEmpty, !bundleID.hasPrefix("local.voicebridge") else { return false }
        if excluded.contains(bundleID) { return false }
        if custom.contains(bundleID) { return true }
        return builtInName(for: bundleID) != nil
    }

    static func isRemote(_ bundleID: String) -> Bool { isRemote(bundleID: bundleID, custom: custom, excluded: excluded) }
}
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
//  1. IOHID（键盘硬件层）负责「识别」按键。远控软件在前台时可能自己截走键盘事件或打开「安全输入」，
//     那时普通的事件监听收不到，但硬件层仍然能读到。
//  2. CGEventTap 负责「吞掉」这两个键（能吞就吞），免得远控软件把它们转发给远端、或豆包在远控窗口里自己启动。

final class KeyWatcher {
    enum Trigger { case optionTap, fnHoldStart, fnHoldEnd }
    var onTrigger: (Trigger) -> Void = { _ in }
    /// 主线程上调用，判断现在是否该接管（远控窗口在前台或浮条在用）。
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

// MARK: - 远端设备（可以有多台，按远控窗口标题自动选择）

struct Remote: Codable, Equatable {
    var id = UUID().uuidString
    var name: String
    var host: String
    var port: Int = defaultPort
    var token: String
    /// 远控窗口标题里包含这段文字时，发到这台设备。只有一台设备时可以留空。
    var keyword: String = ""
}

enum RemoteStore {
    static func load() -> [Remote] {
        let d = UserDefaults.standard
        if let data = d.data(forKey: "remotes"), let list = try? JSONDecoder().decode([Remote].self, from: data) { return list }
        // 旧版只保存了一台：迁移成设备列表
        if let host = d.string(forKey: "host"), !host.isEmpty, let token = d.string(forKey: "token"), !token.isEmpty {
            let p = d.integer(forKey: "port")
            let list = [Remote(name: "远端 1", host: host, port: p > 0 ? p : defaultPort, token: token)]
            save(list)
            return list
        }
        return []
    }

    static func save(_ list: [Remote]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(list), forKey: "remotes")
    }

    /// 按窗口标题选设备：关键词命中的里面取最长（最具体）的；没命中但只有一台时就用它。
    static func match(title: String, in list: [Remote]) -> Remote? {
        resolve(title: title, windowRemoteID: nil, in: list)
    }

    /// 选设备的完整顺序：
    ///  1. 这个窗口被手动指定过（或上次选过）的设备 —— 远控软件全屏时窗口没有标题，靠这个区分
    ///  2. 窗口标题包含某台设备的关键词（取最长的）
    ///  3. 只有一台设备就用它
    static func resolve(title: String, windowRemoteID: String?, in list: [Remote]) -> Remote? {
        if let id = windowRemoteID, let r = list.first(where: { $0.id == id }) { return r }
        let hits = list.filter { !$0.keyword.isEmpty && !title.isEmpty && title.localizedCaseInsensitiveContains($0.keyword) }
        if let best = hits.max(by: { $0.keyword.count < $1.keyword.count }) { return best }
        return list.count == 1 ? list[0] : nil
    }
}

/// 某个程序在当前桌面上最前面的普通窗口编号。远控软件全屏时每个窗口独占一个桌面，就是你正在看的那个。
/// 窗口编号在窗口关闭前不会变（重新连接、新开窗口会变）。
func frontWindowNumber(of app: NSRunningApplication?) -> Int? {
    guard let pid = app?.processIdentifier,
          let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    else { return nil }
    for w in list where (w[kCGWindowOwnerPID as String] as? pid_t) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
        return w[kCGWindowNumber as String] as? Int
    }
    return nil
}

/// 读取某个程序当前窗口的标题（需要辅助功能权限）
func focusedWindowTitle(of app: NSRunningApplication?) -> String {
    guard let app else { return "" }
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, 0.3)
    for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
        if let raw = axValue(root, attr), CFGetTypeID(raw) == AXUIElementGetTypeID() {
            let title = axString(unsafeBitCast(raw, to: AXUIElement.self), kAXTitleAttribute)
            if !title.isEmpty { return title }
        }
    }
    return ""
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

    private var remotes = RemoteStore.load()
    /// 本次听写要发往的设备；nil 表示还不知道（多台设备且窗口没匹配上）
    private var target: Remote?
    /// 本次听写开始时 远控窗口的标题
    private var targetTitle = ""
    /// 本次听写开始时 远控窗口的编号（全屏无标题时用它区分窗口）
    private var targetWindow: Int?
    /// 窗口编号 → 设备 id。手动指定或选过一次就记住，窗口关掉后自然失效（只存在内存里）。
    private var windowTargets: [Int: String] = [:]
    /// 打开菜单时 远控软件当前窗口的编号，「当前窗口改发到」用
    private var menuWindow: Int?
    private let assignItem = NSMenuItem(title: "当前远控窗口改发到", action: nil, keyEquivalent: "")
    private let clientsItem = NSMenuItem(title: "远控软件", action: nil, keyEquivalent: "")
    /// 打开菜单时的前台程序（菜单栏图标不会抢前台，所以就是你正在用的那个）
    private var menuFrontApp: NSRunningApplication?
    private let devicesItem = NSMenuItem(title: "远端设备", action: nil, keyEquivalent: "")
    private var chooser: NSPopUpButton!
    private var targetSuffix: String { remotes.count > 1 ? (target.map { " → \($0.name)" } ?? " → ？") : "" }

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

        if remotes.isEmpty { editRemote(nil) }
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
        // 认远控软件：内置常见软件 + 菜单里手动加入的（排除名单优先）
        frontIsRemote = front?.processIdentifier != getpid() && RemoteClients.isRemote(id)
    }

    // MARK: 菜单栏

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "mic.badge.plus", accessibilityDescription: "VoiceBridge")
        let menu = NSMenu()
        menu.delegate = self
        updateTargetLine()
        menu.addItem(targetLine)
        menu.addItem(assignItem)
        permissionLine.target = self
        permissionLine.action = #selector(openPrivacySettings)
        menu.addItem(permissionLine)
        menu.addItem(NSMenuItem(title: "在远控窗口里：轻按右 Option，或长按左 Fn", action: nil, keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(keyLine)
        menu.addItem(frontLine)
        menu.addItem(.separator())
        menu.addItem(devicesItem)
        rebuildDevicesMenu()
        menu.addItem(clientsItem)
        rebuildClientsMenu()
        for (title, sel) in [("手动打开输入框（⌃⌥V）", #selector(manualOpen)),
                             ("测试全部连接", #selector(testConnection))] {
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

    /// 第一行：当前 远控窗口会发到哪台设备
    private func updateTargetLine() {
        if remotes.isEmpty { targetLine.title = "远端：还没添加设备（远端设备 → 添加）"; return }
        let front = NSWorkspace.shared.frontmostApplication
        guard frontIsRemote, front?.processIdentifier != getpid() else {
            targetLine.title = remotes.count == 1 ? "远端：\(remotes[0].name)（\(remotes[0].host)）" : "远端：\(remotes.count) 台设备，按远控窗口标题自动选择"
            return
        }
        let title = focusedWindowTitle(of: front)
        let window = frontWindowNumber(of: front)
        menuWindow = window
        let shown = title.isEmpty ? "（无标题" + (window.map { "，窗口 #\($0)" } ?? "") + "）" : "「\(title)」"
        if let r = RemoteStore.resolve(title: title, windowRemoteID: window.flatMap { windowTargets[$0] }, in: remotes) {
            targetLine.title = "当前 远控窗口\(shown) → \(r.name)"
        } else {
            targetLine.title = "当前 远控窗口\(shown) → 还没对应设备（听写后会让你选）"
        }
        // 「当前 远控窗口改发到」：多台设备、且能拿到窗口编号时才显示
        let sub = NSMenu()
        for (i, r) in remotes.enumerated() {
            let item = NSMenuItem(title: r.name, action: #selector(assignWindow(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            if let w = window, windowTargets[w] == r.id { item.state = .on }
            sub.addItem(item)
        }
        assignItem.submenu = sub
        assignItem.isHidden = remotes.count < 2 || window == nil
    }

    /// 手动把当前 远控窗口指定给某台设备（优先于标题关键词，窗口开着期间一直有效）
    @objc private func assignWindow(_ sender: NSMenuItem) {
        guard let w = menuWindow, remotes.indices.contains(sender.tag) else { return }
        windowTargets[w] = remotes[sender.tag].id
        pill.setAnchor(NSEvent.mouseLocation)
        pill.flash("当前窗口 → \(remotes[sender.tag].name)")
    }

    /// 「远控软件」子菜单：看支持哪些；把当前前台程序加入 / 排除；移除自定义的
    private func rebuildClientsMenu() {
        let sub = NSMenu()
        let front = NSWorkspace.shared.frontmostApplication
        menuFrontApp = front?.processIdentifier == getpid() ? nil : front
        if let app = menuFrontApp, let id = app.bundleIdentifier {
            let name = app.localizedName ?? id
            if RemoteClients.isRemote(id) {
                let tip = NSMenuItem(title: "「\(name)」已识别为远控软件 ✓", action: nil, keyEquivalent: "")
                sub.addItem(tip)
                let off = NSMenuItem(title: "不要把「\(name)」当作远控软件", action: #selector(excludeFrontApp), keyEquivalent: "")
                off.target = self
                sub.addItem(off)
            } else {
                let on = NSMenuItem(title: "把「\(name)」当作远控软件", action: #selector(addFrontApp), keyEquivalent: "")
                on.target = self
                sub.addItem(on)
            }
            sub.addItem(.separator())
        }
        sub.addItem(NSMenuItem(title: "内置支持：", action: nil, keyEquivalent: ""))
        // 每行放几个名字，免得菜单太宽
        let names = RemoteClients.builtInNames
        stride(from: 0, to: names.count, by: 5).forEach { i in
            sub.addItem(NSMenuItem(title: "  " + names[i..<min(i + 5, names.count)].joined(separator: "、"), action: nil, keyEquivalent: ""))
        }
        let custom = RemoteClients.custom, excluded = RemoteClients.excluded
        if !custom.isEmpty || !excluded.isEmpty { sub.addItem(.separator()) }
        for id in custom {
            let item = NSMenuItem(title: "自定义：\(appName(id))（点击移除）", action: #selector(removeCustomApp(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = id
            sub.addItem(item)
        }
        for id in excluded {
            let item = NSMenuItem(title: "已排除：\(appName(id))（点击恢复）", action: #selector(removeExcludedApp(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = id
            sub.addItem(item)
        }
        clientsItem.submenu = sub
    }

    private func appName(_ bundleID: String) -> String {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        return bundleID
    }

    @objc private func addFrontApp() {
        guard let id = menuFrontApp?.bundleIdentifier else { return }
        RemoteClients.excluded.removeAll { $0 == id }
        if RemoteClients.builtInName(for: id) == nil, !RemoteClients.custom.contains(id) { RemoteClients.custom.append(id) }
        frontChanged()
        pill.setAnchor(NSEvent.mouseLocation)
        pill.flash("已加入：\(menuFrontApp?.localizedName ?? id)，现在可以按右 Option 了")
    }

    @objc private func excludeFrontApp() {
        guard let id = menuFrontApp?.bundleIdentifier else { return }
        RemoteClients.custom.removeAll { $0 == id }
        if RemoteClients.builtInName(for: id) != nil, !RemoteClients.excluded.contains(id) { RemoteClients.excluded.append(id) }
        frontChanged()
    }

    @objc private func removeCustomApp(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        RemoteClients.custom.removeAll { $0 == id }
        frontChanged()
    }

    @objc private func removeExcludedApp(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        RemoteClients.excluded.removeAll { $0 == id }
        frontChanged()
    }

    /// 「远端设备」子菜单：每台设备可编辑 / 测试 / 删除，最后是「添加」
    private func rebuildDevicesMenu() {
        let sub = NSMenu()
        for (i, r) in remotes.enumerated() {
            let item = NSMenuItem(title: "\(r.name)（\(r.host)）" + (r.keyword.isEmpty ? "" : "· 窗口含「\(r.keyword)」"), action: nil, keyEquivalent: "")
            let actions = NSMenu()
            for (title, sel) in [("编辑…", #selector(editRemoteItem(_:))), ("测试连接", #selector(testRemoteItem(_:))), ("删除", #selector(deleteRemoteItem(_:)))] {
                let a = NSMenuItem(title: title, action: sel, keyEquivalent: "")
                a.target = self
                a.tag = i
                actions.addItem(a)
            }
            item.submenu = actions
            sub.addItem(item)
        }
        if !remotes.isEmpty { sub.addItem(.separator()) }
        let add = NSMenuItem(title: "添加远端设备…", action: #selector(addRemoteItem), keyEquivalent: "")
        add.target = self
        sub.addItem(add)
        devicesItem.title = "远端设备（\(remotes.count) 台）"
        devicesItem.submenu = sub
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
        frontChanged()
        updateTargetLine()
        rebuildClientsMenu()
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
        guard !remotes.isEmpty else { editRemote(nil); return }
        session += 1
        let current = session
        stopRequested = false
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != getpid() { remoteApp = front }
        // 同一个远控软件的多个窗口属于同一个程序，只能靠窗口标题区分发往哪台设备
        targetTitle = frontIsRemote ? focusedWindowTitle(of: front) : ""
        targetWindow = frontIsRemote ? frontWindowNumber(of: front) : nil
        target = RemoteStore.resolve(title: targetTitle, windowRemoteID: targetWindow.flatMap { windowTargets[$0] }, in: remotes)
        chooser.isHidden = true
        panel.title = "VoiceBridge → \(target?.name ?? "远端")"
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
        setPill("🎙 启动豆包…\(targetSuffix)")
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
            self.setPill("🎙 听写中\(self.targetSuffix)")
            if self.stopRequested { self.stopRecording() }
        }
    }

    private func stopRecording() {
        guard phase == .recording else { return }
        phase = .settling
        setHint("正在识别…")
        setPill("⏳ 识别中\(targetSuffix)")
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
        guard let remote = target else { askForTarget(); return }
        let current = session
        phase = .sending
        setHint("发送到 \(remote.name)…")
        setPill("↗︎ 发送中 \(text.count) 字\(targetSuffix)")
        let wasHidden = panelHidden
        transmit(text, to: remote) { [weak self] ok, message in
            guard let self, self.session == current else { return }
            if ok {
                self.finishSession()
                if wasHidden { self.pill.flash("✓ 已发送 \(text.count) 字" + (self.remotes.count > 1 ? " → \(remote.name)" : "")) }
            } else {
                self.phase = .failed
                self.setHint("发送失败：\(message)（Return 重试，Esc 放弃）", error: true)
            }
        }
    }

    /// 多台设备、而这个 远控窗口还没对应设备：展开输入框，让用户选一台，并记住这个窗口。
    private func askForTarget() {
        phase = .failed
        chooser.removeAllItems()
        chooser.addItem(withTitle: "发送到…")
        for r in remotes { chooser.addItem(withTitle: r.name) }
        chooser.isHidden = false
        if targetTitle.isEmpty {
            setHint("这个 远控窗口（全屏、没有标题）还没对应设备：在右边选一台，这个窗口开着期间都会自动发过去", error: true)
        } else {
            setHint("远控窗口「\(targetTitle)」还没对应设备：在右边选一台，以后这个窗口会自动发过去", error: true)
        }
    }

    @objc private func chooseTarget(_ sender: NSPopUpButton) {
        let i = sender.indexOfSelectedItem - 1
        guard remotes.indices.contains(i) else { return }
        // 记住这个窗口（全屏无标题时只能靠窗口编号）
        if let w = targetWindow { windowTargets[w] = remotes[i].id }
        // 记住：以后标题含这段文字的 远控窗口都发到这台（关键词已有的话不覆盖）
        if remotes[i].keyword.isEmpty && !targetTitle.isEmpty {
            remotes[i].keyword = targetTitle
            RemoteStore.save(remotes)
            rebuildDevicesMenu()
        }
        target = remotes[i]
        chooser.isHidden = true
        panel.title = "VoiceBridge → \(remotes[i].name)"
        submit()
    }

    private func finishSession() {
        session += 1
        target = nil
        chooser.isHidden = true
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

        chooser = NSPopUpButton(frame: NSRect(x: 448, y: 12, width: 160, height: 26), pullsDown: false)
        chooser.autoresizingMask = [.minXMargin]
        chooser.target = self
        chooser.action = #selector(chooseTarget(_:))
        chooser.isHidden = true

        panel.contentView?.addSubview(scroll)
        panel.contentView?.addSubview(hint)
        panel.contentView?.addSubview(chooser)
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

    private func transmit(_ text: String, to remote: Remote, completion: @escaping (Bool, String) -> Void) {
        let host = remote.host, port = remote.port, token = remote.token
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
                let payload = Data((token + "\n" + text).utf8)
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
                finish(false, "连不上 \(host):\(port)（\(e.localizedDescription)）")
            default: break
            }
        }
        conn.start(queue: .main)
    }

    // MARK: 设置与测试

    @objc private func addRemoteItem() { editRemote(nil) }
    @objc private func editRemoteItem(_ sender: NSMenuItem) { editRemote(sender.tag) }

    @objc private func testRemoteItem(_ sender: NSMenuItem) {
        guard remotes.indices.contains(sender.tag) else { return }
        let r = remotes[sender.tag]
        transmit("", to: r) { [weak self] ok, message in
            self?.alert(ok ? "\(r.name)：连接正常 ✓" : "\(r.name)：连接失败：\(message)")
        }
    }

    @objc private func deleteRemoteItem(_ sender: NSMenuItem) {
        guard remotes.indices.contains(sender.tag) else { return }
        let a = NSAlert()
        a.messageText = "删除设备「\(remotes[sender.tag].name)」？"
        a.addButton(withTitle: "删除")
        a.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        remotes.remove(at: sender.tag)
        RemoteStore.save(remotes)
        rebuildDevicesMenu()
        updateTargetLine()
    }

    private var lastRemoteTitle = ""
    private weak var keywordTarget: NSTextField?

    /// 添加（index = nil）或编辑一台远端设备
    func editRemote(_ index: Int?) {
        let editing = index.flatMap { remotes.indices.contains($0) ? remotes[$0] : nil }
        // 记下当前 远控窗口标题，方便一键填进「窗口标题包含」
        let front = NSWorkspace.shared.frontmostApplication
        if frontIsRemote { lastRemoteTitle = focusedWindowTitle(of: front) }

        let a = NSAlert()
        a.messageText = editing == nil ? "添加远端设备" : "编辑「\(editing!.name)」"
        a.informativeText = "地址和配对码在被控 Mac 菜单栏的 VoiceBridge Receiver 图标里（点一下就能复制）。\n同时控制多台时，填「窗口标题包含」：远控窗口标题里含这段文字，就发到这台。"
        let nameField = NSTextField(string: editing?.name ?? "远端 \(remotes.count + 1)")
        let hostField = NSTextField(string: editing?.host ?? "")
        let portField = NSTextField(string: String(editing?.port ?? defaultPort))
        let tokenField = NSTextField(string: editing?.token ?? "")
        let keywordField = NSTextField(string: editing?.keyword ?? "")
        hostField.placeholderString = "被控 Mac 的 Tailscale IP，如 100.x.x.x"
        tokenField.placeholderString = "8 位配对码（可 ⌘V 粘贴）"
        keywordField.placeholderString = remotes.isEmpty ? "只有一台设备时可留空" : "例如 远控窗口标题里的设备名"
        if tokenField.stringValue.isEmpty, let code = Self.pairingCode(in: NSPasteboard.general.string(forType: .string)) {
            tokenField.stringValue = code
        }
        pasteTarget = tokenField
        keywordTarget = keywordField
        let pasteButton = NSButton(title: "粘贴", target: self, action: #selector(pasteToken))
        pasteButton.bezelStyle = .rounded
        let tokenRow = labeled("配对码", tokenField, width: 190)
        (tokenRow as? NSStackView)?.addArrangedSubview(pasteButton)
        var rows: [NSView] = [labeled("名称", nameField), labeled("地址", hostField), labeled("端口", portField), tokenRow]
        let keywordRow = labeled("窗口含", keywordField, width: lastRemoteTitle.isEmpty ? 260 : 150)
        if !lastRemoteTitle.isEmpty {
            let useTitle = NSButton(title: "用当前窗口标题", target: self, action: #selector(fillKeyword))
            useTitle.bezelStyle = .rounded
            (keywordRow as? NSStackView)?.addArrangedSubview(useTitle)
        }
        rows.append(keywordRow)
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame = NSRect(x: 0, y: 0, width: 330, height: 160)
        a.accessoryView = stack
        a.addButton(withTitle: "保存并测试")
        a.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        a.window.initialFirstResponder = hostField.stringValue.isEmpty ? hostField : nameField
        guard a.runModal() == .alertFirstButtonReturn else { return }

        let host = hostField.stringValue.trimmingCharacters(in: .whitespaces)
        let token = tokenField.stringValue.trimmingCharacters(in: .whitespaces).uppercased()
        guard !host.isEmpty, !token.isEmpty else { alert("地址和配对码都要填。"); return }
        var r = editing ?? Remote(name: "", host: "", token: "")
        r.name = nameField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty ? host : nameField.stringValue.trimmingCharacters(in: .whitespaces)
        r.host = host
        r.port = Int(portField.stringValue) ?? defaultPort
        r.token = token
        r.keyword = keywordField.stringValue.trimmingCharacters(in: .whitespaces)
        if let index, remotes.indices.contains(index) { remotes[index] = r } else { remotes.append(r) }
        RemoteStore.save(remotes)
        rebuildDevicesMenu()
        updateTargetLine()
        transmit("", to: r) { [weak self] ok, message in
            self?.alert(ok ? "\(r.name)：连接正常 ✓ 现在在 远控窗口里按右 Option 或长按 Fn 试试。" : "\(r.name)：连接失败：\(message)")
        }
    }

    @objc private func fillKeyword() { keywordTarget?.stringValue = lastRemoteTitle }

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

    /// 依次测试所有设备
    @objc func testConnection() {
        guard !remotes.isEmpty else { editRemote(nil); return }
        var results = [String](repeating: "", count: remotes.count)
        var pending = remotes.count
        for (i, r) in remotes.enumerated() {
            transmit("", to: r) { [weak self] ok, message in
                results[i] = ok ? "✓ \(r.name)：连接正常" : "✗ \(r.name)：\(message)"
                pending -= 1
                if pending == 0 { self?.alert(results.joined(separator: "\n")) }
            }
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
