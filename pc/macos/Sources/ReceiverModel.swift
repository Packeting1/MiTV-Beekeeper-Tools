import AppKit
import Foundation
import SwiftUI

@MainActor
final class ReceiverModel: ObservableObject {
    enum Phase: Equatable {
        case idle, scanning, pairing, connecting, receiving, retrying, failed

        var isStreaming: Bool { self == .connecting || self == .receiving || self == .retrying }

        var title: String {
            switch self {
            case .idle: return "待连接"
            case .scanning: return "扫描设备"
            case .pairing: return "等待配对"
            case .connecting: return "正在连接"
            case .receiving: return "正在收音"
            case .retrying: return "等待重连"
            case .failed: return "操作失败"
            }
        }
    }

    private enum StreamEvent {
        case located(String)
        case connecting(String)
        case receiving(StreamFormat, String)
        case level(Float)
        case retry(String, TimeInterval)
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var message = "配对后即可把显示器麦克风用作 Mac 的输入。"
    @Published private(set) var displays: [SavedDisplay]
    @Published private(set) var found: [DiscoveredDisplay] = []
    @Published private(set) var blackHoleAvailable = false
    @Published private(set) var level: Float = 0
    @Published private(set) var format: StreamFormat?
    @Published var selectedID: UUID?
    @Published var manualAddress = ""
    @Published var autoReconnect: Bool {
        didSet { defaults.set(autoReconnect, forKey: "autoReconnect") }
    }
    @Published var gain: Double {
        didSet {
            defaults.set(gain, forKey: "gain")
            session?.control.gain = Float(gain)
        }
    }

    var selected: SavedDisplay? { displays.first { $0.id == selectedID } }
    var busy: Bool { session != nil }
    var trimmedAddress: String { manualAddress.trimmingCharacters(in: .whitespacesAndNewlines) }

    private let defaults = UserDefaults.standard
    private let store = PairingStore()
    private let worker = DispatchQueue(label: "local.mitvmic.mac.network", qos: .userInitiated)
    private var session: (id: UUID, control: SessionControl)?

    init() {
        let displays = store.displays()
        self.displays = displays
        selectedID = displays.first?.id
        autoReconnect = defaults.object(forKey: "autoReconnect") as? Bool ?? true
        let savedGain = defaults.object(forKey: "gain") as? Double ?? 1
        gain = savedGain.isFinite && (0...3).contains(savedGain) ? savedGain : 1
    }

    func refreshAudioDevice() {
        blackHoleAvailable = (try? BlackHoleDevice.find()) != nil
    }

    func useSystemInput() {
        do {
            try BlackHoleDevice.find().setDefaultInput()
            message = "系统声音输入已设为 BlackHole 2ch。"
        } catch {
            refreshAudioDevice()
            message = error.localizedDescription
            if !phase.isStreaming { phase = .failed }
        }
    }

    func scan() {
        guard !busy else { return }
        let address = trimmedAddress
        guard address.isEmpty || MicProtocol.isIPv4(address) else {
            fail(MicError.invalidAddress)
            return
        }
        let credentials = displays.compactMap { try? store.credentials(for: $0) }
        let job = begin(.scanning, message: "正在局域网中查找已开启麦克风推流的显示器…")
        worker.async { [weak self] in
            let result = Result {
                try MicProtocol().scan(manual: address, credentials: credentials, control: job.control)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.finish(job.id) else { return }
                switch result {
                case let .success(found):
                    self.found = found
                    for display in found {
                        if let id = display.pairingID { self.updateAddress(display.address, for: id) }
                    }
                    self.message = found.isEmpty
                        ? "没有收到响应。请确认 Mac 的本地网络权限和显示器的「麦克风推流」开关。"
                        : "找到 \(found.count) 台显示器。"
                case let .failure(error): self.fail(error)
                }
            }
        }
    }

    func pairAtEnteredAddress() {
        let address = trimmedAddress
        guard MicProtocol.isIPv4(address) else {
            fail(MicError.invalidAddress)
            return
        }
        let name = found.first { $0.address == address }?.name
            ?? displays.first { $0.address == address }?.name ?? "显示器"
        pair(address: address, name: name)
    }

    func pairSelectedAgain() {
        guard let selected else { return }
        pair(address: selected.address, name: selected.name)
    }

    func pair(address: String, name: String) {
        guard !busy else { return }
        let job = begin(.pairing, message: "请在显示器上用遥控器选择「允许」。最多等待 60 秒。")
        let computer = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        worker.async { [weak self] in
            let result = Result {
                try MicProtocol().pair(address: address, computerName: computer, control: job.control)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.finish(job.id) else { return }
                do {
                    let token = try result.get()
                    let replaced = self.displays.filter { $0.address == address }
                    let id = UUID()
                    let display = SavedDisplay(id: id, name: name, address: address)
                    let updated = [display] + self.displays.filter { $0.address != address }
                    try self.store.saveToken(token, for: id)
                    do {
                        try self.store.saveDisplays(updated)
                    } catch {
                        try? self.store.deleteToken(for: id)
                        throw error
                    }
                    self.displays = updated
                    self.selectedID = id
                    self.message = "已与 \(name) 配对。点「开始接收」收音。"
                    for old in replaced {
                        try? self.store.deleteToken(for: old.id)
                    }
                } catch {
                    self.fail(error)
                }
            }
        }
    }

