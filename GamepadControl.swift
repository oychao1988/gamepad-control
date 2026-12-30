import SwiftUI
import IOKit.hid
import ApplicationServices
import Carbon.HIToolbox
import AppKit
import Combine
import QuartzCore
import Network
import UniformTypeIdentifiers

// MARK: - 诊断日志

/// 只记录异常事件（输入循环断档、上报断档、网页接管），不做逐次操作记录。
/// 写文件放在独立串行队列，避免在 8ms 输入循环里同步做磁盘 I/O。
final class DiagnosticsLog {
    static let shared = DiagnosticsLog()
    private let queue = DispatchQueue(label: "local.oychao.gamepad.diagnostics", qos: .utility)
    private let url: URL
    private var handle: FileHandle? = nil
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private init() {
        let fm = FileManager.default
        guard let library = fm.urls(for: .libraryDirectory, in: .userDomainMask).first else {
            url = URL(fileURLWithPath: "/tmp/GamepadControl-diagnostics.log")
            return
        }
        let dir = library.appendingPathComponent("Logs/GamepadControl", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("diagnostics.log")
        // 超过 2MB 换新文件，旧文件只留一份，避免日志无限增长。
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber, size.intValue > 2_000_000 {
            let old = dir.appendingPathComponent("diagnostics.old.log")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: url, to: old)
        }
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
    }

    func log(_ message: String) {
        queue.async { [weak self] in
            guard let self, let handle = self.handle else { return }
            let stamp = self.formatter.string(from: Date())
            try? handle.write(contentsOf: Data("\(stamp) \(message)\n".utf8))
        }
    }
}

// MARK: - 手柄状态

struct PadState: Equatable {
    var lx = 128, ly = 128
    var rx = 128, ry = 128
    var lt = 0, rt = 0
    var hat = 15
    var buttons: Set<Int> = []
    /// Switch Pro 的 ZL/ZR 只有 0/255，没有可插值的模拟量。
    var isSwitchPro = false
}

/// 手柄 HID 协议。北通鲲鹏20 在接收器/有线模式下可能回退成 Switch Pro 模式，
/// 需要单独解析 0x30 报文。
private enum HIDProtocol {
    case xinput
    case switchPro
    /// Xbox 兼容的蓝牙 HID 手柄（北通鲲鹏20 的 XINPUT 蓝牙档会伪装成 045E:02E0）。
    case xboxBluetooth
}

struct LogLine: Identifiable {
    let id = UUID()
    let t: String
    let text: String
}

enum PadMode: Int, CaseIterable, Codable {
    case mouse = 0, browser, media, rider

    var title: String {
        switch self {
        case .mouse: return "鼠标"
        case .browser: return "浏览器"
        case .media: return "媒体"
        case .rider: return "机器人"
        }
    }
}

struct PadTrigger: Hashable, Codable {
    var mods: [Int] = []   // 修饰键（M1=14 / M2=15），空 = 单键
    var button: Int = 0    // 主按键（1-15, 30/31=LT/RT, 101-104=十字键方向）
    init(mods: [Int] = [], button: Int = 0) { self.mods = mods; self.button = button }
    init(layer: Int, button: Int) { self.mods = layer == 0 ? [] : [layer]; self.button = button }
    var label: String {
        let parts = mods.map { PadTrigger.buttonTitle($0) } + [PadTrigger.buttonTitle(button)]
        return parts.joined(separator: " + ")
    }
    /// 旧版本/早期捕获可能把 LT/RT 记成原始位号 9/10，统一成 30/31（LT/RT）。
    var normalized: PadTrigger {
        var t = self
        if t.button == 9 { t.button = 30 }
        if t.button == 10 { t.button = 31 }
        t.mods = t.mods.map { $0 == 9 ? 30 : ($0 == 10 ? 31 : $0) }
        return t
    }
    static func buttonTitle(_ b: Int) -> String {
        switch b {
        case 0: return "未绑定"
        case 1: return "A"
        case 2: return "B"
        case 4: return "X"
        case 5: return "Y"
        case 7: return "LB"
        case 8: return "RB"
        case 9: return "LT"
        case 10: return "RT"
        case 11: return "Back"
        case 12: return "Start"
        case 13: return "Home"
        case 14: return "M1"
        case 15: return "M2"
        case 30: return "LT"
        case 31: return "RT"
        case 101: return "↑"
        case 102: return "→"
        case 103: return "↓"
        case 104: return "←"
        default: return "键\(b)"
        }
    }
}

enum LayerAction: String, CaseIterable, Codable {
    case copy, paste, cut, undo, selectAll, save, delete
    case reload
    case spotlight, lockScreen, screenshot, snapshot
    case prevApp, nextApp, inputSource, fullScreen
    case mission, spaceLeft, spaceRight, appWindows
    case keymap   // 显示当前按键映射速查浮层

    var title: String {
        switch self {
        case .copy: return "复制"
        case .paste: return "粘贴"
        case .cut: return "剪切"
        case .undo: return "撤销"
        case .selectAll: return "全选"
        case .save: return "保存"
        case .delete: return "删除"
        case .reload: return "刷新页面"
        case .spotlight: return "聚焦搜索"
        case .lockScreen: return "锁屏"
        case .screenshot: return "截图（框选）"
        case .snapshot: return "Snapshot（F1）"
        case .prevApp: return "上一应用"
        case .nextApp: return "下一应用"
        case .inputSource: return "切换输入法"
        case .fullScreen: return "全屏"
        case .mission: return "调度中心"
        case .spaceLeft: return "左移桌面"
        case .spaceRight: return "右移桌面"
        case .appWindows: return "应用窗口总览"
        case .keymap: return "显示按键映射"
        }
    }
    var shortcut: String {
        switch self {
        case .copy: return "⌘C"
        case .paste: return "⌘V"
        case .cut: return "⌘X"
        case .undo: return "⌘Z"
        case .selectAll: return "⌘A"
        case .save: return "⌘S"
        case .delete: return "⌫"
        case .reload: return "⌘R"
        case .spotlight: return "⌘Space"
        case .lockScreen: return "⌃⌘Q"
        case .screenshot: return "⌘⇧4"
        case .snapshot: return "F1"
        case .prevApp: return "⌘⇧Tab"
        case .nextApp: return "⌘Tab"
        case .inputSource: return "⌃Space"
        case .fullScreen: return "⌃⌘F"
        case .mission: return "系统"
        case .spaceLeft: return "⌃←"
        case .spaceRight: return "⌃→"
        case .appWindows: return "⌃↓"
        case .keymap: return "速查"
        }
    }
    var defaultTrigger: PadTrigger {
        switch self {
        case .copy: return PadTrigger(mods: [14], button: 1)
        case .paste: return PadTrigger(mods: [14], button: 2)
        case .cut: return PadTrigger(mods: [14], button: 4)
        case .undo: return PadTrigger(mods: [14], button: 5)
        case .selectAll: return PadTrigger(mods: [14], button: 11)
        case .save: return PadTrigger(mods: [14], button: 12)
        case .delete: return PadTrigger(mods: [14], button: 31)
        case .reload: return PadTrigger(mods: [15], button: 5)
        case .spotlight: return PadTrigger(mods: [14], button: 7)
        case .lockScreen: return PadTrigger(mods: [14], button: 8)
        case .screenshot: return PadTrigger(mods: [14], button: 13)
        case .snapshot: return PadTrigger(mods: [14], button: 15)   // M1 + M2 同时按
        case .prevApp: return PadTrigger(mods: [15], button: 7)
        case .nextApp: return PadTrigger(mods: [15], button: 8)
        case .inputSource: return PadTrigger(mods: [15], button: 11)
        case .fullScreen: return PadTrigger(mods: [15], button: 12)
        case .mission: return PadTrigger(mods: [15], button: 101)
        case .spaceLeft: return PadTrigger(mods: [15], button: 104)
        case .spaceRight: return PadTrigger(mods: [15], button: 102)
        case .appWindows: return PadTrigger(mods: [15], button: 103)
        case .keymap: return PadTrigger(mods: [15], button: 2)   // M2 + B
        }
    }
}

enum RiderCommand: String {
    case arm, stop, neutral, heightUp, heightDown, rollLeft, rollRight, follow, resume, stand, doubao
}

enum ActionKind {
    case mouseLeft, mouseRight, mouseMiddle
    case key(CGKeyCode, CGEventFlags)
    case media(Int32)
    case system(Int, [String])
    case mission
    case slow, fast
    case layer(LayerAction)          // 系统动作（复制/切桌面等）
    case hold(CGKeyCode, CGEventFlags)  // 按住型按键（语音输入）
    case rider(RiderCommand)          // Rider-Pi 机器人控制
    case custom(CustomActionKind)
}

struct ModeAction: Identifiable {
    var id: String
    var title: String
    var shortcut: String
    var kind: ActionKind
    var defaultTrigger: PadTrigger
}

enum ModeActions {
    static let dirUp = 101
    static let dirRight = 102
    static let dirDown = 103
    static let dirLeft = 104

    private static func a(_ id: String, _ title: String, _ shortcut: String, _ kind: ActionKind, _ button: Int,
                          mods: [Int] = []) -> ModeAction {
        ModeAction(id: id, title: title, shortcut: shortcut, kind: kind,
                   defaultTrigger: PadTrigger(mods: mods, button: button))
    }

    static func actions(for mode: PadMode) -> [ModeAction] {
        switch mode {
        case .mouse:
            return [
                a("left", "左键", "左键", .mouseLeft, 1),
                a("right", "右键", "右键", .mouseRight, 2),
                a("middle", "中键", "中键", .mouseMiddle, 4),
                a("enter", "Enter", "⏎", .key(36, []), 5),
                a("volDown", "音量−", "音量−", .media(1), 7),
                a("volUp", "音量+", "音量+", .media(0), 8),
                a("esc", "Esc", "Esc", .key(53, []), 11),
                a("tab", "Tab", "Tab", .key(48, []), 12),
                a("mission", "调度中心", "短按", .mission, 13),
                a("prev", "上一曲", "上一曲", .media(18), 14),
                a("next", "下一曲", "下一曲", .media(17), 15),
                a("slow", "精准（减速）", "可调倍率", .slow, 30),
                a("fast", "加速", "可调倍率", .fast, 31),
                a("dUp", "方向上", "↑", .key(126, []), dirUp),
                a("dDown", "方向下", "↓", .key(125, []), dirDown),
                a("dLeft", "方向左", "←", .key(123, []), dirLeft),
                a("dRight", "方向右", "→", .key(124, []), dirRight),
            ]
        case .browser:
            return [
                a("enter", "回车", "⏎", .key(36, []), 1),
                a("back", "后退", "⌘[", .key(33, .maskCommand), 2),
                a("forward", "前进", "⌘]", .key(30, .maskCommand), 4),
                a("reload", "刷新", "⌘R", .key(15, .maskCommand), 5),
                a("prevTab", "上一标签", "⌃⇧Tab", .key(48, [.maskControl, .maskShift]), 7),
                a("nextTab", "下一标签", "⌃Tab", .key(48, .maskControl), 8),
                a("closeTab", "关闭标签", "⌘W", .key(13, .maskCommand), 11),
                a("newTab", "新建标签", "⌘T", .key(17, .maskCommand), 12),
                a("mission", "调度中心", "短按", .mission, 13),
                a("pageUp", "PageUp", "M1 键", .key(116, []), 14),
                a("pageDown", "PageDown", "M2 键", .key(121, []), 15),
                a("leftClick", "左键", "左键", .mouseLeft, 30),
                a("rightClick", "右键", "右键", .mouseRight, 31),
                a("dUp", "方向上", "PageUp", .key(116, []), dirUp),
                a("dDown", "方向下", "PageDown", .key(121, []), dirDown),
                a("dLeft", "方向左", "←", .key(123, []), dirLeft),
                a("dRight", "方向右", "→", .key(124, []), dirRight),
            ]
        case .media:
            return [
                a("playPause", "播放/暂停", "媒体播放键", .media(16), 1),
                a("next", "下一曲", "下一曲", .media(17), 2),
                a("prev", "上一曲", "上一曲", .media(18), 4),
                a("mission", "调度中心", "短按", .mission, 5),
                a("mute", "静音", "静音", .media(7), 7),
                a("esc", "Esc", "Esc", .key(53, []), 11),
                a("tab", "Tab", "Tab", .key(48, []), 12),
                a("brightDown", "亮度−", "F1", .media(3), 30),
                a("brightUp", "亮度+", "F2", .media(2), 31),
                a("missionHome", "调度中心", "短按", .mission, 13),
                a("prevStick", "上一曲", "M1 键", .media(18), 14),
                a("nextStick", "下一曲", "M2 键", .media(17), 15),
                a("dUp", "方向上", "音量+", .media(0), dirUp),
                a("dDown", "方向下", "音量−", .media(1), dirDown),
                a("dLeft", "方向左", "上一曲", .media(18), dirLeft),
                a("dRight", "方向右", "下一曲", .media(17), dirRight),
            ]
        case .rider:
            return [
                a("riderArm", "解锁（允许运动）", "A", .rider(.arm), 1),
                a("riderStop", "紧急停止", "B", .rider(.stop), 2),
                a("riderFollow", "人体跟随", "M2+X", .rider(.follow), 4, mods: [15]),
                a("riderDoubao", "进入豆包语音", "M2+B", .rider(.doubao), 3, mods: [15]),
                a("riderResume", "返回遥控", "M2+A", .rider(.resume), 1, mods: [15]),
                a("riderStand", "起身（站起）", "M2+Y", .rider(.stand), 5, mods: [15]),
                a("riderNeutral", "回中（松开摇杆恢复）", "Y", .rider(.neutral), 5),
                a("riderHeightUp", "升高", "十字↑", .rider(.heightUp), dirUp),
                a("riderHeightDown", "降低", "十字↓", .rider(.heightDown), dirDown),
                a("riderRollLeft", "左倾", "十字←", .rider(.rollLeft), dirLeft),
                a("riderRollRight", "右倾", "十字→", .rider(.rollRight), dirRight),
                a("slow", "精准（减速）", "可调倍率", .slow, 30),
                a("fast", "加速", "可调倍率", .fast, 31),
            ]
        }
    }
}

/// 所有动作（模式动作 + 系统动作 + 语音输入）统一成一份列表，每个模式各存一份绑定。
enum AllActions {
    static let voice = ModeAction(id: "sys.voice", title: "语音输入（按住）", shortcut: "左⌥",
                                  kind: .hold(58, .maskAlternate),
                                  defaultTrigger: PadTrigger(mods: [15], button: 13))
    static let systemActions: [ModeAction] = LayerAction.allCases.map { l in
        ModeAction(id: "sys." + l.rawValue, title: l.title, shortcut: l.shortcut,
                   kind: .layer(l), defaultTrigger: l.defaultTrigger)
    } + [voice]

    static func actions(for mode: PadMode) -> [ModeAction] {
        var sys = systemActions
        if mode == .rider {
            // Rider 模式把 M2+Y 留给「起身」、M2+B 留给「进入豆包语音」，
            // 桌面端的「刷新页面」「显示按键映射」默认在此模式不绑定。
            sys = sys.map { action in
                guard action.id == "sys.reload" || action.id == "sys.keymap" else { return action }
                var copy = action
                copy.defaultTrigger = PadTrigger(mods: [], button: 0)
                return copy
            }
        }
        return ModeActions.actions(for: mode) + sys
    }
}

struct StoredTrigger: Codable, Equatable {
    var mods: [Int]
    var button: Int
}

enum CaptureTarget: Equatable {
    case profile(String, String)
}

// MARK: - 配置 / 自定义动作

enum CustomActionKind: Codable, Equatable {
    case key(code: Int, flags: UInt64)
    case text(String)
    case openApp(String)      // bundle id；没有 bundle id 时存 .app 路径
    case openURL(String)
    case runShortcut(String)
    case shell(String)

    var typeTitle: String {
        switch self {
        case .key: return "快捷键"
        case .text: return "输入文本"
        case .openApp: return "打开 App"
        case .openURL: return "打开链接"
        case .runShortcut: return "快捷指令"
        case .shell: return "Shell"
        }
    }

    var summary: String {
        switch self {
        case .key(let code, let flags):
            return KeyName.shortcut(code: code, flags: CGEventFlags(rawValue: flags))
        case .text(let s):
            return s.replacingOccurrences(of: "\n", with: "⏎")
        case .openApp(let s):
            return AppName.display(s)
        case .openURL(let s):
            return s
        case .runShortcut(let s):
            return s
        case .shell(let s):
            return s
        }
    }
}

struct CustomAction: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var kind: CustomActionKind
}

struct ActionProfile: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var baseMode: PadMode
    var isBuiltIn: Bool
    var bindings: [String: StoredTrigger]
    var customActions: [CustomAction]
    var appBundleIDs: [String]

    static func builtInID(_ mode: PadMode) -> String { "builtin.\(mode.rawValue)" }

    static func builtIn(_ mode: PadMode) -> ActionProfile {
        var dict: [String: StoredTrigger] = [:]
        for a in AllActions.actions(for: mode) {
            dict[a.id] = StoredTrigger(mods: a.defaultTrigger.mods, button: a.defaultTrigger.button)
        }
        return ActionProfile(id: builtInID(mode), name: mode.title, baseMode: mode,
                             isBuiltIn: true, bindings: dict, customActions: [], appBundleIDs: [])
    }

    var actions: [ModeAction] {
        AllActions.actions(for: baseMode) + customActions.map { ca in
            ModeAction(id: ca.id, title: ca.title, shortcut: ca.kind.summary,
                       kind: .custom(ca.kind), defaultTrigger: PadTrigger(mods: [], button: 0))
        }
    }

    func trigger(for action: ModeAction) -> PadTrigger {
        if let st = bindings[action.id] { return PadTrigger(mods: st.mods, button: st.button) }
        return action.defaultTrigger
    }
}

enum AppName {
    static func display(_ target: String) -> String {
        if target.hasPrefix("/") { return FileManager.default.displayName(atPath: target) }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: target) {
            return FileManager.default.displayName(atPath: url.path)
        }
        return target
    }
}

enum KeyName {
    static func flagText(_ f: CGEventFlags) -> String {
        var s = ""
        if f.contains(.maskControl) { s += "⌃" }
        if f.contains(.maskAlternate) { s += "⌥" }
        if f.contains(.maskShift) { s += "⇧" }
        if f.contains(.maskCommand) { s += "⌘" }
        return s
    }

    static func shortcut(code: Int, flags: CGEventFlags) -> String {
        flagText(flags) + name(code: code, shift: flags.contains(.maskShift))
    }

    static func cgFlags(from m: NSEvent.ModifierFlags) -> CGEventFlags {
        var f: CGEventFlags = []
        if m.contains(.control) { f.insert(.maskControl) }
        if m.contains(.option) { f.insert(.maskAlternate) }
        if m.contains(.shift) { f.insert(.maskShift) }
        if m.contains(.command) { f.insert(.maskCommand) }
        return f
    }

    static func name(code: Int, shift: Bool = false) -> String {
        switch code {
        case 36: return "⏎"
        case 48: return "⇥"
        case 49: return "Space"
        case 51: return "⌫"
        case 53: return "Esc"
        case 117: return "⌦"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        case 115: return "↖"
        case 119: return "↘"
        case 116: return "⇞"
        case 121: return "⇟"
        case 122: return "F1"
        case 120: return "F2"
        case 99: return "F3"
        case 118: return "F4"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 100: return "F8"
        case 101: return "F9"
        case 109: return "F10"
        case 103: return "F11"
        case 111: return "F12"
        default: break
        }
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return "键\(code)"
        }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        var result = "键\(code)"
        data.withUnsafeBytes { raw in
            guard let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return }
            var dead: UInt32 = 0
            var chars = [UniChar](repeating: 0, count: 4)
            var length = 0
            let mods: UInt32 = shift ? (UInt32(shiftKey) >> 8) : 0
            let err = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), mods,
                                     UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit),
                                     &dead, chars.count, &length, &chars)
            if err == noErr, length > 0 {
                let s = String(utf16CodeUnits: chars, count: length)
                result = s.uppercased()
            }
        }
        return result
    }
}

// MARK: - 网页直通

/// 恒大之家页面在前台时会通过隐藏 iframe 定时访问本机 52839 端口。
/// 收到 /game/on 后的几秒内暂停所有键鼠输出，把按键交还给网页自己的游戏手柄逻辑；
/// 页面切到后台或发送 /game/off 后自动恢复。直通中长按 Home 可以收回控制，
/// 此时 App 在响应里告诉网页「已接管」（state=2），让网页也暂停自己的手柄映射，
/// 避免两边同时响应。再长按 Home 可交还给网页。
final class GameBridge {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "local.oychao.gamepad.bridge", qos: .utility)
    private var leaseUntil = Date.distantPast
    private var override = false     // 用户从网页手里收回了控制，等下一次交还或页面消失
    private var lastPing = Date.distantPast
    private var listener: NWListener?
    private let lease: TimeInterval = 4

    init() {
        startListener()
    }

    deinit {
        listener?.cancel()
    }

    private func startListener() {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        // 只绑定回环地址，避免被局域网里的其他设备访问。
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 52839)
        do {
            let l = try NWListener(using: params)
            l.stateUpdateHandler = { [weak self] state in
                if case .failed = state { self?.listener = nil }
            }
            l.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            l.start(queue: queue)
            listener = l
        } catch {
            // 端口被占用或系统不允许时静默跳过；网页逻辑仍然独立可用。
        }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, _ in
            guard let self else {
                connection.cancel()
                return
            }
            let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let line = request.components(separatedBy: "\r\n").first ?? ""
            let target = line.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
            let wantsReport = target.contains("report=1")
            if path.hasPrefix("/game/off") {
                self.pageEnded()
            } else if path.hasPrefix("/game/on") {
                self.pagePing()
            }
            // state: 0 = 空闲；1 = 网页持有手柄（App 让出）；2 = App 已收回控制，网页应暂停手柄映射。
            let state = self.stateCode()
            let type: String
            let body: String
            if wantsReport {
                type = "text/html; charset=utf-8"
                body = "<!doctype html><meta charset=\"utf-8\"><script>parent.postMessage({type:'gamebridge',state:'\(state)'},'*')</script>"
            } else {
                type = "text/plain"
                body = state
            }
            let response = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\n"
                + "Content-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                + body
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    /// 页面心跳超过 4 秒没来，视为页面已经离开，租约和接管状态一起重置。
    private func pruneLocked(_ now: Date) {
        if now.timeIntervalSince(lastPing) > lease {
            leaseUntil = .distantPast
            override = false
        }
    }

    private func pagePing() {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        pruneLocked(now)
        lastPing = now
        // 接管期间保持 override，网页继续心跳只是为了维持「页面还在」的判断。
        if !override { leaseUntil = now.addingTimeInterval(lease) }
    }

    private func pageEnded() {
        lock.lock()
        defer { lock.unlock() }
        leaseUntil = .distantPast
        override = false
        lastPing = .distantPast
    }

    private func stateCode() -> String {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        pruneLocked(now)
        if override { return "2" }
        return leaseUntil > now ? "1" : "0"
    }

    /// 供 8ms tick 使用的一次性快照，避免两次加锁之间状态变化。
    func state() -> (holding: Bool, overriding: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        pruneLocked(now)
        return (!override && leaseUntil > now, override)
    }

    func active() -> Bool {
        state().holding
    }

    func overridingPage() -> Bool {
        state().overriding
    }

    /// 直通中长按 Home 收回：只有网页确实还在持有手柄时才生效。
    @discardableResult
    func takeOverFromPage() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        pruneLocked(now)
        guard leaseUntil > now else { return false }
        override = true
        leaseUntil = .distantPast
        return true
    }

    /// 收回后再长按 Home，把控制交还给仍在线的网页。
    @discardableResult
    func handBackToPage() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        pruneLocked(now)
        guard override else { return false }
        override = false
        leaseUntil = now.addingTimeInterval(lease)
        return true
    }
}

// MARK: - Rider-Pi WiFi 连接

/// 与机器人上的 rider_server.py 保持一条 JSON-lines TCP 连接。
/// 网络状态都在串行 queue 上维护；configure/send/stop 可安全地从 8ms tick 调用。
struct RiderLinkTelemetry {
    var ready = false
    var status = "未连接"
    var rttLastMs: Double?
    var rttAvgMs: Double?
    var rttMinMs: Double?
    var rttMaxMs: Double?
    var jitterMs: Double?
    var lossPercent = 0.0
    var pingsSent = 0
    var pongsReceived = 0
    var pingsLost = 0
    var framesSent = 0
    var commandsSent = 0
    var acksReceived = 0
}

private struct RiderTelemetryAction {
    let id: String
    let title: String
    let shortcut: String
    let trigger: String
    let category: String
    let transport: String
}

private struct RiderPendingCommand {
    let actionID: String
    let title: String
    let startedAt: TimeInterval
    var sentAt: TimeInterval?
}

private struct RiderActionStat {
    var last: Double
    var total: Double
    var minimum: Double
    var maximum: Double
    var count: Int
    var lastAt: TimeInterval
    var average: Double { count > 0 ? total / Double(count) : 0 }
}

private struct RiderLastCommand {
    let actionID: String
    let title: String
    let latencyMs: Double
    let at: TimeInterval
}

final class RiderLink {
    private let stateLock = NSLock()
    private let statsLock = NSLock()
    private let queue = DispatchQueue(label: "local.oychao.gamepad.rider", qos: .userInteractive)
    private var readyFlag = false
    private var requestedActive = false
    private var requestedHost = ""
    private var requestedPort: UInt16 = 0
    private var telemetry = RiderLinkTelemetry()

    // 以下只在 queue 上访问
    private var connection: NWConnection?
    private var targetHost = ""
    private var targetPort: UInt16 = 0
    private var retryWork: DispatchWorkItem?
    private var lastStatus = ""
    private var receiveBuffer = Data()
    private var rttSamples: [Double] = []
    private var pendingPings: [Int: TimeInterval] = [:]
    private var pendingAcks: [Int: TimeInterval] = [:]
    private var pingCounter = 0
    private var lastPingSentAt: TimeInterval = 0
    private var lastServerActivityAt: TimeInterval = 0
    private let pingInterval: TimeInterval = 0.25
    private let pingTimeout: TimeInterval = 2.0
    private let healthTimeout: TimeInterval = 3.0
    private var reconnectCount = 0
    private var lastConnectLogAt: TimeInterval = 0
    private var sessionStartedAt: TimeInterval = 0

    var onStatus: ((String) -> Void)?
    var onReady: ((Bool) -> Void)?
    /// ack 到达时回调（切到主线程），时间戳为收到 ack 时的单调时钟。
    var onAck: ((Int, TimeInterval) -> Void)?
    /// 起身命令回执（切到主线程）：成功与否和错误信息。
    var onStandResult: ((Bool, String?) -> Void)?

