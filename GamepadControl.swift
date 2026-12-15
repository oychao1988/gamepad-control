import SwiftUI
import IOKit.hid
import ApplicationServices
import Carbon.HIToolbox
import AppKit
import Combine
import QuartzCore
import Network

// MARK: - 手柄状态

struct PadState: Equatable {
    var lx = 128, ly = 128
    var rx = 128, ry = 128
    var lt = 0, rt = 0
    var hat = 15
    var buttons: Set<Int> = []
}

struct LogLine: Identifiable {
    let id = UUID()
    let t: String
    let text: String
}

enum PadMode: Int, CaseIterable {
    case mouse = 0, browser, media

    var title: String {
        switch self {
        case .mouse: return "鼠标"
        case .browser: return "浏览器"
        case .media: return "媒体"
        }
    }
}

struct PadTrigger: Hashable, Codable {
    var mods: [Int] = []   // 修饰键（L3=14 / R3=15），空 = 单键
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
        case 14: return "L3"
        case 15: return "R3"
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
    case copy, paste, cut, undo, selectAll, save
    case spotlight, lockScreen, screenshot
    case prevApp, nextApp, inputSource, fullScreen
    case mission, spaceLeft, spaceRight, appWindows

    var title: String {
        switch self {
        case .copy: return "复制"
        case .paste: return "粘贴"
        case .cut: return "剪切"
        case .undo: return "撤销"
        case .selectAll: return "全选"
        case .save: return "保存"
        case .spotlight: return "聚焦搜索"
        case .lockScreen: return "锁屏"
        case .screenshot: return "截图（框选）"
        case .prevApp: return "上一应用"
        case .nextApp: return "下一应用"
        case .inputSource: return "切换输入法"
        case .fullScreen: return "全屏"
        case .mission: return "调度中心"
        case .spaceLeft: return "左移桌面"
        case .spaceRight: return "右移桌面"
        case .appWindows: return "应用窗口总览"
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
        case .spotlight: return "⌘Space"
        case .lockScreen: return "⌃⌘Q"
        case .screenshot: return "⌘⇧4"
        case .prevApp: return "⌘⇧Tab"
        case .nextApp: return "⌘Tab"
        case .inputSource: return "⌃Space"
        case .fullScreen: return "⌃⌘F"
        case .mission: return "系统"
        case .spaceLeft: return "⌃←"
        case .spaceRight: return "⌃→"
        case .appWindows: return "⌃↓"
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
        case .spotlight: return PadTrigger(mods: [14], button: 7)
        case .lockScreen: return PadTrigger(mods: [14], button: 8)
        case .screenshot: return PadTrigger(mods: [14], button: 13)
        case .prevApp: return PadTrigger(mods: [15], button: 7)
        case .nextApp: return PadTrigger(mods: [15], button: 8)
        case .inputSource: return PadTrigger(mods: [15], button: 11)
        case .fullScreen: return PadTrigger(mods: [15], button: 12)
        case .mission: return PadTrigger(mods: [15], button: 101)
        case .spaceLeft: return PadTrigger(mods: [15], button: 104)
        case .spaceRight: return PadTrigger(mods: [15], button: 102)
        case .appWindows: return PadTrigger(mods: [15], button: 103)
        }
    }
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

    private static func a(_ id: String, _ title: String, _ shortcut: String, _ kind: ActionKind, _ button: Int) -> ModeAction {
        ModeAction(id: id, title: title, shortcut: shortcut, kind: kind,
                   defaultTrigger: PadTrigger(layer: 0, button: button))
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
                a("pageUp", "PageUp", "L3 键", .key(116, []), 14),
                a("pageDown", "PageDown", "R3 键", .key(121, []), 15),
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
                a("prevStick", "上一曲", "L3 键", .media(18), 14),
                a("nextStick", "下一曲", "R3 键", .media(17), 15),
                a("dUp", "方向上", "音量+", .media(0), dirUp),
                a("dDown", "方向下", "音量−", .media(1), dirDown),
                a("dLeft", "方向左", "上一曲", .media(18), dirLeft),
                a("dRight", "方向右", "下一曲", .media(17), dirRight),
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
        ModeActions.actions(for: mode) + systemActions
    }
}

struct StoredTrigger: Codable {
    var mods: [Int]
    var button: Int
}

enum CaptureTarget: Equatable {
    case mode(PadMode, String)
}

// MARK: - 网页直通

/// 恒大之家页面在前台时会通过隐藏 iframe 定时访问本机 52839 端口。
/// 收到 /game/on 后的几秒内暂停所有键鼠输出，把按键交还给网页自己的游戏手柄逻辑；
/// 页面切到后台或发送 /game/off 后自动恢复。不需要用户手动暂停。
final class GameBridge {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "local.oychao.gamepad.bridge", qos: .utility)
    private var leaseUntil = Date.distantPast
    private var listener: NWListener?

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
            let path = line.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            if path.hasPrefix("/game/off") {
                self.clearLease()
            } else if path.hasPrefix("/game/on") {
                self.extendLease()
            }
            let body = self.active() ? "1" : "0"
            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n"
                + "Content-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                + body
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    private func extendLease() {
        lock.lock()
        leaseUntil = Date().addingTimeInterval(4)
        lock.unlock()
    }

    private func clearLease() {
        lock.lock()
        leaseUntil = .distantPast
        lock.unlock()
    }

    func active() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return leaseUntil > Date()
    }
}

// MARK: - 引擎

