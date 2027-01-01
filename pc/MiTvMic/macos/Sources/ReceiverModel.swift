import AppKit
import Foundation
import ServiceManagement
import SwiftUI

// 行为与 Windows 客户端对齐：「后台进程」对应本应用的接收服务（serviceRunning），
// enabled 是推流总开关，selectedID 是当前使用的电视，autoReconnect 只控制是否扫描局域网跟随电视 IP。
@MainActor
final class ReceiverModel: ObservableObject {
    enum Phase: Equatable {
        case idle, connecting, receiving, retrying, failed

        var isStreaming: Bool { self == .connecting || self == .receiving || self == .retrying }

        var title: String {
            switch self {
            case .idle: return "待连接"
            case .connecting: return "正在连接"
            case .receiving: return "正在收音"
            case .retrying: return "等待重连"
            case .failed: return "操作失败"
            }
        }
    }

    enum Work: Equatable {
        case scanning, pairing
    }

    enum UpdateState: Equatable {
        case unchecked, checking, failed, latest
        case available(version: String, url: URL)
    }

    struct Notice: Identifiable, Equatable {
        let id = UUID()
        let text: String
        let ok: Bool
    }

    private enum StreamEvent {
        case located(String)
        case connecting(String)
        case receiving(StreamFormat, String)
        case silent(String)
        case retry(String)
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var streamMessage = ""
    @Published private(set) var displays: [SavedDisplay]
    @Published private(set) var found: [DiscoveredDisplay] = []
    @Published private(set) var blackHoleAvailable = false
    @Published private(set) var blackHoleIsDefaultInput = false
    @Published private(set) var format: StreamFormat?
    @Published private(set) var enabled: Bool {
        didSet { defaults.set(enabled, forKey: "enabled") }
    }
    @Published private(set) var serviceRunning = true
    @Published private(set) var autoReconnectIDs: Set<UUID>
    @Published private(set) var selectedID: UUID? {
        didSet { defaults.set(selectedID?.uuidString ?? "", forKey: "selectedID") }
    }
    @Published private(set) var work: Work?
    @Published private(set) var mask: String?
    @Published private(set) var notice: Notice?
    @Published private(set) var updateState = UpdateState.unchecked
    @Published private(set) var loginItemStatus = SMAppService.mainApp.status
    @Published var manualAddress = ""
    @Published var showMenuBar: Bool {
        didSet { defaults.set(showMenuBar, forKey: "showMenuBar") }
    }
    @Published var gain: Double {
        didSet {
            defaults.set(gain, forKey: "gain")
            stream?.control.gain = Float(gain)
        }
    }

    var selected: SavedDisplay? { displays.first { $0.id == selectedID } }
    var trimmedAddress: String { manualAddress.trimmingCharacters(in: .whitespacesAndNewlines) }
    var loginItemOn: Bool { loginItemStatus == .enabled || loginItemStatus == .requiresApproval }

    var updateAvailable: Bool {
        if case .available = updateState { return true }
        return false
    }

    private let defaults = UserDefaults.standard
    private let store = PairingStore()
    private let worker = DispatchQueue(label: "local.mitvmic.mac.network", qos: .userInitiated)
    private let jobQueue = DispatchQueue(label: "local.mitvmic.mac.job", qos: .userInitiated)
    private var stream: (id: UUID, control: SessionControl, displayID: UUID)?
    private var job: (id: UUID, control: SessionControl)?
    private var switchTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?

    init() {
        let displays = store.displays()
        self.displays = displays
        enabled = defaults.object(forKey: "enabled") as? Bool ?? true
        if let saved = defaults.string(forKey: "selectedID"), !saved.isEmpty {
            let savedID = UUID(uuidString: saved)
            selectedID = displays.first { $0.id == savedID }?.id
        } else {
            selectedID = nil
        }
        autoReconnectIDs = store.autoReconnectIDs()
        let savedGain = defaults.object(forKey: "gain") as? Double ?? 1
        gain = savedGain.isFinite && (0...3).contains(savedGain) ? savedGain : 1
        showMenuBar = defaults.object(forKey: "showMenuBar") as? Bool ?? false
    }