    var isReady: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return readyFlag
    }

    var linkTelemetry: RiderLinkTelemetry {
        statsLock.lock()
        defer { statsLock.unlock() }
        return telemetry
    }

    func configure(host: String, port: Int) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let validPort = (port > 0 && port <= 65535) ? UInt16(port) : 0
        stateLock.lock()
        let same = requestedActive && requestedHost == trimmed && requestedPort == validPort
        if same {
            stateLock.unlock()
            return
        }
        requestedActive = true
        requestedHost = trimmed
        requestedPort = validPort
        let oldReady = readyFlag
        readyFlag = false
        stateLock.unlock()
        setTelemetryReady(false)
        if oldReady { deliverReady(false) }
        DiagnosticsLog.shared.log("RiderLink 目标 \(trimmed):\(validPort)")
        queue.async { [weak self] in
            self?.reconcile(host: trimmed, port: validPort)
        }
    }

    func stop() {
        stateLock.lock()
        let wasActive = requestedActive
        let oldReady = readyFlag
        requestedActive = false
        requestedHost = ""
        requestedPort = 0
        readyFlag = false
        stateLock.unlock()
        setTelemetryReady(false)
        if oldReady { deliverReady(false) }
        guard wasActive || oldReady else { return }
        DiagnosticsLog.shared.log("RiderLink 停止")
        queue.async { [weak self] in
            self?.reconcile(host: "", port: 0)
        }
    }

    func send(fwd: Double, turn: Double, height: Double, roll: Double, armed: Bool, seq: Int? = nil) {
        stateLock.lock()
        let canSend = readyFlag
        stateLock.unlock()
        guard canSend else { return }
        queue.async { [weak self] in
            self?.sendOnQueue(fwd: fwd, turn: turn, height: height, roll: roll, armed: armed, seq: seq)
        }
    }

    /// 发送一次性命令；服务器处理后会关闭当前连接，让跟随应用接管机器人。
    func sendCommand(_ command: String) {
        stateLock.lock()
        let canSend = readyFlag
        stateLock.unlock()
        guard canSend else { return }
        queue.async { [weak self] in
            guard let self, self.connection != nil else { return }
            let payload = "{\"v\":1,\"command\":\"\(command)\"}\n"
            self.write(payload)
        }
    }

    /// 跟随运行时主控制链路已断开，用一次性连接发送 resume 控制命令。
    func sendOneShotCommand(host: String, port: Int, command: String, timeout: TimeInterval = 2.5,
                            completion: @escaping (Bool) -> Void) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard port > 0, port <= 65535, !trimmed.isEmpty,
              let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            DispatchQueue.main.async { completion(false) }
            return
        }
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        let conn = NWConnection(host: NWEndpoint.Host(trimmed), port: nwPort, using: parameters)
        let connectionQueue = DispatchQueue(label: "local.oychao.gamepad.rider.oneshot.\(UUID().uuidString)",
                                            qos: .userInteractive)
        var finished = false
        var buffer = Data()

        let finish: (Bool) -> Void = { ok in
            guard !finished else { return }
            finished = true
            conn.cancel()
            DispatchQueue.main.async { completion(ok) }
        }
        let consume: (Data) -> Bool? = { data in
            buffer.append(data)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<newline)
                buffer.removeSubrange(buffer.startIndex...newline)
                if !line.isEmpty,
                   let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                   let ok = object["ok"] as? Bool {
                    return ok
                }
            }
            if buffer.count > 65536 { buffer.removeAll(keepingCapacity: true) }
            return nil
        }
        var readNext: (() -> Void)!
        readNext = {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, isComplete, error in
                if let data, let result = consume(data) {
                    finish(result)
                    return
                }
                if error != nil || isComplete {
                    finish(false)
                    return
                }
                readNext()
            }
        }
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let payload = "{\"v\":1,\"command\":\"\(command)\"}\n"
                conn.send(content: Data(payload.utf8), completion: .contentProcessed { error in
                    if error != nil {
                        finish(false)
                    } else {
                        readNext()
                    }
                })
            case .waiting, .failed:
                finish(false)
            default:
                break
            }
        }
        connectionQueue.asyncAfter(deadline: .now() + timeout) { finish(false) }
        conn.start(queue: connectionQueue)
    }

    private func sendOnQueue(fwd: Double, turn: Double, height: Double, roll: Double, armed: Bool, seq: Int?) {
        guard connection != nil else { return }
        let now = CACurrentMediaTime()
        // 无线链路半开时 TCP 可能长时间不报错；机器人没有回包就主动断开重连。
        if lastServerActivityAt > 0, now - lastServerActivityAt > healthTimeout {
            logLink("健康超时：服务器 \(String(format: "%.1f", now - lastServerActivityAt))s 无数据")
            notifyReady(false)
            notifyStatus("连接超时，重连中…")
            if let c = connection { drop(c, reason: "health_timeout") }
            return
        }
        prunePending(now: now)
        var pingId: Int?
        if now - lastPingSentAt >= pingInterval {
            lastPingSentAt = now
            pingCounter += 1
            pingId = pingCounter
            pendingPings[pingCounter] = now
            updateTelemetry { $0.pingsSent += 1 }
        }
        var payload = String(format: "{\"v\":1,\"fwd\":%.3f,\"turn\":%.3f,\"height\":%.2f,\"roll\":%.2f,\"armed\":%@",
                             fwd, turn, height, roll, armed ? "true" : "false")
        if let seq {
            pendingAcks[seq] = now
            updateTelemetry { $0.commandsSent += 1 }
            payload += ",\"seq\":\(seq)"
        }
        if let pingId {
            payload += ",\"ping\":\(pingId)"
        }
        payload += "}\n"
        updateTelemetry { $0.framesSent += 1 }
        write(payload)
    }

    private func reconcile(host: String, port: UInt16) {
        retryWork?.cancel()
        retryWork = nil
        stateLock.lock()
        let active = requestedActive
        let stillSame = requestedHost == host && requestedPort == port
        stateLock.unlock()
        if !active || !stillSame {
            if let c = connection {
                sendDisarmAndCancel(c)
            }
            connection = nil
            targetHost = ""
            targetPort = 0
            notifyReady(false)
            notifyStatus("未连接")
            return
        }
        guard !host.isEmpty, port > 0 else {
            if let c = connection { sendDisarmAndCancel(c) }
            connection = nil
            notifyReady(false)
            notifyStatus("地址无效")
            return
        }
        if let c = connection {
            if targetHost == host && targetPort == port {
                _ = c
                return
            }
            sendDisarmAndCancel(c)
            connection = nil
        }
        targetHost = host
        targetPort = port
        openConnection(host: host, port: port)
    }

    private func sendDisarmAndCancel(_ conn: NWConnection) {
        let disarm = "{\"v\":1,\"fwd\":0.000,\"turn\":0.000,\"height\":85.00,\"roll\":0.00,\"armed\":false}\n"
        conn.send(content: Data(disarm.utf8), completion: .contentProcessed { _ in })
        conn.cancel()
    }

    private func openConnection(host: String, port: UInt16) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            notifyStatus("端口无效")
            return
        }
        resetLinkSession()
        notifyStatus("连接中…")
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
        connection = conn
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, self.connection === conn else { return }
            switch state {
            case .ready:
                self.lastServerActivityAt = CACurrentMediaTime()
                self.sessionStartedAt = CACurrentMediaTime()
                self.logLinkThrottled("TCP 已连接 \(host):\(port)，等待握手（第 \(self.reconnectCount + 1) 次尝试）", force: true)
                self.receive(conn)
            case .waiting(let error):
                self.notifyReady(false)
                self.notifyStatus("连接失败：\(error.localizedDescription)")
                self.logLinkThrottled("连接等待/失败 \(host):\(port) \(error.localizedDescription)")
                self.drop(conn, reason: "waiting: \(error.localizedDescription)")
            case .failed(let error):
                self.notifyReady(false)
                self.notifyStatus("连接失败：\(error.localizedDescription)")
                self.logLinkThrottled("连接失败 \(host):\(port) \(error.localizedDescription)")
                self.drop(conn, reason: "failed: \(error.localizedDescription)")
            case .cancelled:
                self.notifyReady(false)
                if self.connection === conn {
                    self.logLink("连接已取消")
                    self.connection = nil
                    self.scheduleRetry(host: host, port: port)
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func receive(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self, weak conn] data, _, isComplete, error in
            guard let self, let conn, self.connection === conn else { return }
            if let data {
                self.lastServerActivityAt = CACurrentMediaTime()
                self.parseServerData(data)
            }
            if isComplete || error != nil {
                let reason: String
                if let error {
                    reason = "receive_error: \(error.localizedDescription)"
                } else {
                    reason = "peer_closed"
                }
                self.logLink("断开：\(reason)")
                self.notifyReady(false)
                self.drop(conn, reason: reason)
                return
            }
            self.receive(conn)
        }
    }

    private func parseServerData(_ data: Data) {
        receiveBuffer.append(data)
        while let newline = receiveBuffer.firstIndex(of: 0x0A) {
            let line = receiveBuffer.subdata(in: receiveBuffer.startIndex..<newline)
            receiveBuffer.removeSubrange(receiveBuffer.startIndex...newline)
            parseServerLine(line)
        }
        if receiveBuffer.count > 65536 {
            receiveBuffer.removeAll(keepingCapacity: true)
        }
    }

    private func parseServerLine(_ line: Data) {
        guard !line.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        let now = CACurrentMediaTime()
        if object["service"] as? String == "rider-pi-gamepad" {
            notifyReady(true)
            notifyStatus("已连接 \(targetHost):\(targetPort)")
        }
        if let ack = (object["ack"] as? NSNumber)?.intValue {
            handleAck(seq: ack, at: now)
        }
        if let pong = (object["pong"] as? NSNumber)?.intValue {
            handlePong(id: pong, at: now)
        }
        if let stood = object["stood"] as? Bool {
            let message = object["error"] as? String
            if let onStandResult {
                DispatchQueue.main.async { onStandResult(stood, message) }
            }
        }
    }

    private func handleAck(seq: Int, at now: TimeInterval) {
        guard pendingAcks.removeValue(forKey: seq) != nil else { return }
        updateTelemetry { $0.acksReceived += 1 }
        guard let onAck else { return }
        DispatchQueue.main.async { onAck(seq, now) }
    }

    private func handlePong(id: Int, at now: TimeInterval) {
        guard let sentAt = pendingPings.removeValue(forKey: id) else { return }
        let rtt = max(0, (now - sentAt) * 1000)
        rttSamples.append(rtt)
        if rttSamples.count > 60 { rttSamples.removeFirst(rttSamples.count - 60) }
        let average = rttSamples.reduce(0, +) / Double(rttSamples.count)
        var jitter = 0.0
        if rttSamples.count > 1 {
            var variation = 0.0
            for index in 1..<rttSamples.count {
                variation += abs(rttSamples[index] - rttSamples[index - 1])
            }
            jitter = variation / Double(rttSamples.count - 1)
        }
        let minimum = rttSamples.min()
        let maximum = rttSamples.max()
        updateTelemetry {
            $0.pongsReceived += 1
            $0.rttLastMs = rtt
            $0.rttAvgMs = average
            $0.rttMinMs = minimum
            $0.rttMaxMs = maximum
            $0.jitterMs = jitter
            let completed = $0.pongsReceived + $0.pingsLost
            $0.lossPercent = completed > 0 ? Double($0.pingsLost) / Double(completed) * 100 : 0
        }
    }

    private func prunePending(now: TimeInterval) {
        var expiredPings: [Int] = []
        for (id, sentAt) in pendingPings where now - sentAt > pingTimeout {
            expiredPings.append(id)
        }
        if !expiredPings.isEmpty {
            for id in expiredPings { pendingPings.removeValue(forKey: id) }
            let lost = expiredPings.count
            updateTelemetry {
                $0.pingsLost += lost
                let completed = $0.pongsReceived + $0.pingsLost
                $0.lossPercent = completed > 0 ? Double($0.pingsLost) / Double(completed) * 100 : 0
            }
        }
        for (seq, sentAt) in pendingAcks where now - sentAt > 3.0 {
            pendingAcks.removeValue(forKey: seq)
        }
    }

    private func resetLinkSession() {
        receiveBuffer.removeAll(keepingCapacity: true)
        rttSamples.removeAll()
        pendingPings.removeAll()
        pendingAcks.removeAll()
        pingCounter = 0
        lastPingSentAt = 0
        lastServerActivityAt = 0
        updateTelemetry {
            $0.rttLastMs = nil
            $0.rttAvgMs = nil
            $0.rttMinMs = nil
            $0.rttMaxMs = nil
            $0.jitterMs = nil
            $0.lossPercent = 0
            $0.pingsSent = 0
            $0.pongsReceived = 0
            $0.pingsLost = 0
            $0.framesSent = 0
            $0.commandsSent = 0
            $0.acksReceived = 0
        }
    }

    private func updateTelemetry(_ body: (inout RiderLinkTelemetry) -> Void) {
        statsLock.lock()
        body(&telemetry)
        statsLock.unlock()
    }

    private func setTelemetryReady(_ ready: Bool) {
        updateTelemetry { $0.ready = ready }
    }

    private func write(_ payload: String) {
        guard let c = connection else { return }
        c.send(content: Data(payload.utf8), completion: .contentProcessed { [weak self] error in
            guard let self, error != nil, let c = self.connection else { return }
            let reason = error.map { "send_error: \($0.localizedDescription)" } ?? "send_error"
            self.logLink("发送失败：\(reason)")
            self.notifyReady(false)
            self.notifyStatus("发送失败，重连中…")
            self.drop(c, reason: reason)
        })
    }

    private func drop(_ conn: NWConnection, reason: String) {
        guard connection === conn else { return }
        conn.cancel()
        connection = nil
        let duration = sessionStartedAt > 0 ? CACurrentMediaTime() - sessionStartedAt : 0
        if duration > 0 {
            logLink("断开统计：\(reason)，本次连接持续 \(String(format: "%.1f", duration))s")
        }
        stateLock.lock()
        let host = requestedHost
        let port = requestedPort
        let active = requestedActive
        stateLock.unlock()
        if active {
            scheduleRetry(host: host, port: port)
        }
    }

    private func scheduleRetry(host: String, port: UInt16) {
        retryWork?.cancel()
        stateLock.lock()
        let still = requestedActive && requestedHost == host && requestedPort == port
        stateLock.unlock()
        guard still, !host.isEmpty, port > 0 else { return }
        reconnectCount += 1
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            stateLock.lock()
            let still = self.requestedActive && self.requestedHost == host && self.requestedPort == port
            stateLock.unlock()
            guard still, self.connection == nil else { return }
            self.targetHost = host
            self.targetPort = port
            self.openConnection(host: host, port: port)
        }
        retryWork = work
        queue.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func notifyReady(_ ready: Bool) {
        stateLock.lock()
        let changed = readyFlag != ready
        readyFlag = ready
        stateLock.unlock()
        setTelemetryReady(ready)
        if changed { deliverReady(ready) }
    }

    private func deliverReady(_ ready: Bool) {
        guard let onReady else { return }
        DispatchQueue.main.async { onReady(ready) }
    }

    private func notifyStatus(_ text: String) {
        guard lastStatus != text else { return }
        lastStatus = text
        updateTelemetry { $0.status = text }
        guard let onStatus else { return }
        DispatchQueue.main.async { onStatus(text) }
    }

    /// 链路事件日志：附带当前统计，便于判断断线前链路健康度。
    private func logLink(_ message: String) {
        let t = linkTelemetry
        let rtt = t.rttLastMs.map { String(format: "%.1fms", $0) } ?? "n/a"
        DiagnosticsLog.shared.log(String(
            format: "RiderLink %@ | ready=%@ status=%@ rtt=%@ avg=%@ max=%@ jitter=%@ loss=%.1f%% pings=%d/%d lost=%d frames=%d cmds=%d acks=%d",
            message, t.ready ? "true" : "false", t.status, rtt,
            t.rttAvgMs.map { String(format: "%.1fms", $0) } ?? "n/a",
            t.rttMaxMs.map { String(format: "%.1fms", $0) } ?? "n/a",
            t.jitterMs.map { String(format: "%.1fms", $0) } ?? "n/a",
            t.lossPercent, t.pongsReceived, t.pingsSent, t.pingsLost,
            t.framesSent, t.commandsSent, t.acksReceived
        ))
    }

    private func logLinkThrottled(_ message: String, force: Bool = false) {
        let now = CACurrentMediaTime()
        guard force || now - lastConnectLogAt >= 5.0 else { return }
        lastConnectLogAt = now
        logLink(message)
    }
}

// MARK: - 引擎

/// 独立于 TCP 的 ping 探测：区分 WiFi/路由层和机器人服务层。
final class PingProbe {
    let label: String
    let host: String
    private let lock = NSLock()
    private let timerQueue = DispatchQueue(label: "local.oychao.gamepad.ping.timer")
    private let workQueue = DispatchQueue(label: "local.oychao.gamepad.ping.work", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var running = false
    private var sent = 0
    private var received = 0
    private var rttSamples: [Double] = []
    private var rttLast: Double?
    private var rttAvg: Double?
    private var rttMax: Double?
    private var consecutiveFailures = 0
    private var lastFailureLogAt: TimeInterval = 0

    init(label: String, host: String) {
        self.label = label
        self.host = host
    }

    func start() {
        timerQueue.async { [weak self] in
            guard let self, self.timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: self.timerQueue)
            t.schedule(deadline: .now(), repeating: 1.0, leeway: .milliseconds(100))
            t.setEventHandler { [weak self] in self?.probeOnce() }
            self.timer = t
            t.resume()
        }
    }

    func stop() {
        timerQueue.async { [weak self] in
            self?.timer?.cancel()
            self?.timer = nil
        }
    }

    private func probeOnce() {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        running = true
        lock.unlock()
        workQueue.async { [weak self] in
            guard let self else { return }
            let rtt = self.runPing()
            var failureCount = 0
            var shouldLogFailure = false
            var shouldLogRecovery = false
            self.lock.lock()
            self.running = false
            self.sent += 1
            if let rtt {
                self.received += 1
                self.rttLast = rtt
                self.rttSamples.append(rtt)
                if self.rttSamples.count > 60 { self.rttSamples.removeFirst(self.rttSamples.count - 60) }
                self.rttAvg = self.rttSamples.reduce(0, +) / Double(self.rttSamples.count)
                self.rttMax = self.rttSamples.max()
                if self.consecutiveFailures >= 3 { shouldLogRecovery = true }
                self.consecutiveFailures = 0
            } else {
                self.consecutiveFailures += 1
                failureCount = self.consecutiveFailures
                let now = CACurrentMediaTime()
                if failureCount == 3 || (failureCount > 3 && now - self.lastFailureLogAt >= 30) {
                    shouldLogFailure = true
                    self.lastFailureLogAt = now
                }
            }
            self.lock.unlock()
            if shouldLogFailure {
                DiagnosticsLog.shared.log("网络探测 \(self.label)(\(self.host)) 连续丢包 \(failureCount) 次")
            }
            if shouldLogRecovery {
                DiagnosticsLog.shared.log("网络探测恢复 \(self.label)(\(self.host)) rtt=\(String(format: "%.1f", rtt ?? 0))ms")
            }
        }
    }

    private func runPing() -> Double? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/ping")
        p.arguments = ["-c", "1", "-W", "1000", "-n", host]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        let text = String(data: data, encoding: .utf8) ?? ""
        if let r = text.range(of: "time=") {
            let rest = text[r.upperBound...]
            let num = rest.prefix { $0.isNumber || $0 == "." }
            if let v = Double(num) { return v }
        }
        if text.contains("time<") { return 1.0 }
        return nil
    }

    func snapshot() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let lost = max(0, sent - received)
        let completed = received + lost
        var d: [String: Any] = [
            "host": host,
            "sent": sent,
            "received": received,
            "lost": lost,
            "loss_percent": completed > 0 ? Double(lost) / Double(completed) * 100 : 0
        ]
        if let rttLast { d["rtt_last_ms"] = rttLast }
        if let rttAvg { d["rtt_avg_ms"] = rttAvg }
        if let rttMax { d["rtt_max_ms"] = rttMax }
        return d
    }
}

final class NetworkProbe {
    private let lock = NSLock()
    private var robotProbe: PingProbe?
    private var gatewayProbe: PingProbe?
    private let discoveryQueue = DispatchQueue(label: "local.oychao.gamepad.network.discovery", qos: .utility)

    func start(host: String) {
        updateRobot(host: host)
        discoverGateway()
    }

    func updateRobot(host: String) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            stop()
            return
        }
        lock.lock()
        if robotProbe?.host == trimmed {
            lock.unlock()
            return
        }
        let old = robotProbe
        let probe = PingProbe(label: "robot", host: trimmed)
        robotProbe = probe
        lock.unlock()
        old?.stop()
        probe.start()
    }

    private func discoverGateway() {
        discoveryQueue.async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/sbin/route")
            p.arguments = ["-n", "get", "default"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let text = String(data: data, encoding: .utf8) ?? ""
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.count == 2, parts[0] == "gateway", !parts[1].isEmpty else { continue }
                self?.setGateway(parts[1])
                return
            }
        }
    }

    private func setGateway(_ host: String) {
        lock.lock()
        if gatewayProbe?.host == host {
            lock.unlock()
            return
        }
        let old = gatewayProbe
        let probe = PingProbe(label: "gateway", host: host)
        gatewayProbe = probe
        lock.unlock()
        old?.stop()
        probe.start()
    }

    func stop() {
        lock.lock()
        let r = robotProbe
        let g = gatewayProbe
        robotProbe = nil
        gatewayProbe = nil
        lock.unlock()
        r?.stop()
        g?.stop()
    }

    func snapshot() -> [String: Any] {
        lock.lock()
        let robot = robotProbe
        let gateway = gatewayProbe
        lock.unlock()
        var result: [String: Any] = [:]
        if let robot { result["robot"] = robot.snapshot() }
        if let gateway { result["gateway"] = gateway.snapshot() }
        return result
    }
}

/// 悬浮球专用输入：只在有效按键/摇杆/扳机时更新，避免原始报文噪声触发 SwiftUI 重绘。
final class HUDInputModel: ObservableObject {
    @Published var snapshot = PadState()
}

/// 测试器高频数据，与 Engine 的低频界面状态分开，避免主窗口关闭后其视图树仍被高频刷新。
final class TesterDataModel: ObservableObject {
    @Published var snapshot = PadState()
    @Published var rawBytes: [UInt8] = []
    @Published var reportRate = 0
    @Published var eventLog: [LogLine] = []
}

final class Engine: ObservableObject {
    @Published var connected = false
    @Published var trusted = AXIsProcessTrusted()
    @Published var enabled = true
    @Published var gameHolding = false
    @Published var webOverride = false
    @Published var speed = 16.0
    @Published var scrollSpeed = 12.0
    @Published var deadzone = 0.15
    @Published var slowScale = 0.35
    @Published var fastScale = 1.8
    /// 扳机压感曲线指数：1=线性，>1=轻按细腻、后段快速收紧。
    @Published var triggerExponent = 1.8
    @Published var showHUD = true
    /// 手柄功能键唤出的按键映射速查浮层（再按一次关闭）。
    @Published var showKeymapOverlay = false
    @Published var autoSwitchProfiles = true
    @Published var activeProfileID = ActionProfile.builtInID(.mouse)
    @Published var profiles: [ActionProfile] = []
    /// 参与切换的配置；鼠标内置配置始终必选，其余需用户勾选。
    @Published var enabledProfileIDs: Set<String> = [ActionProfile.builtInID(.mouse)]
    @Published var lastExternalAppBundleID: String?
    @Published var lastAction = "—"
    var lastActivity = Date()
    @Published var batteryEstimatePercent: Int?
    @Published var deviceName = "未检测到手柄"
    @Published var transport = "—"
    // MARK: Rider-Pi 机器人
    @Published var riderHost = "192.168.1.100"
    @Published var riderPort = 6001
    @Published var riderLinkReady = false
    @Published var riderLinkStatus = "未连接"
    @Published var riderArmed = false
    @Published var riderHeight = 85.0
    @Published var riderRoll = 0.0
    let hudInput = HUDInputModel()
    let testerData = TesterDataModel()
    private var hud: HUDController?
    private var keymapPanel: KeymapPanelController?

    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    private let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    private var device: IOHIDDevice?
    private var hidThread: Thread?
    private let hidModeLock = NSLock()
    private var hidExclusiveDesired = true
    private var hidExclusiveActive = true
    private var hidRunLoop: CFRunLoop?
    private var latest: [UInt8] = []      // 由 stateLock 保护
    private var hidProtocol: HIDProtocol = .xinput     // 由 stateLock 保护
    /// Xbox 蓝牙的 Home/Guide 在独立的 0x02 报文里，不能覆盖主摇杆状态。
    private var xboxGuideHeld = false                  // 由 stateLock 保护
    private var lastInputReportAt = Date.distantPast   // 由 stateLock 保护
    private let stateLock = NSLock()
    private let tickQueue = DispatchQueue(label: "local.oychao.gamepad.tick", qos: .userInteractive)
    private let tickQueueKey = DispatchSpecificKey<UInt8>()

    private var timer: DispatchSourceTimer?
    private let gameBridge = GameBridge()
    private let riderLink = RiderLink()
    private let networkProbe = NetworkProbe()
    private let riderStateLock = NSLock()
    private var riderHostName = "192.168.1.100"      // guarded by riderStateLock
    private var riderPortNumber: UInt16 = 6001       // guarded by riderStateLock
    private var riderArmedFlag = false               // guarded by riderStateLock
    private var riderHeightTarget = 85.0             // guarded by riderStateLock
    private var riderRollTarget = 0.0                // guarded by riderStateLock
    private var riderLastSendTime = CACurrentMediaTime() - 1   // guarded by riderStateLock
    private var riderForceSend = false               // guarded by riderStateLock
    private var riderFollowActive = false            // guarded by riderStateLock
    private var riderFollowResumePending = false     // guarded by riderStateLock
    private let riderTelemetryLock = NSLock()
    private var riderNextSeq = 1
    private var riderPendingCommands: [Int: RiderPendingCommand] = [:]  // guarded by riderTelemetryLock
    private var riderActionStats: [String: RiderActionStat] = [:]       // guarded by riderTelemetryLock
    private var riderLastCommand: RiderLastCommand?       // guarded by riderTelemetryLock
    private var riderLastTelemetryPush = CACurrentMediaTime() - 1
    private static let riderTelemetryEndpoint = URL(string: "http://127.0.0.1:6002/api/gamepad/telemetry")!
    /// 防止 App Nap 与定时器合并：本 App 必须在后台持续以 8ms 节奏处理输入，
    /// 否则系统会在其他 App 在前台时把 tick 延迟到几十上百毫秒，表现为光标间歇卡顿。
    private var controlActivity: NSObjectProtocol?
    private var gameBridgeHeld = false
    private var prevButtons: Set<Int> = []
    private var prevHat = 15
    private var lastLeftClick = Date.distantPast
    private var lastCheck = Date()
    private var homeDownAt: Date?
    private var homeLongFired = false
    private var lastActivityPosted = Date.distantPast
    private var batteryEstimateSeconds = 0.0
    private var batteryEstimateCalibrated = false
    private var batteryLastSample = Date()
    private var batteryLastSave = Date()
    private var batteryLastPublishedPercent: Int?
    private var frameCount = 0
    private var rateWindowStart = Date()
    private var prevLogSnap = PadState()
    private var lastRawPublish = Date.distantPast
    private var lastSnapshotPublish = Date.distantPast
    private var publishedHudSnapshot = PadState()
    private var publishedTesterSnapshot = PadState()
    private let clockText: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()
    private var lastTick = CACurrentMediaTime()
    /// 诊断：输入循环/上报是否出现断档（仅在异常时写日志）。
    private var lastTickObserved = CACurrentMediaTime()
    private var lastTickGapLog = CACurrentMediaTime()
    private var lastHIDReportAt: Double?
    private var lastHIDGapLog = CACurrentMediaTime()
    /// 诊断：移动期间的细分时序（每 5 秒有移动才汇总一条）。
    private var moveStatsStart = CACurrentMediaTime()
    private var moveTickGapsMs: [Double] = []
    private var moveTickWorkMaxMs = 0.0
    private var moveLocMaxMs = 0.0
    private var movePostMaxMs = 0.0
    private var moveHIDAgeMaxMs = 0.0
    private var moveDriftMaxPx = 0.0
    private var moveEventCount = 0
    private var moveResyncCount = 0
    private var moveResyncMaxPx = 0.0
    private var lastTickGapMs = 0.0
    private var lastTickWorkMs = 0.0
    private var systemAsleep = false
    private var screenLocked = false
    private var systemSleepStartedAt: TimeInterval = 0
    private let systemEventLock = NSLock()
    private var systemObserverTokens: [NSObjectProtocol] = []
    private var lastMoveAt = CACurrentMediaTime() - 1
    private var lastCursorProbeAt = CACurrentMediaTime() - 1
    private var cachedDisplayBounds: [CGRect] = []
    private var lastDisplayRefresh = CACurrentMediaTime() - 1
    private var smoothVX = 0.0
    private var smoothVY = 0.0
    private var virtualCursor: CGPoint?
    private var leftHeld = false
    private var rightHeld = false
    private var centerHeld = false
    private var mouseDownAt = Date.distantPast
    /// 每个合成按键按下时锁定的位置。松开时若期间没有新的指针输入，
    /// 必须沿用这个事务坐标，避免系统光标仍在追赶造成按下/松开错位。
    private struct MousePress {
        var point: CGPoint
        var at: CFTimeInterval
    }
    private var leftPress: MousePress?
    private var rightPress: MousePress?
    private var centerPress: MousePress?
    private var lastPostedAction = ""
    private var lastProfileSeen = ""
    @Published var capturing: CaptureTarget?
    private var profileActionMaps: [String: [PadTrigger: ModeAction]] = [:]
    private let tickMapLock = NSLock()
    private var tickProfileID = ActionProfile.builtInID(.mouse)   // guarded by tickMapLock
    private var tickMode = PadMode.mouse                          // guarded by tickMapLock
    private var tickActionMap: [PadTrigger: ModeAction] = [:]     // guarded by tickMapLock
    private var tickProfileName = "鼠标"                          // guarded by tickMapLock
    private var tickProfileEntries: [RiderTelemetryAction] = []   // guarded by tickMapLock
    private var appObserver: NSObjectProtocol?
    private var activeModeActions: [Int: ModeAction] = [:]
    private var slowHeld = false
    private var fastHeld = false
    /// Switch Pro 数字扳机的渐进压力：按下后按短时间常数升到 1，松开后平滑回落。
    /// XInput 模拟扳机仍直接使用真实按压力度，不经过这个斜坡。
    private var switchSlowRamp = 0.0
    private var switchFastRamp = 0.0
    private static let switchRampTimeConstant = 0.06
    /// 删除键按住连发：为 nil 表示当前没在连发。
    private var deleteRepeatNext: Double?
    private static let deleteRepeatDelay: Double = 0.4
    private static let deleteRepeatInterval: Double = 0.06
    /// M1+M2 同时按住多久才触发 Snapshot（秒），避免误碰背键就拍照。
    private static let paddleHoldDelay: Double = 0.4
    private var prevDirs: Set<Int> = []
    private var capturedMods: Set<Int> = []
    private var captureLocked = false
    private var layerDownAt: [Int: Date] = [:]
    private var layerUsed: Set<Int> = []
    private var paddleComboActive = false
    private var paddleBothDownAt: Date?   // 两只背键都处于按下状态的起点（取后按下的那一只）
    private var r3PageDir = 0
    private var r3LastPage = Date.distantPast
    private var r3BrowserNavDir = 0
    private var homeConsumed = false

    private let src = CGEventSource(stateID: .hidSystemState)
    private let actionLock = NSLock()

    /// 本进程合成的指针事件带上的标记，用来把系统监听里的真实鼠标事件区分开。
    private let syntheticPointerMarker: Int64 = 0x4750434D
    /// 最近一次真实鼠标/触控板指针输入的时间；由 stateLock 保护。
    private var lastPhysicalPointerAt = CACurrentMediaTime() - 1
    private var physicalPointerMonitor: Any?
    private var physicalPointerLocalMonitor: Any?

    private static let batteryCalibratedKey = "batteryEstimateCalibrated"
    private static let batterySecondsKey = "batteryEstimateSeconds"
    private static let batteryReferenceHours = 20.0
    private static let batteryReportFreshness: TimeInterval = 2
    private static let batterySampleInterval: TimeInterval = 1

    var mode: PadMode { currentProfile.baseMode }

    var currentProfile: ActionProfile {
        profiles.first(where: { $0.id == activeProfileID }) ?? profiles.first ?? ActionProfile.builtIn(.mouse)
    }

    /// 参与切换的配置：鼠标内置配置始终可用，其余按勾选状态过滤。
    var enabledProfiles: [ActionProfile] {
        profiles.filter { isProfileEnabled($0.id) }
    }

    func isProfileEnabled(_ id: String) -> Bool {
        id == ActionProfile.builtInID(.mouse) || enabledProfileIDs.contains(id)
    }