final class Engine: ObservableObject {
    @Published var connected = false
    @Published var trusted = AXIsProcessTrusted()
    @Published var enabled = true
    @Published var gameHolding = false
    @Published var speed = 16.0
    @Published var scrollSpeed = 12.0
    @Published var deadzone = 0.15
    @Published var slowScale = 0.35
    @Published var fastScale = 1.8
    @Published var mode: PadMode = .mouse
    @Published var showHUD = true
    @Published var lastAction = "—"
    @Published var lastActivity = Date()
    // 测试器数据
    @Published var deviceName = "未检测到手柄"
    @Published var transport = "—"
    @Published var snapshot = PadState()
    @Published var rawBytes: [UInt8] = []
    @Published var reportRate = 0
    @Published var eventLog: [LogLine] = []
    private var hud: HUDController?

    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    private let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    private var device: IOHIDDevice?
    private var hidThread: Thread?
    private var latest: [UInt8] = []      // 由 stateLock 保护
    private let stateLock = NSLock()
    private let tickQueue = DispatchQueue(label: "local.oychao.gamepad.tick", qos: .userInteractive)

    private var timer: DispatchSourceTimer?
    private let gameBridge = GameBridge()
    private var gameBridgeHeld = false
    private var prevButtons: Set<Int> = []
    private var prevHat = 15
    private var lastLeftClick = Date.distantPast
    private var lastCheck = Date()
    private var homeDownAt: Date?
    private var homeLongFired = false
    private var lastReport: [UInt8] = []
    private var lastActivityPosted = Date.distantPast
    private var frameCount = 0
    private var rateWindowStart = Date()
    private var prevUiSnap = PadState()
    private var lastUiPublish = Date.distantPast
    private let clockText: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()
    private var lastTick = CACurrentMediaTime()
    private var smoothVX = 0.0
    private var smoothVY = 0.0
    private var virtualCursor: CGPoint?
    private var leftHeld = false
    private var rightHeld = false
    private var centerHeld = false
    private var mouseDownAt = Date.distantPast
    private var lastPostedAction = ""
    private var lastModeSeen: PadMode = .mouse
    @Published var capturing: CaptureTarget?
    @Published var modeBindings: [PadMode: [String: PadTrigger]] = [:]
    private var modeActionMap: [PadMode: [PadTrigger: ModeAction]] = [:]
    private var activeModeActions: [Int: ModeAction] = [:]
    private var slowHeld = false
    private var fastHeld = false
    private var prevDirs: Set<Int> = []
    private var capturedMods: Set<Int> = []
    private var captureLocked = false
    private var layerDownAt: [Int: Date] = [:]
    private var layerUsed: Set<Int> = []
    private var r3PageDir = 0
    private var r3LastPage = Date.distantPast
    private var homeConsumed = false

    private let src = CGEventSource(stateID: .hidSystemState)