    func removeSelected() {
        guard !busy, let selected else { return }
        do {
            try store.deleteToken(for: selected.id)
            let remaining = displays.filter { $0.id != selected.id }
            try store.saveDisplays(remaining)
            displays = remaining
            selectedID = remaining.first?.id
            phase = .idle
            message = "已从这台 Mac 移除 \(selected.name) 的配对。"
        } catch {
            fail(error)
        }
    }

    func start() {
        guard !busy, let selected else { return }
        let credential: DisplayCredential
        do {
            _ = try BlackHoleDevice.find()
            blackHoleAvailable = true
            credential = try store.credentials(for: selected)
        } catch {
            refreshAudioDevice()
            fail(error)
            return
        }
        let retry = autoReconnect
        let job = begin(.connecting, message: "正在连接 \(selected.name)…")
        worker.async { [weak self] in
            let result = Result {
                try Self.run(credential: credential, autoReconnect: retry, control: job.control) { event in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.session?.id == job.id else { return }
                        self.update(event, displayID: selected.id)
                    }
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.finish(job.id) else { return }
                if case let .failure(error) = result { self.fail(error) }
            }
        }
    }

    func stop() {
        let previous = phase
        session?.control.cancel()
        session = nil
        phase = .idle
        format = nil
        level = 0
        if previous.isStreaming {
            message = "接收已停止。"
        } else {
            message = "操作已取消。"
        }
    }

    private func begin(_ phase: Phase, message: String) -> (id: UUID, control: SessionControl) {
        let job = (id: UUID(), control: SessionControl(gain: Float(gain)))
        session = job
        self.phase = phase
        self.message = message
        return job
    }

    private func finish(_ id: UUID) -> Bool {
        guard session?.id == id else { return false }
        session = nil
        phase = .idle
        level = 0
        format = nil
        return true
    }

    private func fail(_ error: Error) {
        phase = .failed
        message = error.localizedDescription
        level = 0
        format = nil
    }

    private func updateAddress(_ address: String, for id: UUID) {
        guard let index = displays.firstIndex(where: { $0.id == id }), displays[index].address != address else { return }
        var updated = displays
        updated[index].address = address
        if (try? store.saveDisplays(updated)) != nil { displays = updated }
    }

    private func update(_ event: StreamEvent, displayID: UUID) {
        switch event {
        case let .located(address):
            updateAddress(address, for: displayID)
        case let .connecting(address):
            phase = .connecting
            message = "正在连接 \(address)…"
        case let .receiving(format, address):
            phase = .receiving
            self.format = format
            blackHoleAvailable = true
            message = "正在将 \(address) 的麦克风音频写入 BlackHole 2ch。"
        case let .level(peak):
            level = peak
        case let .retry(reason, delay):
            phase = .retrying
            level = 0
            format = nil
            message = "\(reason)。\(Int(delay)) 秒后重试。"
        }
    }

    nonisolated private static func run(
        credential: DisplayCredential, autoReconnect: Bool, control: SessionControl, report: (StreamEvent) -> Void
    ) throws {
        var credential = credential
        let client = MicProtocol()
        var retryDelay: TimeInterval = 2
        while true {
            try control.check()
            var receivedAudio = false
            do {
                let device = try BlackHoleDevice.find()
                let previousAddress = credential.display.address
                if autoReconnect {
                    let signed = try? client.scan(manual: previousAddress, credentials: [credential],
                                                  pairedOnly: true, control: control)
                    try control.check()
                    if let address = signed?.first?.address, address != previousAddress {
                        credential.display.address = address
                        report(.located(address))
                    }
                }
                let address = credential.display.address
                report(.connecting(address))
                var format: StreamFormat?
                var output: BlackHoleOutput?
                var nextMeter: TimeInterval = 0
                var peak: Float = 0
                try client.stream(address: address, token: credential.token, control: control) { incoming in
                    format = incoming
                    output = try BlackHoleOutput(device: device, sourceFormat: incoming)
                } receive: { data in
                    guard let output, let format else { throw MicError.invalidFormat }
                    peak = max(peak, try output.enqueue(data, control: control))
                    if !receivedAudio {
                        receivedAudio = true
                        report(.receiving(format, address))
                    }
                    let now = ProcessInfo.processInfo.systemUptime
                    if now >= nextMeter {
                        report(.level(peak))
                        peak = 0
                        nextMeter = now + 0.1
                    }
                }
            } catch {
                try control.check()
                if case MicError.tokenRejected = error { throw error }
                if !autoReconnect { throw error }
                if receivedAudio { retryDelay = 2 }
                report(.retry(error.localizedDescription, retryDelay))
                try control.wait(retryDelay)
                retryDelay = min(retryDelay * 2, 8)
            }
        }
    }
}