    init() {
        tickQueue.setSpecific(key: tickQueueKey, value: 1)
        controlActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical],
            reason: "手柄控制鼠标需要稳定的低延迟输入循环")
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        DiagnosticsLog.shared.log("启动 v\(version)，输入循环 8ms")
        let d = UserDefaults.standard
        if let v = d.object(forKey: "enabled") as? Bool { enabled = v }
        if let v = d.object(forKey: "speed") as? Double { speed = v }
        if let v = d.object(forKey: "scrollSpeed") as? Double { scrollSpeed = v }
        if let v = d.object(forKey: "deadzone") as? Double { deadzone = v }
        if let v = d.object(forKey: "slowScale") as? Double { slowScale = v }
        if let v = d.object(forKey: "fastScale") as? Double { fastScale = v }
        if let v = d.object(forKey: "triggerExponent") as? Double { triggerExponent = min(3.0, max(1.0, v)) }
        if let v = d.object(forKey: "showHUD") as? Bool { showHUD = v }
        if let v = d.object(forKey: "autoSwitchProfiles") as? Bool { autoSwitchProfiles = v }
        if let v = d.string(forKey: "riderHost") { riderHost = v }
        if d.object(forKey: "riderPort") != nil {
            let p = d.integer(forKey: "riderPort")
            if p > 0, p <= 65535 { riderPort = p }
        }
        riderStateLock.lock()
        riderHostName = riderHost.trimmingCharacters(in: .whitespacesAndNewlines)
        riderPortNumber = UInt16(riderPort)
        riderStateLock.unlock()
        riderLink.onReady = { [weak self] ready in
            guard let self else { return }
            if self.riderLinkReady != ready { self.riderLinkReady = ready }
            if ready {
                self.riderStateLock.lock()
                self.riderFollowActive = false
                self.riderFollowResumePending = false
                self.riderStateLock.unlock()
            } else {
                self.resetRiderState(stopLink: false)
            }
        }
        riderLink.onStatus = { [weak self] text in
            guard let self else { return }
            if self.riderLinkStatus != text { self.riderLinkStatus = text }
        }
        riderLink.onAck = { [weak self] seq, receivedAt in
            self?.handleRiderAck(seq: seq, at: receivedAt)
        }
        riderLink.onStandResult = { [weak self] ok, error in
            guard let self else { return }
            if ok {
                self.action("机器人已起身，按 A 解锁")
            } else {
                self.action(error.map { "起身失败：\($0)" } ?? "起身失败")
            }
        }

        if d.bool(forKey: Self.batteryCalibratedKey) {
            batteryEstimateCalibrated = true
            batteryEstimateSeconds = max(0, d.double(forKey: Self.batterySecondsKey))
            let pct = Self.batteryPercent(seconds: batteryEstimateSeconds)
            batteryEstimatePercent = pct
            batteryLastPublishedPercent = pct
        }

        if let data = d.string(forKey: "profiles")?.data(using: .utf8),
           let stored = try? JSONDecoder().decode([ActionProfile].self, from: data), !stored.isEmpty {
            var missing: [ActionProfile] = []
            for m in PadMode.allCases where !stored.contains(where: { $0.id == ActionProfile.builtInID(m) }) {
                missing.append(.builtIn(m))
            }
            profiles = missing + stored
        } else {
            let legacy = Engine.loadLegacyBindings(d)
            profiles = PadMode.allCases.map { m in
                var p = ActionProfile.builtIn(m)
                if let dict = legacy[m] {
                    p.bindings = Dictionary(uniqueKeysWithValues: dict.map {
                        ($0.key, StoredTrigger(mods: $0.value.mods, button: $0.value.button))
                    })
                }
                return p
            }
            if let v = d.object(forKey: "mode") as? Int, let m = PadMode(rawValue: v) {
                activeProfileID = ActionProfile.builtInID(m)
            }
        }
        // 旧版本升级后默认只保留鼠标；用户勾选过的配置从 UserDefaults 恢复。
        if let data = d.string(forKey: "enabledProfileIDs")?.data(using: .utf8),
           let stored = try? JSONDecoder().decode([String].self, from: data) {
            enabledProfileIDs = Set(stored)
        } else {
            enabledProfileIDs = []
        }
        enabledProfileIDs.insert(ActionProfile.builtInID(.mouse))
        enabledProfileIDs = enabledProfileIDs.filter { id in
            profiles.contains(where: { $0.id == id })
        }
        if let saved = d.string(forKey: "activeProfileID"),
           profiles.contains(where: { $0.id == saved }) {
            activeProfileID = saved
        }
        if !profiles.contains(where: { $0.id == activeProfileID }) || !isProfileEnabled(activeProfileID) {
            activeProfileID = ActionProfile.builtInID(.mouse)
        }
        if !d.bool(forKey: "riderFollowComboMigration") {
            for i in profiles.indices {
                Engine.migrateRiderComboBindings(&profiles[i])
            }
            d.set(true, forKey: "riderFollowComboMigration")
        }
        if !d.bool(forKey: "riderStandComboMigration") {
            for i in profiles.indices {
                Engine.migrateRiderStandBinding(&profiles[i])
            }
            d.set(true, forKey: "riderStandComboMigration")
        }
        if !d.bool(forKey: "riderDoubaoComboMigration") {
            for i in profiles.indices {
                Engine.migrateRiderDoubaoBinding(&profiles[i])
            }
            d.set(true, forKey: "riderDoubaoComboMigration")
        }
        for i in profiles.indices {
            Engine.fillMissingBindings(&profiles[i])
        }

        rebuildActionMaps()
        saveProfiles()

        NotificationCenter.default.addObserver(self, selector: #selector(toggle), name: .toggleControl, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(diagnosticMarkerNotification), name: .diagnosticMarker, object: nil)
        observeApplications()
        observeSystemEvents()
        networkProbe.start(host: riderHost.trimmingCharacters(in: .whitespacesAndNewlines))
        startHID()
        startTimer()
        setupHotKey()
        startPhysicalPointerTracking()
    }

    deinit {
        if let m = physicalPointerMonitor { NSEvent.removeMonitor(m) }
        if let m = physicalPointerLocalMonitor { NSEvent.removeMonitor(m) }
        riderLink.stop()
        networkProbe.stop()
        if let controlActivity { ProcessInfo.processInfo.endActivity(controlActivity) }
        NotificationCenter.default.removeObserver(self)
        if let appObserver { NSWorkspace.shared.notificationCenter.removeObserver(appObserver) }
        for token in systemObserverTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
    }

    /// 旧版 modeBindings2 / layerBindings / modeBindings 迁移成三个内置配置。
    private static func loadLegacyBindings(_ d: UserDefaults) -> [PadMode: [String: PadTrigger]] {
        var result: [PadMode: [String: PadTrigger]] = [:]
        for m in PadMode.allCases {
            var dict: [String: PadTrigger] = [:]
            for a in AllActions.actions(for: m) { dict[a.id] = a.defaultTrigger }
            result[m] = dict
        }
        if let data = d.string(forKey: "modeBindings2")?.data(using: .utf8),
           let stored = try? JSONDecoder().decode([String: [String: StoredTrigger]].self, from: data) {
            for (modeKey, entries) in stored {
                guard let raw = Int(modeKey), let m = PadMode(rawValue: raw),
                      var dict = result[m] else { continue }
                for (id, st) in entries where dict[id] != nil {
                    dict[id] = PadTrigger(mods: st.mods, button: st.button)
                }
                result[m] = dict
            }
        } else {
            if let stored = d.dictionary(forKey: "layerBindings") as? [String: [Int]] {
                for (k, pair) in stored where pair.count == 2 {
                    if let a = LayerAction(rawValue: k) {
                        let t = PadTrigger(layer: pair[0], button: pair[1])
                        for m in PadMode.allCases { result[m]?["sys." + a.rawValue] = t }
                    }
                }
            }
            if let stored = d.dictionary(forKey: "modeBindings") as? [String: [String: [Int]]] {
                for (modeKey, entries) in stored {
                    guard let raw = Int(modeKey), let m = PadMode(rawValue: raw),
                          var dict = result[m] else { continue }
                    for (id, pair) in entries where pair.count == 2 && dict[id] != nil {
                        dict[id] = PadTrigger(layer: pair[0], button: pair[1])
                    }
                    result[m] = dict
                }
            }
        }
        // 旧版本可能把 LT/RT 记成 9/10：统一成 30/31，并解决由此产生的重复绑定。
        for m in PadMode.allCases {
            guard var dict = result[m] else { continue }
            let old = dict
            var changed = Set<String>()
            for (id, t) in old { let n = t.normalized; dict[id] = n; if n != t { changed.insert(id) } }
            var groups: [PadTrigger: [String]] = [:]
            for (id, t) in dict { groups[t, default: []].append(id) }
            let defs = Dictionary(uniqueKeysWithValues: AllActions.actions(for: m).map { ($0.id, $0.defaultTrigger) })
            for (t, ids) in groups where ids.count > 1 {
                // 原值是被改过（9/10）的动作优先保留新键位
                let ordered = ids.sorted { a, b in
                    let ca = changed.contains(a), cb = changed.contains(b)
                    if ca != cb { return ca }
                    return a < b
                }
                let winner = ordered[0]
                var used = Set(dict.values)
                for loser in ordered.dropFirst() {
                    var cand: PadTrigger?
                    if let dd = defs[loser], !used.contains(dd), dd != t { cand = dd }
                    if cand == nil, let wd = defs[winner], !used.contains(wd) { cand = wd }
                    if let c = cand { dict[loser] = c; used.insert(c) }
                }
            }
            result[m] = dict
        }
        return result
    }

    /// 旧版 Rider 把人体跟随绑在 X、按键映射绑在 M2+A；升级为 M2+X / M2+A 后，
    /// 把旧默认值迁移到新键位，给「返回遥控」腾出 M2+A。
    private static func migrateRiderComboBindings(_ p: inout ActionProfile) {
        guard p.baseMode == .rider else { return }
        if let b = p.bindings["riderFollow"], b.mods.isEmpty, b.button == 4 {
            p.bindings["riderFollow"] = StoredTrigger(mods: [15], button: 4)
        }
        if let b = p.bindings["sys.keymap"], b.mods == [15], b.button == 1 {
            p.bindings["sys.keymap"] = StoredTrigger(mods: [15], button: 2)
        }
    }

    /// 新增「起身（M2+Y）」：旧 Rider 配置里 M2+Y 仍是默认的「刷新页面」时让它让位，
    /// 随后 fillMissingBindings 会把新动作绑到腾出来的 M2+Y；用户自定义过的绑定不动。
    private static func migrateRiderStandBinding(_ p: inout ActionProfile) {
        guard p.baseMode == .rider, p.bindings["riderStand"] == nil else { return }
        if let reload = p.bindings["sys.reload"], reload.mods == [15], reload.button == 5 {
            p.bindings["sys.reload"] = StoredTrigger(mods: [], button: 0)
        }
    }

    /// 新增「进入豆包语音（M2+B）」：旧 Rider 配置里 M2+B 仍是默认的「显示按键映射」时
    /// 让它让位，随后 fillMissingBindings 会把新动作绑到腾出来的 M2+B；
    /// 用户自定义过的绑定不动。
    private static func migrateRiderDoubaoBinding(_ p: inout ActionProfile) {
        guard p.baseMode == .rider, p.bindings["riderDoubao"] == nil else { return }
        if let keymap = p.bindings["sys.keymap"], keymap.mods == [15], keymap.button == 2 {
            p.bindings["sys.keymap"] = StoredTrigger(mods: [], button: 0)
        }
    }

    /// 版本升级新增的动作补进已有配置；若默认键位已被占用则保持未绑定，避免覆盖用户设置。
    private static func fillMissingBindings(_ p: inout ActionProfile) {
        var used = Set(p.bindings.values.map {
            PadTrigger(mods: $0.mods, button: $0.button)
        }.filter { $0.button != 0 })
        for a in p.actions where p.bindings[a.id] == nil {
            let t = a.defaultTrigger
            if t.button != 0, !used.contains(t) {
                p.bindings[a.id] = StoredTrigger(mods: t.mods, button: t.button)
                used.insert(t)
            } else {
                p.bindings[a.id] = StoredTrigger(mods: [], button: 0)
            }
        }
    }

    @objc private func toggle() {
        enabled.toggle()
        UserDefaults.standard.set(enabled, forKey: "enabled")
        lastActivity = Date()
    }

    @objc private func diagnosticMarkerNotification() {
        markDiagnostic(reason: "快捷键标记")
    }

    /// 用户感觉掉线时手动写标记，方便把主观时刻与各层日志对齐。
    func markDiagnostic(reason: String = "用户标记") {
        let t = riderLink.linkTelemetry
        let s = state()
        stateLock.lock()
        let hidAge = lastHIDReportAt.map { max(0, (CACurrentMediaTime() - $0) * 1000) } ?? -1
        stateLock.unlock()
        DiagnosticsLog.shared.log(String(
            format: "掉线标记 %@ | enabled=%@ riderMode=%@ connected=%@ linkReady=%@ linkStatus=%@ hidAge=%.1fms lastGap=%.1fms lastWork=%.1fms armed=%@ buttons=%d lx=%d ly=%d",
            reason, enabled ? "true" : "false", (currentProfile.baseMode == .rider) ? "true" : "false",
            connected ? "true" : "false", t.ready ? "true" : "false", t.status,
            hidAge, lastTickGapMs, lastTickWorkMs, riderArmed ? "true" : "false",
            s.buttons.count, s.lx, s.ly
        ))
    }

    func setProfile(_ id: String) {
        guard id != activeProfileID, isProfileEnabled(id),
              let p = profiles.first(where: { $0.id == id }) else { return }
        if capturing != nil { cancelCapture() }
        activeProfileID = id
        UserDefaults.standard.set(id, forKey: "activeProfileID")
        publishTickMap()
        lastAction = "配置：\(p.name)"
        lastActivity = Date()
    }

    /// 勾选/取消某个配置是否参与切换。鼠标内置配置始终必选，不能取消。
    func setProfileEnabled(_ id: String, _ on: Bool) {
        let mouseID = ActionProfile.builtInID(.mouse)
        guard id != mouseID, profiles.contains(where: { $0.id == id }) else { return }
        if on {
            enabledProfileIDs.insert(id)
        } else {
            enabledProfileIDs.remove(id)
            if activeProfileID == id {
                setProfile(mouseID)
            }
        }
        saveProfiles()
        lastActivity = Date()
    }

    func cycleProfile() {
        let list = enabledProfiles
        guard !list.isEmpty else { return }
        let idx = list.firstIndex(where: { $0.id == activeProfileID }) ?? -1
        setProfile(list[(idx + 1) % list.count].id)
    }

    /// 从菜单/控制面板收回网页直通时的手柄控制。
    func takeOverFromWebPage() {
        guard enabled, gameBridge.takeOverFromPage() else { return }
        lastAction = "已收回手柄控制"
        lastActivity = Date()
    }

    /// 把控制交还给仍在线的网页，恢复游戏直通。
    func handBackToWebPage() {
        guard gameBridge.handBackToPage() else { return }
        lastAction = "交还网页 · 游戏直通"
        lastActivity = Date()
    }

    func setAutoSwitch(_ on: Bool) {
        autoSwitchProfiles = on
        saveProfiles()
    }

    // MARK: Rider-Pi 机器人

    func setRiderHost(_ value: String) {
        if riderHost != value { riderHost = value }
        UserDefaults.standard.set(value, forKey: "riderHost")
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        riderStateLock.lock()
        riderHostName = trimmed
        riderStateLock.unlock()
        networkProbe.updateRobot(host: trimmed)
    }

    func setRiderPort(_ value: Int) {
        let clamped = min(max(value, 1), 65535)
        if riderPort != clamped { riderPort = clamped }
        UserDefaults.standard.set(clamped, forKey: "riderPort")
        riderStateLock.lock()
        riderPortNumber = UInt16(clamped)
        riderStateLock.unlock()
    }

    private func driveRider(_ s: PadState) {
        riderStateLock.lock()
        let host = riderHostName
        let port = Int(riderPortNumber)
        riderStateLock.unlock()
        riderLink.configure(host: host, port: port)
        guard riderLink.isReady else { return }
        riderStateLock.lock()
        let now = CACurrentMediaTime()
        let force = riderForceSend
        let due = force || now - riderLastSendTime >= 0.02
        if !due {
            riderStateLock.unlock()
            return
        }
        riderForceSend = false
        riderLastSendTime = now
        let armed = riderArmedFlag
        let height = riderHeightTarget
        let roll = riderRollTarget
        riderStateLock.unlock()
        let speedScale = effectiveSpeedScale(s)
        // 左摇杆同时负责前进/后退（Y）与左右转向（X）；右摇杆在机器人模式下不参与运动。
        let fwd = max(-1.0, min(1.0, -riderNorm(s.ly) * speedScale))
        let turn = max(-1.0, min(1.0, riderNorm(s.lx) * speedScale))
        let seq = nextPendingRiderSeq(at: now)
        riderLink.send(fwd: fwd, turn: turn, height: height, roll: roll, armed: armed, seq: seq)
    }

    private func applyRiderCommand(_ cmd: RiderCommand, action act: ModeAction) {
        let startedAt = CACurrentMediaTime()
        switch cmd {
        case .arm:
            guard riderLink.isReady else {
                action("机器人未连接")
                return
            }
            let cur = state()
            let centered = abs(norm(cur.ly)) <= 0.1 && abs(norm(cur.lx)) <= 0.1
            guard centered else {
                action("请先回中摇杆")
                return
            }
            riderStateLock.lock()
            riderArmedFlag = true
            riderForceSend = true
            riderStateLock.unlock()
            publishRiderState()
            action("机器人解锁")
        case .stop:
            riderStateLock.lock()
            riderArmedFlag = false
            riderHeightTarget = 85.0
            riderRollTarget = 0.0
            riderForceSend = true
            riderStateLock.unlock()
            publishRiderState()
            action("机器人急停")
        case .neutral:
            riderStateLock.lock()
            riderHeightTarget = 85.0
            riderRollTarget = 0.0
            riderForceSend = true
            riderStateLock.unlock()
            publishRiderState()
            action("姿态回中")
        case .heightUp:
            adjustRiderHeight(5)
        case .heightDown:
            adjustRiderHeight(-5)
        case .rollLeft:
            adjustRiderRoll(-5)
        case .rollRight:
            adjustRiderRoll(5)
        case .follow:
            guard riderLink.isReady else {
                action("机器人未连接")
                return
            }
            riderStateLock.lock()
            riderArmedFlag = false
            riderHeightTarget = 85.0
            riderRollTarget = 0.0
            riderForceSend = true
            riderFollowActive = true
            riderFollowResumePending = false
            riderStateLock.unlock()
            riderLink.sendCommand("follow")
            publishRiderState()
            action("启动人体跟随")
        case .resume:
            riderStateLock.lock()
            let followActive = riderFollowActive
            let host = riderHostName
            let port = Int(riderPortNumber)
            let alreadyPending = riderFollowResumePending
            if followActive && !alreadyPending {
                riderFollowResumePending = true
            }
            riderStateLock.unlock()
            guard followActive else {
                action("当前已是遥控模式")
                return
            }
            guard !alreadyPending else {
                action("正在退出人体跟随…")
                return
            }
            action("正在退出人体跟随…")
            riderLink.sendOneShotCommand(host: host, port: port, command: "resume") { [weak self] ok in
                guard let self else { return }
                self.riderStateLock.lock()
                self.riderFollowResumePending = false
                self.riderStateLock.unlock()
                self.action(ok ? "已请求退出跟随，恢复遥控中…" : "退出跟随失败，请重试")
            }
        case .doubao:
            guard riderLink.isReady else {
                action("机器人未连接")
                return
            }
            riderStateLock.lock()
            let followActive = riderFollowActive
            if !followActive {
                riderArmedFlag = false
                riderHeightTarget = 85.0
                riderRollTarget = 0.0
                riderForceSend = true
            }
            riderStateLock.unlock()
            guard !followActive else {
                action("人体跟随中，按 M2+A 返回遥控后再进语音")
                return
            }
            publishRiderState()
            riderLink.sendCommand("doubao")
            action("正在进入豆包语音…")
        case .stand:
            riderStateLock.lock()
            let followActive = riderFollowActive
            if !followActive {
                riderArmedFlag = false
                riderHeightTarget = 85.0
                riderRollTarget = 0.0
                riderForceSend = true
            }
            riderStateLock.unlock()
            guard !followActive else {
                action("人体跟随中，按 M2+A 返回遥控后再起身")
                return
            }
            guard riderLink.isReady else {
                action("机器人未连接")
                return
            }
            publishRiderState()
            riderLink.sendCommand("stand")
            action("机器人起身中…")
        }
        if cmd != .follow && cmd != .resume && cmd != .stand && cmd != .doubao {
            recordRiderCommand(act, startedAt: startedAt)
        }
    }

    private func recordRiderCommand(_ act: ModeAction, startedAt: TimeInterval) {
        guard riderLink.isReady else { return }
        riderTelemetryLock.lock()
        defer { riderTelemetryLock.unlock() }
        let now = CACurrentMediaTime()
        riderPendingCommands = riderPendingCommands.filter { now - $0.value.startedAt < 5.0 }
        if riderNextSeq > 2_000_000_000 { riderNextSeq = 1 }
        while riderPendingCommands[riderNextSeq] != nil { riderNextSeq += 1 }
        let seq = riderNextSeq
        riderNextSeq += 1
        riderPendingCommands[seq] = RiderPendingCommand(actionID: act.id, title: act.title,
                                                        startedAt: startedAt, sentAt: nil)
    }

    private func nextPendingRiderSeq(at now: TimeInterval) -> Int? {
        riderTelemetryLock.lock()
        defer { riderTelemetryLock.unlock() }
        var chosen: Int?
        var oldest = TimeInterval.greatestFiniteMagnitude
        for (seq, command) in riderPendingCommands where command.sentAt == nil {
            if command.startedAt < oldest {
                oldest = command.startedAt
                chosen = seq
            }
        }
        if let chosen {
            riderPendingCommands[chosen]?.sentAt = now
        }
        return chosen
    }

    private func handleRiderAck(seq: Int, at receivedAt: TimeInterval) {
        riderTelemetryLock.lock()
        defer { riderTelemetryLock.unlock() }
        guard let command = riderPendingCommands.removeValue(forKey: seq) else { return }
        let latency = max(0, (receivedAt - command.startedAt) * 1000)
        var stat = riderActionStats[command.actionID] ?? RiderActionStat(
            last: latency, total: 0, minimum: latency, maximum: latency, count: 0, lastAt: receivedAt)
        stat.last = latency
        stat.total += latency
        stat.minimum = min(stat.minimum, latency)
        stat.maximum = max(stat.maximum, latency)
        stat.count += 1
        stat.lastAt = receivedAt
        riderActionStats[command.actionID] = stat
        riderLastCommand = RiderLastCommand(actionID: command.actionID, title: command.title,
                                            latencyMs: latency, at: receivedAt)
    }

    private func clearRiderPendingCommands() {
        riderTelemetryLock.lock()
        riderPendingCommands.removeAll()
        riderTelemetryLock.unlock()
    }

    private func adjustRiderHeight(_ delta: Double) {
        riderStateLock.lock()
        let h = min(115.0, max(75.0, riderHeightTarget + delta))
        riderHeightTarget = h
        riderForceSend = true
        riderStateLock.unlock()
        publishRiderState()
        action(String(format: "身高 %.0f", h))
    }

    private func adjustRiderRoll(_ delta: Double) {
        riderStateLock.lock()
        let r = min(17.0, max(-17.0, riderRollTarget + delta))
        riderRollTarget = r
        riderForceSend = true
        riderStateLock.unlock()
        publishRiderState()
        action(String(format: "侧倾 %.0f°", r))
    }

    /// 断开或退出 Rider 模式时把目标恢复为安全值。
    private func resetRiderState(stopLink: Bool) {
        riderStateLock.lock()
        let changed = riderArmedFlag || riderHeightTarget != 85.0 || riderRollTarget != 0.0
        riderArmedFlag = false
        riderHeightTarget = 85.0
        riderRollTarget = 0.0
        if changed { riderForceSend = true }
        riderStateLock.unlock()
        clearRiderPendingCommands()
        if stopLink { riderLink.stop() }
        if changed { publishRiderState() }
    }

    private func publishRiderState() {
        riderStateLock.lock()
        let armed = riderArmedFlag
        let height = riderHeightTarget
        let roll = riderRollTarget
        riderStateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.riderArmed != armed { self.riderArmed = armed }
            if self.riderHeight != height { self.riderHeight = height }
            if self.riderRoll != roll { self.riderRoll = roll }
        }
    }

    // MARK: 配置管理

    @discardableResult
    func addProfile(name: String, baseMode: PadMode) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var p = ActionProfile.builtIn(baseMode)
        p.id = "custom.profile." + UUID().uuidString
        p.name = trimmed.isEmpty ? "配置 \(profiles.count + 1)" : trimmed
        p.isBuiltIn = false
        profiles.append(p)
        enabledProfileIDs.insert(p.id)
        rebuildActionMaps()
        saveProfiles()
        return p.id
    }

    func renameProfile(_ id: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[idx].name = trimmed
        saveProfiles()
        if id == activeProfileID { lastActivity = Date() }
    }

    func duplicateProfile(_ id: String) {
        guard let src = profiles.first(where: { $0.id == id }) else { return }
        var copy = src
        copy.id = "custom.profile." + UUID().uuidString
        copy.isBuiltIn = false
        copy.name = src.name + " 副本"
        copy.appBundleIDs = []
        var newBindings: [String: StoredTrigger] = [:]
        for (key, t) in src.bindings where !src.customActions.contains(where: { $0.id == key }) {
            newBindings[key] = t
        }
        var newCustom: [CustomAction] = []
        for ca in src.customActions {
            var n = ca
            let newID = "custom." + UUID().uuidString
            n.id = newID
            newCustom.append(n)
            if let t = src.bindings[ca.id] { newBindings[newID] = t }
        }
        copy.customActions = newCustom
        copy.bindings = newBindings
        profiles.append(copy)
        enabledProfileIDs.insert(copy.id)
        rebuildActionMaps()
        saveProfiles()
    }

    func deleteProfile(_ id: String) {
        guard let p = profiles.first(where: { $0.id == id }), !p.isBuiltIn, profiles.count > 1 else { return }
        if capturing != nil { cancelCapture() }
        profiles.removeAll { $0.id == id }
        enabledProfileIDs.remove(id)
        if activeProfileID == id { activeProfileID = ActionProfile.builtInID(.mouse) }
        rebuildActionMaps()
        saveProfiles()
        lastActivity = Date()
    }

    func addAppRule(bundleID: String, to profileID: String) {
        guard !bundleID.isEmpty, let idx = profiles.firstIndex(where: { $0.id == profileID }) else { return }
        for i in profiles.indices { profiles[i].appBundleIDs.removeAll { $0 == bundleID } }
        profiles[idx].appBundleIDs.append(bundleID)
        saveProfiles()
    }

    func removeAppRule(bundleID: String, from profileID: String) {
        guard let idx = profiles.firstIndex(where: { $0.id == profileID }) else { return }
        profiles[idx].appBundleIDs.removeAll { $0 == bundleID }
        saveProfiles()
    }

    @discardableResult
    func addCustomAction(title: String, kind: CustomActionKind, to profileID: String) -> String? {
        guard let idx = profiles.firstIndex(where: { $0.id == profileID }) else { return nil }
        let id = "custom." + UUID().uuidString
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let action = CustomAction(id: id, title: trimmed.isEmpty ? kind.typeTitle : trimmed, kind: kind)
        let trigger = firstFreeTrigger(in: profiles[idx])
        profiles[idx].customActions.append(action)
        profiles[idx].bindings[id] = StoredTrigger(mods: trigger.mods, button: trigger.button)
        rebuildActionMaps()
        saveProfiles()
        return id
    }

    func updateCustomAction(id: String, title: String, kind: CustomActionKind, in profileID: String) {
        guard let idx = profiles.firstIndex(where: { $0.id == profileID }),
              let cidx = profiles[idx].customActions.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        profiles[idx].customActions[cidx].title = trimmed.isEmpty ? kind.typeTitle : trimmed
        profiles[idx].customActions[cidx].kind = kind
        rebuildActionMaps()
        saveProfiles()
    }

    func removeCustomAction(id: String, from profileID: String) {
        guard let idx = profiles.firstIndex(where: { $0.id == profileID }) else { return }
        profiles[idx].customActions.removeAll { $0.id == id }
        profiles[idx].bindings[id] = nil
        if capturing == .profile(profileID, id) { cancelCapture() }
        rebuildActionMaps()
        saveProfiles()
    }

    private func firstFreeTrigger(in profile: ActionProfile) -> PadTrigger {
        var used = Set<PadTrigger>()
        for a in profile.actions {
            let t = profile.trigger(for: a)
            if t.button != 0 { used.insert(t) }
        }
        let buttons = [1, 2, 4, 5, 7, 8, 11, 12, 30, 31, 101, 102, 103, 104]
        var candidates: [PadTrigger] = buttons.map { PadTrigger(mods: [], button: $0) }
        for mod in [14, 15] {
            for b in buttons + [13] {
                candidates.append(PadTrigger(mods: [mod], button: b))
            }
        }
        return candidates.first(where: { !used.contains($0) }) ?? PadTrigger(mods: [], button: 0)
    }

    // MARK: 键位绑定

    var currentModeActions: [ModeAction] { currentProfile.actions }

    func trigger(for action: ModeAction, profileID: String? = nil) -> PadTrigger {
        let id = profileID ?? activeProfileID
        return profiles.first(where: { $0.id == id })?.trigger(for: action) ?? action.defaultTrigger
    }

    private func rebuildActionMaps() {
        var maps: [String: [PadTrigger: ModeAction]] = [:]
        for p in profiles {
            var mm: [PadTrigger: ModeAction] = [:]
            for a in p.actions {
                let t = p.trigger(for: a)
                guard t.button != 0 else { continue }
                mm[t] = a
            }
            maps[p.id] = mm
        }
        profileActionMaps = maps
        publishTickMap()
    }

    private func publishTickMap() {
        let profile = profiles.first(where: { $0.id == activeProfileID })
            ?? profiles.first
            ?? ActionProfile.builtIn(.mouse)
        let mode = profile.baseMode
        var map: [PadTrigger: ModeAction] = [:]
        var entries: [RiderTelemetryAction] = []
        for action in profile.actions {
            let trigger = profile.trigger(for: action)
            guard trigger.button != 0 else { continue }
            map[trigger] = action
            let category: String
            let transport: String
            switch action.kind {
            case .rider:
                category = "rider"
                transport = "robot"
            case .slow, .fast:
                category = mode == .rider ? "rider" : "mode"
                transport = "local"
            case .layer, .hold:
                category = "system"
                transport = "local"
            case .custom:
                category = "custom"
                transport = "local"
            default:
                category = "mode"
                transport = "local"
            }
            entries.append(RiderTelemetryAction(
                id: action.id, title: action.title, shortcut: action.shortcut,
                trigger: trigger.label, category: category, transport: transport))
        }
        if mode == .rider {
            entries.insert(RiderTelemetryAction(
                id: "stickForward", title: "前进 / 后退", shortcut: "左摇杆",
                trigger: "左摇杆", category: "stick", transport: "stream"), at: 0)
            entries.insert(RiderTelemetryAction(
                id: "stickTurn", title: "左右转向", shortcut: "左摇杆",
                trigger: "左摇杆", category: "stick", transport: "stream"), at: 1)
        }
        tickMapLock.lock()
        tickProfileID = activeProfileID
        tickMode = mode
        tickActionMap = map
        tickProfileName = profile.name
        tickProfileEntries = entries
        tickMapLock.unlock()
    }

    private func tickState() -> (String, PadMode, [PadTrigger: ModeAction]) {
        tickMapLock.lock()
        defer { tickMapLock.unlock() }
        return (tickProfileID, tickMode, tickActionMap)
    }

    private func tickTelemetrySnapshot() -> (String, String, PadMode, [RiderTelemetryAction]) {
        tickMapLock.lock()
        defer { tickMapLock.unlock() }
        return (tickProfileID, tickProfileName, tickMode, tickProfileEntries)
    }

    private func pushRiderTelemetryIfDue() {
        let now = CACurrentMediaTime()
        guard now - riderLastTelemetryPush >= 0.1 else { return }
        riderLastTelemetryPush = now
        let (profileID, profileName, mode, entries) = tickTelemetrySnapshot()
        let link = riderLink.linkTelemetry
        riderTelemetryLock.lock()
        let stats = riderActionStats
        let pendingCount = riderPendingCommands.count
        let last = riderLastCommand
        riderTelemetryLock.unlock()
        riderStateLock.lock()
        let host = riderHostName
        let port = Int(riderPortNumber)
        riderStateLock.unlock()
        let modeKey: String
        switch mode {
        case .mouse: modeKey = "mouse"
        case .browser: modeKey = "browser"
        case .media: modeKey = "media"
        case .rider: modeKey = "rider"
        }
        let actions: [[String: Any]] = entries.map { entry in
            var item: [String: Any] = [
                "id": entry.id, "title": entry.title, "shortcut": entry.shortcut,
                "trigger": entry.trigger, "category": entry.category, "transport": entry.transport
            ]
            if let stat = stats[entry.id] {
                item["latency_ms"] = stat.last
                item["latency_avg_ms"] = stat.average
                item["latency_min_ms"] = stat.minimum
                item["latency_max_ms"] = stat.maximum
                item["latency_count"] = stat.count
            }
            return item
        }
        var linkDict: [String: Any] = [
            "ready": link.ready,
            "status": link.status,
            "loss_percent": link.lossPercent,
            "pings_sent": link.pingsSent,
            "pongs_received": link.pongsReceived,
            "pings_lost": link.pingsLost,
            "frames_sent": link.framesSent,
            "commands_sent": link.commandsSent,
            "acks_received": link.acksReceived
        ]
        if let value = link.rttLastMs { linkDict["rtt_last_ms"] = value }
        if let value = link.rttAvgMs { linkDict["rtt_avg_ms"] = value }
        if let value = link.rttMinMs { linkDict["rtt_min_ms"] = value }
        if let value = link.rttMaxMs { linkDict["rtt_max_ms"] = value }
        if let value = link.jitterMs { linkDict["jitter_ms"] = value }
        let live = state()
        let effectiveScale = effectiveSpeedScale(live)
        let modifiers: [String: Any] = [
            "slow": slowHeld, "fast": fastHeld,
            "slow_scale": slowScale, "fast_scale": fastScale,
            "effective_scale": effectiveScale
        ]
        // 状态中心显示与实际操控使用同一套死区：右摇杆回中偏移不再显示成有效输入。
        let leftDeadzone = mode == .rider ? min(deadzone, 0.06) : deadzone
        func stick(_ value: Int, dz: Double) -> Double {
            let x = max(-1.0, min(1.0, Double(value - 128) / 127.0))
            if abs(x) <= dz { return 0 }
            return (x < 0 ? -1 : 1) * (abs(x) - dz) / (1 - dz)
        }
        func trigger(_ value: Int) -> Double {
            max(0.0, min(1.0, Double(value) / 255.0))
        }
        let input: [String: Any] = [
            "lx": stick(live.lx, dz: leftDeadzone), "ly": stick(live.ly, dz: leftDeadzone),
            "rx": stick(live.rx, dz: deadzone), "ry": stick(live.ry, dz: deadzone),
            "lt": trigger(live.lt), "rt": trigger(live.rt),
            "hat": live.hat,
            "buttons": live.buttons.sorted()
        ]
        var payload: [String: Any] = [
            "v": 1,
            "at": Date().timeIntervalSince1970,
            "app_version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?",
            "connected": connected,
            "trusted": trusted,
            "enabled": enabled,
            "device": ["name": deviceName, "transport": transport],
            "profile": [
                "id": profileID, "name": profileName, "mode": modeKey,
                "mode_title": mode.title, "is_rider": mode == .rider
            ],
            "link": linkDict,
            "link_host": host,
            "link_port": port,
            "modifiers": modifiers,
            "actions": actions,
            "pending_commands": pendingCount,
            "input": input,
            "input_loop": [
                "last_gap_ms": lastTickGapMs,
                "last_work_ms": lastTickWorkMs,
                "max_gap_ms_recent": moveTickGapsMs.max() ?? 0,
                "recent_ticks": moveTickGapsMs.count
            ],
            "system": systemTelemetry(),
            "network": networkProbe.snapshot(),
            "send_interval_ms": 100
        ]
        if let last {
            payload["last_command"] = [
                "action_id": last.actionID, "title": last.title,
                "latency_ms": last.latencyMs,
                "age_ms": max(0, (now - last.at) * 1000)
            ]
        }
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }
        var request = URLRequest(url: Self.riderTelemetryEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        request.timeoutInterval = 0.8
        URLSession.shared.dataTask(with: request).resume()
    }

    private func saveProfiles() {
        if let data = try? JSONEncoder().encode(profiles), let str = String(data: data, encoding: .utf8) {
            UserDefaults.standard.set(str, forKey: "profiles")
        }
        if let data = try? JSONEncoder().encode(enabledProfileIDs.sorted()),
           let str = String(data: data, encoding: .utf8) {
            UserDefaults.standard.set(str, forKey: "enabledProfileIDs")
        }
        UserDefaults.standard.set(activeProfileID, forKey: "activeProfileID")
        UserDefaults.standard.set(autoSwitchProfiles, forKey: "autoSwitchProfiles")
    }

    func beginCapture(_ target: CaptureTarget) {
        capturedMods = []
        captureLocked = false
        capturing = target
        lastActivity = Date()
    }

    func cancelCapture() {
        capturing = nil
        capturedMods = []
        captureLocked = false
    }

    func resetCurrentBindings() {
        cancelCapture()
        guard let idx = profiles.firstIndex(where: { $0.id == activeProfileID }) else { return }
        var dict: [String: StoredTrigger] = [:]
        for a in profiles[idx].actions {
            if a.id.hasPrefix("custom.") {
                dict[a.id] = StoredTrigger(mods: [], button: 0)
            } else {
                dict[a.id] = StoredTrigger(mods: a.defaultTrigger.mods, button: a.defaultTrigger.button)
            }
        }
        profiles[idx].bindings = dict
        rebuildActionMaps()
        saveProfiles()
        releaseAllHeld()
        lastActivity = Date()
    }

    private func commitCapture(_ target: CaptureTarget, _ trigger: PadTrigger) {
        let trigger = trigger.normalized
        captureLocked = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch target {
            case .profile(let pid, let id):
                guard let idx = self.profiles.firstIndex(where: { $0.id == pid }),
                      let act = self.profiles[idx].actions.first(where: { $0.id == id }) else { return }
                var dict = self.profiles[idx].bindings
                let oldTrigger = self.profiles[idx].trigger(for: act)
                let old = StoredTrigger(mods: oldTrigger.mods, button: oldTrigger.button)
                if let other = dict.first(where: {
                    $0.value.button != 0 && $0.key != id &&
                    $0.value.mods == trigger.mods && $0.value.button == trigger.button
                })?.key {
                    dict[other] = old
                }
                dict[id] = StoredTrigger(mods: trigger.mods, button: trigger.button)
                self.profiles[idx].bindings = dict
                self.rebuildActionMaps()
                self.saveProfiles()
            }
            self.releaseAllHeld()
            self.capturing = nil
            self.capturedMods = []
            self.captureLocked = false
            self.lastActivity = Date()
        }
    }

    /// 在 tickQueue 上调用：读取下一个按键作为新触发器（单键，或按住 M1 / M2 再加一个键的组合）。
    private func handleCapture(_ s: PadState) {
        guard let target = capturing else { return }
        let added = s.buttons.subtracting(prevButtons)
        let removed = prevButtons.subtracting(s.buttons)
        let hatChanged = s.hat != prevHat
        for m in [14, 15] where added.contains(m) { capturedMods.insert(m) }
        // 两个背键同时按下 = M1 + M2 组合（原来只捕获 14/15 作为层键，这里补上）。
        if s.buttons.contains(14) && s.buttons.contains(15) {
            commitCapture(target, PadTrigger(mods: [14], button: 15))
            return
        }
        var candidates = added.filter({ $0 != 14 && $0 != 15 })
        if candidates.contains(30) { candidates.remove(9) }
        if candidates.contains(31) { candidates.remove(10) }
        if let b = candidates.min() {
            commitCapture(target, PadTrigger(mods: capturedMods.sorted(), button: b))
            return
        }
        if hatChanged, s.hat != 15, let d = captureDirection(s.hat) {
            commitCapture(target, PadTrigger(mods: capturedMods.sorted(), button: d))
            return
        }
        for m in [14, 15] where removed.contains(m) && capturedMods.contains(m) {
            if s.buttons.subtracting([m]).isEmpty {
                commitCapture(target, PadTrigger(mods: [], button: m))
                return
            }
            capturedMods.remove(m)
        }
    }

    private func captureDirection(_ hat: Int) -> Int? {
        switch hat {
        case 0, 1, 7: return ModeActions.dirUp
        case 2, 3: return ModeActions.dirRight
        case 4, 5: return ModeActions.dirDown
        case 6: return ModeActions.dirLeft
        default: return nil
        }
    }

    private func observeApplications() {
        if let app = NSWorkspace.shared.frontmostApplication,
           let bundle = app.bundleIdentifier, bundle != Bundle.main.bundleIdentifier {
            lastExternalAppBundleID = bundle
        }
        appObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let bundle = app.bundleIdentifier
            if let bundle, bundle != Bundle.main.bundleIdentifier {
                self.lastExternalAppBundleID = bundle
            }
            guard self.autoSwitchProfiles, let bundle else { return }
            if let target = self.profiles.first(where: { self.isProfileEnabled($0.id) && $0.appBundleIDs.contains(bundle) }),
               target.id != self.activeProfileID {
                self.setProfile(target.id)
            }
        }
        if autoSwitchProfiles, let bundle = lastExternalAppBundleID,
           let target = profiles.first(where: { isProfileEnabled($0.id) && $0.appBundleIDs.contains(bundle) }),
           target.id != activeProfileID {
            setProfile(target.id)
        }
    }

    /// 记录系统睡眠/屏幕锁定等会冻结输入循环的事件，用来区分“程序卡顿”和“系统挂起”。
    private func observeSystemEvents() {
        let center = NSWorkspace.shared.notificationCenter
        func observe(_ name: NSNotification.Name, _ body: @escaping () -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in body() }
            systemObserverTokens.append(token)
        }
        observe(NSWorkspace.willSleepNotification) { [weak self] in
            guard let self else { return }
            self.systemEventLock.lock()
            self.systemAsleep = true
            self.systemSleepStartedAt = CACurrentMediaTime()
            self.systemEventLock.unlock()
            DiagnosticsLog.shared.log("系统即将睡眠（输入循环将暂停）")
        }
        observe(NSWorkspace.didWakeNotification) { [weak self] in
            guard let self else { return }
            self.systemEventLock.lock()
            self.systemAsleep = false
            let slept = self.systemSleepStartedAt > 0 ? CACurrentMediaTime() - self.systemSleepStartedAt : 0
            self.systemSleepStartedAt = 0
            self.systemEventLock.unlock()
            DiagnosticsLog.shared.log(String(format: "系统已唤醒（睡眠 %.1fs）", slept))
        }
        observe(NSWorkspace.screensDidSleepNotification) { [weak self] in
            guard let self else { return }
            self.systemEventLock.lock()
            self.screenLocked = true
            self.systemEventLock.unlock()
            DiagnosticsLog.shared.log("屏幕锁定/休眠")
        }
        observe(NSWorkspace.screensDidWakeNotification) { [weak self] in
            guard let self else { return }
            self.systemEventLock.lock()
            self.screenLocked = false
            self.systemEventLock.unlock()
            DiagnosticsLog.shared.log("屏幕唤醒")
        }
        observe(NSWorkspace.sessionDidResignActiveNotification) { [weak self] in
            guard let self else { return }
            self.systemEventLock.lock()
            self.screenLocked = true
            self.systemEventLock.unlock()
            DiagnosticsLog.shared.log("用户会话切换/锁定")
        }
        observe(NSWorkspace.sessionDidBecomeActiveNotification) { [weak self] in
            guard let self else { return }
            self.systemEventLock.lock()
            self.screenLocked = false
            self.systemEventLock.unlock()
            DiagnosticsLog.shared.log("用户会话恢复")
        }
    }

    // MARK: 输入

    /// 跟踪最近一次真实指针输入。摇杆事件由本进程合成，必须排除，
    /// 否则会把合成移动误当成物理鼠标接管；反之物理鼠标刚移动过时，
    /// 点击必须以系统光标为准，不能被仍在追赶的 virtualCursor 带偏。
    private func startPhysicalPointerTracking() {
        src?.userData = syntheticPointerMarker
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        physicalPointerMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.notePhysicalPointer(event)
        }
        physicalPointerLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.notePhysicalPointer(event)
            return event
        }
    }

    private func markSyntheticPointer(_ event: CGEvent?) -> CGEvent? {
        event?.setIntegerValueField(.eventSourceUserData, value: syntheticPointerMarker)
        return event
    }

    private func notePhysicalPointer(_ event: NSEvent) {
        if let cg = event.cgEvent {
            let marker = cg.getIntegerValueField(.eventSourceUserData)
            let sourcePID = cg.getIntegerValueField(.eventSourceUnixProcessID)
            if marker == syntheticPointerMarker || sourcePID == Int64(getpid()) { return }
        }
        stateLock.lock()
        lastPhysicalPointerAt = CACurrentMediaTime()
        stateLock.unlock()
    }

    private func startHID() {
        // HID 回调放在独立线程的 RunLoop 上：主线程进入 AppKit 的模态跟踪
        // 循环（例如点击/拖动 Slider 时的 NSEventTrackingRunLoopMode）时，
        // 主 RunLoop 的 defaultMode 回调不再触发，手柄会像是失效。
        let t = Thread { [weak self] in
            guard let self else { return }
            let runLoop = CFRunLoopGetCurrent()!
            self.hidModeLock.lock()
            self.hidRunLoop = runLoop
            let exclusive = self.hidExclusiveDesired
            self.hidModeLock.unlock()
            let gamepad: [String: Any] = [
                kIOHIDDeviceUsagePageKey as String: 1,
                kIOHIDDeviceUsageKey as String: 5,
            ]
            // 鲲鹏20 回退到 Switch Pro 模式时，主接口是 usagePage 1 / usage 4，
            // 而不是标准 Game Pad 的 usage 5。
            let switchPad: [String: Any] = [
                kIOHIDDeviceUsagePageKey as String: 1,
                kIOHIDDeviceUsageKey as String: 4,
                kIOHIDVendorIDKey as String: 0x057E,
                kIOHIDProductIDKey as String: 0x2009,
            ]
            IOHIDManagerSetDeviceMatchingMultiple(self.manager, [gamepad, switchPad] as CFArray)
            IOHIDManagerRegisterDeviceMatchingCallback(self.manager, { ctx, _, _, dev in
                guard let ctx else { return }
                Unmanaged<Engine>.fromOpaque(ctx).takeUnretainedValue().attach(dev)
            }, Unmanaged.passUnretained(self).toOpaque())
            IOHIDManagerRegisterDeviceRemovalCallback(self.manager, { ctx, _, _, dev in
                guard let ctx else { return }
                Unmanaged<Engine>.fromOpaque(ctx).takeUnretainedValue().detach(dev)
            }, Unmanaged.passUnretained(self).toOpaque())
            IOHIDManagerScheduleWithRunLoop(self.manager, runLoop, CFRunLoopMode.defaultMode.rawValue)
            var openResult = IOHIDManagerOpen(self.manager,
                                              IOOptionBits(exclusive ? kIOHIDOptionsTypeSeizeDevice : kIOHIDOptionsTypeNone))
            var activeExclusive = exclusive
            if openResult != kIOReturnSuccess && exclusive {
                DiagnosticsLog.shared.log("手柄独占打开失败 0x\(String(openResult, radix: 16))，回退共享模式")
                openResult = IOHIDManagerOpen(self.manager, IOOptionBits(kIOHIDOptionsTypeNone))
                activeExclusive = false
            }
            if openResult != kIOReturnSuccess {
                DiagnosticsLog.shared.log("手柄 HID 管理器打开失败 0x\(String(openResult, radix: 16))")
                activeExclusive = false
            }
            self.hidModeLock.lock()
            self.hidExclusiveActive = activeExclusive
            self.hidModeLock.unlock()
            if openResult == kIOReturnSuccess {
                DiagnosticsLog.shared.log("手柄\(activeExclusive ? "独占" : "共享")模式已启用")
            }
            CFRunLoopRun()
        }
        t.name = "gamepad-hid"
        t.qualityOfService = .userInteractive
        hidThread = t
        t.start()
    }

    /// 控制期间独占手柄，避免系统 GameController 同时接收按键；网页直通或暂停时释放。
    private func requestHIDExclusiveMode(_ exclusive: Bool) {
        hidModeLock.lock()
        guard hidExclusiveDesired != exclusive else {
            hidModeLock.unlock()
            return
        }
        hidExclusiveDesired = exclusive
        let runLoop = hidRunLoop
        hidModeLock.unlock()
        guard let runLoop else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
            self?.applyHIDExclusiveMode()
        }
        CFRunLoopWakeUp(runLoop)
    }

    /// 只能在 HID 线程的 RunLoop 上调用。
    private func applyHIDExclusiveMode() {
        hidModeLock.lock()
        let desired = hidExclusiveDesired
        let current = hidExclusiveActive
        hidModeLock.unlock()
        guard desired != current else { return }

        let oldOption = current ? kIOHIDOptionsTypeSeizeDevice : kIOHIDOptionsTypeNone
        let newOption = desired ? kIOHIDOptionsTypeSeizeDevice : kIOHIDOptionsTypeNone

        if let dev = device {
            IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        _ = IOHIDManagerClose(manager, IOOptionBits(oldOption))
        let managerOpened = IOHIDManagerOpen(manager, IOOptionBits(newOption)) == kIOReturnSuccess
        if managerOpened, let dev = device {
            if IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess {
                IOHIDDeviceRegisterInputReportCallback(dev, buf, 64, { ctx, _, _, _, _, report, len in
                    guard let ctx else { return }
                    Unmanaged<Engine>.fromOpaque(ctx).takeUnretainedValue().ingest(report, len)
                }, Unmanaged.passUnretained(self).toOpaque())
                IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            }
        }

        hidModeLock.lock()
        if managerOpened { hidExclusiveActive = desired }
        hidModeLock.unlock()
        DiagnosticsLog.shared.log("手柄\(desired ? "独占" : "共享")模式\(managerOpened ? "已启用" : "切换失败")")
    }

    private func attach(_ dev: IOHIDDevice) {
        device = dev
        lastHIDReportAt = nil
        let product = IOHIDDeviceGetProperty(dev, kIOHIDProductKey as CFString) as? String ?? "手柄"
        let bus = IOHIDDeviceGetProperty(dev, kIOHIDTransportKey as CFString) as? String ?? "—"
        let vid = IOHIDDeviceGetProperty(dev, kIOHIDVendorIDKey as CFString) as? Int ?? 0
        let pid = IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? Int ?? 0
        let protocolType: HIDProtocol
        if vid == 0x057E && pid == 0x2009 {
            protocolType = .switchPro
        } else if bus == "Bluetooth" && vid == 0x045E {
            protocolType = .xboxBluetooth
        } else {
            protocolType = .xinput
        }
        stateLock.lock()
        latest = []
        hidProtocol = protocolType
        xboxGuideHeld = false
        stateLock.unlock()
        IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDDeviceRegisterInputReportCallback(dev, buf, 64, { ctx, _, _, _, _, report, len in
            guard let ctx else { return }
            Unmanaged<Engine>.fromOpaque(ctx).takeUnretainedValue().ingest(report, len)
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        let name = String(format: "%@  %04X:%04X%@", product, vid, pid,
                          protocolType == .switchPro ? "（Switch 模式）"
                          : (protocolType == .xboxBluetooth ? "（蓝牙模式）" : ""))
        DiagnosticsLog.shared.log("手柄已连接 \(name)")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.connected = true
            self.deviceName = name
            self.transport = bus
            self.testerData.eventLog.insert(LogLine(t: self.clockText.string(from: Date()), text: "已连接 · \(product)"), at: 0)
            if self.testerData.eventLog.count > 30 { self.testerData.eventLog.removeLast(self.testerData.eventLog.count - 30) }
        }
    }

    private func detach(_ dev: IOHIDDevice) {
        guard device == dev else { return }
        device = nil
        lastHIDReportAt = nil
        DiagnosticsLog.shared.log("手柄已断开")
        stateLock.lock()
        latest = []
        hidProtocol = .xinput
        xboxGuideHeld = false
        stateLock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.connected = false
            self.deviceName = "未检测到手柄"
            self.transport = "—"
            self.hudInput.snapshot = PadState()
            self.testerData.snapshot = PadState()
            self.testerData.rawBytes = []
            self.testerData.eventLog.insert(LogLine(t: self.clockText.string(from: Date()), text: "已断开"), at: 0)
            if self.testerData.eventLog.count > 30 { self.testerData.eventLog.removeLast(self.testerData.eventLog.count - 30) }
        }
        prevButtons = []
        prevHat = 15
    }



    private func ingest(_ p: UnsafeMutablePointer<UInt8>, _ len: CFIndex) {
        let now = CACurrentMediaTime()
        if let last = lastHIDReportAt {
            let gap = now - last
            if gap > 0.03, now - lastHIDGapLog > 0.5 {
                lastHIDGapLog = now
                DiagnosticsLog.shared.log(String(format: "HID 上报断档 %.1fms", gap * 1000))
            }
        }
        lastHIDReportAt = now
        var a = [UInt8](repeating: 0, count: max(len, 0))
        for i in 0..<a.count { a[i] = p[i] }
        stateLock.lock()
        // Switch Pro 的 0x30 才是摇杆/按键状态报文；Xbox 蓝牙的摇杆/按键在 0x01，
        // Home/Guide 在独立的 0x02（System Main Menu），不能覆盖主状态。
        if hidProtocol == .xboxBluetooth, a.first == 0x02 {
            xboxGuideHeld = a.count >= 2 && (a[1] & 0x01) != 0
            frameCount += 1
            lastInputReportAt = Date()
            stateLock.unlock()
            return
        }
        if (hidProtocol == .switchPro && a.first != 0x30)
            || (hidProtocol == .xboxBluetooth && a.first != 0x01) {
            stateLock.unlock()
            return
        }
        latest = a
        frameCount += 1
        lastInputReportAt = Date()
        stateLock.unlock()
    }

    /// 只在 tickQueue 里调用；去重后回到主线程刷新 UI。
    /// 测试器数据：把最新报文/快照/按键事件发布到主线程（UI 用）。
    private func publishTester(_ raw: PadState, now: Date) {
        if now.timeIntervalSince(rateWindowStart) >= 0.5 {
            let span = now.timeIntervalSince(rateWindowStart)
            stateLock.lock()
            let n = frameCount
            frameCount = 0
            stateLock.unlock()
            rateWindowStart = now
            let r = Int(Double(n) / span)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.testerData.reportRate != r else { return }
                self.testerData.reportRate = r
            }
        }
        var snap = raw
        // 动作映射内部用 30/31 表示 LT/RT；测试器的按键格沿用 9/10 这个历史编号。
        // 这里把 30/31 镜像成 9/10，保证 XInput 与 Switch 模式下测试器显示一致。
        if snap.buttons.remove(30) != nil { snap.buttons.insert(9) }
        if snap.buttons.remove(31) != nil { snap.buttons.insert(10) }
        if snap.buttons != prevLogSnap.buttons || snap.hat != prevLogSnap.hat {
            var logs: [String] = []
            for n in snap.buttons.subtracting(prevLogSnap.buttons).sorted() { logs.append("btn \(n)  ↓") }
            for n in prevLogSnap.buttons.subtracting(snap.buttons).sorted() { logs.append("btn \(n)  ↑") }
            if snap.hat != prevLogSnap.hat { logs.append("hat " + (snap.hat == 15 ? "—" : "\(snap.hat)")) }
            prevLogSnap.buttons = snap.buttons
            prevLogSnap.hat = snap.hat
            if !logs.isEmpty {
                let stamp = clockText.string(from: Date())
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    for line in logs {
                        self.testerData.eventLog.insert(LogLine(t: stamp, text: line), at: 0)
                    }
                    if self.testerData.eventLog.count > 30 { self.testerData.eventLog.removeLast(self.testerData.eventLog.count - 30) }
                }
            }
        }

        let activityDue = now.timeIntervalSince(lastActivityPosted) >= 0.25
        let snapshotDue = now.timeIntervalSince(lastSnapshotPublish) >= 1.0 / 15.0
        // 不必在 125Hz 的输入节奏上反复计算 HUD 映射，降到 15Hz 快照/4Hz 活跃检查即可。
        let input = (snapshotDue || activityDue) ? ballInput(snap) : nil
        if activityDue, let input, input.active {
            lastActivityPosted = now
            DispatchQueue.main.async { [weak self] in self?.lastActivity = now }
        }

        // 15Hz 对悬浮球和测试器已经足够；原来 33Hz 会明显放大 SwiftUI 重绘开销。
        if snapshotDue {
            lastSnapshotPublish = now
            let currentInput = input ?? ballInput(snap)
            let hudSnap = currentInput.active ? snap : PadState()
            let sendTester = snap != publishedTesterSnapshot
            let sendHud = hudSnap != publishedHudSnapshot
            if sendTester || sendHud {
                publishedTesterSnapshot = snap
                publishedHudSnapshot = hudSnap
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if sendTester { self.testerData.snapshot = snap }
                    if sendHud { self.hudInput.snapshot = hudSnap }
                }
            }
        }

        if now.timeIntervalSince(lastRawPublish) >= 0.1 {
            lastRawPublish = now
            stateLock.lock()
            let b = latest
            stateLock.unlock()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.testerData.rawBytes != b { self.testerData.rawBytes = b }
            }
        }
    }

    private func action(_ s: String) {
        actionLock.lock()
        if s == lastPostedAction {
            actionLock.unlock()
            return
        }
        lastPostedAction = s
        actionLock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lastAction != s else { return }
            self.lastAction = s
        }
    }

    // MARK: 循环

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: tickQueue)
        t.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .microseconds(800))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func state() -> PadState {
        stateLock.lock()
        let b = latest
        let protocolType = hidProtocol
        let guideHeld = xboxGuideHeld
        stateLock.unlock()
        if protocolType == .switchPro { return parseSwitchPro(b) }
        if protocolType == .xboxBluetooth { return parseXboxBluetooth(b, guideHeld: guideHeld) }
        var s = PadState()
        guard b.count >= 11 else { return s }
        s.lx = Int(b[5]); s.ly = Int(b[6])
        s.rx = Int(b[7]); s.ry = Int(b[8])
        s.lt = Int(b[9]); s.rt = Int(b[10])
        let h = Int(b[2] & 0x0F)
        s.hat = h <= 7 ? h : 15
        for n in 1...8 where (b[3] >> (n - 1)) & 1 == 1 { s.buttons.insert(n) }
        for n in 9...15 where (b[4] >> (n - 9)) & 1 == 1 { s.buttons.insert(n) }
        if s.lt > Self.triggerDigitalThreshold { s.buttons.insert(30) }
        if s.rt > Self.triggerDigitalThreshold { s.buttons.insert(31) }
        return s
    }

    /// Xbox 兼容蓝牙手柄（北通鲲鹏20 XINPUT 蓝牙档会伪装成 045E:02E0；微软 Xbox 手柄
    /// 走蓝牙时也是同一套 BLE HID 报文）：
    /// 0=报告 ID 0x01，1-2/3-4/5-6/7-8 左右摇杆（uint16 小端，中心 32768，左/上=0），
    /// 9-10/11-12 LT/RT（10 位，0-1023），13 低 4 位十字键（0=中，1=上，顺时针）。
    /// 14-15 是 HID Descriptor 里连续的 10 个 Button Usage（1..10）：
    /// A、B、X、Y、LB、RB、Back、Start、LS、RS。这里按本 App 在 XInput/Switch 模式下的
    /// 既有按键号映射（LS/RS 对应 M1/M2），Home/Guide 来自单独的 0x02 报文。
    private func parseXboxBluetooth(_ b: [UInt8], guideHeld: Bool) -> PadState {
        var s = PadState()
        guard b.count >= 16, b[0] == 0x01 else { return s }
        func axis(_ lo: Int, _ hi: Int) -> Int {
            let v = Int(b[lo]) | (Int(b[hi]) << 8)
            return max(0, min(255, v >> 8))
        }
        s.lx = axis(1, 2)
        s.ly = axis(3, 4)
        s.rx = axis(5, 6)
        s.ry = axis(7, 8)
        let lt10 = (Int(b[9]) | (Int(b[10]) << 8)) & 0x03FF
        let rt10 = (Int(b[11]) | (Int(b[12]) << 8)) & 0x03FF
        s.lt = (lt10 * 255 + 511) / 1023
        s.rt = (rt10 * 255 + 511) / 1023
        let hat = Int(b[13] & 0x0F)
        s.hat = (hat >= 1 && hat <= 8) ? hat - 1 : 15
        let buttons = UInt16(b[14]) | (UInt16(b[15]) << 8)
        let pressed: [UInt16] = [0x0001, 0x0002, 0x0004, 0x0008, 0x0010,
                                 0x0020, 0x0040, 0x0080, 0x0100, 0x0200]
        let appButtons = [1, 2, 4, 5, 7, 8, 11, 12, 14, 15]
        for (mask, appButton) in zip(pressed, appButtons) where buttons & mask != 0 {
            s.buttons.insert(appButton)
        }
        if guideHeld { s.buttons.insert(13) }
        if s.lt > Self.triggerDigitalThreshold { s.buttons.insert(30) }
        if s.rt > Self.triggerDigitalThreshold { s.buttons.insert(31) }
        return s
    }

    /// Switch Pro 0x30 完整输入报文：
    /// 0=报告 ID，1=计数器，2=电量/连接信息，3-5=按键，6-8=左摇杆，
    /// 9-11=右摇杆，12=振动，13 起是 IMU。
    private func parseSwitchPro(_ b: [UInt8]) -> PadState {
        var s = PadState()
        s.isSwitchPro = true
        guard b.count >= 12, b[0] == 0x30 else { return s }

        let lxRaw = Int(b[6]) | ((Int(b[7]) & 0x0F) << 8)
        let lyRaw = (Int(b[7]) >> 4) | (Int(b[8]) << 4)
        let rxRaw = Int(b[9]) | ((Int(b[10]) & 0x0F) << 8)
        let ryRaw = (Int(b[10]) >> 4) | (Int(b[11]) << 4)
        s.lx = max(0, min(255, lxRaw >> 4))
        s.rx = max(0, min(255, rxRaw >> 4))
        // Switch Pro 的 Y 轴是「上=大值」；本 App 沿用 XInput 的「上=小值」约定。
        s.ly = max(0, min(255, 255 - (lyRaw >> 4)))
        s.ry = max(0, min(255, 255 - (ryRaw >> 4)))

        // Switch 的 A/B、X/Y 与手柄物理标识相反；按手柄上的物理标识映射，
        // 让 A 仍然对应本 App 的 A（按钮 1）。
        let b3 = b[3]
        let b4 = b[4]
        let b5 = b[5]
        if b3 & 0x04 != 0 { s.buttons.insert(1) }   // 物理 A
        if b3 & 0x08 != 0 { s.buttons.insert(2) }   // 物理 B
        if b3 & 0x01 != 0 { s.buttons.insert(4) }   // 物理 X
        if b3 & 0x02 != 0 { s.buttons.insert(5) }   // 物理 Y
        if b5 & 0x40 != 0 { s.buttons.insert(7) }   // LB / L
        if b3 & 0x40 != 0 { s.buttons.insert(8) }   // RB / R
        if b4 & 0x01 != 0 { s.buttons.insert(11) }  // Minus -> Back
        if b4 & 0x02 != 0 { s.buttons.insert(12) }  // Plus -> Start
        if b4 & 0x10 != 0 { s.buttons.insert(13) }  // Home
        // 鲲鹏20 在 Switch 模式下把物理 M1/M2 上报成左右摇杆按下位。
        // 这里按左右背键位置映射回 App 的 M1/M2（14/15）。
        if b4 & 0x08 != 0 { s.buttons.insert(14) }
        if b4 & 0x04 != 0 { s.buttons.insert(15) }

        if b5 & 0x80 != 0 { s.lt = 255 }            // ZL
        if b3 & 0x80 != 0 { s.rt = 255 }            // ZR
        if s.lt > Self.triggerDigitalThreshold { s.buttons.insert(30) }
        if s.rt > Self.triggerDigitalThreshold { s.buttons.insert(31) }

        let up = b5 & 0x02 != 0
        let down = b5 & 0x01 != 0
        let left = b5 & 0x08 != 0
        let right = b5 & 0x04 != 0
        if up && right { s.hat = 1 }
        else if right && down { s.hat = 3 }
        else if down && left { s.hat = 5 }
        else if up && left { s.hat = 7 }
        else if up { s.hat = 0 }
        else if right { s.hat = 2 }
        else if down { s.hat = 4 }
        else if left { s.hat = 6 }
        return s
    }

    // MARK: 电量估算（按使用时长估算，不是真实读数）

    private static func batteryPercent(seconds: Double) -> Int {
        let remaining = 1 - seconds / (batteryReferenceHours * 3600)
        // 加一个极小量，避免 20%/10% 等精确边界因浮点误差向下少 1。
        return max(0, min(100, Int((remaining * 100 + 1e-9).rounded(.down))))
    }

    /// 每约一秒累计一次；只有本 App 正在运行且最近 2 秒内收到手柄输入上报时才计时。
    private func updateBatteryEstimate(now: Date) {
        let elapsed = now.timeIntervalSince(batteryLastSample)
        guard elapsed >= Self.batterySampleInterval else { return }
        let delta = min(elapsed, 2)
        batteryLastSample = now
        guard batteryEstimateCalibrated else { return }
        stateLock.lock()
        let reportAge = now.timeIntervalSince(lastInputReportAt)
        stateLock.unlock()
        guard reportAge <= Self.batteryReportFreshness else { return }
        batteryEstimateSeconds += delta
        let pct = Self.batteryPercent(seconds: batteryEstimateSeconds)
        if pct != batteryLastPublishedPercent {
            batteryLastPublishedPercent = pct
            DispatchQueue.main.async { [weak self] in
                guard let self, self.batteryEstimatePercent != pct else { return }
                self.batteryEstimatePercent = pct
            }
        }
        if now.timeIntervalSince(batteryLastSave) >= 60 {
            batteryLastSave = now
            UserDefaults.standard.set(batteryEstimateSeconds, forKey: Self.batterySecondsKey)
        }
    }

    /// 用户充满电后调用：从 100% 重新开始估算。
    func resetBatteryEstimate() {
        tickQueue.async { [weak self] in
            guard let self else { return }
            self.batteryEstimateCalibrated = true
            self.batteryEstimateSeconds = 0
            self.batteryLastSample = Date()
            self.batteryLastSave = Date()
            self.batteryLastPublishedPercent = 100
            let d = UserDefaults.standard
            d.set(true, forKey: Self.batteryCalibratedKey)
            d.set(0.0, forKey: Self.batterySecondsKey)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.batteryEstimatePercent != 100 else { return }
                self.batteryEstimatePercent = 100
            }
        }
    }

    private func finishMoveStats(at tickTime: Double) {
        let elapsed = tickTime - moveStatsStart
        guard elapsed >= 5 else { return }
        if moveEventCount > 0, !moveTickGapsMs.isEmpty {
            let sorted = moveTickGapsMs.sorted()
            let n = sorted.count
            func pct(_ q: Double) -> Double {
                sorted[min(n - 1, max(0, Int(Double(n - 1) * q)))]
            }
            let over12 = sorted.filter { $0 > 12 }.count
            let over20 = sorted.filter { $0 > 20 }.count
            DiagnosticsLog.shared.log(String(
                format: "移动计时 %.1fs ticks=%d moves=%d gapP50=%.2f P95=%.2f max=%.2fms >12=%d >20=%d tickMax=%.2fms locMax=%.2fms postMax=%.2fms hidAgeMax=%.1fms driftMax=%.1fpx resync=%d resyncMax=%.1fpx",
                elapsed, n, moveEventCount, pct(0.5), pct(0.95), sorted.last ?? 0,
                over12, over20, moveTickWorkMaxMs, moveLocMaxMs, movePostMaxMs,
                moveHIDAgeMaxMs, moveDriftMaxPx, moveResyncCount, moveResyncMaxPx
            ))
        }
        moveStatsStart = tickTime
        moveTickGapsMs.removeAll(keepingCapacity: true)
        moveTickWorkMaxMs = 0
        moveLocMaxMs = 0
        movePostMaxMs = 0
        moveHIDAgeMaxMs = 0
        moveDriftMaxPx = 0
        moveEventCount = 0
        moveResyncCount = 0
        moveResyncMaxPx = 0
    }

    private func tick() {
        let tickTime = CACurrentMediaTime()
        let tickGap = tickTime - lastTickObserved
        lastTickObserved = tickTime
        lastTickGapMs = tickGap * 1000
        if tickGap > 0.03, tickTime - lastTickGapLog > 0.5 {
            lastTickGapLog = tickTime
            DiagnosticsLog.shared.log(String(format: "输入循环断档 %.1fms %@", tickGap * 1000, inputLoopContext()))
        }
        moveTickGapsMs.append(tickGap * 1000)
        defer {
            let work = (CACurrentMediaTime() - tickTime) * 1000
            lastTickWorkMs = work
            moveTickWorkMaxMs = max(moveTickWorkMaxMs, work)
            finishMoveStats(at: tickTime + work / 1000)
        }
        let now = Date()
        if now.timeIntervalSince(lastCheck) > 1 {
            lastCheck = now
            let t = AXIsProcessTrusted()
            if t != trusted {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.trusted != t else { return }
                    self.trusted = t
                }
            }
        }

        updateBatteryEstimate(now: now)

        let s = state()
        publishTester(s, now: now)
        let homeDown = s.buttons.contains(13)
        let (pid, tickModeNow, actionMap) = tickState()
        updateSwitchTriggerRamps(s, dt: tickGap, map: actionMap)
        pushRiderTelemetryIfDue()

        // 网页（恒大之家探索模式等）正在前台使用时，暂停所有键鼠输出。
        // 先释放已经按住的鼠标键/键盘键，再把当前按键状态同步给边沿检测，
        // 这样网页切走时不会把仍按着的键误判成一次新按下。
        let bridgeState = gameBridge.state()
        let holding = bridgeState.holding
        let overriding = bridgeState.overriding
        requestHIDExclusiveMode(enabled && !holding)
        if holding != gameBridgeHeld {
            gameBridgeHeld = holding
            DiagnosticsLog.shared.log(holding ? "网页接管，暂停键鼠输出" : "网页交还，恢复键鼠输出")
            releaseAllHeld()
            if holding, capturing != nil {
                DispatchQueue.main.async { [weak self] in self?.cancelCapture() }
            }
            // 刚进入直通时如果 Home 已经按着，把它算作已消费，避免松手前又立刻被收回。
            if holding, homeDown { homeLongFired = true }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.gameHolding != holding else { return }
                self.gameHolding = holding
                self.lastActivity = Date()
            }
        }
        if overriding != webOverride {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.webOverride != overriding else { return }
                self.webOverride = overriding
                self.lastActivity = Date()
            }
        }
        if holding {
            prevButtons = s.buttons
            prevHat = s.hat
            prevDirs = hatDirections(s.hat)
            // 游戏直通中网页不会处理 Home：长按 Home 0.7 秒把控制收回本 App。
            if homeDown {
                if homeDownAt == nil { homeDownAt = now }
                if let t = homeDownAt, !homeLongFired, !homeConsumed, now.timeIntervalSince(t) > 0.7 {
                    homeLongFired = true
                    if enabled, gameBridge.takeOverFromPage() {
                        DispatchQueue.main.async { [weak self] in
                            guard let self else { return }
                            self.lastAction = "已收回手柄控制"
                            self.lastActivity = Date()
                        }
                    }
                }
            } else {
                homeDownAt = nil
                homeLongFired = false
                homeConsumed = false
            }
            return
        }

        // 控制已暂停：长按 Home 1.2 秒可重新启用（避免误点面板后只能用真鼠标）
        if !enabled {
            // 暂停期间不能让网页继续以为 App 已接管，否则两边都不会输出。
            if overriding { _ = gameBridge.handBackToPage() }
            if capturing != nil { DispatchQueue.main.async { [weak self] in self?.cancelCapture() } }
            releaseAllHeld()
            if homeDown {
                if homeDownAt == nil { homeDownAt = now }
                if let t = homeDownAt, !homeLongFired, now.timeIntervalSince(t) > 1.2 {
                    homeLongFired = true
                    DispatchQueue.main.async { [weak self] in self?.toggle() }
                }
            } else {
                homeDownAt = nil
                homeLongFired = false
                homeConsumed = false
            }
            prevButtons = s.buttons
            prevHat = s.hat
            prevDirs = hatDirections(s.hat)
            return
        }

        guard connected, trusted else {
            releaseAllHeld()
            prevButtons = s.buttons
            prevHat = s.hat
            prevDirs = hatDirections(s.hat)
            homeDownAt = nil
            homeLongFired = false
            return
        }

        // 配置切换时把按着的按键弹起来，避免卡在按下状态
        if pid != lastProfileSeen {
            lastProfileSeen = pid
            releaseAllHeld()
        }

        // 自定义键位捕获：仍允许移动光标（否则手柄点「修改」后就像失去控制），
        // 只用按键来捕获新绑定；松开已按下的键照常释放，避免鼠标键卡住。
        let isCapturing = capturing != nil
        if isCapturing {
            if !captureLocked { handleCapture(s) }
            let capRemoved = prevButtons.subtracting(s.buttons)
            prevButtons = s.buttons
            // 只释放当前确实按着的模式动作（例如点「修改」的那个左键），
            // 不把 M1/M2 的松开当成单击动作。
            for b in capRemoved where activeModeActions[b] != nil { release(b, map: actionMap) }
            prevHat = s.hat
            prevDirs = hatDirections(s.hat)
            homeDownAt = nil
            homeLongFired = false
            if tickModeNow == .rider { resetRiderState(stopLink: true) }
        } else {
            captureLocked = false
        }

        // M1+M2 同时按住时不再算作 M1/M2 的层键，避免触发 M1/M2 + 其他键的组合（复制、截图等）。
        let bothPaddles = s.buttons.contains(14) && s.buttons.contains(15)
        let layerKey = bothPaddles ? 0 : (s.buttons.contains(14) ? 14 : (s.buttons.contains(15) ? 15 : 0))
        let browserHistoryLayer = tickModeNow != .rider && layerKey == 14
        if tickModeNow != .rider {
            if layerKey == 15 {
                r3Stick(s)
            } else if browserHistoryLayer {
                // M1 层：左摇杆照常移动光标；右摇杆左右控制历史前进/后退并屏蔽横向滚动
                browserHistory(s)
                moveMouse(s, horizontalOnly: true, horizontalScroll: false)
            } else {
                // 除 Rider 模式外保留光标移动（模式只换按键映射），右摇杆滚动
                moveMouse(s)
            }
        }
        if !browserHistoryLayer {
            r3BrowserNavDir = 0
        }

        // 捕获期间不触发普通按键，等绑定完成（或取消）后恢复
        if isCapturing { return }

        // 按钮边沿
        let added = s.buttons.subtracting(prevButtons)
        let removed = prevButtons.subtracting(s.buttons)
        prevButtons = s.buttons
        let paddleEdge = added.contains(14) || added.contains(15) || removed.contains(14) || removed.contains(15)
        if paddleEdge {
            DiagnosticsLog.shared.log("背键边沿 added=\(added.sorted()) removed=\(removed.sorted()) both=\(bothPaddles) layer=\(layerKey)")
        }
        for b in added { press(b, layerKey: layerKey, bothPaddles: bothPaddles, now: now, map: actionMap) }
        for b in removed { release(b, map: actionMap) }

        // M1 + M2 双背键长按触发：两只都按住且持续超过 paddleHoldDelay 才触发一次，
        // 短按不触发。计时起点取后按下的那只背键的时间，松开任一只就清零。
        let paddleCombo = PadTrigger(mods: [14], button: 15)
        if bothPaddles, !paddleComboActive, actionMap[paddleCombo] != nil {
            if paddleBothDownAt == nil {
                paddleBothDownAt = max(layerDownAt[14] ?? now, layerDownAt[15] ?? now)
            }
            if let since = paddleBothDownAt, now.timeIntervalSince(since) >= Self.paddleHoldDelay {
                paddleComboActive = true
                DiagnosticsLog.shared.log("M1+M2 长按 \(Self.paddleHoldDelay)s 达标，触发 combo")
                pressTrigger(paddleCombo, map: actionMap)
            }
        } else if !bothPaddles {
            paddleBothDownAt = nil
        }
        repeatHeldDelete()

        // Home：短按执行绑定的动作（默认调度中心），长按 0.7 秒切换模式
        if homeDown {
            // 双背键按住期间连 Home 的短按/长按也屏蔽，避免两个组合动作一起触发。
            if bothPaddles { homeConsumed = true }
            if layerKey == 0, !homeConsumed {
                if homeDownAt == nil { homeDownAt = now }
                if let t = homeDownAt, !homeLongFired, now.timeIntervalSince(t) > 0.7 {
                    homeLongFired = true
                    if gameBridge.handBackToPage() {
                        DispatchQueue.main.async { [weak self] in
                            guard let self else { return }
                            self.lastAction = "交还网页 · 游戏直通"
                            self.lastActivity = Date()
                        }
                    } else {
                        DispatchQueue.main.async { [weak self] in self?.cycleProfile() }
                    }
                }
            }
        } else {
            if !homeConsumed, layerKey == 0, let t = homeDownAt, !homeLongFired, now.timeIntervalSince(t) <= 0.7,
               let a = actionMap[PadTrigger(mods: [], button: 13)] {
                performTap(a)
            }
            homeDownAt = nil
            homeLongFired = false
            homeConsumed = false
        }

        // 十字键（方向触发器 101-104）
        let dirs = hatDirections(s.hat)
        if dirs != prevDirs {
            let addedDirs = dirs.subtracting(prevDirs)
            let removedDirs = prevDirs.subtracting(dirs)
            prevDirs = dirs
            for d in addedDirs {
                let mods = layerKey != 0 ? [layerKey] : []
                if !mods.isEmpty, actionMap[PadTrigger(mods: mods, button: d)] != nil {
                    layerUsed.insert(layerKey)
                    pressTrigger(PadTrigger(mods: mods, button: d), map: actionMap)
                } else {
                    pressTrigger(PadTrigger(mods: [], button: d), map: actionMap)
                }
            }
            for d in removedDirs { releaseTrigger(PadTrigger(mods: [], button: d)) }
        }

        if tickModeNow == .rider {
            driveRider(s)
        }
    }

    private func inputLoopContext() -> String {
        systemEventLock.lock()
        let asleep = systemAsleep
        let locked = screenLocked
        systemEventLock.unlock()
        return "thermal=\(thermalStateName()) lowPower=\(ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0) asleep=\(asleep ? 1 : 0) screenLocked=\(locked ? 1 : 0)"
    }

    private func thermalStateName() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private func systemTelemetry() -> [String: Any] {
        systemEventLock.lock()
        let asleep = systemAsleep
        let locked = screenLocked
        systemEventLock.unlock()
        return [
            "asleep": asleep,
            "screen_locked": locked,
            "low_power": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "thermal_state": thermalStateName()
        ]
    }

    /// 扳机数字按下的阈值，与 state() / parseSwitchPro 中生成 30/31 按键位保持一致。
    private static let triggerDigitalThreshold = 60

    /// 把扳机模拟量归一化到 0...1 并套指数曲线：刚触发（>60）≈0，按到底（255）=1。
    /// 指数 >1 时轻按段变化平缓、后段快速收紧；指数 =1 即线性。
    /// Switch Pro 的 ZL/ZR 只有 0/255，因此自动退化成原来的固定倍率。
    private func triggerPressure(_ raw: Int) -> Double {
        let linear = min(1.0, max(0.0, Double(raw - Self.triggerDigitalThreshold)
                                  / Double(255 - Self.triggerDigitalThreshold)))
        return pow(linear, triggerExponent)
    }

    /// Switch 模式的数字扳机没有压力值可用：按下后让压力在约 0.2 秒内平滑升到 1，
    /// 松开后平滑回落，避免倍率瞬间跳变。只有「减速/加速」确实绑在 LT/RT 时才推进。
    private func updateSwitchTriggerRamps(_ s: PadState, dt: Double, map: [PadTrigger: ModeAction]) {
        guard s.isSwitchPro else {
            switchSlowRamp = 0
            switchFastRamp = 0
            return
        }
        let k = 1 - exp(-min(max(dt, 0), 0.05) / Self.switchRampTimeConstant)
        var slowTarget = 0.0
        if case .slow? = map[PadTrigger(mods: [], button: 30)]?.kind {
            slowTarget = s.lt > Self.triggerDigitalThreshold ? 1 : 0
        }
        var fastTarget = 0.0
        if case .fast? = map[PadTrigger(mods: [], button: 31)]?.kind {
            fastTarget = s.rt > Self.triggerDigitalThreshold ? 1 : 0
        }
        switchSlowRamp += (slowTarget - switchSlowRamp) * k
        switchFastRamp += (fastTarget - switchFastRamp) * k
    }

    /// 取「精准（减速）」/「加速」当前所绑扳机的模拟力度；若绑在普通按键上则按满力度，
    /// 仍使用设置里的固定倍率。Switch 模式的数字扳机改用斜坡压力。
    private func modifierPressure(isSlow: Bool, s: PadState) -> Double {
        let (_, _, map) = tickState()
        for (button, raw) in [(30, s.lt), (31, s.rt)] {
            guard let a = map[PadTrigger(mods: [], button: button)] else { continue }
            switch a.kind {
            case .slow where isSlow:
                return s.isSwitchPro ? switchSlowRamp : triggerPressure(raw)
            case .fast where !isSlow:
                return s.isSwitchPro ? switchFastRamp : triggerPressure(raw)
            default:
                break
            }
        }
        return 1.0
    }

    /// 当前实际倍率：按住扳机时按模拟力度在 1× 与设定倍率之间线性变化。
    /// 减速：1× → slowScale（越按越慢）；加速：1× → fastScale（越按越快）。
    /// Switch 模式下松开扳机后斜坡仍在回落，要继续应用对应的倍率。
    private func effectiveSpeedScale(_ s: PadState) -> Double {
        var mult = 1.0
        if slowHeld || (s.isSwitchPro && switchSlowRamp > 0.001) {
            mult *= 1.0 - (1.0 - slowScale) * modifierPressure(isSlow: true, s: s)
        }
        if fastHeld || (s.isSwitchPro && switchFastRamp > 0.001) {
            mult *= 1.0 + (fastScale - 1.0) * modifierPressure(isSlow: false, s: s)
        }
        return mult
    }

    private func moveMouse(_ s: PadState, horizontalOnly: Bool = false, horizontalScroll: Bool = true) {
        let now = CACurrentMediaTime()
        let dt = min(max(now - lastTick, 0.001), 0.05)
        lastTick = now
        let frame = dt / 0.016   // speed 仍按「每 16ms 的像素数」

        var vx = norm(s.lx), vy = norm(s.ly)
        let clicking = leftHeld || rightHeld || centerHeld
        // 点按钮时摇杆常还有一点余量：只在按下后很短的时间内、且推杆幅度较小时
        // 稳住光标，避免短按点空。推杆明显偏转说明是在拖动，必须立即跟随，
        // 否则按住鼠标键移动时会整段冻结，主观上就是明显的卡顿。
        let clickGuard = clicking
            && Date().timeIntervalSince(mouseDownAt) < 0.06
            && max(abs(vx), abs(vy)) < 0.3
        if clickGuard { vx = 0; vy = 0 }
        // 平滑掉 8 位摇杆逐格跳变；回中时快速归零，避免滑行
        smoothVX += (vx - smoothVX) * (vx == 0 ? 0.8 : 0.55)
        smoothVY += (vy - smoothVY) * (vy == 0 ? 0.8 : 0.55)

        if !clickGuard && (abs(smoothVX) > 0.004 || abs(smoothVY) > 0.004) {
            let mult = effectiveSpeedScale(s)
            // 中段更线性，手感更顺；满推仍到 1
            let curve = { (v: Double) in v * (0.4 + 0.6 * abs(v)) }
            let dx = curve(smoothVX) * speed * mult * frame
            let dy = curve(smoothVY) * speed * mult * frame
            // 只在重新开始移动时回读实际光标。移动中每 tick 回读会看到光标
            // 比 virtualCursor 慢一帧甚至数帧（WindowServer 按显示刷新更新），
            // 旧的重同步逻辑因此把刚积累的位移丢掉，移动就会周期性顿一下。
            // 移动过程中完全靠 virtualCursor 累加；低频探测只用于诊断，不回写。
            let resumed = virtualCursor == nil || now - lastMoveAt > 0.15
            let probe = resumed || now - lastCursorProbeAt > 0.5
            var actual: CGPoint?
            if probe {
                let locStart = CACurrentMediaTime()
                actual = CGEvent(source: nil)?.location ?? .zero
                moveLocMaxMs = max(moveLocMaxMs, (CACurrentMediaTime() - locStart) * 1000)
                lastCursorProbeAt = now
            }
            var p = virtualCursor ?? actual ?? .zero
            if let cur = actual, let old = virtualCursor {
                let drift = hypot(old.x - cur.x, old.y - cur.y)
                moveDriftMaxPx = max(moveDriftMaxPx, Double(drift))
                if resumed {
                    p = cur
                    moveResyncCount += 1
                    moveResyncMaxPx = max(moveResyncMaxPx, Double(drift))
                }
            } else if let cur = actual {
                p = cur
                moveResyncCount += 1
            }
            lastMoveAt = now
            p.x += CGFloat(dx)
            p.y += CGFloat(dy)
            p = clampToActiveDisplays(p)
            virtualCursor = p
            updateHeldPosition(p)

            let type: CGEventType
            let button: CGMouseButton
            if leftHeld { type = .leftMouseDragged; button = .left }
            else if rightHeld { type = .rightMouseDragged; button = .right }
            else if centerHeld { type = .otherMouseDragged; button = .center }
            else { type = .mouseMoved; button = .left }

            let e = markSyntheticPointer(CGEvent(mouseEventSource: src, mouseType: type,
                                                 mouseCursorPosition: p, mouseButton: button))
            e?.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
            e?.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
            if leftHeld || rightHeld || centerHeld {
                e?.setIntegerValueField(.mouseEventClickState, value: 1)
            }
            let postStart = CACurrentMediaTime()
            e?.post(tap: .cghidEventTap)
            movePostMaxMs = max(movePostMaxMs, (CACurrentMediaTime() - postStart) * 1000)
            moveEventCount += 1
            stateLock.lock()
            let hidAge = Date().timeIntervalSince(lastInputReportAt) * 1000
            stateLock.unlock()
            moveHIDAgeMaxMs = max(moveHIDAgeMaxMs, hidAge)
            action(leftHeld || rightHeld || centerHeld ? "拖动"
                   : (mult < 1 ? "精准移动" : (mult > 1 ? "快速移动" : "移动")))
        } else if leftHeld || rightHeld || centerHeld {
            // 按住不动时仍保持拖动事件流（有些应用需要）
            let p = clickPosition()
            virtualCursor = p
            updateHeldPosition(p)
            let type: CGEventType = leftHeld ? .leftMouseDragged : (rightHeld ? .rightMouseDragged : .otherMouseDragged)
            let button: CGMouseButton = leftHeld ? .left : (rightHeld ? .right : .center)
            let e = markSyntheticPointer(CGEvent(mouseEventSource: src, mouseType: type,
                                                 mouseCursorPosition: p, mouseButton: button))
            e?.post(tap: .cghidEventTap)
            action("拖动")
        }

        // 滚动：右摇杆，向上 = 内容向上滚
        let sy = horizontalOnly ? 0.0 : norm(256 - s.ry), sx = horizontalScroll ? norm(s.rx) : 0.0
        if sy != 0 || sx != 0 {
            let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2,
                            wheel1: Int32(sy * scrollSpeed),
                            wheel2: Int32(sx * scrollSpeed),
                            wheel3: 0)
            e?.post(tap: .cghidEventTap)
            action("滚动")
        }
    }

    /// 合成事件用绝对坐标；推到屏幕边缘时把 virtualCursor 限制在显示器内，
    /// 否则虚拟位置会一直飞出屏幕，反向推杆时要等它“飞回来”才能移动。
    /// 注意 CGDisplayBounds 的 maxX/maxY 是开区间上界（宽高本身），合法的最后一行/列
    /// 像素是 maxX-1 / maxY-1。钳到 maxY 会让光标实际停在屏幕外 1px，
    /// 贴底边触发的系统 UI（Dock 自动显示、底部热区等）就收不到落在屏内的光标。
    private func clampToActiveDisplays(_ point: CGPoint) -> CGPoint {
        let now = CACurrentMediaTime()
        if cachedDisplayBounds.isEmpty || now - lastDisplayRefresh > 1 {
            lastDisplayRefresh = now
            var ids = [CGDirectDisplayID](repeating: 0, count: 16)
            var count: UInt32 = 0
            if CGGetActiveDisplayList(16, &ids, &count) == .success, count > 0 {
                cachedDisplayBounds = (0..<Int(count)).map { CGDisplayBounds(ids[$0]) }
            }
        }
        guard !cachedDisplayBounds.isEmpty else { return point }
        var best = point
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for b in cachedDisplayBounds {
            if b.contains(point) { return point }
            let x = min(max(point.x, b.minX), b.maxX - 1)
            let y = min(max(point.y, b.minY), b.maxY - 1)
            let d = hypot(point.x - x, point.y - y)
            if d < bestDistance {
                bestDistance = d
                best = CGPoint(x: x, y: y)
            }
        }
        return best
    }

    /// M1 + 右摇杆左右 = 后退 / 前进（除机器人配置外的所有配置）。同一方向按住只触发一次，
    /// 反向时立即触发相反动作，回中后重置，避免按住时连跳多个历史页面。
    private func browserHistory(_ s: PadState) {
        let x = norm(s.rx)
        let navDir = x < -0.5 ? -1 : (x > 0.5 ? 1 : 0)
        if navDir == 0 {
            r3BrowserNavDir = 0
        } else if navDir != r3BrowserNavDir {
            r3BrowserNavDir = navDir
            key(navDir > 0 ? 30 : 33, flags: .maskCommand)
            action(navDir > 0 ? "前进" : "后退")
        }
    }

    private func r3Stick(_ s: PadState) {
        let ly = norm(s.ly)
        let dir = ly < -0.3 ? 1 : (ly > 0.3 ? -1 : 0)
        if dir != 0 {
            if dir != r3PageDir || Date().timeIntervalSince(r3LastPage) > 0.4 {
                r3PageDir = dir
                r3LastPage = Date()
                key(dir > 0 ? 116 : 121)
                action(dir > 0 ? "PageUp" : "PageDown")
            }
        } else {
            r3PageDir = 0
        }
        let sx = norm(s.rx) * scrollSpeed
        if sx != 0 {
            let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2,
                            wheel1: 0, wheel2: Int32(sx), wheel3: 0)
            e?.post(tap: .cghidEventTap)
            action("横向滚动")
        }
    }

    /// 系统类快捷键（切桌面/应用窗口）用 System Events 发送；需要「自动化」权限。
    private func osaKey(_ code: Int, _ mods: [String]) {
        var script = "tell application \"System Events\" to key code \(code)"
        if !mods.isEmpty {
            script += " using {" + mods.map { "\($0) down" }.joined(separator: ", ") + "}"
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script]
            p.standardOutput = Pipe()
            p.standardError = Pipe()
            do {
                try p.run()
                p.waitUntilExit()
                if p.terminationStatus != 0 {
                    DispatchQueue.main.async { self?.lastAction = "需允许控制 System Events" }
                }
            } catch {
                DispatchQueue.main.async { self?.lastAction = "系统快捷键失败" }
            }
        }
    }

    private func norm(_ v: Int) -> Double {
        let x = Double(v - 128) / 127.0
        let dz = deadzone
        if abs(x) <= dz { return 0 }
        return (x < 0 ? -1 : 1) * (abs(x) - dz) / (1 - dz)
    }

    /// Rider 需要比鼠标更灵敏的中心响应；保留用户调小的死区值。
    private func riderNorm(_ v: Int) -> Double {
        let x = Double(v - 128) / 127.0
        let dz = min(deadzone, 0.06)
        if abs(x) <= dz { return 0 }
        return (x < 0 ? -1 : 1) * (abs(x) - dz) / (1 - dz)
    }

    private func hatDirections(_ hat: Int) -> Set<Int> {
        switch hat {
        case 0: return [ModeActions.dirUp]
        case 1: return [ModeActions.dirUp, ModeActions.dirRight]
        case 2: return [ModeActions.dirRight]
        case 3: return [ModeActions.dirRight, ModeActions.dirDown]
        case 4: return [ModeActions.dirDown]
        case 5: return [ModeActions.dirDown, ModeActions.dirLeft]
        case 6: return [ModeActions.dirLeft]
        case 7: return [ModeActions.dirUp, ModeActions.dirLeft]
        default: return []
        }
    }

    // MARK: 事件

    /// 合成按键事件应使用的坐标。
    /// 摇杆刚移动过时，系统光标可能还落后 virtualCursor 一两帧（WindowServer 按刷新更新），
    /// 这时必须用用户看到的虚拟位置，否则点击会落在光标后面而点空。
    /// 停下来后系统光标已经追上，改用真实位置，也能继续跟随物理鼠标的移动。
    private func clickPosition() -> CGPoint {
        let actual = CGEvent(source: nil)?.location ?? .zero
        stateLock.lock()
        let physicalAt = lastPhysicalPointerAt
        stateLock.unlock()
        // 只有最近一次指针输入确实来自摇杆时才采用未追上的 virtualCursor。
        // 真实鼠标一旦接管，就立即以系统光标为准，不能继续沿用旧虚拟坐标。
        if CACurrentMediaTime() - lastMoveAt < 0.15, lastMoveAt > physicalAt, let vc = virtualCursor {
            return vc
        }
        return actual
    }

    /// 合成点击前把光标下的普通窗口及其应用激活到前台。
    /// 注入的 mouseDown 与真实鼠标不同：可能只把事件派发给窗口内容，却
    /// 不会触发系统的“点击即激活”，导致之后注入的快捷键（如刷新 ⌘R）
    /// 仍发到原来的前台应用。这里做一次 best-effort 激活。
    private func activateWindowUnderCursor(at point: CGPoint) {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return }
        // Dock、通知中心会常驻一些覆盖整个显示器的透明窗口，且层级高于普通窗口。
        // 它们不是点击目标，必须跳过继续找后面的真正窗口；否则一些系统上
        // 这段激活逻辑永远提前返回，第一次点击可能只激活 App 而点不进输入框。
        var displayBounds = CGDisplayBounds(CGMainDisplayID())
        var displayID: CGDirectDisplayID = CGMainDisplayID()
        var displayCount: UInt32 = 0
        if CGGetDisplaysWithPoint(point, 1, &displayID, &displayCount) == .success, displayCount > 0 {
            displayBounds = CGDisplayBounds(displayID)
        }
        var targetPID: pid_t = 0
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int,
                  let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict)
            else { continue }
            guard bounds.contains(point) else { continue }
            // 手柄自己的 HUD / 窗口：保持不抢前台，让合成点击照常落到 HUD。
            if ownerPID == ProcessInfo.processInfo.processIdentifier { return }
            // 菜单栏、弹层等不是要激活的普通内容窗口；但覆盖整块屏幕的系统
            // 透明覆盖层要跳过，继续向后寻找真正的点击窗口。
            guard layer == 0 else {
                if bounds.insetBy(dx: -1, dy: -1).contains(displayBounds) { continue }
                return
            }
            targetPID = ownerPID
            break
        }
        guard targetPID > 0 else { return }

        // 用 AX 抬起光标下的具体窗口，同一个 App 有多个窗口时也正确。
        let systemWide = AXUIElementCreateSystemWide()
        var element: AXUIElement?
        if AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &element) == .success,
           let element {
            var axPID: pid_t = 0
            AXUIElementGetPid(element, &axPID)
            // 真正覆盖在点击位置的若是另一个 App（例如交互弹层），不要越过它去激活底层窗口。
            guard axPID == targetPID else { return }
            var windowRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &windowRef) == .success,
               let windowRef {
                let window = windowRef as! AXUIElement
                let app = AXUIElementCreateApplication(axPID)
                AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                AXUIElementSetAttributeValue(app, kAXFocusedWindowAttribute as CFString, window)
            }
        }
        NSRunningApplication(processIdentifier: targetPID)?.activate(options: [.activateAllWindows])
    }

    private func mouseDown(_ b: CGMouseButton, _ t: CGEventType) {
        let clickPos = clickPosition()
        virtualCursor = clickPos
        mouseDownAt = Date()
        switch b {
        case .left:
            leftHeld = true; leftPress = MousePress(point: clickPos, at: CACurrentMediaTime())
        case .right:
            rightHeld = true; rightPress = MousePress(point: clickPos, at: CACurrentMediaTime())
        default:
            centerHeld = true; centerPress = MousePress(point: clickPos, at: CACurrentMediaTime())
        }
        activateWindowUnderCursor(at: clickPos)
        // 先发一个 mouseMoved 更新 hover/hit-test，否则 App 自己合成的 mouseDown 会被系统忽略
        markSyntheticPointer(CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: clickPos, mouseButton: .left))?.post(tap: .cghidEventTap)
        usleep(8_000)
        let e = markSyntheticPointer(CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: clickPos, mouseButton: b))
        e?.post(tap: .cghidEventTap)
    }

    private func mouseUp(_ b: CGMouseButton, _ t: CGEventType) {
        let p = mouseUpPosition(for: b)
        virtualCursor = p
        switch b {
        case .left:
            leftHeld = false; leftPress = nil
        case .right:
            rightHeld = false; rightPress = nil
        default:
            centerHeld = false; centerPress = nil
        }
        let e = markSyntheticPointer(CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: b))
        e?.post(tap: .cghidEventTap)
    }

    private func heldPress(for b: CGMouseButton) -> MousePress? {
        switch b {
        case .left: return leftPress
        case .right: return rightPress
        default: return centerPress
        }
    }

    private func updateHeldPosition(_ point: CGPoint) {
        let now = CACurrentMediaTime()
        if leftHeld { leftPress = MousePress(point: point, at: now) }
        if rightHeld { rightPress = MousePress(point: point, at: now) }
        if centerHeld { centerPress = MousePress(point: point, at: now) }
    }

    /// 按下后没有任何新指针输入时，松开必须回到按压时的同一坐标；
    /// 若期间摇杆继续拖动或真实鼠标接管，则使用当前指针位置。
    private func mouseUpPosition(for b: CGMouseButton) -> CGPoint {
        stateLock.lock()
        let physicalAt = lastPhysicalPointerAt
        stateLock.unlock()
        if let press = heldPress(for: b), lastMoveAt <= press.at, physicalAt <= press.at {
            return press.point
        }
        return clickPosition()
    }

    /// 把所有仍按着的鼠标键弹起来（暂停、断连、切换模式时调用）。
    /// 重置绑定、捕获完成等 UI 操作发生在主线程，而 tick 会在自己的队列上
    /// 并发读写按键/按压事务状态；这里同步切到 tickQueue，既保证状态串行，
    /// 也保证调用返回时按键已经真正松开。
    private func releaseAllHeld() {
        guard DispatchQueue.getSpecific(key: tickQueueKey) != nil else {
            tickQueue.sync { [weak self] in self?.releaseAllHeld() }
            return
        }
        if leftHeld { mouseUp(.left, .leftMouseUp) }
        if rightHeld { mouseUp(.right, .rightMouseUp) }
        if centerHeld { mouseUp(.center, .otherMouseUp) }
        activeModeActions.removeAll()
        paddleComboActive = false
        paddleBothDownAt = nil
        slowHeld = false
        fastHeld = false
        switchSlowRamp = 0
        switchFastRamp = 0
        deleteRepeatNext = nil
        resetRiderState(stopLink: true)
    }

    private func leftDown() {
        let clickPos = clickPosition()
        virtualCursor = clickPos
        mouseDownAt = Date()
        leftHeld = true
        leftPress = MousePress(point: clickPos, at: CACurrentMediaTime())
        activateWindowUnderCursor(at: clickPos)
        // 先发一个 mouseMoved 更新 hover/hit-test，否则 App 自己合成的点击不会触发按钮
        markSyntheticPointer(CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: clickPos, mouseButton: .left))?.post(tap: .cghidEventTap)
        usleep(8_000)
        let e = markSyntheticPointer(CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: clickPos, mouseButton: .left))
        let now = Date()
        let state: Int64 = now.timeIntervalSince(lastLeftClick) < 0.35 ? 2 : 1
        e?.setIntegerValueField(.mouseEventClickState, value: state)
        lastLeftClick = now
        e?.post(tap: .cghidEventTap)
    }

    private func press(_ b: Int, layerKey: Int, bothPaddles: Bool, now: Date, map: [PadTrigger: ModeAction]) {
        if b == 14 || b == 15 {
            layerDownAt[b] = now
            layerUsed.remove(b)
            // M1 + M2 组合改为长按触发：抬起时不发动作，由 tick 里按住满 paddleHoldDelay 才触发。
            // 先占位抑制两背键各自的单键动作（上一曲/下一曲），避免组合长按响应中混进单键。
            let paddleCombo = PadTrigger(mods: [14], button: 15)
            if bothPaddles, map[paddleCombo] != nil {
                layerUsed.insert(14)
                layerUsed.insert(15)
            }
            return
        }
        let mods = layerKey != 0 ? [layerKey] : []
        if b == 13 {
            if !mods.isEmpty {
                homeConsumed = true
                if map[PadTrigger(mods: mods, button: 13)] != nil {
                    layerUsed.insert(layerKey)
                    pressTrigger(PadTrigger(mods: mods, button: 13), map: map)
                }
            }
            // 单独按 Home：松开时短按触发；按住 0.7 秒切换配置
            return
        }
        if mods.isEmpty {
            pressTrigger(PadTrigger(mods: [], button: b), map: map)
        } else if map[PadTrigger(mods: mods, button: b)] != nil {
            layerUsed.insert(layerKey)
            pressTrigger(PadTrigger(mods: mods, button: b), map: map)
        } else {
            pressTrigger(PadTrigger(mods: [], button: b), map: map)
        }
    }

    private func release(_ b: Int, map: [PadTrigger: ModeAction]) {
        if b == 14 || b == 15 {
            let used = layerUsed.contains(b)
            layerUsed.remove(b)
            layerDownAt[b] = nil
            paddleBothDownAt = nil   // 任一只背键松开即重新计时
            // M1 + M2 组合动作在松开任一背键时就结束（发送抬起）。
            if let a = activeModeActions.removeValue(forKey: 15) {
                paddleComboActive = false
                performMode(a, down: false)
            } else if !used, let a = map[PadTrigger(mods: [], button: b)] {
                performTap(a)
            }
            return
        }
        if let a = activeModeActions.removeValue(forKey: b) {
            performMode(a, down: false)
        }
    }

    private func pressTrigger(_ t: PadTrigger, map: [PadTrigger: ModeAction]) {
        guard let a = map[t] else { return }
        activeModeActions[t.button] = a
        performMode(a, down: true)
    }

    private func releaseTrigger(_ t: PadTrigger) {
        if let a = activeModeActions.removeValue(forKey: t.button) {
            performMode(a, down: false)
        }
    }

    private func performMode(_ act: ModeAction, down: Bool) {
        switch act.kind {
        case .mouseLeft:
            if down { leftDown(); action(act.title) } else { mouseUp(.left, .leftMouseUp) }
        case .mouseRight:
            if down { mouseDown(.right, .rightMouseDown); action(act.title) } else { mouseUp(.right, .rightMouseUp) }
        case .mouseMiddle:
            if down { mouseDown(.center, .otherMouseDown); action(act.title) } else { mouseUp(.center, .otherMouseUp) }
        case .key(let code, let flags):
            if down { key(code, flags: flags); action(act.title) }
        case .media(let k):
            if down { mediaKey(k); action(act.title) }
        case .mission:
            if down { toggleMissionControl(); action(act.title) }
        case .system(let code, let mods):
            if down { osaKey(code, mods); action(act.title) }
        case .slow:
            slowHeld = down
        case .fast:
            fastHeld = down
        case .layer(let a):
            if a == .delete {
                if down {
                    perform(.delete)
                    deleteRepeatNext = CACurrentMediaTime() + Self.deleteRepeatDelay
                } else {
                    deleteRepeatNext = nil
                }
            } else if down {
                perform(a)
            }
        case .hold(let code, let flags):
            if down { holdKeyDown(code, flags); action(act.title) } else { holdKeyUp(code, flags) }
        case .rider(let cmd):
            if down { applyRiderCommand(cmd, action: act) }
        case .custom(let kind):
            if down { performCustom(kind); action(act.title) }
        }
    }

    /// 删除键按住时的自动连发（按住 0.4 秒后每 60ms 发一次退格）。
    private func repeatHeldDelete() {
        guard let next = deleteRepeatNext else { return }
        let now = CACurrentMediaTime()
        guard now >= next else { return }
        key(51)
        action("删除")
        deleteRepeatNext = now + Self.deleteRepeatInterval
    }

    private func performCustom(_ kind: CustomActionKind) {
        switch kind {
        case .key(let code, let flags):
            key(CGKeyCode(code), flags: CGEventFlags(rawValue: flags))
        case .text(let text):
            typeText(text)
        case .openApp(let target):
            openApp(target)
        case .openURL(let s):
            guard let url = URL(string: s), let scheme = url.scheme, !scheme.isEmpty else {
                action("链接无效")
                return
            }
            DispatchQueue.main.async { NSWorkspace.shared.open(url) }
        case .runShortcut(let name):
            runProcess("/usr/bin/shortcuts", ["run", name], label: "快捷指令")
        case .shell(let command):
            runProcess("/bin/zsh", ["-c", command], label: "Shell")
        }
    }

    private func typeText(_ text: String) {
        guard !text.isEmpty else { return }
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            for ch in text {
                if ch == "\n" { self.key(36); continue }
                if ch == "\t" { self.key(48); continue }
                let units = Array(String(ch).utf16)
                for down in [true, false] {
                    guard let e = CGEvent(keyboardEventSource: self.src, virtualKey: 0, keyDown: down) else { continue }
                    units.withUnsafeBufferPointer { buf in
                        if let base = buf.baseAddress {
                            e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: base)
                        }
                    }
                    e.post(tap: .cghidEventTap)
                }
                usleep(1200)
            }
        }
    }

    private func openApp(_ target: String) {
        let url: URL?
        if target.hasPrefix("/") {
            url = URL(fileURLWithPath: target)
        } else {
            url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: target)
        }
        guard let appURL = url else {
            action("找不到 App")
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        DispatchQueue.main.async { [weak self] in
            NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, error in
                if error != nil { self?.action("打开 App 失败") }
            }
        }
    }

    private func runProcess(_ path: String, _ args: [String], label: String) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                p.waitUntilExit()
                if p.terminationStatus != 0 {
                    self?.action("\(label) 失败（\(p.terminationStatus)）")
                }
            } catch {
                self?.action("\(label) 无法运行")
            }
        }
    }

    /// 按住型按键（语音输入用）：修饰键用 flagsChanged，普通键用 keyDown/keyUp。
    private func isModifierKey(_ code: CGKeyCode) -> Bool {
        [55, 56, 58, 59, 61, 62, 63].contains(Int(code))
    }

    private func holdKeyDown(_ code: CGKeyCode, _ flags: CGEventFlags) {
        let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)
        if isModifierKey(code) { e?.type = .flagsChanged }
        e?.flags = flags
        e?.post(tap: .cghidEventTap)
    }

    private func holdKeyUp(_ code: CGKeyCode, _ flags: CGEventFlags) {
        let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
        if isModifierKey(code) { e?.type = .flagsChanged }
        e?.flags = []
        e?.post(tap: .cghidEventTap)
    }

    private func performTap(_ a: ModeAction) {
        performMode(a, down: true)
        performMode(a, down: false)
    }

    private func perform(_ a: LayerAction) {
        switch a {
        case .copy: key(8, flags: .maskCommand); action("复制")
        case .paste: key(9, flags: .maskCommand); action("粘贴")
        case .cut: key(7, flags: .maskCommand); action("剪切")
        case .undo: key(6, flags: .maskCommand); action("撤销")
        case .selectAll: key(0, flags: .maskCommand); action("全选")
        case .save: key(1, flags: .maskCommand); action("保存")
        case .delete: key(51); action("删除")
        case .reload: key(15, flags: .maskCommand); action("刷新页面")
        case .spotlight: key(49, flags: .maskCommand); action("聚焦搜索")
        case .lockScreen: osaKey(12, ["control", "command"]); action("锁屏")
        case .screenshot: osaKey(21, ["command", "shift"]); action("截图")
        case .snapshot:
            DiagnosticsLog.shared.log("发送 Snapshot：F1 (System Events key code 122)")
            // 功能键用 CGEvent 合成会被系统当成亮度键吞掉，改用 System Events 才送得到前台应用。
            osaKey(122, [])
            action("Snapshot（F1）")   // 游戏内的 Snapshot 快捷键
        case .prevApp: key(48, flags: [.maskCommand, .maskShift]); action("上一应用")
        case .nextApp: key(48, flags: .maskCommand); action("下一应用")
        case .inputSource: osaKey(49, ["control"]); action("切换输入法")
        case .fullScreen: osaKey(3, ["control", "command"]); action("全屏")
        case .mission: toggleMissionControl(); action("调度中心")
        case .spaceLeft: osaKey(123, ["control"]); action("左移桌面")
        case .spaceRight: osaKey(124, ["control"]); action("右移桌面")
        case .appWindows: osaKey(125, ["control"]); action("应用窗口")
        case .keymap:
            // 手柄输入在 tickQueue 上，UI 状态必须回主线程切换。
            DispatchQueue.main.async { [weak self] in self?.toggleKeymapOverlay() }
        }
    }

    /// 调度中心：直接通过 LaunchServices 调起 exposelauncher（再调一次即关闭）。
    /// 实测合成 Ctrl+Up 的 CGEvent 不会触发系统调度中心，所以不用键盘快捷键注入。
    private func toggleMissionControl() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-b", "com.apple.exposelauncher"]
        try? p.run()
    }

    private func key(_ code: CGKeyCode, flags: CGEventFlags = []) {
        // 只给主键事件带 flags 会让系统把修饰键留在“按下”状态（实测 Command 会一直卡住），
        // 之后的合成鼠标点击就会变成 ⌘+点击——浏览器里表现为点标签多选、点链接新开标签页。
        // 像真实键盘一样显式发出修饰键的 flagsChanged 按下/抬起，结束时会话的修饰键状态是干净的。
        let modifierKeys: [(flag: CGEventFlags, code: CGKeyCode)] = [
            (.maskCommand, 55),
            (.maskShift, 56),
            (.maskAlternate, 58),
            (.maskControl, 59),
        ]
        let active = modifierKeys.filter { flags.contains($0.flag) }
        var held: CGEventFlags = []
        for m in active {
            held.insert(m.flag)
            let e = CGEvent(keyboardEventSource: src, virtualKey: m.code, keyDown: true)
            e?.type = .flagsChanged
            e?.flags = held
            e?.post(tap: .cghidEventTap)
            usleep(2_000)
        }
        let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)
        down?.flags = flags
        down?.post(tap: .cghidEventTap)
        let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
        up?.flags = flags
        up?.post(tap: .cghidEventTap)
        for m in active.reversed() {
            held.remove(m.flag)
            let e = CGEvent(keyboardEventSource: src, virtualKey: m.code, keyDown: false)
            e?.type = .flagsChanged
            e?.flags = held
            e?.post(tap: .cghidEventTap)
            usleep(2_000)
        }
    }

    private func mediaKey(_ k: Int32) {
        for down in [true, false] {
            let data1 = Int((k << 16) | ((down ? 0xA : 0xB) << 8))
            if let e = NSEvent.otherEvent(with: NSEvent.EventType.systemDefined, location: NSPoint.zero,
                               modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1) {
                e.cgEvent?.post(tap: CGEventTapLocation.cghidEventTap)
            }
        }
    }

    // MARK: 热键 ⌃⌥⌘G

    private func setupHotKey() {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            if id.id == 1 {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .toggleControl, object: nil)
                }
            } else if id.id == 2 {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .diagnosticMarker, object: nil)
                }
            }
            return noErr
        }, 1, &type, nil, nil)
        let id = EventHotKeyID(signature: OSType(0x47504354), id: 1)
        RegisterEventHotKey(UInt32(kVK_ANSI_G), UInt32(cmdKey | controlKey | optionKey),
                            id, GetApplicationEventTarget(), 0, nil)
        let markID = EventHotKeyID(signature: OSType(0x47504354), id: 2)
        RegisterEventHotKey(UInt32(kVK_ANSI_M), UInt32(cmdKey | controlKey | optionKey),
                            markID, GetApplicationEventTarget(), 0, nil)
    }

    func requestPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func startHUD() {
        guard hud == nil else { return }
        let h = HUDController()
        h.attach(engine: self)
        hud = h
        let k = KeymapPanelController()
        k.attach(engine: self)
        keymapPanel = k
    }

    /// 供手柄功能键 / 菜单栏调用：切换映射速查浮层。
    func toggleKeymapOverlay() {
        showKeymapOverlay.toggle()
        lastActivity = Date()
    }
}

