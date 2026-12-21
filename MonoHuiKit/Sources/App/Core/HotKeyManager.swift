import Foundation
import Carbon
import AppKit

/// 快捷键组合：keyCode + 修饰键
struct KeyCombination: Codable, Equatable {
    let keyCode: UInt32       // Carbon virtual keyCode
    let modifiers: UInt32     // cmdKey/shiftKey/optionKey/controlKey 的位掩码

    /// 显示用符号，如 "⌥⇧C"
    var displayName: String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(optionKey)  != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey)   != 0 { s += "⇧" }
        if modifiers & UInt32(cmdKey)     != 0 { s += "⌘" }
        s += keyName
        return s
    }

    private var keyName: String {
        switch keyCode {
        case 0: return "A";   case 1: return "S";   case 2: return "D";   case 3: return "F"
        case 4: return "H";   case 5: return "G";   case 6: return "Z";   case 7: return "X"
        case 8: return "C";   case 9: return "V";   case 11: return "B";  case 12: return "Q"
        case 13: return "W";  case 14: return "E";  case 15: return "R";  case 16: return "Y"
        case 17: return "T";  case 18: return "1";  case 19: return "2";  case 20: return "3"
        case 21: return "4";  case 22: return "6";  case 23: return "5";  case 24: return "="
        case 25: return "9";  case 26: return "7";  case 27: return "-";  case 28: return "8"
        case 29: return "0";  case 30: return "]";  case 31: return "O";  case 32: return "U"
        case 33: return "[";  case 34: return "I";  case 35: return "P";  case 36: return "Return"
        case 37: return "L";  case 38: return "J";  case 39: return "'";  case 40: return "K"
        case 41: return ";";  case 42: return "\\"; case 43: return ",";  case 44: return "/"
        case 45: return "N";  case 46: return "M";  case 47: return ".";  case 48: return "Tab"
        case 49: return "Space"; case 50: return "`"; case 51: return "Delete"; case 53: return "Esc"
        case 122: return "F1"; case 120: return "F2"; case 99: return "F3";  case 118: return "F4"
        case 96: return "F5";  case 97: return "F6";  case 98: return "F7";  case 100: return "F8"
        case 101: return "F9"; case 109: return "F10"; case 103: return "F11"; case 111: return "F12"
        case 123: return "←"; case 124: return "→"; case 125: return "↓"; case 126: return "↑"
        default: return "Key\(keyCode)"
        }
    }
}

enum HotKeyActionId: String, CaseIterable {
    case compressQuick          = "compress.quick"
    case compressInteractive    = "compress.interactive"
    case videoQuick             = "video.quick"
    case radialMenu             = "radial.menu"
    case datefolderInteractive  = "datefolder.interactive"
    case quickRename            = "quickrename"

    var displayName: String {
        switch self {
        case .compressQuick:         return "快速压缩"
        case .compressInteractive:   return "压缩为…"
        case .videoQuick:            return "视频压缩"
        case .radialMenu:            return "圆环菜单"
        case .datefolderInteractive: return "新建文件夹弹窗"
        case .quickRename:           return "快速改名"
        }
    }

    var category: String {
        switch self {
        case .compressQuick, .compressInteractive: return "图片压缩"
        case .videoQuick:                           return "视频压缩"
        case .radialMenu:                           return "圆环菜单"
        case .datefolderInteractive:                return "文件命名"
        case .quickRename:                          return "文件命名"
        }
    }

    /// 全局热键：不随 Finder 失活而注销。
    /// 圆环菜单是跨 App 的操作入口，必须常驻；其余动作依赖 Finder 选中项，只在 Finder 前台注册。
    var isGlobal: Bool { self == .radialMenu }

    var userDefaultsKey: String { "hotkey_\(rawValue)" }
}

final class HotKeyManager {
    static let shared = HotKeyManager()

    private var registered: [String: (hotKeyRef: EventHotKeyRef, handler: () -> Void)] = [:]
    /// 已注册的组合：组合没变时跳过 unregister + register（每次都是 WindowServer 同步 IPC）
    private var registeredCombos: [String: KeyCombination] = [:]
    private var hotKeyIdToActionId: [UInt32: String] = [:]  // carbonId -> actionId 反查
    private var eventHandler: EventHandlerRef?
    /// 是否已通过 NSWorkspace 通知监听 Finder 激活/失活，用于动态注册/注销热键
    private var finderWatcherInstalled = false
    /// 上一次激活时 Finder 是否在前台。只在「Finder ↔ 非 Finder」切换时才动热键
    private var lastFinderActive: Bool?
    /// 分批注册的世代号：切走 / 手动重注册 / 注销时递增，未执行的分批任务随之作废
    private var registrationGeneration = 0