    // MARK: 显示用的状态

    static func title(_ display: SavedDisplay) -> String {
        display.name.isEmpty ? "电视" : display.name
    }

    func isActive(_ id: UUID) -> Bool { enabled && selectedID == id }

    func autoReconnect(_ id: UUID) -> Bool { autoReconnectIDs.contains(id) }

    func rowState(_ display: SavedDisplay) -> String {
        guard selectedID == display.id else { return "" }
        if !enabled { return "已关闭" }
        return phase == .receiving && stream?.displayID == display.id ? "使用中" : "未连接"
    }

    func reconnectState(_ display: SavedDisplay) -> String {
        enabled && selectedID == display.id && autoReconnect(display.id) ? "重连目标" : ""
    }

    // 优先级：虚拟声卡 > 后台进程状态 > 推流开关 > 是否选了电视 > 接收状态
    var linkLine: String {
        if !blackHoleAvailable {
            return "未检测到 \(BlackHoleDevice.name)。可执行 brew install blackhole-2ch 安装，或点击「下载 BlackHole」。"
        }
        if !serviceRunning { return "" }
        if !enabled { return "推流已关闭" }
        if selected == nil { return "未选择电视" }
        return streamMessage
    }

    // MARK: 推流

    // 目标状态：后台进程运行、推流开启、已选电视、虚拟声卡可用时才连接；任何一项变化都重新对齐。
    private func reconcile() {
        let wanted = serviceRunning && enabled && blackHoleAvailable ? selected : nil
        if let current = stream, current.displayID != wanted?.id {
            current.control.cancel()
            stream = nil
            phase = .idle
            format = nil
            streamMessage = ""
        }
        if stream == nil, let wanted = wanted { startStream(wanted) }
    }

    private func startStream(_ display: SavedDisplay) {
        guard MicProtocol.isIPv4(display.address) else {
            failStream(MicError.audio("保存的电视地址无效，请重新配对。"))
            return
        }
        let credential: DisplayCredential
        do {
            credential = try store.credentials(for: display)
        } catch {
            failStream(error)
            return
        }
        let current = (id: UUID(),
                       control: SessionControl(gain: Float(gain), autoFind: autoReconnectIDs.contains(display.id)),
                       displayID: display.id)
        stream = current
        phase = .connecting
        streamMessage = "正在连接 \(display.address)…"
        worker.async { [weak self] in
            let result = Result {
                try Self.run(credential: credential, control: current.control) { event in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.stream?.id == current.id else { return }
                        self.update(event, displayID: display.id)
                    }
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.stream?.id == current.id else { return }
                self.stream = nil
                self.phase = .idle
                self.format = nil
                if case let .failure(error) = result { self.failStream(error) }
            }
        }
    }

    private func failStream(_ error: Error) {
        phase = .failed
        format = nil
        if case MicError.tokenRejected = error {
            streamMessage = "电视拒绝了该口令，请扫描已配对电视或重新配对"
        } else {
            streamMessage = error.localizedDescription
        }
    }

    private func update(_ event: StreamEvent, displayID: UUID) {
        switch event {
        case let .located(address):
            updateAddress(address, for: displayID)
        case let .connecting(address):
            phase = .connecting
            streamMessage = "正在连接 \(address)…"
        case let .receiving(format, address):
            phase = .receiving
            self.format = format
            blackHoleAvailable = true
            let name = displays.first { $0.id == displayID }.map { Self.title($0) } ?? "电视"
            streamMessage = "已连接 \(address)，\(name)，\(format.rate) Hz \(format.channels) 声道 \(format.bits) 位，"
                + "输出到 \(BlackHoleDevice.name)"
        case let .silent(address):
            streamMessage = "已连接 \(address)，电视传来的一直是静音，请检查电视麦克风"
        case let .retry(message):
            phase = .retrying
            format = nil
            streamMessage = message
        }
    }