extension Notification.Name {
    static let toggleControl = Notification.Name("toggleControl")
    static let diagnosticMarker = Notification.Name("diagnosticMarker")
}

// MARK: - 界面

private struct PressButton: View {
    let title: String
    var tint: Color = Color.white.opacity(0.62)
    var minWidth: CGFloat = 46
    let action: () -> Void
    @State private var pressed = false

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(pressed ? Color.white : tint)
            .frame(minWidth: minWidth, minHeight: 22)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(pressed ? 0.2 : 0.07)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.09), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if !pressed { pressed = true; action() }
                    }
                    .onEnded { _ in pressed = false }
            )
    }
}

private struct PressToggle: View {
    let title: String
    let isOn: Bool
    var compact = false
    let action: () -> Void
    @State private var pressed = false

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: compact ? 10 : 12, weight: compact ? .regular : .medium))
                .foregroundStyle(Color.white.opacity(compact ? 0.45 : 0.85))
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? Color(red: 0.36, green: 0.92, blue: 0.78) : Color.white.opacity(0.14))
                    .frame(width: compact ? 30 : 36, height: compact ? 16 : 20)
                Circle()
                    .fill(Color.white)
                    .frame(width: compact ? 12 : 16, height: compact ? 12 : 16)
                    .padding(2)
            }
        }
        .contentShape(Rectangle())
        .opacity(pressed ? 0.75 : 1)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if !pressed { pressed = true; action() }
                }
                .onEnded { _ in pressed = false }
        )
    }
}