    init() {
        let d = UserDefaults.standard
        if let v = d.object(forKey: "enabled") as? Bool { enabled = v }
        if let v = d.object(forKey: "speed") as? Double { speed = v }
        if let v = d.object(forKey: "scrollSpeed") as? Double { scrollSpeed = v }
        if let v = d.object(forKey: "deadzone") as? Double { deadzone = v }
        if let v = d.object(forKey: "slowScale") as? Double { slowScale = v }
        if let v = d.object(forKey: "fastScale") as? Double { fastScale = v }
        if let v = d.object(forKey: "mode") as? Int, let m = PadMode(rawValue: v) { mode = m }
        if let v = d.object(forKey: "showHUD") as? Bool { showHUD = v }
        for m in PadMode.allCases {
            var dict: [String: PadTrigger] = [:]
            for a in AllActions.actions(for: m) { dict[a.id] = a.defaultTrigger }
            modeBindings[m] = dict
        }
        if let data = d.string(forKey: "modeBindings2")?.data(using: .utf8),
           let stored = try? JSONDecoder().decode([String: [String: StoredTrigger]].self, from: data) {
            for (modeKey, entries) in stored {
                guard let raw = Int(modeKey), let m = PadMode(rawValue: raw),
                      var dict = modeBindings[m] else { continue }
                for (id, st) in entries where dict[id] != nil {
                    dict[id] = PadTrigger(mods: st.mods, button: st.button)
                }
                modeBindings[m] = dict
            }
        } else {
            // 迁移旧版：layerBindings（系统动作，三模式通用）与 modeBindings（模式动作）
            if let stored = d.dictionary(forKey: "layerBindings") as? [String: [Int]] {
                for (k, pair) in stored where pair.count == 2 {
                    if let a = LayerAction(rawValue: k) {
                        let t = PadTrigger(layer: pair[0], button: pair[1])
                        for m in PadMode.allCases { modeBindings[m]?["sys." + a.rawValue] = t }
                    }
                }
            }
            if let stored = d.dictionary(forKey: "modeBindings") as? [String: [String: [Int]]] {
                for (modeKey, entries) in stored {
                    guard let raw = Int(modeKey), let m = PadMode(rawValue: raw),
                          var dict = modeBindings[m] else { continue }
                    for (id, pair) in entries where pair.count == 2 && dict[id] != nil {
                        dict[id] = PadTrigger(layer: pair[0], button: pair[1])
                    }
                    modeBindings[m] = dict
                }
            }
        }
        // 旧版本可能把 LT/RT 记成 9/10：统一成 30/31，并解决由此产生的重复绑定。
        for m in PadMode.allCases {
            guard var dict = modeBindings[m] else { continue }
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
                    if let d = defs[loser], !used.contains(d), d != t { cand = d }
                    if cand == nil, let wd = defs[winner], !used.contains(wd) { cand = wd }
                    if let c = cand { dict[loser] = c; used.insert(c) }
                }
            }
            modeBindings[m] = dict
        }
        rebuildModeActionMap()
        saveModeBindings()

        NotificationCenter.default.addObserver(self, selector: #selector(toggle), name: .toggleControl, object: nil)
        startHID()
        startTimer()
        setupHotKey()
    }

    @objc private func toggle() {
        enabled.toggle()
        UserDefaults.standard.set(enabled, forKey: "enabled")
        lastActivity = Date()
    }

    func setMode(_ m: PadMode) {
        guard m != mode else { return }
        if capturing != nil { cancelCapture() }
        mode = m
        UserDefaults.standard.set(m.rawValue, forKey: "mode")
        lastAction = "模式：\(m.title)"
        lastActivity = Date()
    }

    func cycleMode() {
        let all = PadMode.allCases
        let next = all[((all.firstIndex(of: mode) ?? 0) + 1) % all.count]
        setMode(next)
    }

    // MARK: 键位绑定

    var currentModeActions: [ModeAction] {
        AllActions.actions(for: mode)
    }

    func modeTrigger(for action: ModeAction) -> PadTrigger {
        modeBindings[mode]?[action.id] ?? action.defaultTrigger
    }

    private func rebuildModeActionMap() {
        var map: [PadMode: [PadTrigger: ModeAction]] = [:]
        for m in PadMode.allCases {
            var mm: [PadTrigger: ModeAction] = [:]
            for a in AllActions.actions(for: m) {
                let t = modeBindings[m]?[a.id] ?? a.defaultTrigger
                mm[t] = a
            }
            map[m] = mm
        }
        modeActionMap = map
    }

    private func saveModeBindings() {
        var raw: [String: [String: StoredTrigger]] = [:]
        for (m, dict) in modeBindings {
            var entries: [String: StoredTrigger] = [:]
            for (id, t) in dict { entries[id] = StoredTrigger(mods: t.mods, button: t.button) }
            raw[String(m.rawValue)] = entries
        }
        if let data = try? JSONEncoder().encode(raw), let str = String(data: data, encoding: .utf8) {
            UserDefaults.standard.set(str, forKey: "modeBindings2")
        }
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

    func resetAllBindings() {
        cancelCapture()
        for m in PadMode.allCases {
            var dict: [String: PadTrigger] = [:]
            for a in AllActions.actions(for: m) { dict[a.id] = a.defaultTrigger }
            modeBindings[m] = dict
        }
        rebuildModeActionMap()
        saveModeBindings()
        releaseAllHeld()
        lastActivity = Date()
    }

    private func commitCapture(_ target: CaptureTarget, _ trigger: PadTrigger) {
        let trigger = trigger.normalized
        captureLocked = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch target {
            case .mode(let m, let id):
                guard var dict = self.modeBindings[m], let old = dict[id] else { return }
                if let other = dict.first(where: { $0.value == trigger && $0.key != id })?.key {
                    dict[other] = old
                }
                dict[id] = trigger
                self.modeBindings[m] = dict
                self.rebuildModeActionMap()
                self.saveModeBindings()
            }
            self.releaseAllHeld()
            self.capturing = nil
            self.capturedMods = []
            self.captureLocked = false
            self.lastActivity = Date()
        }
    }

    /// 在 tickQueue 上调用：读取下一个按键作为新触发器（单键，或按住 L3 / R3 再加一个键的组合）。
    private func handleCapture(_ s: PadState) {
        guard let target = capturing else { return }
        let added = s.buttons.subtracting(prevButtons)
        let removed = prevButtons.subtracting(s.buttons)
        let hatChanged = s.hat != prevHat
        for m in [14, 15] where added.contains(m) { capturedMods.insert(m) }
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

    // MARK: 输入

    private func startHID() {
        // HID 回调放在独立线程的 RunLoop 上：主线程进入 AppKit 的模态跟踪
        // 循环（例如点击/拖动 Slider 时的 NSEventTrackingRunLoopMode）时，
        // 主 RunLoop 的 defaultMode 回调不再触发，手柄会像是失效。
        let t = Thread { [weak self] in
            guard let self else { return }
            let gamepad: [String: Any] = [
                kIOHIDDeviceUsagePageKey as String: 1,
                kIOHIDDeviceUsageKey as String: 5,
            ]
            IOHIDManagerSetDeviceMatchingMultiple(self.manager, [gamepad] as CFArray)
            IOHIDManagerRegisterDeviceMatchingCallback(self.manager, { ctx, _, _, dev in
                guard let ctx else { return }
                Unmanaged<Engine>.fromOpaque(ctx).takeUnretainedValue().attach(dev)
            }, Unmanaged.passUnretained(self).toOpaque())
            IOHIDManagerRegisterDeviceRemovalCallback(self.manager, { ctx, _, _, dev in
                guard let ctx else { return }
                Unmanaged<Engine>.fromOpaque(ctx).takeUnretainedValue().detach(dev)
            }, Unmanaged.passUnretained(self).toOpaque())
            IOHIDManagerScheduleWithRunLoop(self.manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerOpen(self.manager, IOOptionBits(kIOHIDOptionsTypeNone))
            CFRunLoopRun()
        }
        t.name = "gamepad-hid"
        t.qualityOfService = .userInteractive
        hidThread = t
        t.start()
    }

    private func attach(_ dev: IOHIDDevice) {
        device = dev
        IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDDeviceRegisterInputReportCallback(dev, buf, 64, { ctx, _, _, _, _, report, len in
            guard let ctx else { return }
            Unmanaged<Engine>.fromOpaque(ctx).takeUnretainedValue().ingest(report, len)
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        let product = IOHIDDeviceGetProperty(dev, kIOHIDProductKey as CFString) as? String ?? "手柄"
        let bus = IOHIDDeviceGetProperty(dev, kIOHIDTransportKey as CFString) as? String ?? "—"
        let vid = IOHIDDeviceGetProperty(dev, kIOHIDVendorIDKey as CFString) as? Int ?? 0
        let pid = IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? Int ?? 0
        let name = String(format: "%@  %04X:%04X", product, vid, pid)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.connected = true
            self.deviceName = name
            self.transport = bus
            self.eventLog.insert(LogLine(t: self.clockText.string(from: Date()), text: "已连接 · \(product)"), at: 0)
            if self.eventLog.count > 30 { self.eventLog.removeLast(self.eventLog.count - 30) }
        }
    }

    private func detach(_ dev: IOHIDDevice) {
        guard device == dev else { return }
        device = nil
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.connected = false
            self.deviceName = "未检测到手柄"
            self.transport = "—"
            self.snapshot = PadState()
            self.rawBytes = []
            self.eventLog.insert(LogLine(t: self.clockText.string(from: Date()), text: "已断开"), at: 0)
            if self.eventLog.count > 30 { self.eventLog.removeLast(self.eventLog.count - 30) }
        }
        prevButtons = []
        prevHat = 15
    }



    private func ingest(_ p: UnsafeMutablePointer<UInt8>, _ len: CFIndex) {
        var a = [UInt8](repeating: 0, count: max(len, 0))
        for i in 0..<a.count { a[i] = p[i] }
        stateLock.lock()
        latest = a
        frameCount += 1
        stateLock.unlock()
        if a != lastReport {
            lastReport = a
            // ingest 现在跑在 HID 线程上，UI 状态一律回主线程更新；0.05s 节流。
            let now = Date()
            if now.timeIntervalSince(lastActivityPosted) > 0.05 {
                lastActivityPosted = now
                DispatchQueue.main.async { [weak self] in self?.lastActivity = now }
            }
        }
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
            DispatchQueue.main.async { [weak self] in self?.reportRate = r }
        }
        var snap = raw
        snap.buttons.remove(30)
        snap.buttons.remove(31)
        if snap != prevUiSnap {
            var logs: [String] = []
            for n in snap.buttons.subtracting(prevUiSnap.buttons).sorted() { logs.append("btn \(n)  ↓") }
            for n in prevUiSnap.buttons.subtracting(snap.buttons).sorted() { logs.append("btn \(n)  ↑") }
            if snap.hat != prevUiSnap.hat { logs.append("hat " + (snap.hat == 15 ? "—" : "\(snap.hat)")) }
            prevUiSnap = snap
            let stamp = clockText.string(from: Date())
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.snapshot = snap
                for line in logs {
                    self.eventLog.insert(LogLine(t: stamp, text: line), at: 0)
                }
                if self.eventLog.count > 30 { self.eventLog.removeLast(self.eventLog.count - 30) }
            }
        }
        if now.timeIntervalSince(lastUiPublish) >= 0.033 {
            lastUiPublish = now
            stateLock.lock()
            let b = latest
            stateLock.unlock()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.rawBytes != b { self.rawBytes = b }
            }
        }
    }

    private func action(_ s: String) {
        guard s != lastPostedAction else { return }
        lastPostedAction = s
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
        var s = PadState()
        stateLock.lock()
        let b = latest
        stateLock.unlock()
        guard b.count >= 11 else { return s }
        s.lx = Int(b[5]); s.ly = Int(b[6])
        s.rx = Int(b[7]); s.ry = Int(b[8])
        s.lt = Int(b[9]); s.rt = Int(b[10])
        let h = Int(b[2] & 0x0F)
        s.hat = h <= 7 ? h : 15
        for n in 1...8 where (b[3] >> (n - 1)) & 1 == 1 { s.buttons.insert(n) }
        for n in 9...15 where (b[4] >> (n - 9)) & 1 == 1 { s.buttons.insert(n) }
        if s.lt > 60 { s.buttons.insert(30) }
        if s.rt > 60 { s.buttons.insert(31) }
        return s
    }

    private func tick() {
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

        let s = state()
        publishTester(s, now: now)
        let homeDown = s.buttons.contains(13)

        // 网页（恒大之家探索模式等）正在前台使用时，暂停所有键鼠输出。
        // 先释放已经按住的鼠标键/键盘键，再把当前按键状态同步给边沿检测，
        // 这样网页切走时不会把仍按着的键误判成一次新按下。
        let holding = gameBridge.active()
        if holding != gameBridgeHeld {
            gameBridgeHeld = holding
            releaseAllHeld()
            if holding, capturing != nil {
                DispatchQueue.main.async { [weak self] in self?.cancelCapture() }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.gameHolding != holding else { return }
                self.gameHolding = holding
                self.lastActivity = Date()
            }
        }
        if holding {
            prevButtons = s.buttons
            prevHat = s.hat
            prevDirs = hatDirections(s.hat)
            homeDownAt = nil
            homeLongFired = false
            homeConsumed = false
            return
        }

        // 控制已暂停：长按 Home 1.2 秒可重新启用（避免误点面板后只能用真鼠标）
        if !enabled {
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

        // 模式切换时把按着的按键弹起来，避免卡在按下状态
        if mode != lastModeSeen {
            lastModeSeen = mode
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
            // 不把 L3/R3 的松开当成单击动作。
            for b in capRemoved where activeModeActions[b] != nil { release(b) }
            prevHat = s.hat
            prevDirs = hatDirections(s.hat)
            homeDownAt = nil
            homeLongFired = false
        } else {
            captureLocked = false
        }

        let layerKey = s.buttons.contains(14) ? 14 : (s.buttons.contains(15) ? 15 : 0)
        if layerKey == 15 {
            r3Stick(s)
        } else if layerKey == 14 {
            // L3 层：左摇杆照常移动光标，右摇杆横向滚动
            moveMouse(s, horizontalOnly: true)
        } else {
            // 任何模式都保留光标移动（模式只换按键映射），右摇杆滚动
            moveMouse(s)
        }

        // 捕获期间不触发普通按键，等绑定完成（或取消）后恢复
        if isCapturing { return }

        // 按钮边沿
        let added = s.buttons.subtracting(prevButtons)
        let removed = prevButtons.subtracting(s.buttons)
        prevButtons = s.buttons
        for b in added { press(b, layerKey: layerKey, now: now) }
        for b in removed { release(b) }

        // Home：短按执行绑定的动作（默认调度中心），长按 0.7 秒切换模式
        if homeDown {
            if layerKey == 0, !homeConsumed {
                if homeDownAt == nil { homeDownAt = now }
                if let t = homeDownAt, !homeLongFired, now.timeIntervalSince(t) > 0.7 {
                    homeLongFired = true
                    DispatchQueue.main.async { [weak self] in self?.cycleMode() }
                }
            }
        } else {
            if !homeConsumed, layerKey == 0, let t = homeDownAt, !homeLongFired, now.timeIntervalSince(t) <= 0.7,
               let a = modeActionMap[mode]?[PadTrigger(mods: [], button: 13)] {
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
                if !mods.isEmpty, modeActionMap[mode]?[PadTrigger(mods: mods, button: d)] != nil {
                    layerUsed.insert(layerKey)
                    pressTrigger(PadTrigger(mods: mods, button: d))
                } else {
                    pressTrigger(PadTrigger(mods: [], button: d))
                }
            }
            for d in removedDirs { releaseTrigger(PadTrigger(mods: [], button: d)) }
        }
    }

    private func moveMouse(_ s: PadState, horizontalOnly: Bool = false) {
        let now = CACurrentMediaTime()
        let dt = min(max(now - lastTick, 0.001), 0.05)
        lastTick = now
        let frame = dt / 0.016   // speed 仍按「每 16ms 的像素数」

        var vx = norm(s.lx), vy = norm(s.ly)
        let clicking = leftHeld || rightHeld || centerHeld
        if clicking {
            // 点按钮时摇杆常还有一点余量，小幅偏转不移动光标，避免点空
            if abs(vx) < 0.3 { vx = 0 }
            if abs(vy) < 0.3 { vy = 0 }
        }
        // 平滑掉 8 位摇杆逐格跳变；回中时快速归零，避免滑行
        smoothVX += (vx - smoothVX) * (vx == 0 ? 0.8 : 0.55)
        smoothVY += (vy - smoothVY) * (vy == 0 ? 0.8 : 0.55)

        // 刚按下的 120ms 内先稳住光标（推杆拖动时仍会移动），保证短按是一次点击
        let clickLock = clicking && Date().timeIntervalSince(mouseDownAt) < 0.12
        if !clickLock && (abs(smoothVX) > 0.004 || abs(smoothVY) > 0.004) {
            var mult = 1.0
            if slowHeld { mult *= slowScale }
            if fastHeld { mult *= fastScale }
            // 中段更线性，手感更顺；满推仍到 1
            let curve = { (v: Double) in v * (0.4 + 0.6 * abs(v)) }
            let cur = CGEvent(source: nil)?.location ?? .zero
            var p = virtualCursor ?? cur
            if hypot(p.x - cur.x, p.y - cur.y) > 4 { p = cur }   // 真鼠标动过就重新同步
            let dx = curve(smoothVX) * speed * mult * frame
            let dy = curve(smoothVY) * speed * mult * frame
            p.x += CGFloat(dx)
            p.y += CGFloat(dy)
            virtualCursor = p

            let type: CGEventType
            let button: CGMouseButton
            if leftHeld { type = .leftMouseDragged; button = .left }
            else if rightHeld { type = .rightMouseDragged; button = .right }
            else if centerHeld { type = .otherMouseDragged; button = .center }
            else { type = .mouseMoved; button = .left }

            let e = CGEvent(mouseEventSource: src, mouseType: type,
                            mouseCursorPosition: p, mouseButton: button)
            e?.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
            e?.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
            if leftHeld || rightHeld || centerHeld {
                e?.setIntegerValueField(.mouseEventClickState, value: 1)
            }
            e?.post(tap: .cghidEventTap)
            action(leftHeld || rightHeld || centerHeld ? "拖动"
                   : (mult < 1 ? "精准移动" : (mult > 1 ? "快速移动" : "移动")))
        } else if leftHeld || rightHeld || centerHeld {
            // 按住不动时仍保持拖动事件流（有些应用需要）
            let p = CGEvent(source: nil)?.location ?? .zero
            virtualCursor = p
            let type: CGEventType = leftHeld ? .leftMouseDragged : (rightHeld ? .rightMouseDragged : .otherMouseDragged)
            let button: CGMouseButton = leftHeld ? .left : (rightHeld ? .right : .center)
            let e = CGEvent(mouseEventSource: src, mouseType: type,
                            mouseCursorPosition: p, mouseButton: button)
            e?.post(tap: .cghidEventTap)
            action("拖动")
        }

        // 滚动：右摇杆，向上 = 内容向上滚
        let sy = horizontalOnly ? 0.0 : norm(256 - s.ry), sx = norm(s.rx)
        if sy != 0 || sx != 0 {
            let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2,
                            wheel1: Int32(sy * scrollSpeed),
                            wheel2: Int32(sx * scrollSpeed),
                            wheel3: 0)
            e?.post(tap: .cghidEventTap)
            action("滚动")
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

    private func mouseDown(_ b: CGMouseButton, _ t: CGEventType) {
        let p = CGEvent(source: nil)?.location ?? .zero
        virtualCursor = p
        mouseDownAt = Date()
        switch b {
        case .left: leftHeld = true
        case .right: rightHeld = true
        default: centerHeld = true
        }
        // 先发一个 mouseMoved 更新 hover/hit-test，否则 App 自己合成的 mouseDown 会被系统忽略
        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(8_000)
        let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: b)
        e?.post(tap: .cghidEventTap)
    }

    private func mouseUp(_ b: CGMouseButton, _ t: CGEventType) {
        let p = CGEvent(source: nil)?.location ?? .zero
        virtualCursor = p
        switch b {
        case .left: leftHeld = false
        case .right: rightHeld = false
        default: centerHeld = false
        }
        let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: b)
        e?.post(tap: .cghidEventTap)
    }

    /// 把所有仍按着的鼠标键弹起来（暂停、断连、切换模式时调用）
    private func releaseAllHeld() {
        if leftHeld { mouseUp(.left, .leftMouseUp) }
        if rightHeld { mouseUp(.right, .rightMouseUp) }
        if centerHeld { mouseUp(.center, .otherMouseUp) }
        activeModeActions.removeAll()
        slowHeld = false
        fastHeld = false
    }

    private func leftDown() {
        let p = CGEvent(source: nil)?.location ?? .zero
        virtualCursor = p
        mouseDownAt = Date()
        leftHeld = true
        // 先发一个 mouseMoved 更新 hover/hit-test，否则 App 自己合成的点击不会触发按钮
        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(8_000)
        let e = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)
        let now = Date()
        let state: Int64 = now.timeIntervalSince(lastLeftClick) < 0.35 ? 2 : 1
        e?.setIntegerValueField(.mouseEventClickState, value: state)
        lastLeftClick = now
        e?.post(tap: .cghidEventTap)
    }

    private func press(_ b: Int, layerKey: Int, now: Date) {
        if b == 14 || b == 15 {
            layerDownAt[b] = now
            layerUsed.remove(b)
            return
        }
        let mods = layerKey != 0 ? [layerKey] : []
        if b == 13 {
            if !mods.isEmpty {
                homeConsumed = true
                if modeActionMap[mode]?[PadTrigger(mods: mods, button: 13)] != nil {
                    layerUsed.insert(layerKey)
                    pressTrigger(PadTrigger(mods: mods, button: 13))
                }
            }
            // 单独按 Home：松开时短按触发；按住 0.7 秒切换模式
            return
        }
        if mods.isEmpty {
            pressTrigger(PadTrigger(mods: [], button: b))
        } else if modeActionMap[mode]?[PadTrigger(mods: mods, button: b)] != nil {
            layerUsed.insert(layerKey)
            pressTrigger(PadTrigger(mods: mods, button: b))
        } else {
            pressTrigger(PadTrigger(mods: [], button: b))
        }
    }

    private func release(_ b: Int) {
        if b == 14 || b == 15 {
            let used = layerUsed.contains(b)
            layerUsed.remove(b)
            layerDownAt[b] = nil
            if !used, let a = modeActionMap[mode]?[PadTrigger(mods: [], button: b)] {
                performTap(a)
            }
            return
        }
        if let a = activeModeActions.removeValue(forKey: b) {
            performMode(a, down: false)
        }
    }

    private func pressTrigger(_ t: PadTrigger) {
        guard let a = modeActionMap[mode]?[t] else { return }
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
            if down { perform(a) }
        case .hold(let code, let flags):
            if down { holdKeyDown(code, flags); action(act.title) } else { holdKeyUp(code, flags) }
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
        case .spotlight: key(49, flags: .maskCommand); action("聚焦搜索")
        case .lockScreen: osaKey(12, ["control", "command"]); action("锁屏")
        case .screenshot: osaKey(21, ["command", "shift"]); action("截图")
        case .prevApp: key(48, flags: [.maskCommand, .maskShift]); action("上一应用")
        case .nextApp: key(48, flags: .maskCommand); action("下一应用")
        case .inputSource: osaKey(49, ["control"]); action("切换输入法")
        case .fullScreen: osaKey(3, ["control", "command"]); action("全屏")
        case .mission: toggleMissionControl(); action("调度中心")
        case .spaceLeft: osaKey(123, ["control"]); action("左移桌面")
        case .spaceRight: osaKey(124, ["control"]); action("右移桌面")
        case .appWindows: osaKey(125, ["control"]); action("应用窗口")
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
        let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)
        down?.flags = flags
        down?.post(tap: .cghidEventTap)
        let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
        up?.flags = flags
        up?.post(tap: .cghidEventTap)
    }

    private func mediaKey(_ k: Int32) {
        for down in [true, false] {
            let data1 = Int((k << 16) | ((down ? 0xA00 : 0xB00) << 8))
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
            }
            return noErr
        }, 1, &type, nil, nil)
        let id = EventHotKeyID(signature: OSType(0x47504354), id: 1)
        RegisterEventHotKey(UInt32(kVK_ANSI_G), UInt32(cmdKey | controlKey | optionKey),
                            id, GetApplicationEventTarget(), 0, nil)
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
    }
}