    private init() {
        installEventHandler()
    }

    // MARK: - Finder 激活/失活动态注册

    /// 安装 Finder 激活/失活监听。Finder 激活时注册热键，失活时注销热键，
    /// 避免在其他 App 中按快捷键触发或与其他 App 快捷键冲突。
    func installFinderWatcher() {
        guard !finderWatcherInstalled else { return }
        finderWatcherInstalled = true

        // 注意：NSWorkspace 的通知必须用 NSWorkspace.shared.notificationCenter 监听，
        // 用 NotificationCenter.default 永远收不到回调
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(onAppActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )

        // 启动时如果 Finder 已在前台，注册全部；否则只注册全局热键
        lastFinderActive = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder"
        if lastFinderActive == true {
            registerAllFromSettings()
        } else {
            registerGlobalOnly()
        }
        AppLog.shared.log("Finder watcher 已安装（当前 Finder 前台：\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder")）", category: "HotKey")
    }

    @objc private func onAppActivated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let bid = app.bundleIdentifier ?? "nil"
        let finderActive = (bid == "com.apple.finder")

        // 只在「Finder 在前台 ↔ 不在前台」真正翻转时才动热键。
        // 每次激活都注销一遍的话，`UnregisterEventHotKey` 要走一次 WindowServer 同步 IPC
        // （实测每个 ~8ms，4 个就是 30ms+），而绝大多数激活并不改变状态。
        guard lastFinderActive != finderActive else { return }
        lastFinderActive = finderActive
        registrationGeneration &+= 1