private struct PressCheck: View {
    let title: String
    let isOn: Bool
    let action: () -> Void
    @State private var pressed = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: isOn ? "checkmark.square.fill" : "square")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isOn ? Color(red: 0.36, green: 0.92, blue: 0.78) : Color.white.opacity(0.35))
            Text(title)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(Color.white.opacity(isOn ? 0.78 : 0.45))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .opacity(pressed ? 0.75 : 1)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if !pressed { pressed = true; action() }
                }
                .onEnded { _ in pressed = false }
        )
    }
}

private enum CustomActionType: Int, CaseIterable {
    case key, text, app, url, shortcut, shell

    var title: String {
        switch self {
        case .key: return "快捷键"
        case .text: return "文本"
        case .app: return "App"
        case .url: return "链接"
        case .shortcut: return "快捷指令"
        case .shell: return "Shell"
        }
    }
}

private final class ShortcutRecorderModel: ObservableObject {
    @Published var isRecording = false
    @Published var code: Int?
    @Published var flags: CGEventFlags = []
    private var monitor: Any?

    var display: String {
        guard let code else { return "未设置" }
        return KeyName.shortcut(code: code, flags: flags)
    }

    func start() {
        stop()
        isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, self.isRecording else { return event }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53 && mods.isEmpty {
                self.stop()
                return nil
            }
            self.code = Int(event.keyCode)
            self.flags = KeyName.cgFlags(from: mods)
            self.stop()
            return nil
        }
    }

    func stop() {
        isRecording = false
        if let m = monitor {
            NSEvent.removeMonitor(m)
            monitor = nil
        }
    }

    deinit {
        if let m = monitor { NSEvent.removeMonitor(m) }
    }
}