extension Notification.Name {
    static let toggleControl = Notification.Name("toggleControl")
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

private struct ModeSegment: View {
    let current: PadMode
    let select: (PadMode) -> Void
    @State private var pressedMode: PadMode?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(PadMode.allCases, id: \.self) { m in
                Text(m.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(m == current ? Color.white : Color.white.opacity(0.5))
                    .frame(maxWidth: .infinity)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(m == current ? Color.white.opacity(0.14) : Color.clear)
                    )
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in
                                if pressedMode != m { pressedMode = m; select(m) }
                            }
                            .onEnded { _ in pressedMode = nil }
                    )
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.05)))
    }
}

struct ControlPanelView: View {
    @ObservedObject var engine: Engine

    private var stickRows: [(String, String)] {
        [("左摇杆", "移动鼠标"), ("右摇杆", "滚动")]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            // 开关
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

            // 模式
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("控制模式")
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(1.2)
                        .foregroundStyle(Color.white.opacity(0.38))
                    Spacer()
                    PressToggle(title: "悬浮球", isOn: engine.showHUD, compact: true) {
                        engine.showHUD.toggle()
                        UserDefaults.standard.set(engine.showHUD, forKey: "showHUD")
                    }
                }
                ModeSegment(current: engine.mode) { engine.setMode($0) }
                Text("长按 Home 0.7 秒切换模式 · 暂停时长按 1.2 秒恢复")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.3))
            }
            .padding(12)
            .background(panel())

            // 参数
            if engine.mode != .media {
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
                }
                .padding(12)
                .background(panel())
            }

            // 映射
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("当前映射 · \(engine.mode.title)")
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(1.2)
                        .foregroundStyle(Color.white.opacity(0.38))
                    Spacer()
                    PressButton(title: "恢复默认") { engine.resetAllBindings() }
                }
                ScrollView {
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
                                       trigger: engine.modeTrigger(for: action),
                                       target: .mode(engine.mode, action.id))
                        }
                    }
                }
                .frame(minHeight: 160, maxHeight: .infinity)
                Text("点「修改」后按下手柄按键即可更换；可直接按单键，或先按住 L3 / R3 再按另一个键作为组合键；冲突自动交换")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.28))
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(panel())

            if !engine.trusted {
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
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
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
                Text(engine.gameHolding ? "游戏直通" : (engine.enabled ? "运行中 · \(engine.mode.title)" : "已暂停"))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.4))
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
                    ScrollView { TesterView(engine: engine) }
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
        14: "L3", 15: "R3", 3: "?", 6: "?",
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
                Text("\(engine.reportRate) Hz")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.55))
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.05)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.07)))
            }

            HStack(alignment: .top, spacing: 12) {
                VStack(spacing: 12) {
                    TCard(title: "左摇杆") { TStick(x: engine.snapshot.lx, y: engine.snapshot.ly) }
                    TCard(title: "右摇杆") { TStick(x: engine.snapshot.rx, y: engine.snapshot.ry) }
                }
                .frame(width: 172)
                VStack(spacing: 12) {
                    TCard(title: "十字键") { TDPad(hat: engine.snapshot.hat) }
                    TCard(title: "扳机") { TTriggers(lt: engine.snapshot.lt, rt: engine.snapshot.rt) }
                }
                .frame(width: 170)
                VStack(spacing: 12) {
                    TCard(title: "按键 1–15") { TButtonGrid(pressed: engine.snapshot.buttons) }
                    TCard(title: "原始报文") { TRawHex(bytes: engine.rawBytes) }
                    TCard(title: "事件") { TEventLog(lines: engine.eventLog) }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(16)
    }
}