        if finderActive {
            AppLog.shared.log("Finder 激活，分批注册热键", category: "HotKey", level: .success)
            registerAllFromSettingsStaggered(generation: registrationGeneration)
        } else {
            // 其他 App 激活：只注销依赖 Finder 选中项的热键，全局热键（圆环）保留
            if !registered.isEmpty {
                AppLog.shared.log("\(bid) 激活，注销非全局热键", category: "HotKey")
                unregisterNonGlobal()
            }
        }
    }

    /// Finder 激活时把热键拆到多个 runloop 周期注册。
    ///
    /// `RegisterEventHotKey` 是 WindowServer 同步 IPC（每个约 15~20ms），
    /// 一口气注册 5 个会占住主线程约 100ms（日志里的 [Perf] 138ms 就是这里）。
    /// 每个周期只注册一个，单次占用降到 20ms 以内；全部就绪仍在一帧多的总时长内。
    private func registerAllFromSettingsStaggered(generation: Int) {
        let actions = HotKeyActionId.allCases
        for (index, actionId) in actions.enumerated() {
            if index == 0 {
                registerFromSettings(actionId)
                continue
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(index) * 0.016) { [weak self] in
                guard let self, self.registrationGeneration == generation else { return }
                self.registerFromSettings(actionId)
            }
        }
        AppLog.shared.log("热键分批注册已排程（\(actions.count) 个）", category: "HotKey")
    }

    // MARK: - 注册/注销

    func register(_ combination: KeyCombination, id: String, handler: @escaping () -> Void) throws {
        // 组合与当前已注册的一致：什么都不用做（省掉一次注销 + 一次注册的同步 IPC）
        if registered[id] != nil, registeredCombos[id] == combination { return }
        unregister(id: id)
        guard combination.modifiers != 0 else {
            throw NSError(domain: "HotKeyManager", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "至少需要一个修饰键"])
        }
        // carbonId 用 action 的固定序号：hashValue 每次进程启动都随机，
        // 两个 action 理论上可能撞到同一个 id，派发时就会触发错误动作
        let carbonId: UInt32
        if let action = HotKeyActionId(rawValue: id),
           let index = HotKeyActionId.allCases.firstIndex(of: action) {
            carbonId = UInt32(index + 1)
        } else {
            carbonId = UInt32(abs(id.hashValue) % 0x7FFFFFFF)
        }
        let hotKeyId = EventHotKeyID(signature: fourChar("QAQA"), id: carbonId)
        var hotKeyRef: EventHotKeyRef?
        // 注意：不要把 activeFlag 加到 modifiers 里——它是事件状态标志，
        // 不是修饰键，加上会导致热键行为异常（无法触发）
        let carbonMods = UInt32(combination.modifiers)
        let status = RegisterEventHotKey(
            combination.keyCode, carbonMods, hotKeyId,
            GetApplicationEventTarget(), 0, &hotKeyRef
        )
        guard status == noErr, let ref = hotKeyRef else {
            AppLog.shared.log("注册失败 id=\(id) status=\(status) combo=\(combination.displayName)", category: "HotKey", level: .error)
            throw NSError(domain: "HotKeyManager", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "注册失败（可能与其他应用冲突）"])
        }
        registered[id] = (ref, handler)
        registeredCombos[id] = combination
        hotKeyIdToActionId[carbonId] = id
        AppLog.shared.log("已注册 id=\(id) combo=\(combination.displayName) carbonId=\(carbonId) keyCode=\(combination.keyCode) mods=0x\(String(combination.modifiers, radix: 16))", category: "HotKey", level: .success)
    }

    func unregister(id: String) {
        if let entry = registered[id] {
            if let carbonId = hotKeyIdToActionId.first(where: { $0.value == id })?.key {
                hotKeyIdToActionId.removeValue(forKey: carbonId)
            }
            UnregisterEventHotKey(entry.hotKeyRef)
            registered.removeValue(forKey: id)
            registeredCombos.removeValue(forKey: id)
        }
    }

    func unregisterAll() {
        registrationGeneration &+= 1
        for (_, entry) in registered {
            UnregisterEventHotKey(entry.hotKeyRef)
        }
        registered.removeAll()
        registeredCombos.removeAll()
        hotKeyIdToActionId.removeAll()
    }

    // MARK: - 冲突检测

    /// 尝试注册看是否失败；失败即冲突
    func hasConflict(_ combination: KeyCombination) -> Bool {
        let carbonId = UInt32(0x7FFFFFFE)
        let hotKeyId = EventHotKeyID(signature: fourChar("QAQA"), id: carbonId)
        var hotKeyRef: EventHotKeyRef?
        let carbonMods = UInt32(combination.modifiers)
        let status = RegisterEventHotKey(
            combination.keyCode, carbonMods, hotKeyId,
            GetApplicationEventTarget(), 0, &hotKeyRef
        )
        if status == noErr, let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            return false
        }
        return true
    }

    // MARK: - 从配置批量注册

    /// 注册全部热键（Finder 在前台时使用）
    func registerAllFromSettings() {
        registrationGeneration &+= 1
        // 不再先 unregisterAll()：全局热键（圆环）本来就在注册状态，
        // 全量注销再重注册会白付两次 WindowServer 同步 IPC；每个 action 的
        // register/unregister 会按需处理自己的旧绑定。
        AppLog.shared.log("开始批量注册热键", category: "HotKey")
        for actionId in HotKeyActionId.allCases {
            registerFromSettings(actionId)
        }
        AppLog.shared.log("批量注册完成，当前注册数=\(registered.count)", category: "HotKey", level: .success)
    }

    /// 只注册全局热键（其他 App 在前台时使用）
    func registerGlobalOnly() {
        registrationGeneration &+= 1
        for actionId in HotKeyActionId.allCases where actionId.isGlobal {
            registerFromSettings(actionId)
        }
        AppLog.shared.log("注册全局热键，当前注册数=\(registered.count)", category: "HotKey")
    }

    /// 注销非全局热键（切到其他 App 时使用）
    func unregisterNonGlobal() {
        registrationGeneration &+= 1
        for actionId in HotKeyActionId.allCases where !actionId.isGlobal {
            unregister(id: actionId.rawValue)
        }
    }

    /// 按当前前台 App 决定注册范围
    func refreshForFrontmostApp() {
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder" {
            registerAllFromSettings()
        } else {
            registerGlobalOnly()
        }
    }

    private func registerFromSettings(_ actionId: HotKeyActionId) {
        // 圆环关闭时不占用快捷键，避免与用户其他 App 冲突
        if actionId == .radialMenu, !RadialMenuSettings.shared.enabled {
            unregister(id: actionId.rawValue)
            return
        }

        let combo: KeyCombination
        let source: String
        if let data = UserDefaults.standard.data(forKey: actionId.userDefaultsKey),
           let decoded = try? JSONDecoder().decode(KeyCombination.self, from: data) {
            combo = decoded
            source = "UserDefaults"
        } else if UserDefaults.standard.data(forKey: actionId.userDefaultsKey) != nil {
            // 有数据但解码失败：配置损坏，记日志并回退默认
            AppLog.shared.log("\(actionId.rawValue) 配置损坏，回退默认值", category: "HotKey", level: .warn)
            guard let def = defaultCombination(for: actionId) else { return }
            combo = def
            source = "默认值（配置损坏）"
        } else if let def = defaultCombination(for: actionId) {
            combo = def
            source = "默认值"
        } else {
            AppLog.shared.log("跳过 \(actionId.rawValue)（无组合）", category: "HotKey", level: .warn)
            return
        }

        do {
            AppLog.shared.log("准备注册 \(actionId.rawValue) combo=\(combo.displayName) 来源=\(source)", category: "HotKey")
            try register(combo, id: actionId.rawValue) { [weak self] in
                self?.handleHotKey(actionId: actionId)
            }
        } catch {
            AppLog.shared.log("注册失败 \(actionId.rawValue): \(error.localizedDescription)", category: "HotKey", level: .error)
        }
    }

    // MARK: - 默认值 & 配置读写

    private func defaultCombination(for id: HotKeyActionId) -> KeyCombination? {
        switch id {
        case .compressQuick:         return KeyCombination(keyCode: 8,  modifiers: UInt32(optionKey | shiftKey)) // ⌥⇧C
        case .compressInteractive:   return KeyCombination(keyCode: 34, modifiers: UInt32(optionKey | shiftKey)) // ⌥⇧I
        case .videoQuick:            return KeyCombination(keyCode: 9,  modifiers: UInt32(optionKey | shiftKey)) // ⌥⇧V
        case .radialMenu:            return KeyCombination(keyCode: 15, modifiers: UInt32(optionKey | shiftKey)) // ⌥⇧R
        case .datefolderInteractive: return KeyCombination(keyCode: 45, modifiers: UInt32(optionKey | shiftKey)) // ⌥⇧N
        case .quickRename:           return KeyCombination(keyCode: 15, modifiers: UInt32(cmdKey)) // ⌘R
        }
    }

    func currentCombination(for id: HotKeyActionId) -> KeyCombination? {
        if let data = UserDefaults.standard.data(forKey: id.userDefaultsKey),
           let decoded = try? JSONDecoder().decode(KeyCombination.self, from: data) {
            return decoded
        }
        return defaultCombination(for: id)
    }

    func saveCombination(_ combo: KeyCombination, for id: HotKeyActionId) {
        do {
            let data = try JSONEncoder().encode(combo)
            UserDefaults.standard.set(data, forKey: id.userDefaultsKey)
        } catch {
            AppLog.shared.log("保存快捷键失败 \(id.rawValue): \(error)", category: "HotKey", level: .error)
        }
    }

    func clearCombination(for id: HotKeyActionId) {
        UserDefaults.standard.removeObject(forKey: id.userDefaultsKey)
    }

    // MARK: - 触发

    private func handleHotKey(actionId: HotKeyActionId) {
        let frontBid = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"
        AppLog.shared.log("热键触发 actionId=\(actionId.rawValue) 前台=\(frontBid)", category: "HotKey", level: .hot)
        Task { @MainActor in
            HotKeyDispatcher.shared.dispatch(actionId: actionId)
        }
    }

    // MARK: - Carbon 事件处理

    private func installEventHandler() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        InstallEventHandler(
            GetApplicationEventTarget(),
            { (_, event, userData) -> OSStatus in
                guard let userData = userData else { return noErr }
                let manager = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                var hotKeyId = EventHotKeyID()
                let result = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyId
                )
                if result == noErr {
                    manager.dispatchByCarbonId(hotKeyId.id)
                }
                return noErr
            },
            1,
            &spec,
            selfPtr,
            &eventHandler
        )
    }

    private func dispatchByCarbonId(_ carbonId: UInt32) {
        AppLog.shared.log("Carbon 事件触发 carbonId=\(carbonId)", category: "HotKey", level: .hot)
        guard let actionId = hotKeyIdToActionId[carbonId],
              let entry = registered[actionId] else {
            AppLog.shared.log("未找到 carbonId 对应的 action（注册表：\(hotKeyIdToActionId)）", category: "HotKey", level: .error)
            return
        }
        AppLog.shared.log("派发 actionId=\(actionId)", category: "HotKey", level: .info)
        entry.handler()
    }

    private func fourChar(_ s: String) -> OSType {
        var result: OSType = 0
        for char in s.utf8 {
            result = (result << 8) | OSType(char)
        }
        return result
    }
}