private struct ProfileEditorRequest: Identifiable {
    enum Mode {
        case new
        case rename(String)
    }
    let id = UUID()
    let mode: Mode
}

private struct CustomActionEditorRequest: Identifiable {
    let id = UUID()
    let profileID: String
    let action: CustomAction?
}

private struct ProfileEditorSheet: View {
    @ObservedObject var engine: Engine
    let request: ProfileEditorRequest
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var baseMode: PadMode

    init(engine: Engine, request: ProfileEditorRequest) {
        self.engine = engine
        self.request = request
        switch request.mode {
        case .new:
            _name = State(initialValue: "配置 \(engine.profiles.count + 1)")
            _baseMode = State(initialValue: engine.currentProfile.baseMode)
        case .rename(let id):
            let p = engine.profiles.first(where: { $0.id == id })
            _name = State(initialValue: p?.name ?? "")
            _baseMode = State(initialValue: p?.baseMode ?? .mouse)
        }
    }

    private var isNew: Bool {
        if case .new = request.mode { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "新建配置" : "重命名配置")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.92))
            VStack(alignment: .leading, spacing: 6) {
                Text("名称")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.45))
                TextField("配置名称", text: $name)
                    .textFieldStyle(.roundedBorder)
            }
            if isNew {
                VStack(alignment: .leading, spacing: 6) {
                    Text("基础动作集")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.45))
                    Picker("", selection: $baseMode) {
                        ForEach(PadMode.allCases, id: \.self) { m in
                            Text(m.title).tag(m)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    Text("决定内置动作列表和默认键位；创建后不可更改。")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.3))
                }
            } else {
                Text("基础动作集：\(baseMode.title)（创建后不可更改）")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.4))
            }
            HStack(spacing: 8) {
                Spacer()
                PressButton(title: "取消") { dismiss() }
                PressButton(title: "保存") {
                    switch request.mode {
                    case .new:
                        let id = engine.addProfile(name: name, baseMode: baseMode)
                        engine.setProfile(id)
                    case .rename(let id):
                        engine.renameProfile(id, to: name)
                    }
                    dismiss()
                }
            }
        }
        .padding(18)
        .frame(width: 360)
        .background(Color(red: 0.08, green: 0.09, blue: 0.12))
        .preferredColorScheme(.dark)
    }
}

private struct CustomActionEditorSheet: View {
    @ObservedObject var engine: Engine
    let profileID: String
    let existing: CustomAction?
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var type: CustomActionType
    @State private var text: String
    @State private var appTarget: String
    @State private var urlString: String
    @State private var shortcutName: String
    @State private var shellCommand: String
    @StateObject private var recorder: ShortcutRecorderModel
    @State private var validationMessage: String?

    init(engine: Engine, profileID: String, existing: CustomAction?) {
        self.engine = engine
        self.profileID = profileID
        self.existing = existing
        _title = State(initialValue: existing?.title ?? "")
        var t: CustomActionType = .key
        var text = ""
        var app = ""
        var url = ""
        var shortcut = ""
        var shell = ""
        var code: Int?
        var flags: CGEventFlags = []
        if let kind = existing?.kind {
            switch kind {
            case .key(let c, let f):
                t = .key
                code = c
                flags = CGEventFlags(rawValue: f)
            case .text(let s):
                t = .text
                text = s
            case .openApp(let s):
                t = .app
                app = s
            case .openURL(let s):
                t = .url
                url = s
            case .runShortcut(let s):
                t = .shortcut
                shortcut = s
            case .shell(let s):
                t = .shell
                shell = s
            }
        }
        _type = State(initialValue: t)
        _text = State(initialValue: text)
        _appTarget = State(initialValue: app)
        _urlString = State(initialValue: url)
        _shortcutName = State(initialValue: shortcut)
        _shellCommand = State(initialValue: shell)
        let model = ShortcutRecorderModel()
        model.code = code
        model.flags = flags
        _recorder = StateObject(wrappedValue: model)
    }

    private var draftKind: CustomActionKind? {
        switch type {
        case .key:
            guard let code = recorder.code else { return nil }
            return .key(code: code, flags: recorder.flags.rawValue)
        case .text:
            return text.isEmpty ? nil : .text(text)
        case .app:
            return appTarget.isEmpty ? nil : .openApp(appTarget)
        case .url:
            let s = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let u = URL(string: s), let scheme = u.scheme, !scheme.isEmpty else { return nil }
            return .openURL(s)
        case .shortcut:
            let s = shortcutName.trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : .runShortcut(s)
        case .shell:
            return shellCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : .shell(shellCommand)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(existing == nil ? "新增自定义动作" : "编辑自定义动作")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.92))
            TextField("标题（留空则使用类型名）", text: $title)
                .textFieldStyle(.roundedBorder)
            Picker("类型", selection: $type) {
                ForEach(CustomActionType.allCases, id: \.self) { t in
                    Text(t.title).tag(t)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: type) { _ in
                recorder.stop()
                validationMessage = nil
            }
            fieldView
            if let validationMessage {
                Text(validationMessage)
                    .font(.system(size: 10))
                    .foregroundStyle(Color.orange)
            }
            HStack(spacing: 8) {
                Spacer()
                PressButton(title: "取消") { dismiss() }
                PressButton(title: "保存") { save() }
            }
        }
        .padding(18)
        .frame(width: 490)
        .background(Color(red: 0.08, green: 0.09, blue: 0.12))
        .preferredColorScheme(.dark)
        .onDisappear { recorder.stop() }
    }

    @ViewBuilder
    private var fieldView: some View {
        switch type {
        case .key:
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(recorder.isRecording ? "请按下按键组合…" : recorder.display)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(recorder.code == nil ? Color.white.opacity(0.35) : Color.white.opacity(0.9))
                    Spacer()
                    PressButton(title: recorder.isRecording ? "取消录制" : "录制") {
                        if recorder.isRecording { recorder.stop() } else { recorder.start() }
                    }
                }
                Text("点击「录制」后按下任意按键组合；Esc 取消录制")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.3))
            }
        case .text:
            codeEditor($text, placeholder: "要输入的文本…")
        case .app:
            HStack(spacing: 8) {
                Text(appTarget.isEmpty ? "未选择 App" : AppName.display(appTarget))
                    .font(.system(size: 11))
                    .foregroundStyle(Color.white.opacity(appTarget.isEmpty ? 0.35 : 0.8))
                    .lineLimit(1)
                Spacer()
                PressButton(title: "选择 App…") { chooseApp() }
            }
        case .url:
            TextField("https://example.com", text: $urlString)
                .textFieldStyle(.roundedBorder)
        case .shortcut:
            TextField("快捷指令名称（与「快捷指令」App 中一致）", text: $shortcutName)
                .textFieldStyle(.roundedBorder)
        case .shell:
            codeEditor($shellCommand, placeholder: "例如：open -a Terminal /tmp")
        }
    }

    private func codeEditor(_ text: Binding<String>, placeholder: String) -> some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: text)
                .font(.system(size: 11, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(4)
            if text.wrappedValue.isEmpty {
                Text(placeholder)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.25))
                    .padding(.top, 9)
                    .padding(.leading, 9)
                    .allowsHitTesting(false)
            }
        }
        .frame(height: 110)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.white.opacity(0.1)))
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        if panel.runModal() == .OK, let url = panel.url {
            appTarget = Bundle(url: url)?.bundleIdentifier ?? url.path
        }
    }

    private func save() {
        guard let kind = draftKind else {
            validationMessage = "请先填写或选择该类型需要的内容"
            return
        }
        recorder.stop()
        if let existing {
            engine.updateCustomAction(id: existing.id, title: title, kind: kind, in: profileID)
        } else {
            engine.addCustomAction(title: title, kind: kind, to: profileID)
        }
        dismiss()
    }
}

struct ControlPanelView: View {
    @ObservedObject var engine: Engine
    @State private var profileEditor: ProfileEditorRequest?
    @State private var customEditor: CustomActionEditorRequest?

    private var stickRows: [(String, String)] {
        if engine.mode == .rider {
            return [("左摇杆", "前进 / 后退 / 左右转向")]
        }
        return [("左摇杆", "移动鼠标"), ("右摇杆", "滚动"), ("M1 + 右摇杆", "← 后退 / → 前进")]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                header
                enableRow
                profilePanel
                if engine.mode == .rider {
                    riderPanel
                } else if engine.mode != .media {
                    slidersPanel
                }
                mappingPanel
                customActionsPanel
                appRulesPanel
                if !engine.trusted { permissionPanel }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .sheet(item: $profileEditor) { req in
            ProfileEditorSheet(engine: engine, request: req)
        }
        .sheet(item: $customEditor) { req in
            CustomActionEditorSheet(engine: engine, profileID: req.profileID, existing: req.action)
        }
    }