// MARK: - 悬浮球

struct FloatingBallView: View {
    @ObservedObject var engine: Engine
    @State private var spin = false
    @State private var orbit = false
    @State private var breathe = false
    @State private var pulse = false
    @State private var hovered = false

    private var accent: Color {
        switch engine.mode {
        case .mouse: return Color(red: 0.30, green: 0.95, blue: 0.84)
        case .browser: return Color(red: 0.44, green: 0.72, blue: 1.0)
        case .media: return Color(red: 1.0, green: 0.68, blue: 0.34)
        }
    }

    private var accent2: Color {
        switch engine.mode {
        case .mouse: return Color(red: 0.16, green: 0.55, blue: 0.95)
        case .browser: return Color(red: 0.66, green: 0.42, blue: 1.0)
        case .media: return Color(red: 1.0, green: 0.36, blue: 0.58)
        }
    }

    private var icon: String {
        switch engine.mode {
        case .mouse: return "cursorarrow"
        case .browser: return "globe"
        case .media: return "music.note"
        }
    }

    private var actionText: String {
        if engine.gameHolding { return "游戏直通" }
        if !engine.enabled { return "已暂停 · 长按 Home 恢复" }
        return engine.lastAction == "—" ? "待机" : engine.lastAction
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { ctx in
            let idle = ctx.date.timeIntervalSince(engine.lastActivity) > 5 && !hovered
            orb
                .opacity(idle ? 0.35 : 1.0)
                .scaleEffect(idle ? 0.95 : 1.0)
                .animation(.easeInOut(duration: 1.4), value: idle)
                .onHover { hovered = $0 }
        }
        .onAppear {
            spin = true
            orbit = true
            breathe = true
        }
        .onChange(of: engine.lastAction) { _, _ in
            pulse = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                pulse = false
            }
        }
    }

    private var orb: some View {
        ZStack {
            // 深色玻璃底
            Circle().fill(
                LinearGradient(
                    colors: [Color(red: 0.14, green: 0.16, blue: 0.22),
                             Color(red: 0.045, green: 0.05, blue: 0.075)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            // 边缘暗角
            Circle().fill(
                RadialGradient(
                    colors: [Color.clear, Color.black.opacity(0.55)],
                    center: .center, startRadius: 34, endRadius: 74)
            )

            // 内核极光
            Circle()
                .fill(accent.opacity(0.30))
                .frame(width: 64, height: 64)
                .blur(radius: 24)
                .offset(x: 20, y: 34)
                .blendMode(.plusLighter)

            // 呼吸光
            Circle()
                .fill(accent.opacity(0.18))
                .blur(radius: 18)
                .scaleEffect(breathe ? 1.08 : 0.92)
                .animation(.easeInOut(duration: 2.6).repeatForever(autoreverses: true), value: breathe)

            // 主环：一段流光
            Circle()
                .trim(from: 0.0, to: 0.24)
                .stroke(
                    AngularGradient(
                        gradient: Gradient(colors: [accent.opacity(0), accent, accent2]),
                        center: .center),
                    style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                .padding(5)
                .rotationEffect(.degrees(spin ? 360 : 0))
                .animation(.linear(duration: 10).repeatForever(autoreverses: false), value: spin)
                .shadow(color: accent.opacity(0.85), radius: 4)

            // 副环：反向更慢
            Circle()
                .trim(from: 0.52, to: 0.66)
                .stroke(accent2,
                        style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                .padding(8)
                .opacity(0.6)
                .rotationEffect(.degrees(orbit ? -360 : 0))
                .animation(.linear(duration: 16).repeatForever(autoreverses: false), value: orbit)

            // 玻璃边缘高光
            Circle()
                .trim(from: 0.58, to: 0.86)
                .stroke(Color.white.opacity(0.35),
                        style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
                .padding(2)
                .blur(radius: 0.4)

            // 内容
            VStack(spacing: 0) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(
                        LinearGradient(colors: [accent, accent2],
                                       startPoint: .topLeading, endPoint: .bottomTrailing))
                    .shadow(color: accent.opacity(0.75), radius: 5)
                Text(engine.mode.title)
                    .font(.system(size: 15.5, weight: .semibold, design: .rounded))
                    .kerning(2.2)
                    .foregroundStyle(Color.white.opacity(0.95))
                    .padding(.top, 5)
                Text(actionText)
                    .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(accent.opacity(0.88))
                    .lineLimit(1)
                    .frame(width: 70)
                    .padding(.top, 2)
                HStack(spacing: 4) {
                    Circle()
                        .fill(engine.enabled ? accent : Color.white.opacity(0.3))
                        .frame(width: 3.5, height: 3.5)
                    Text(engine.enabled ? "运行中" : "已暂停")
                        .font(.system(size: 7.5, weight: .medium, design: .monospaced))
                        .kerning(1)
                        .foregroundStyle(Color.white.opacity(0.45))
                }
                .padding(.top, 6)
            }
        }
        .frame(width: 116, height: 116)
        .clipShape(Circle())
        .overlay(
            Circle().strokeBorder(
                LinearGradient(colors: [Color.white.opacity(0.30),
                                        Color.white.opacity(0.04),
                                        Color.white.opacity(0.10)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                lineWidth: 0.8)
        )
        .scaleEffect(pulse ? 1.035 : 1.0)
        .animation(.spring(response: 0.22, dampingFraction: 0.55), value: pulse)
        .shadow(color: accent.opacity(0.38), radius: 14, y: 3)
        .saturation(engine.enabled ? 1 : 0.25)
        .animation(.easeInOut(duration: 0.4), value: engine.mode)
        .frame(width: 148, height: 148)
    }
}

final class HUDController {
    private var panel: NSPanel?
    private var cancellables: Set<AnyCancellable> = []

    func attach(engine: Engine) {
        let host = NSHostingView(rootView: FloatingBallView(engine: engine))
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 148, height: 148),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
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
            p.setFrameOrigin(NSPoint(x: vf.maxX - 148 - 24, y: vf.minY + 24))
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

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let engine = Engine()
    private var window: NSWindow?
    private var statusItem: NSStatusItem?
    private var statusCancellables: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.regular)
        setupStatusItem()
        engine.startHUD()
        showMainWindow()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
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

    @objc private func toggleHUDAction() {
        engine.showHUD.toggle()
        UserDefaults.standard.set(engine.showHUD, forKey: "showHUD")
    }

    @objc private func quitAction() {
        NSApp.terminate(nil)
    }

    @objc private func selectModeAction(_ sender: NSMenuItem) {
        if let m = PadMode(rawValue: sender.tag) { engine.setMode(m) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let status = NSMenuItem(title: "\(engine.connected ? "已连接" : "未连接") · \(engine.mode.title)\(engine.enabled ? "" : " · 已暂停")\(engine.gameHolding ? " · 游戏直通" : "")",
                                action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)

        let enable = NSMenuItem(title: "启用控制", action: #selector(toggleEnabledAction), keyEquivalent: "")
        enable.target = self
        enable.state = engine.enabled ? .on : .off
        menu.addItem(enable)

        let modeItem = NSMenuItem(title: "控制模式", action: nil, keyEquivalent: "")
        let modeMenu = NSMenu()
        for m in PadMode.allCases {
            let mi = NSMenuItem(title: m.title, action: #selector(selectModeAction(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = m.rawValue
            mi.state = engine.mode == m ? .on : .off
            modeMenu.addItem(mi)
        }
        modeItem.submenu = modeMenu
        menu.addItem(modeItem)

        let hud = NSMenuItem(title: "悬浮球", action: #selector(toggleHUDAction), keyEquivalent: "")
        hud.target = self
        hud.state = engine.showHUD ? .on : .off
        menu.addItem(hud)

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

@main
struct GamepadControlApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}