    func setEnabled(_ on: Bool) {
        enabled = on
        reconcile()
    }

    func setServiceRunning(_ on: Bool) {
        serviceRunning = on
        reconcile()
    }

    func startIfEnabled() {
        refreshAudioDevice()
        reconcile()
    }

    func shutdown() {
        stream?.control.cancel()
        job?.control.cancel()
        stream = nil
        job = nil
    }

    // MARK: 选择电视

    func use(_ id: UUID) {
        guard let display = displays.first(where: { $0.id == id }) else { return }
        enabled = true
        selectedID = id
        reconcile()
        beginSwitch("正在连接 \(Self.title(display))…")
    }

    func deselect() {
        guard selectedID != nil else { return }
        selectedID = nil
        reconcile()
        beginSwitch("正在断开连接…")
    }

    func toggleAutoReconnect(_ id: UUID) {
        let on = !autoReconnectIDs.contains(id)
        store.setAutoReconnect(on, for: id)
        if on { autoReconnectIDs.insert(id) } else { autoReconnectIDs.remove(id) }
        if stream?.displayID == id { stream?.control.autoFind = on }
        if on, !isActive(id) { use(id) }
    }

    func remove(_ id: UUID) {
        guard displays.contains(where: { $0.id == id }) else { return }
        do {
            let remaining = displays.filter { $0.id != id }
            try store.saveDisplays(remaining)
            try? store.deleteToken(for: id)
            store.setAutoReconnect(false, for: id)
            autoReconnectIDs.remove(id)
            let wasSelected = selectedID == id
            displays = remaining
            if wasSelected {
                selectedID = nil
                reconcile()
                beginSwitch("正在断开连接…")
            }
        } catch {
            showNotice(error.localizedDescription, ok: false)
        }
    }