    private var enableRow: some View {
        HStack(spacing: 12) {
            PressToggle(title: "启用控制", isOn: engine.enabled) {
                engine.enabled.toggle()
                engine.lastActivity = Date()
                UserDefaults.standard.set(engine.enabled, forKey: "enabled")
            }
            Spacer()
            HStack(spacing: 5) {
                Circle().fill(engine.enabled ? Color.green : Color.gray)
                    .frame(width: 6, height: 6)
                Text(engine.lastAction)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.45))
            }
            Text("⌃⌥⌘G 切换")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.3))
        }
        .padding(12)
        .background(panel())
    }

    @ViewBuilder
    private var profilePanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("配置")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(1.2)
                    .foregroundStyle(Color.white.opacity(0.38))
                Spacer()
                PressToggle(title: "悬浮球", isOn: engine.showHUD, compact: true) {
                    engine.showHUD.toggle()
                    UserDefaults.standard.set(engine.showHUD, forKey: "showHUD")
                }
            }
            batteryEstimateRow
            HStack(spacing: 8) {
                Picker("", selection: Binding(get: { engine.activeProfileID }, set: { engine.setProfile($0) })) {
                    ForEach(engine.enabledProfiles) { p in
                        Text(p.name).tag(p.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 240, alignment: .leading)
                PressButton(title: "＋ 新建") {
                    profileEditor = ProfileEditorRequest(mode: .new)
                }
                Spacer()
            }
            HStack(spacing: 6) {
                Text("基础动作：\(engine.currentProfile.baseMode.title)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.4))
                Spacer()
                PressButton(title: "重命名") {
                    profileEditor = ProfileEditorRequest(mode: .rename(engine.activeProfileID))
                }
                PressButton(title: "复制") { engine.duplicateProfile(engine.activeProfileID) }
                if !engine.currentProfile.isBuiltIn {
                    PressButton(title: "删除", tint: Color(red: 1.0, green: 0.45, blue: 0.45)) {
                        confirmDeleteProfile()
                    }
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("可切换模式（勾选后参与切换，鼠标必选）")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.3))
                ForEach(engine.profiles) { p in
                    if p.id == ActionProfile.builtInID(.mouse) {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.square.fill")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color(red: 0.36, green: 0.92, blue: 0.78))
                            Text(p.name)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(Color.white.opacity(0.78))
                            Spacer(minLength: 0)
                            Text("必选")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(Color.white.opacity(0.3))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.045)))
                    } else {
                        PressCheck(title: p.name, isOn: engine.isProfileEnabled(p.id)) {
                            engine.setProfileEnabled(p.id, !engine.isProfileEnabled(p.id))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.045)))
                    }
                }
            }
            Text("长按 Home 0.7 秒在已勾选模式间切换配置 / 直通中收回控制 · 再长按交还网页 · 暂停时长按 1.2 秒恢复")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.3))
        }
        .padding(12)
        .background(panel())
    }

    private var batteryEstimateRow: some View {
        HStack(spacing: 8) {
            Text("电量估算")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.45))
            if let pct = engine.batteryEstimatePercent {
                Text("≈\(pct)%")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.8))
            } else {
                Text("未校准")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.35))
            }
            Spacer()
            PressButton(title: "充满时重置") {
                engine.resetBatteryEstimate()
            }
        }
        .help("按使用时长和 20 小时参考续航估算，不是真实电量。充满电后点“充满时重置”从 100% 开始。低电仍以手柄灯效为最终提醒。")
    }

    private var slidersPanel: some View {
        VStack(spacing: 9) {
            slider("指针速度", value: Binding(get: { engine.speed }, set: {
                engine.speed = $0; UserDefaults.standard.set($0, forKey: "speed") }), range: 2...36, unit: "px/帧", step: 1)
            slider("滚动速度", value: Binding(get: { engine.scrollSpeed }, set: {
                engine.scrollSpeed = $0; UserDefaults.standard.set($0, forKey: "scrollSpeed") }), range: 2...36, unit: "px/帧", step: 1)
            slider("摇杆死区", value: Binding(get: { engine.deadzone }, set: {
                engine.deadzone = $0; UserDefaults.standard.set($0, forKey: "deadzone") }), range: 0...0.4, unit: "", step: 0.02)
            slider("减速倍率", value: Binding(get: { engine.slowScale }, set: {
                engine.slowScale = ($0 * 100).rounded() / 100; UserDefaults.standard.set(engine.slowScale, forKey: "slowScale") }), range: 0.1...1.0, unit: "×", format: "%.2f", step: 0.05)
            slider("加速倍率", value: Binding(get: { engine.fastScale }, set: {
                engine.fastScale = ($0 * 100).rounded() / 100; UserDefaults.standard.set(engine.fastScale, forKey: "fastScale") }), range: 1.0...4.0, unit: "×", format: "%.2f", step: 0.1)
            slider("压感曲线", value: Binding(get: { engine.triggerExponent }, set: {
                engine.triggerExponent = ($0 * 10).rounded() / 10; UserDefaults.standard.set(engine.triggerExponent, forKey: "triggerExponent") }), range: 1.0...3.0, unit: "", format: "%.1f", step: 0.1)
            Text("指数越大轻按越细腻、后段收紧越快；1.0=线性。轻按≈1×，按到底=设定倍率（LT 减速 / RT 加速）")
                .font(.system(size: 10))
                .foregroundStyle(Color.white.opacity(0.35))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(panel())
    }

    private var riderPanel: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text("RIDER-PI 机器人")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(1.2)
                    .foregroundStyle(Color.white.opacity(0.38))
                Spacer()
                Circle()
                    .fill(engine.riderLinkReady ? Color.green : Color.orange)
                    .frame(width: 6, height: 6)
                Text(engine.riderLinkStatus)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.5))
            }
            HStack(spacing: 6) {
                Text("地址")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.45))
                TextField("192.168.1.100", text: Binding(
                    get: { engine.riderHost },
                    set: { engine.setRiderHost($0) }))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(width: 150)
                Text("端口")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.45))
                TextField("6001", value: Binding(
                    get: { engine.riderPort },
                    set: { engine.setRiderPort($0) }), format: .number)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(width: 64)
            }
            HStack(spacing: 10) {
                Text(engine.riderArmed ? "已解锁" : (engine.riderLinkReady ? "待机 · 按 A 解锁" : "未连接"))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(engine.riderArmed
                                     ? Color(red: 1.0, green: 0.55, blue: 0.35)
                                     : Color.white.opacity(0.75))
                Text(String(format: "身高 %.0f", engine.riderHeight))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.5))
                Text(String(format: "侧倾 %.0f°", engine.riderRoll))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.5))
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("左摇杆 前进/后退/转向 · RT 加速 · LT 减速 · A 解锁 · B 急停 · Y 回中 · 十字键 升高/降低/左倾/右倾")
                Text("M2 组合：X 人体跟随 · A 返回遥控 · Y 起身（站起，先自动停车回中，完成后按 A 解锁）")
                Text("安全：松手、断连、暂停或切走配置后 0.3 秒内自动停止；首次实测请架空轮子、低速开始。")
            }
            .font(.system(size: 9, design: .monospaced))
            .foregroundStyle(Color.white.opacity(0.3))
        }
        .padding(12)
        .background(panel())
    }

    private var mappingPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("当前映射 · \(engine.currentProfile.name)")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(1.2)
                    .foregroundStyle(Color.white.opacity(0.38))
                Spacer()
                PressButton(title: "恢复默认") { engine.resetCurrentBindings() }
            }
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(stickRows.enumerated()), id: \.offset) { _, m in
                    HStack(spacing: 8) {
                        Text(m.0)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.7))
                            .frame(width: 116, alignment: .leading)
                        Text(m.1)
                            .font(.system(size: 11))
                            .foregroundStyle(Color.white.opacity(0.4))
                        Spacer()
                    }
                }
                ForEach(engine.currentModeActions) { action in
                    mappingRow(title: action.title, shortcut: action.shortcut,
                               trigger: engine.trigger(for: action),
                               target: .profile(engine.activeProfileID, action.id))
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("点「修改」后按下手柄按键即可更换；可按单键、先按住 M1 / M2 再按另一个键，或同时按 M1 + M2；冲突自动交换")
                Text(keymapHint)
                    .foregroundStyle(Color(red: 0.36, green: 0.92, blue: 0.78).opacity(0.55))
            }
            .font(.system(size: 9, design: .monospaced))
            .foregroundStyle(Color.white.opacity(0.28))
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(panel())
    }

    /// 提示文字跟随当前配置里「显示按键映射」实际绑定的键，改绑后仍然准确。
    private var keymapHint: String {
        guard let action = engine.currentModeActions.first(where: { $0.id == "sys.keymap" }) else { return "" }
        let t = engine.trigger(for: action)
        return t.button == 0
            ? "映射速查未绑定按键：在上方找到「显示按键映射」重新绑定，或点「恢复默认」"
            : "按 \(t.label) 可随时唤出映射速查浮层，再按一次收起"
    }

    @ViewBuilder
    private var customActionsPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("自定义动作")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(1.2)
                    .foregroundStyle(Color.white.opacity(0.38))
                Spacer()
                PressButton(title: "＋ 新增动作") {
                    customEditor = CustomActionEditorRequest(profileID: engine.activeProfileID, action: nil)
                }
            }
            let list = engine.currentProfile.customActions
            if list.isEmpty {
                Text("把常用快捷键、文本、App、链接、快捷指令或 Shell 命令绑定到手柄按键。")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.3))
            } else {
                ForEach(list) { ca in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(ca.title)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(Color.white.opacity(0.78))
                            Text("\(ca.kind.typeTitle) · \(ca.kind.summary)")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(Color.white.opacity(0.35))
                                .lineLimit(1)
                        }
                        Spacer()
                        PressButton(title: "编辑") {
                            customEditor = CustomActionEditorRequest(profileID: engine.activeProfileID, action: ca)
                        }
                        PressButton(title: "删除") {
                            engine.removeCustomAction(id: ca.id, from: engine.activeProfileID)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.045)))
                }
            }
        }
        .padding(12)
        .background(panel())
    }

    @ViewBuilder
    private var appRulesPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("按应用自动切换")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(1.2)
                    .foregroundStyle(Color.white.opacity(0.38))
                Spacer()
                PressToggle(title: "启用", isOn: engine.autoSwitchProfiles, compact: true) {
                    engine.setAutoSwitch(!engine.autoSwitchProfiles)
                }
            }
            Text("进入关联应用时自动切到对应配置；未关联的应用不会改变当前配置。")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.3))
            let rules = engine.currentProfile.appBundleIDs
            if rules.isEmpty {
                Text("当前配置尚未关联应用")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.white.opacity(0.35))
            } else {
                ForEach(rules, id: \.self) { bundle in
                    HStack(spacing: 8) {
                        Image(systemName: "app.dashed")
                            .font(.system(size: 10))
                            .foregroundStyle(Color.white.opacity(0.4))
                        Text(AppName.display(bundle))
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.72))
                            .lineLimit(1)
                        Spacer()
                        PressButton(title: "移除") {
                            engine.removeAppRule(bundleID: bundle, from: engine.activeProfileID)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.045)))
                }
            }
            HStack(spacing: 6) {
                PressButton(title: "＋ 最近前台应用") {
                    if let bundle = engine.lastExternalAppBundleID {
                        engine.addAppRule(bundleID: bundle, to: engine.activeProfileID)
                    }
                }
                PressButton(title: "选择 App…") { chooseAppForRule() }
                Spacer()
                if let bundle = engine.lastExternalAppBundleID {
                    Text("最近：\(AppName.display(bundle))")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.3))
                        .lineLimit(1)
                }
            }
            Text("一个 App 只能关联一个配置；添加到当前配置会从其他配置移除。")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.28))
        }
        .padding(12)
        .background(panel())
    }

    private var permissionPanel: some View {
        HStack(spacing: 10) {
            Text("需要「辅助功能」权限才能注入鼠标和键盘事件")
                .font(.system(size: 11))
                .foregroundStyle(Color.orange.opacity(0.9))
            Spacer()
            PressButton(title: "去授权", tint: .orange) { engine.openAccessibilitySettings() }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12)
            .fill(Color.orange.opacity(0.08))
            .overlay(RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.orange.opacity(0.25))))
    }

    private func chooseAppForRule() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        if panel.runModal() == .OK, let url = panel.url {
            let bundle = Bundle(url: url)?.bundleIdentifier ?? url.path
            engine.addAppRule(bundleID: bundle, to: engine.activeProfileID)
        }
    }

    private func confirmDeleteProfile() {
        let p = engine.currentProfile
        guard !p.isBuiltIn else { return }
        let alert = NSAlert()
        alert.messageText = "删除配置「\(p.name)」？"
        alert.informativeText = "该配置的键位绑定和自定义动作会一并删除。"
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        alert.alertStyle = .warning
        if alert.runModal() == .alertFirstButtonReturn {
            engine.deleteProfile(p.id)
        }
    }

    private func mappingRow(title: String, shortcut: String,
                            trigger: PadTrigger, target: CaptureTarget) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.78))
                .frame(width: 116, alignment: .leading)
            Text(shortcut)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.35))
                .frame(width: 82, alignment: .leading)
                .lineLimit(1)
            Spacer()
            if engine.capturing == target {
                Text("请按手柄按键…")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.orange)
                PressButton(title: "取消") { engine.cancelCapture() }
            } else {
                Text(trigger.label)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.72))
                PressButton(title: "修改") { engine.beginCapture(target) }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.045)))
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("手柄鼠标控制")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.92))
                Text("北通鲲鹏20 · IOKit 直读 · 200 Hz")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.32))
            }
            Spacer()
            pill(engine.connected ? "已连接" : "未连接", good: engine.connected)
            pill(engine.trusted ? "辅助功能 ✓" : "需授权", good: engine.trusted)
        }
    }

    private func slider(_ name: String, value: Binding<Double>, range: ClosedRange<Double>, unit: String,
                        format: String? = nil, step: Double = 0.1) -> some View {
        HStack(spacing: 6) {
            Text(name)
                .font(.system(size: 11))
                .foregroundStyle(Color.white.opacity(0.55))
                .frame(width: 64, alignment: .leading)
            PressButton(title: "−", minWidth: 24) {
                value.wrappedValue = snapped(value.wrappedValue - step, in: range, step: step)
            }
            Slider(value: value, in: range)
                .tint(Color(red: 0.36, green: 0.92, blue: 0.78))
            PressButton(title: "+", minWidth: 24) {
                value.wrappedValue = snapped(value.wrappedValue + step, in: range, step: step)
            }
            Text(String(format: format ?? (range.upperBound > 1 ? "%.0f" : "%.2f"), value.wrappedValue) + unit)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.45))
                .frame(width: 56, alignment: .trailing)
        }
    }

    private func snapped(_ v: Double, in range: ClosedRange<Double>, step: Double) -> Double {
        let s = ((v / step).rounded() * step * 1000).rounded() / 1000
        return min(range.upperBound, max(range.lowerBound, s))
    }

    private func pill(_ t: String, good: Bool) -> some View {
        Text(t)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(good ? Color(red: 0.36, green: 0.92, blue: 0.78) : Color.white.opacity(0.55))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Capsule().fill(Color.white.opacity(0.05)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.07)))
    }

    private func panel() -> some View {
        RoundedRectangle(cornerRadius: 12)
            .fill(Color.white.opacity(0.035))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.white.opacity(0.07)))
    }
}


// MARK: - 侧边栏 + 新版界面

// MARK: - 侧边栏 + 新版界面

private struct NavButton: View {
    let title: String
    let icon: String
    let selected: Bool
    let action: () -> Void
    @State private var pressed = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 16)
            Text(title)
                .font(.system(size: 12, weight: .medium))
            Spacer()
        }
        .foregroundStyle(selected ? Color.white : Color.white.opacity(0.55))
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(selected ? Color.white.opacity(0.10) : Color.white.opacity(pressed ? 0.06 : 0.0)))
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in
                if !pressed { pressed = true; action() }
            }
            .onEnded { _ in pressed = false })
    }
}

private struct SidebarView: View {
    @ObservedObject var engine: Engine
    @Binding var section: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "gamecontroller.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color(red: 0.36, green: 0.92, blue: 0.78))
                Text("手柄鼠标控制")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.92))
            }
            .padding(.top, 6)
            .padding(.bottom, 6)

            NavButton(title: "控制", icon: "slider.horizontal.3", selected: section == 0) { section = 0 }
            NavButton(title: "测试器", icon: "gamecontroller", selected: section == 1) { section = 1 }

            Spacer()

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Circle().fill(engine.connected ? Color(red: 0.36, green: 0.92, blue: 0.78) : Color.white.opacity(0.3))
                        .frame(width: 6, height: 6)
                    Text(engine.connected ? "已连接" : "未连接")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.55))
                }
                HStack(spacing: 6) {
                    Circle().fill(engine.trusted ? Color(red: 0.36, green: 0.92, blue: 0.78) : Color.orange)
                        .frame(width: 6, height: 6)
                    Text(engine.trusted ? "辅助功能 ✓" : "需授权")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(engine.trusted ? Color.white.opacity(0.55) : Color.orange.opacity(0.9))
                }
                Text(engine.gameHolding ? "游戏直通" : (engine.enabled ? "运行中 · \(engine.currentProfile.name)" : "已暂停"))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.4))
                    .lineLimit(1)
                Text("⌃⌥⌘G 切换")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.28))
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.03)))
        }
        .padding(12)
        .frame(width: 180, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Color(red: 0.045, green: 0.05, blue: 0.065))
    }
}

struct RootView: View {
    @ObservedObject var engine: Engine
    @State private var section = 0

    var body: some View {
        HStack(spacing: 0) {
            SidebarView(engine: engine, section: $section)
            Rectangle().fill(Color.white.opacity(0.06)).frame(width: 1)
            Group {
                if section == 0 {
                    ControlPanelView(engine: engine)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    ScrollView { TesterView(engine: engine, tester: engine.testerData) }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(red: 0.06, green: 0.07, blue: 0.09))
        }
        .frame(minWidth: 900, minHeight: 560)
        .preferredColorScheme(.dark)
        .onAppear {
            engine.requestPermission()
            engine.startHUD()
        }
    }
}

// MARK: - 测试器界面

private struct TCard<C: View>: View {
    let title: String
    @ViewBuilder var content: C
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .tracking(1.2)
                .foregroundStyle(Color.white.opacity(0.38))
            content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.white.opacity(0.07)))
    }
}

private struct TStick: View {
    let x: Int
    let y: Int
    private let accent = Color(red: 0.36, green: 0.92, blue: 0.78)

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle().fill(Color.white.opacity(0.025))
                Circle().strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                Rectangle().fill(Color.white.opacity(0.06)).frame(width: 1)
                Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1)
                Circle().strokeBorder(Color.white.opacity(0.06), lineWidth: 1).frame(width: 70, height: 70)
                Circle()
                    .fill(accent)
                    .frame(width: 14, height: 14)
                    .offset(x: CGFloat(x - 128) / 128 * 62, y: CGFloat(y - 128) / 128 * 62)
                    .shadow(color: accent.opacity(0.55), radius: 8)
            }
            .frame(width: 140, height: 140)
            HStack(spacing: 8) {
                readout("X", x)
                readout("Y", y)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func readout(_ n: String, _ v: Int) -> some View {
        HStack(spacing: 4) {
            Text(n).foregroundStyle(Color.white.opacity(0.30))
            Text("\(v)").foregroundStyle(Color.white.opacity(0.9)).frame(width: 30)
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.05)))
    }
}

private struct TDPad: View {
    let hat: Int
    private let accent = Color(red: 0.36, green: 0.92, blue: 0.78)

    var body: some View {
        Grid(horizontalSpacing: 6, verticalSpacing: 6) {
            GridRow { cell(7); cell(0); cell(1) }
            GridRow { cell(6); center; cell(2) }
            GridRow { cell(5); cell(4); cell(3) }
        }
        .frame(maxWidth: .infinity)
    }
    private func cell(_ v: Int) -> some View {
        let on = hat == v
        return RoundedRectangle(cornerRadius: 8)
            .fill(on ? accent : Color.white.opacity(0.045))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.07)))
            .frame(width: 40, height: 40)
            .overlay(Text("\(v)").font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(on ? Color.black.opacity(0.8) : Color.white.opacity(0.28)))
    }
    private var center: some View {
        Circle().strokeBorder(Color.white.opacity(0.12), lineWidth: 1).frame(width: 18, height: 18)
            .overlay(Text(hat == 15 ? "—" : "\(hat)").font(.system(size: 9, weight: .medium, design: .rounded)).foregroundStyle(Color.white.opacity(0.30)))
    }
}

private struct TTriggers: View {
    let lt: Int
    let rt: Int
    private let accent = Color(red: 0.36, green: 0.92, blue: 0.78)

    var body: some View {
        VStack(spacing: 10) { bar("LT", lt); bar("RT", rt) }
    }
    private func bar(_ name: String, _ v: Int) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(name).font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.white.opacity(0.55))
                Spacer()
                Text("\(v)").font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundStyle(Color.white.opacity(0.85))
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.06))
                    Capsule().fill(accent).frame(width: max(0, g.size.width * CGFloat(min(max(v, 0), 255)) / 255))
                }
            }
            .frame(height: 7)
        }
    }
}

private struct TButtonGrid: View {
    let pressed: Set<Int>
    private let accent = Color(red: 0.36, green: 0.92, blue: 0.78)
    private let cols = Array(repeating: GridItem(.fixed(48), spacing: 6), count: 5)
    private let names: [Int: String] = [
        1: "A", 2: "B", 4: "X", 5: "Y",
        7: "LB", 8: "RB", 9: "LT", 10: "RT",
        11: "BACK", 12: "START", 13: "HOME",
        14: "M1", 15: "M2", 3: "?", 6: "?",
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LazyVGrid(columns: cols, spacing: 6) {
                ForEach(1...15, id: \.self) { n in
                    let on = pressed.contains(n)
                    RoundedRectangle(cornerRadius: 8)
                        .fill(on ? accent : Color.white.opacity(0.045))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.07)))
                        .frame(height: 42)
                        .overlay(
                            VStack(spacing: 0) {
                                Text("\(n)").font(.system(size: 13, weight: .semibold, design: .rounded))
                                    .foregroundStyle(on ? Color.black.opacity(0.85) : Color.white.opacity(0.5))
                                if let nm = names[n] {
                                    Text(nm).font(.system(size: 7, weight: .medium, design: .monospaced))
                                        .foregroundStyle(on ? Color.black.opacity(0.55) : Color.white.opacity(0.28))
                                }
                            }
                        )
                }
            }
            Text("3 / 6 / Turbo 键：固件不上报")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.20))
        }
    }
}

private struct TRawHex: View {
    let bytes: [UInt8]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 3) {
                ForEach(0..<11, id: \.self) { i in
                    Text(i < bytes.count ? String(format: "%02X", bytes[i]) : "--")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(i == 0 ? 0.30 : 0.88))
                        .frame(width: 22, height: 24)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.06)))
                }
            }
            HStack(spacing: 3) {
                ForEach(0..<11, id: \.self) { i in
                    Text("\(i)").font(.system(size: 8, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.22)).frame(width: 22)
                }
            }
        }
    }
}

private struct TEventLog: View {
    let lines: [LogLine]
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if lines.isEmpty {
                Text("按一下手柄上的键…")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.22))
            } else {
                ForEach(Array(lines.prefix(9))) { l in
                    HStack(spacing: 6) {
                        Text(l.t).foregroundStyle(Color.white.opacity(0.22))
                        Text(l.text).foregroundStyle(Color.white.opacity(0.85))
                    }
                    .font(.system(size: 10, design: .monospaced))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct TesterView: View {
    @ObservedObject var engine: Engine
    @ObservedObject var tester: TesterDataModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("测试器")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.92))
                    Text(engine.deviceName + "   " + engine.transport)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.32))
                }
                Spacer()
                HStack(spacing: 5) {
                    Circle().fill(engine.connected ? Color(red: 0.36, green: 0.92, blue: 0.78) : Color.white.opacity(0.3)).frame(width: 6, height: 6)
                    Text(engine.connected ? "已连接" : "未连接")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(engine.connected ? Color(red: 0.36, green: 0.92, blue: 0.78) : Color.white.opacity(0.55))
                }
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(Capsule().fill(Color.white.opacity(0.05)))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.07)))
                Text("\(tester.reportRate) Hz")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.55))
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.05)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.07)))
            }

            HStack(alignment: .top, spacing: 12) {
                VStack(spacing: 12) {
                    TCard(title: "左摇杆") { TStick(x: tester.snapshot.lx, y: tester.snapshot.ly) }
                    TCard(title: "右摇杆") { TStick(x: tester.snapshot.rx, y: tester.snapshot.ry) }
                }
                .frame(width: 172)
                VStack(spacing: 12) {
                    TCard(title: "十字键") { TDPad(hat: tester.snapshot.hat) }
                    TCard(title: "扳机") { TTriggers(lt: tester.snapshot.lt, rt: tester.snapshot.rt) }
                }
                .frame(width: 170)
                VStack(spacing: 12) {
                    TCard(title: "按键 1–15") { TButtonGrid(pressed: tester.snapshot.buttons) }
                    TCard(title: "原始报文") { TRawHex(bytes: tester.rawBytes) }
                    TCard(title: "事件") { TEventLog(lines: tester.eventLog) }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(16)
    }
}

// MARK: - 悬浮球

private struct StickVector {
    var dx: Double = 0
    var dy: Double = 0
    var magnitude: Double = 0

    var active: Bool { magnitude > 0.08 }
}

private struct BallInput {
    var buttons: [Int] = []
    var lt: Double = 0
    var rt: Double = 0
    var left = StickVector()
    var right = StickVector()
    var hat = 15

    var active: Bool {
        !buttons.isEmpty || lt > 0.02 || rt > 0.02
            || left.active || right.active || hat != 15
    }

    var holdsDigital: Bool { !buttons.isEmpty || hat != 15 }
}

private func triggerLevel(_ raw: Int) -> Double {
    guard raw > 10 else { return 0 }
    return min(1, Double(raw - 10) / 245)
}

private func stickVector(x: Int, y: Int) -> StickVector {
    let dx = Double(x - 128) / 127
    let dy = Double(y - 128) / 127
    let magnitude = (dx * dx + dy * dy).squareRoot()
    let deadband = 0.15
    guard magnitude > deadband else { return StickVector() }
    let level = min(1, (magnitude - deadband) / (1 - deadband))
    let scale = level / magnitude
    return StickVector(dx: dx * scale, dy: dy * scale, magnitude: level)
}

private func ballInput(_ s: PadState) -> BallInput {
    var input = BallInput()
    // 3 / 6 是固件不上报的 Turbo 键；9 / 10 的力度改由 LT / RT 模拟量表达。
    input.buttons = s.buttons
        .filter { (1...15).contains($0) && $0 != 3 && $0 != 6 && $0 != 9 && $0 != 10 }
        .sorted()
    input.lt = triggerLevel(s.lt)
    input.rt = triggerLevel(s.rt)
    input.left = stickVector(x: s.lx, y: s.ly)
    input.right = stickVector(x: s.rx, y: s.ry)
    input.hat = s.hat
    return input
}

struct FloatingBallView: View {
    @ObservedObject var engine: Engine
    @ObservedObject var hudInput: HUDInputModel
    @State private var pulse = false
    @State private var hovered = false
    @State private var holdStart: Date?
    @State private var idle = false
    @State private var idleCheck: DispatchWorkItem?
    @State private var wasInputActive = false

    /// 用一次性延时任务代替常驻的 4Hz TimelineView：
    /// 空闲时不再反复重建整个悬浮球视图，只有状态切换时才刷新。
    private func scheduleIdleTransition() {
        idleCheck?.cancel()
        if idle { idle = false }
        let work = DispatchWorkItem {
            guard !ballInput(hudInput.snapshot).active, !hovered else { return }
            guard Date().timeIntervalSince(engine.lastActivity) > 5 else { return }
            idle = true
        }
        idleCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.2, execute: work)
    }

    // MARK: 输入反馈

    private struct BallWave: Shape {
        var phase: Double
        var level: Double

        func path(in rect: CGRect) -> Path {
            let clamped = min(1, max(0, level))
            let base = rect.maxY - rect.height * CGFloat(clamped)
            let amplitude = CGFloat(2.5 + 2.5 * clamped)
            var path = Path()
            path.move(to: CGPoint(x: rect.minX, y: base))
            var x: CGFloat = 0
            while x <= rect.width {
                let t = Double(x / max(1, rect.width))
                let y = base + CGFloat(sin(t * .pi * 2 + phase) * Double(amplitude))
                path.addLine(to: CGPoint(x: x, y: y))
                x += 2
            }
            let endY = base + CGFloat(sin(2 * .pi + phase) * Double(amplitude))
            path.addLine(to: CGPoint(x: rect.maxX, y: endY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.closeSubpath()
            return path
        }
    }

    private static let buttonLabels: [Int: String] = [
        1: "A", 2: "B", 4: "X", 5: "Y", 7: "LB", 8: "RB",
        11: "BACK", 12: "START", 13: "HOME", 14: "M1", 15: "M2",
    ]

    /// 综合力度：扳机和摇杆取真实模拟量；数字按键没有压感，
    /// 用按下键数和按住时长模拟“越按越满”的强度反馈。
    private func strength(of input: BallInput, heldFor: TimeInterval) -> Double {
        guard input.active else { return 0 }
        let ramp = 1 - exp(-max(0, heldFor) / 0.9)
        let countBoost = input.buttons.isEmpty ? 0 : min(0.2, 0.1 * Double(input.buttons.count - 1))
        let digital = input.holdsDigital ? min(1, 0.45 + countBoost + 0.55 * ramp) : 0
        let left = input.left.active ? input.left.magnitude : 0
        let right = input.right.active ? input.right.magnitude : 0
        return min(1, max(input.lt, input.rt, left, right, digital))
    }

    private func percent(_ value: Double) -> String {
        "\(Int((min(1, max(0, value)) * 100).rounded()))%"
    }

    private func updateHoldStart(active: Bool) {
        if active {
            if holdStart == nil { holdStart = Date() }
        } else if holdStart != nil {
            holdStart = nil
        }
    }

    private func ingest(_ snapshot: PadState) {
        let input = ballInput(snapshot)
        updateHoldStart(active: input.active)
    }

    private func chipItems(_ input: BallInput) -> [String] {
        var items: [String] = []
        if input.lt > 0.02 { items.append("LT \(percent(input.lt))") }
        if input.rt > 0.02 { items.append("RT \(percent(input.rt))") }
        for b in input.buttons {
            if let name = Self.buttonLabels[b] { items.append(name) }
        }
        if input.hat != 15 { items.append("十字键") }
        return items
    }

    private func chipText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 6.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(Color.white.opacity(0.92))
            .lineLimit(1)
            .minimumScaleFactor(0.82)
            .padding(.horizontal, 3.5)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.black.opacity(0.28)))
            .overlay(Capsule().strokeBorder(accent.opacity(0.55), lineWidth: 0.6))
    }

    private func chips(_ input: BallInput) -> some View {
        let items = chipItems(input)
        let shown = Array(items.prefix(2))
        let extra = items.count - shown.count
        return HStack(spacing: 2) {
            ForEach(shown.indices, id: \.self) { idx in
                chipText(shown[idx])
            }
            if extra > 0 {
                Text("+\(extra)")
                    .font(.system(size: 6.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.70))
            }
        }
        .frame(maxWidth: 94)
        .opacity(items.isEmpty ? 0 : 1)
        .animation(.easeOut(duration: 0.15), value: items.count)
    }

    @ViewBuilder
    private func statusView(input: BallInput, level: Double) -> some View {
        Group {
            if input.active {
                HStack(spacing: 3) {
                    Text("按住")
                        .foregroundStyle(Color.white.opacity(0.72))
                    Text("·")
                        .foregroundStyle(Color.white.opacity(0.30))
                    Text("力度 \(percent(level))")
                        .foregroundStyle(Color.white.opacity(0.95))
                }
                .font(.system(size: 7.5, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .fixedSize()
            } else {
                HStack(spacing: 4) {
                    Circle()
                        .fill(engine.enabled ? accent : Color.white.opacity(0.3))
                        .frame(width: 3.5, height: 3.5)
                    Text(engine.enabled ? "运行中" : "已暂停")
                        .font(.system(size: 7.5, weight: .medium, design: .monospaced))
                        .kerning(1)
                        .foregroundStyle(Color.white.opacity(0.45))
                }
            }
        }
        .transaction { $0.animation = nil }
    }

    private func miniStick(vector: StickVector, tint: Color, label: String) -> some View {
        let active = vector.active
        let travel: CGFloat = 12
        return VStack(spacing: 1) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color.black.opacity(0.30), Color.white.opacity(0.05)],
                            center: .center, startRadius: 2, endRadius: 23)
                    )
                Circle()
                    .strokeBorder(tint.opacity(active ? 0.70 : 0.22), lineWidth: 1)
                Circle()
                    .trim(from: 0, to: max(0.001, min(1, vector.magnitude)))
                    .stroke(
                        tint.opacity(active ? 0.95 : 0.30),
                        style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(1.5)
                    .opacity(active ? 1 : 0)
                Rectangle()
                    .fill(Color.white.opacity(0.12))
                    .frame(width: 1, height: 28)
                Rectangle()
                    .fill(Color.white.opacity(0.12))
                    .frame(width: 28, height: 1)
                Circle()
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.7)
                    .frame(width: 26, height: 26)
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color.white.opacity(0.98), tint],
                            center: UnitPoint(x: 0.30, y: 0.24),
                            startRadius: 0, endRadius: 9)
                    )
                    .frame(width: 14, height: 14)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.28), lineWidth: 0.6))
                    .offset(
                        x: CGFloat(vector.dx) * travel,
                        y: CGFloat(vector.dy) * travel
                    )
            }
            .frame(width: 46, height: 46)
            Text("\(label) \(percent(vector.magnitude))")
                .font(.system(size: 7, weight: .semibold, design: .monospaced))
                .foregroundStyle(active ? tint : Color.white.opacity(0.42))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(width: 46)
    }

    private func orbContent(input: BallInput, level: Double) -> some View {
        let showingSticks = input.left.active || input.right.active
        return ZStack {
            if showingSticks {
                VStack(spacing: 2) {
                    Text("\(engine.currentProfile.name) · \(actionText)")
                        .font(.system(size: 7.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.78))
                        .lineLimit(1)
                        .minimumScaleFactor(0.55)
                        .frame(width: 84)
                    HStack(alignment: .top, spacing: 8) {
                        miniStick(vector: input.left, tint: accent, label: "左")
                        miniStick(vector: input.right, tint: accent2, label: "右")
                    }
                    statusView(input: input, level: level)
                }
                .offset(y: -1)
            } else {
                normalOrbContent(input: input, level: level)
            }
        }
        .frame(width: 116, height: 116)
        .transaction { $0.animation = nil }
    }

    private func normalOrbContent(input: BallInput, level: Double) -> some View {
        ZStack {
            VStack(spacing: 0) {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(
                        LinearGradient(colors: [accent, accent2],
                                       startPoint: .topLeading, endPoint: .bottomTrailing))
                    .scaleEffect(1 + 0.10 * CGFloat(level))
                Text(engine.currentProfile.name)
                    .font(.system(size: 15.5, weight: .semibold, design: .rounded))
                    .kerning(2.2)
                    .foregroundStyle(Color.white.opacity(0.95))
                    .lineLimit(1)
                    .minimumScaleFactor(0.55)
                    .frame(maxWidth: 92)
                    .padding(.top, 4)
                Text(actionText)
                    .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(level > 0.02 ? Color.white.opacity(0.92) : accent.opacity(0.88))
                    .lineLimit(1)
                    .frame(width: 76)
                    .padding(.top, 2)
                statusView(input: input, level: level)
                    .padding(.top, 4)
            }
            .offset(y: -11)
            VStack {
                Spacer(minLength: 0)
                chips(input)
                    .padding(.bottom, 17)
            }
        }
    }

    private func liquid(level: Double, phase: Double) -> some View {
        ZStack {
            BallWave(phase: phase, level: level)
                .fill(LinearGradient(colors: [accent.opacity(0.38), accent2.opacity(0.10)],
                                     startPoint: .top, endPoint: .bottom))
            BallWave(phase: phase + 1.7, level: max(0, level - 0.05))
                .fill(accent.opacity(0.16))
        }
        .opacity(level > 0.01 ? 0.75 : 0)
    }

    private func orbBody(level: Double, wavePhase: Double, time: Double) -> some View {
        let breathScale = 0.92 + 0.08 * (1 - cos(time * 2 * .pi / 5.2))
        return ZStack {
            // 深色玻璃底
            Circle().fill(
                LinearGradient(
                    colors: [Color(red: 0.15, green: 0.17, blue: 0.24),
                             Color(red: 0.04, green: 0.045, blue: 0.07)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            // 左上玻璃高光
            Circle().fill(
                RadialGradient(colors: [Color.white.opacity(0.16), Color.clear],
                               center: UnitPoint(x: 0.28, y: 0.20),
                               startRadius: 0, endRadius: 78)
            )
            // 边缘暗角
            Circle().fill(
                RadialGradient(
                    colors: [Color.clear, Color.black.opacity(0.55)],
                    center: .center, startRadius: 34, endRadius: 74)
            )
            // 内核极光：用径向渐变代替高斯模糊，省掉离屏渲染。
            Circle()
                .fill(
                    RadialGradient(
                        colors: [accent.opacity(0.26 + 0.30 * level), accent.opacity(0)],
                        center: .center, startRadius: 0, endRadius: 34)
                )
                .frame(width: 96, height: 96)
                .offset(x: 12, y: 18)
            // 呼吸光
            Circle()
                .fill(
                    RadialGradient(
                        colors: [accent.opacity(0.14 + 0.28 * level), accent.opacity(0)],
                        center: .center, startRadius: 0, endRadius: 58)
                )
                .scaleEffect(breathScale)
            // 压力液面
            liquid(level: level, phase: wavePhase)
        }
        .frame(width: 116, height: 116)
        .clipShape(Circle())
    }

    private func mainRing(level: Double, time: Double) -> some View {
        Circle()
            .trim(from: 0.0, to: 0.24)
            .stroke(
                LinearGradient(
                    colors: [accent.opacity(0), accent, accent2],
                    startPoint: .topLeading, endPoint: .bottomTrailing),
                style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
            .padding(5)
            .rotationEffect(.degrees((time * 36).truncatingRemainder(dividingBy: 360)))
            .opacity(0.55 + 0.45 * level)
    }

    private func secondaryRing(level: Double, time: Double) -> some View {
        Circle()
            .trim(from: 0.52, to: 0.66)
            .stroke(accent2, style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
            .padding(8)
            .opacity(0.45 + 0.30 * level)
            .rotationEffect(.degrees(-(time * 22.5).truncatingRemainder(dividingBy: 360)))
    }

    private func specularEdge(level: Double) -> some View {
        Circle()
            .trim(from: 0.58, to: 0.86)
            .stroke(Color.white.opacity(0.35),
                    style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
            .padding(2)
            .opacity(0.75 + 0.25 * level)
    }

    private func pressureRing(level: Double) -> some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.07), lineWidth: 1.4)
                .padding(2)
            Circle()
                .trim(from: 0, to: max(0.001, level))
                .stroke(
                    LinearGradient(colors: [accent, accent2, accent],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(2)
                .opacity(level > 0.01 ? 1 : 0)
        }
    }

    private func pulseRing(index: Int, phase: Double, level: Double) -> some View {
        let p = (phase + Double(index) * 0.5).truncatingRemainder(dividingBy: 1)
        return Circle()
            .stroke(accent.opacity((1 - p) * (0.18 + 0.32 * level)), lineWidth: 1.2)
            .scaleEffect(CGFloat(0.86 + 0.26 * p))
    }

    private func pulseRings(level: Double, phase: Double, active: Bool) -> some View {
        ZStack {
            ForEach(0..<2, id: \.self) { index in
                pulseRing(index: index, phase: phase, level: level)
            }
        }
        .opacity(active ? 1 : 0)
    }

    private func orb(time: Date, input: BallInput, level: Double) -> some View {
        // 静止时冻结装饰动画：光晕/光环/呼吸只在实际输入期间更新，
        // 避免常驻 repeatForever 动画在空闲时持续驱动显示刷新。
        let motionTime = input.active ? time.timeIntervalSinceReferenceDate : 0
        let wavePhase = motionTime * 2.4
        let phase = wavePhase.truncatingRemainder(dividingBy: 1)
        return ZStack {
            // 外发光用径向渐变代替 shadow，省掉每帧离屏模糊。
            Circle()
                .fill(
                    RadialGradient(
                        colors: [accent.opacity(0.20 + 0.25 * level), accent.opacity(0)],
                        center: .center, startRadius: 50, endRadius: 74)
                )
                .frame(width: 148, height: 148)
            ZStack {
                orbBody(level: level, wavePhase: wavePhase, time: motionTime)
                mainRing(level: level, time: motionTime)
                secondaryRing(level: level, time: motionTime)
                specularEdge(level: level)
                pressureRing(level: level)
                pulseRings(level: level, phase: phase, active: input.active)
                orbContent(input: input, level: level)
            }
            .frame(width: 116, height: 116)
            .scaleEffect(1 + 0.045 * CGFloat(level) + (pulse ? 0.015 : 0))
            .overlay(
                Circle().strokeBorder(
                    LinearGradient(colors: [Color.white.opacity(0.32),
                                            Color.white.opacity(0.04),
                                            Color.white.opacity(0.12)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: 0.8)
            )
            .animation(.easeInOut(duration: 0.4), value: engine.activeProfileID)
            .animation(.easeOut(duration: 0.22), value: input.active)
            .animation(.spring(response: 0.22, dampingFraction: 0.55), value: pulse)
        }
        .frame(width: 148, height: 148)
        .opacity(engine.enabled ? 1 : 0.55)
    }

    private var orbLayer: some View {
        let input = ballInput(hudInput.snapshot)
        let now = Date()
        let heldFor = holdStart.map { now.timeIntervalSince($0) } ?? 0
        let level = strength(of: input, heldFor: heldFor)
        return orb(time: now, input: input, level: level)
        .frame(width: 148, height: 148)
    }

    private var accent: Color {
        switch engine.mode {
        case .mouse: return Color(red: 0.30, green: 0.95, blue: 0.84)
        case .browser: return Color(red: 0.44, green: 0.72, blue: 1.0)
        case .media: return Color(red: 1.0, green: 0.68, blue: 0.34)
        case .rider: return Color(red: 1.0, green: 0.48, blue: 0.36)
        }
    }

    private var accent2: Color {
        switch engine.mode {
        case .mouse: return Color(red: 0.16, green: 0.55, blue: 0.95)
        case .browser: return Color(red: 0.66, green: 0.42, blue: 1.0)
        case .media: return Color(red: 1.0, green: 0.36, blue: 0.58)
        case .rider: return Color(red: 0.95, green: 0.25, blue: 0.50)
        }
    }

    private var icon: String {
        switch engine.mode {
        case .mouse: return "cursorarrow"
        case .browser: return "globe"
        case .media: return "music.note"
        case .rider: return "car.fill"
        }
    }

    private var actionText: String {
        if engine.gameHolding { return "游戏直通" }
        if engine.webOverride { return "已收回控制" }
        if !engine.enabled { return "已暂停 · 长按 Home 恢复" }
        if engine.mode == .rider {
            if engine.riderArmed { return "机器人已解锁" }
            return engine.riderLinkReady ? "按 A 解锁" : engine.riderLinkStatus
        }
        return engine.lastAction == "—" ? "待机" : engine.lastAction
    }

    private var batteryText: String {
        guard let pct = engine.batteryEstimatePercent else { return "未校准" }
        return "≈\(pct)%"
    }

    private var batteryColor: Color {
        guard let pct = engine.batteryEstimatePercent else { return Color.white.opacity(0.55) }
        if pct < 20 { return Color(red: 1.0, green: 0.36, blue: 0.36) }
        if pct < 50 { return Color(red: 1.0, green: 0.78, blue: 0.30) }
        return Color(red: 0.36, green: 0.92, blue: 0.58)
    }

    private var batterySymbol: String {
        guard let pct = engine.batteryEstimatePercent else { return "battery.100" }
        switch pct {
        case 88...: return "battery.100"
        case 63...: return "battery.75"
        case 38...: return "battery.50"
        case 13...: return "battery.25"
        default: return "battery.0"
        }
    }

    private var batteryPill: some View {
        HStack(spacing: 3) {
            Image(systemName: batterySymbol)
                .font(.system(size: 9, weight: .semibold))
            Text(batteryText)
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .monospacedDigit()
        }
        .foregroundStyle(batteryColor)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.black.opacity(0.55)))
        .overlay(Capsule().strokeBorder(batteryColor.opacity(0.45), lineWidth: 0.7))
        .help("电量按使用时间估算，不是真实读数；充满时请在控制面板或菜单栏重置。低电仍以手柄灯效为最终提醒。")
        .accessibilityElement(children: .combine)
        .accessibilityLabel(engine.batteryEstimatePercent.map { "电量估算，约 \($0)%" } ?? "电量估算未校准")
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.clear
                .frame(width: 148, height: 148)
                .overlay {
                    orbLayer
                        .frame(width: 188, height: 188)
                        .opacity(idle ? 0.35 : 1.0)
                        .scaleEffect(idle ? 0.95 : 1.0)
                }
            batteryPill
                .padding(.top, 1)
                .padding(.trailing, 1)
                .opacity(idle ? 0.78 : 1.0)
        }
        .frame(width: 148, height: 148)
        .padding(20)
        .animation(.easeInOut(duration: 1.4), value: idle)
        .onHover {
            hovered = $0
            scheduleIdleTransition()
        }
        .onAppear {
            ingest(hudInput.snapshot)
            scheduleIdleTransition()
        }
        .onChange(of: hudInput.snapshot) { newSnapshot in
            ingest(newSnapshot)
            let active = ballInput(newSnapshot).active
            if active != wasInputActive {
                wasInputActive = active
                scheduleIdleTransition()
            }
        }
        .onChange(of: engine.lastAction) { _ in
            pulse = true
            scheduleIdleTransition()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                pulse = false
            }
        }
    }
}

// MARK: - 可拖动浮层窗口

/// macOS 27 起，AppKit 不再为 `NSHostingView` 内容启动
/// `isMovableByWindowBackground` 的背景拖动，悬浮球和速查浮层都会拖不动。
/// 这里保留系统原生拖动路径，同时观察鼠标移动：如果系统没有移动窗口，
/// 就由手动路径接管。旧系统上原生拖动正常工作时不会触发手动路径。
private struct BackgroundDragDecider {
    enum Mode {
        case idle
        case tracking(start: NSPoint, grabOffset: NSPoint, initialOrigin: NSPoint)
        case manual(grabOffset: NSPoint, appliedOrigin: NSPoint)
        case native
    }

    private static let movementThreshold: CGFloat = 4
    /// 原生拖动可能有像素对齐吸附，允许 2pt 误差，避免误判成“系统没有移动”。
    private static let systemMoveTolerance: CGFloat = 2

    private(set) var mode: Mode = .idle

    var isManual: Bool {
        if case .manual = mode { return true }
        return false
    }

    mutating func begin(startScreenPoint: NSPoint, grabOffset: NSPoint, initialFrameOrigin: NSPoint) {
        mode = .tracking(start: startScreenPoint,
                         grabOffset: grabOffset,
                         initialOrigin: initialFrameOrigin)
    }

    mutating func dragged(screenPoint: NSPoint, currentFrameOrigin: NSPoint) -> NSPoint? {
        switch mode {
        case .idle, .native:
            return nil
        case let .tracking(start, offset, initialOrigin):
            guard !frameMoved(currentFrameOrigin, from: initialOrigin) else {
                mode = .native
                return nil
            }
            let dx = screenPoint.x - start.x
            let dy = screenPoint.y - start.y
            guard dx * dx + dy * dy >= Self.movementThreshold * Self.movementThreshold else { return nil }
            return applyingManualMove(screenPoint: screenPoint, grabOffset: offset)
        case let .manual(offset, applied):
            guard !frameMoved(currentFrameOrigin, from: applied) else {
                mode = .native
                return nil
            }
            return applyingManualMove(screenPoint: screenPoint, grabOffset: offset)
        }
    }

    mutating func end() {
        mode = .idle
    }

    private func frameMoved(_ origin: NSPoint, from reference: NSPoint) -> Bool {
        abs(origin.x - reference.x) > Self.systemMoveTolerance
            || abs(origin.y - reference.y) > Self.systemMoveTolerance
    }

    private mutating func applyingManualMove(screenPoint: NSPoint, grabOffset: NSPoint) -> NSPoint {
        let target = NSPoint(x: screenPoint.x - grabOffset.x, y: screenPoint.y - grabOffset.y)
        mode = .manual(grabOffset: grabOffset, appliedOrigin: target)
        return target
    }
}

/// 可在背景上拖动的浮层窗口。
final class DraggablePanel: NSPanel {
    enum DragRegion {
        /// 不接管；只使用系统原生背景拖动。
        case none
        /// 整个窗口都可以拖动。
        case wholeWindow
        /// 只允许从 `WindowDragHandleView` 标记的区域拖动（用于带按钮的浮层）。
        case markedHandles
    }

    var dragRegion: DragRegion = .none {
        didSet { dragDecider.end() }
    }
    private var dragDecider = BackgroundDragDecider()

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            beginDragIfEligible(event)
            super.sendEvent(event)
        case .leftMouseDragged:
            if continueDrag() { return }
            super.sendEvent(event)
        case .leftMouseUp:
            let wasManual = dragDecider.isManual
            dragDecider.end()
            // 手动拖动已经移动了窗口，吞掉抬起事件，避免底下的控件把这次拖动当成点击。
            if wasManual { return }
            super.sendEvent(event)
        default:
            super.sendEvent(event)
        }
    }

    override func resignKey() {
        dragDecider.end()
        super.resignKey()
    }

    override func orderOut(_ sender: Any?) {
        dragDecider.end()
        super.orderOut(sender)
    }

    private func beginDragIfEligible(_ event: NSEvent) {
        dragDecider.end()
        guard let contentView else { return }
        switch dragRegion {
        case .none:
            return
        case .wholeWindow:
            break
        case .markedHandles:
            let point = contentView.convert(event.locationInWindow, from: nil)
            guard containsDragHandle(point, in: contentView) else { return }
        }
        dragDecider.begin(startScreenPoint: NSEvent.mouseLocation,
                          grabOffset: event.locationInWindow,
                          initialFrameOrigin: frame.origin)
    }

    private func continueDrag() -> Bool {
        guard NSEvent.pressedMouseButtons & 0x1 != 0 else {
            dragDecider.end()
            return false
        }
        guard let target = dragDecider.dragged(screenPoint: NSEvent.mouseLocation,
                                               currentFrameOrigin: frame.origin) else {
            return dragDecider.isManual
        }
        setFrameOrigin(target)
        return true
    }

    private func containsDragHandle(_ point: NSPoint, in contentView: NSView) -> Bool {
        var stack: [NSView] = [contentView]
        while let view = stack.popLast() {
            if view is WindowDragHandleView {
                let rect = view.convert(view.bounds, to: contentView)
                if rect.contains(point) { return true }
            }
            stack.append(contentsOf: view.subviews)
        }
        return false
    }
}

/// SwiftUI 里给浮层标题栏加的可拖动标记（不可见、不拦截点击）。
final class WindowDragHandleView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

struct WindowDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowDragHandleView { WindowDragHandleView() }
    func updateNSView(_ nsView: WindowDragHandleView, context: Context) {}
}

final class HUDController {
    private var panel: NSPanel?
    private var cancellables: Set<AnyCancellable> = []

    func attach(engine: Engine) {
        let host = NSHostingView(rootView: FloatingBallView(engine: engine, hudInput: engine.hudInput))
        // 188 面板 = 148 内容 + 四周 20pt 透明留白，避免按住时的光晕被窗口裁成方框。
        let p = DraggablePanel(contentRect: NSRect(x: 0, y: 0, width: 188, height: 188),
                               styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        p.dragRegion = .wholeWindow
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .statusBar
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.contentView = host
        if let screen = NSScreen.main {
            let vf = screen.visibleFrame
            // 保持原球体中心 (vf.maxX - 98, vf.minY + 98) 不变。
            p.setFrameOrigin(NSPoint(x: vf.maxX - 188 - 4, y: vf.minY + 4))
        }
        panel = p

        engine.$connected
            .combineLatest(engine.$showHUD, engine.$gameHolding)
            .receive(on: RunLoop.main)
            .sink { [weak self] connected, show, holding in
                guard let self, let p = self.panel else { return }
                if connected && show && !holding {
                    p.orderFrontRegardless()
                } else {
                    p.orderOut(nil)
                }
            }
            .store(in: &cancellables)
    }
}

/// 手柄功能键唤出的映射速查浮层：不抢前台、覆盖所有桌面，内容随当前配置实时更新。
struct KeymapOverlayView: View {
    @ObservedObject var engine: Engine

    private let accent = Color(red: 0.36, green: 0.92, blue: 0.78)
    private let dimmed = Color.white.opacity(0.26)

    private var columns: [GridItem] {
        [GridItem(.flexible(), spacing: 8),
         GridItem(.flexible(), spacing: 8),
         GridItem(.flexible(), spacing: 8)]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "gamecontroller.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(accent)
                    Text("按键映射")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.9))
                    Text("· \(engine.currentProfile.name)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.45))
                    Spacer(minLength: 0)
                }
                .background(WindowDragHandle())
                PressButton(title: "关闭") { engine.showKeymapOverlay = false }
            }

            HStack(spacing: 8) {
                if engine.mode == .rider {
                    shortcutHint("左摇杆", "前进 / 后退 / 转向")
                    shortcutHint("RT / LT", "加速 / 减速")
                } else {
                    shortcutHint("左摇杆", "移动鼠标")
                    shortcutHint("右摇杆", "滚动")
                }
                shortcutHint("长按 Home", "切换配置 / 收回网页")
                Spacer()
            }

            Divider().background(Color.white.opacity(0.08))

            ScrollView(showsIndicators: true) {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                    ForEach(engine.currentModeActions) { action in
                        let trigger = engine.trigger(for: action)
                        let bound = trigger.button != 0
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Text(trigger.label)
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(bound ? accent : dimmed)
                                    .lineLimit(1)
                                Text(action.shortcut)
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(dimmed)
                                    .lineLimit(1)
                            }
                            Text(action.title)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(bound ? Color.white.opacity(0.8) : dimmed)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.045)))
                    }
                }
            }
            .frame(maxHeight: .infinity)

            Text("再按一次功能键或点「关闭」收起 · 到控制面板「当前映射」可修改任意绑定")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(dimmed)
        }
        .padding(14)
        .frame(width: 760, height: 540)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color(red: 0.05, green: 0.06, blue: 0.08, opacity: 0.94))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.white.opacity(0.12)))
        )
    }

    private func shortcutHint(_ label: String, _ value: String) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.6))
            Text(value)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.35))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color.white.opacity(0.05)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.07)))
    }
}

/// 与悬浮球同样的非激活面板：显示时不改变前台应用，手柄仍可点击浮层上的关闭按钮。
final class KeymapPanelController {
    private var panel: NSPanel?
    private var cancellables: Set<AnyCancellable> = []

    func attach(engine: Engine) {
        let width: CGFloat = 760
        let height: CGFloat = 540
        let host = NSHostingView(rootView: KeymapOverlayView(engine: engine))
        let p = DraggablePanel(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                               styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        p.dragRegion = .markedHandles
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .statusBar
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.contentView = host
        if let screen = NSScreen.main {
            let vf = screen.visibleFrame
            p.setFrameOrigin(NSPoint(x: vf.midX - width / 2, y: vf.midY - height / 2))
        }
        panel = p

        engine.$showKeymapOverlay
            .combineLatest(engine.$enabled, engine.$gameHolding)
            .receive(on: RunLoop.main)
            .sink { [weak self] show, enabled, holding in
                guard let p = self?.panel else { return }
                if show && enabled && !holding {
                    p.orderFrontRegardless()
                } else {
                    p.orderOut(nil)
                }
            }
            .store(in: &cancellables)
    }
}

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    /// NSApplication.delegate 是弱引用，必须自己持有，避免启动后立刻释放。
    private static var retainedDelegate: AppDelegate?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        retainedDelegate = delegate
        app.delegate = delegate
        app.run()
    }

    let engine = Engine()
    private var window: NSWindow?
    private var statusItem: NSStatusItem?
    private var statusCancellables: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.regular)
        setupMainMenu()
        setupStatusItem()
        engine.startHUD()
        showMainWindow()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMainWindow() }
        return true
    }

    /// 本 App 用纯 AppKit 入口，自己补回标准主菜单（编辑/窗口快捷键依赖它）。
    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem(title: "手柄鼠标控制", action: nil, keyEquivalent: "")
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(NSMenuItem(title: "关于手柄鼠标控制",
                                   action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                                   keyEquivalent: ""))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "隐藏手柄鼠标控制",
                                   action: #selector(NSApplication.hide(_:)),
                                   keyEquivalent: "h"))
        let hideOthers = NSMenuItem(title: "隐藏其他",
                                    action: #selector(NSApplication.hideOtherApplications(_:)),
                                    keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(NSMenuItem(title: "显示全部",
                                   action: #selector(NSApplication.unhideAllApplications(_:)),
                                   keyEquivalent: ""))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "退出手柄鼠标控制",
                                   action: #selector(NSApplication.terminate(_:)),
                                   keyEquivalent: "q"))

        let editItem = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "编辑")
        editItem.submenu = editMenu
        editMenu.addItem(NSMenuItem(title: "撤销", action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)
        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(title: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))

        let windowItem = NSMenuItem(title: "窗口", action: nil, keyEquivalent: "")
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: "窗口")
        windowItem.submenu = windowMenu
        windowMenu.addItem(NSMenuItem(title: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowMenu.addItem(NSMenuItem(title: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""))
        windowMenu.addItem(.separator())
        let open = NSMenuItem(title: "打开控制面板", action: #selector(showMainWindow), keyEquivalent: "0")
        open.target = self
        windowMenu.addItem(open)
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let img = NSImage(systemSymbolName: "gamecontroller.fill", accessibilityDescription: "手柄鼠标控制")
            img?.isTemplate = true
            button.image = img
            button.imagePosition = .imageLeading
            button.title = " 手柄"
            button.toolTip = "手柄鼠标控制"
        }
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item

        engine.$connected.combineLatest(engine.$enabled, engine.$gameHolding)
            .receive(on: RunLoop.main)
            .sink { [weak self] connected, enabled, holding in
                guard let self, let button = self.statusItem?.button else { return }
                button.title = holding ? " 手柄 · 游戏直通"
                    : (enabled ? (connected ? " 手柄" : " 手柄 · 未连接") : " 手柄 · 已暂停")
            }
            .store(in: &statusCancellables)
    }

    @objc private func showMainWindow() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 680),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.minSize = NSSize(width: 900, height: 588)
            w.title = "手柄鼠标控制"
            w.isReleasedWhenClosed = false
            w.backgroundColor = NSColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 1)
            w.contentView = NSHostingView(rootView: RootView(engine: engine))
            w.center()
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func toggleEnabledAction() {
        engine.enabled.toggle()
        UserDefaults.standard.set(engine.enabled, forKey: "enabled")
        engine.lastActivity = Date()
    }

    @objc private func takeOverFromWebAction() {
        engine.takeOverFromWebPage()
    }

    @objc private func handBackToWebAction() {
        engine.handBackToWebPage()
    }

    @objc private func toggleHUDAction() {
        engine.showHUD.toggle()
        UserDefaults.standard.set(engine.showHUD, forKey: "showHUD")
    }

    @objc private func toggleKeymapAction() {
        engine.toggleKeymapOverlay()
    }

    @objc private func resetBatteryEstimateAction() {
        engine.resetBatteryEstimate()
    }

    @objc private func markDiagnosticAction() {
        engine.markDiagnostic(reason: "菜单标记")
    }

    @objc private func quitAction() {
        NSApp.terminate(nil)
    }

    @objc private func selectProfileAction(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { engine.setProfile(id) }
    }

    @objc private func toggleProfileEnabledAction(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        engine.setProfileEnabled(id, !engine.isProfileEnabled(id))
    }

    @objc private func toggleAutoSwitchAction() {
        engine.setAutoSwitch(!engine.autoSwitchProfiles)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let status = NSMenuItem(title: "\(engine.connected ? "已连接" : "未连接") · \(engine.currentProfile.name)\(engine.enabled ? "" : " · 已暂停")\(engine.gameHolding ? " · 游戏直通" : (engine.webOverride ? " · 已收回控制" : ""))",
                                action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)

        let enable = NSMenuItem(title: "启用控制", action: #selector(toggleEnabledAction), keyEquivalent: "")
        enable.target = self
        enable.state = engine.enabled ? .on : .off
        menu.addItem(enable)

        if engine.gameHolding, engine.enabled {
            let takeOver = NSMenuItem(title: "收回手柄控制（长按 Home）", action: #selector(takeOverFromWebAction), keyEquivalent: "")
            takeOver.target = self
            menu.addItem(takeOver)
        } else if engine.webOverride {
            let handBack = NSMenuItem(title: "交还网页（游戏直通）", action: #selector(handBackToWebAction), keyEquivalent: "")
            handBack.target = self
            menu.addItem(handBack)
        }

        let profileItem = NSMenuItem(title: "配置", action: nil, keyEquivalent: "")
        let profileMenu = NSMenu()
        for p in engine.enabledProfiles {
            let mi = NSMenuItem(title: p.name, action: #selector(selectProfileAction(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = p.id
            mi.state = engine.activeProfileID == p.id ? .on : .off
            profileMenu.addItem(mi)
        }
        profileItem.submenu = profileMenu
        menu.addItem(profileItem)

        let modeItem = NSMenuItem(title: "可切换模式", action: nil, keyEquivalent: "")
        let modeMenu = NSMenu()
        for p in engine.profiles {
            let mi = NSMenuItem(title: p.name, action: #selector(toggleProfileEnabledAction(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = p.id
            mi.state = engine.isProfileEnabled(p.id) ? .on : .off
            if p.id == ActionProfile.builtInID(.mouse) {
                mi.title = "\(p.name)（必选）"
                mi.isEnabled = false
            }
            modeMenu.addItem(mi)
        }
        modeItem.submenu = modeMenu
        menu.addItem(modeItem)

        let autoSwitch = NSMenuItem(title: "按应用自动切换配置", action: #selector(toggleAutoSwitchAction), keyEquivalent: "")
        autoSwitch.target = self
        autoSwitch.state = engine.autoSwitchProfiles ? .on : .off
        menu.addItem(autoSwitch)

        let hud = NSMenuItem(title: "悬浮球", action: #selector(toggleHUDAction), keyEquivalent: "")
        hud.target = self
        hud.state = engine.showHUD ? .on : .off
        menu.addItem(hud)

        let keymap = NSMenuItem(title: "按键映射速查", action: #selector(toggleKeymapAction), keyEquivalent: "")
        keymap.target = self
        keymap.state = engine.showKeymapOverlay ? .on : .off
        menu.addItem(keymap)

        let resetBattery = NSMenuItem(title: "充满时重置电量估算", action: #selector(resetBatteryEstimateAction), keyEquivalent: "")
        resetBattery.target = self
        menu.addItem(resetBattery)

        let mark = NSMenuItem(title: "记录掉线标记（⌃⌥⌘M）", action: #selector(markDiagnosticAction), keyEquivalent: "")
        mark.target = self
        menu.addItem(mark)

        menu.addItem(.separator())

        let open = NSMenuItem(title: "打开控制面板", action: #selector(showMainWindow), keyEquivalent: "")
        open.target = self
        menu.addItem(open)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "退出手柄鼠标控制", action: #selector(quitAction), keyEquivalent: "")
        quit.target = self
        menu.addItem(quit)
    }
}