    // 启用、停用、删除后等连接结果出来前盖住窗口，免得点太快来回切；10 秒仍无结果就放行。
    private func beginSwitch(_ text: String) {
        guard serviceRunning else { return }
        switchTask?.cancel()
        mask = text
        let started = Date()
        switchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard let self = self, !Task.isCancelled else { return }
                if let outcome = self.switchOutcome(since: started) {
                    self.mask = nil
                    self.showNotice(outcome.text, ok: outcome.ok)
                    return
                }
            }
        }
    }

    private func switchOutcome(since started: Date) -> (text: String, ok: Bool)? {
        if !blackHoleAvailable { return (linkLine, false) }
        if !serviceRunning { return ("后台进程未运行，请先启动后台进程", false) }
        if !enabled { return ("推流已关闭", true) }
        guard let selected = selected else { return ("未选择电视", true) }
        if phase == .receiving, stream?.displayID == selected.id { return (streamMessage, true) }
        if phase == .failed || phase == .retrying { return (streamMessage, false) }
        if Date().timeIntervalSince(started) > 10 { return ("等待 10 秒仍无结果，后台进程可能未响应", false) }
        return nil
    }

    // MARK: 添加电视

    func scan() {
        guard job == nil else { return }
        found = []
        let address = trimmedAddress
        guard address.isEmpty || MicProtocol.isIPv4(address) else {
            showNotice(MicError.invalidAddress.localizedDescription, ok: false)
            return
        }
        let credentials = displays.compactMap { try? store.credentials(for: $0) }
        let current = beginJob(.scanning, mask: "正在扫描电视…")
        jobQueue.async { [weak self] in
            let result = Result {
                try MicProtocol().scan(manual: address, credentials: credentials, control: current.control)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.finishJob(current.id) else { return }
                switch result {
                case let .success(found):
                    self.found = found
                    for display in found {
                        if let id = display.pairingID { self.updateAddress(display.address, for: id) }
                    }
                    if found.isEmpty {
                        self.showNotice("未找到电视。请确认电视已开启「麦克风推流」，与 Mac 处于同一局域网，"
                            + "并已允许 MiTvMic 访问本地网络。", ok: false)
                    } else {
                        self.showNotice("发现 \(found.count) 台电视。已配对的电视可在「选择电视」页启用。", ok: true)
                    }
                case let .failure(error):
                    self.showNotice(error.localizedDescription, ok: false)
                }
            }
        }
    }

    func pair(address: String, name: String) {
        guard job == nil else { return }
        let current = beginJob(.pairing, mask: "已向 \(address) 发送配对请求\n请在电视上用遥控器选择「允许」（最长等待 60 秒）")
        let computer = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        jobQueue.async { [weak self] in
            let result = Result {
                try MicProtocol().pair(address: address, computerName: computer, control: current.control)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.finishJob(current.id) else { return }
                do {
                    let token = try result.get()
                    try self.savePairing(token: token, address: address, name: name)
                    self.showNotice("已与 \(address) 配对。请在「选择电视」页右键该电视，选择「启用」或「自动查找并重连」。",
                                    ok: true)
                } catch {
                    self.showNotice("配对失败：\(error.localizedDescription)。可再次点击「配对」重试。", ok: false)
                }
            }
        }
    }

    func cancelJob() {
        guard let current = job else { return }
        current.control.cancel()
        job = nil
        work = nil
        mask = nil
        showNotice("操作已取消。", ok: true)
    }

    private func savePairing(token: String, address: String, name: String) throws {
        let previous = selected
        let replaced = displays.filter { $0.address == address }
        let id = UUID()
        let display = SavedDisplay(id: id, name: name, address: address)
        let updated = [display] + displays.filter { $0.address != address }
        try store.saveToken(token, for: id)
        do {
            try store.saveDisplays(updated)
        } catch {
            try? store.deleteToken(for: id)
            throw error
        }
        displays = updated
        // 重新配对的正是当前使用的电视：沿用它的选中和自动重连设置。
        if let previous = previous, selected == nil {
            if autoReconnectIDs.contains(previous.id) {
                store.setAutoReconnect(true, for: id)
                autoReconnectIDs.insert(id)
            }
            selectedID = id
        }
        for old in replaced {
            try? store.deleteToken(for: old.id)
            store.setAutoReconnect(false, for: old.id)
            autoReconnectIDs.remove(old.id)
        }
        reconcile()
    }

    private func beginJob(_ kind: Work, mask text: String) -> (id: UUID, control: SessionControl) {
        let current = (id: UUID(), control: SessionControl())
        job = current
        work = kind
        mask = text
        return current
    }

    private func finishJob(_ id: UUID) -> Bool {
        guard job?.id == id else { return false }
        job = nil
        work = nil
        mask = nil
        return true
    }

    private func updateAddress(_ address: String, for id: UUID) {
        guard let index = displays.firstIndex(where: { $0.id == id }), displays[index].address != address else { return }
        var updated = displays
        updated[index].address = address
        if (try? store.saveDisplays(updated)) != nil { displays = updated }
    }

    // MARK: 虚拟声卡、开机自启、更新

    func refreshAudioDevice() {
        let device = try? BlackHoleDevice.find()
        let isDefault = device?.isDefaultInput() ?? false
        if blackHoleIsDefaultInput != isDefault { blackHoleIsDefaultInput = isDefault }
        let available = device != nil
        if blackHoleAvailable != available {
            blackHoleAvailable = available
            reconcile()
        }
    }

    func useSystemInput() {
        do {
            try BlackHoleDevice.find().setDefaultInput()
            refreshAudioDevice()
            showNotice("已将 \(BlackHoleDevice.name) 设为默认麦克风。", ok: true)
        } catch {
            refreshAudioDevice()
            showNotice(error.localizedDescription, ok: false)
        }
    }

    func refreshLoginItem() {
        let status = SMAppService.mainApp.status
        if loginItemStatus != status { loginItemStatus = status }
    }

    func setLoginItem(_ on: Bool) {
        let service = SMAppService.mainApp
        do {
            if on { try service.register() } else { try service.unregister() }
        } catch {
            if !(on && service.status == .requiresApproval) {
                showNotice("设置开机自启失败：\(error.localizedDescription)。如果应用仍在下载目录或 dist 目录，"
                    + "请先把它移到「应用程序」文件夹再试。", ok: false)
            }
        }
        loginItemStatus = service.status
        if on, service.status == .requiresApproval {
            showNotice("请在「系统设置 → 通用 → 登录项」中允许 MiTvMic。", ok: true)
        }
    }

    func checkUpdate(manual: Bool) {
        guard updateState != .checking else { return }
        updateState = .checking
        Task { [weak self] in
            let result = await UpdateChecker.latest()
            guard let self = self else { return }
            switch result {
            case let .failure(error):
                self.updateState = .failed
                if manual { self.showNotice("检查更新失败：\(error.localizedDescription)", ok: false) }
            case let .success(release):
                if let release = release, AppVersion.isNewer(release.version, than: AppVersion.current) {
                    self.updateState = .available(version: release.text, url: release.url)
                    self.showNotice("发现新版本 \(release.text)，可在「关于」页前往下载。", ok: true)
                } else {
                    self.updateState = .latest
                    if manual { self.showNotice("当前已是最新版本。", ok: true) }
                }
            }
        }
    }

    // MARK: 提示条

    func showNotice(_ text: String, ok: Bool) {
        let current = Notice(text: text, ok: ok)
        notice = current
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self = self, !Task.isCancelled, self.notice?.id == current.id else { return }
            self.notice = nil
        }
    }

    // MARK: 接收循环（在 worker 队列上运行）

    nonisolated private static func run(
        credential: DisplayCredential, control: SessionControl, report: (StreamEvent) -> Void
    ) throws {
        var credential = credential
        let client = MicProtocol()
        var nextDiscovery: TimeInterval = 0
        // 与 Windows MicWorker 一致：连接失败后持续重连；autoFind 只额外负责
        // 每 8 秒扫描一次局域网，以便电视换 IP 后自动更新地址。
        while true {
            try control.check()
            do {
                let device = try BlackHoleDevice.find()
                var address = credential.display.address
                let discoveryNow = ProcessInfo.processInfo.systemUptime
                if control.autoFind, discoveryNow >= nextDiscovery {
                    nextDiscovery = discoveryNow + 8
                    if let signed = try? client.scan(manual: address, credentials: [credential],
                                                     pairedOnly: true, control: control),
                       let found = signed.first, found.address != address {
                        address = found.address
                        credential.display.address = address
                        report(.located(address))
                    }
                    try control.check()
                }
                report(.connecting(address))
                var format: StreamFormat?
                var output: BlackHoleOutput?
                var zeroChunks = 0          // 连续全零的块数，每块 20 ms
                var reportedSilent: Bool?   // nil 表示还没收到音频
                try client.stream(address: address, token: credential.token, control: control) { incoming in
                    format = incoming
                    output = try BlackHoleOutput(device: device, sourceFormat: incoming)
                } receive: { data in
                    guard let output, let format else { throw MicError.invalidFormat }
                    try output.enqueue(data, control: control)
                    // 直接遍历 Data 要慢数倍
                    zeroChunks = data.withUnsafeBytes { $0.allSatisfy { $0 == 0 } } ? zeroChunks + 1 : 0
                    let silent = zeroChunks >= 250   // 250 块 = 5 秒
                    if silent != reportedSilent {
                        reportedSilent = silent
                        report(silent ? .silent(address) : .receiving(format, address))
                    }
                }
            } catch {
                try control.check()
                if case MicError.tokenRejected = error { throw error }
                if let micError = error as? MicError, case .audio = micError {
                    report(.retry("\(error.localizedDescription)，5 秒后重试"))
                    try control.wait(5)
                } else {
                    report(.retry("电视连接失败（\(error.localizedDescription)），正在重试"))
                    try control.wait(2)
                }
            }
        }
    }
}
