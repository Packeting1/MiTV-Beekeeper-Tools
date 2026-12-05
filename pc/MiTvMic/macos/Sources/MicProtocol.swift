import CryptoKit
import Darwin
import Foundation

enum MicError: LocalizedError {
    case network(String, Int32)
    case timeout(String)
    case disconnect
    case invalidAddress
    case noNetwork
    case invalidHandshake
    case invalidFormat
    case invalidToken
    case tokenRejected
    case pairingRejected
    case pairingTimeout
    case audio(String)

    var errorDescription: String? {
        switch self {
        case let .network(operation, code):
            return "\(operation)失败（\(String(cString: strerror(code)))）"
        case let .timeout(operation): return "\(operation)超时"
        case .disconnect: return "显示器关闭了音频连接"
        case .invalidAddress: return "请输入有效的 IPv4 地址"
        case .noNetwork: return "找不到可扫描的局域网接口，可尝试直接输入显示器 IP"
        case .invalidHandshake: return "显示器返回了无法识别的握手响应"
        case .invalidFormat: return "显示器返回了无法使用的音频格式"
        case .invalidToken: return "显示器返回的配对口令格式有误"
        case .tokenRejected: return "显示器已拒绝保存的配对口令，请重新配对"
        case .pairingRejected: return "显示器拒绝了配对，或确认已超时"
        case .pairingTimeout: return "配对超时。请确认显示器已开启「麦克风推流」"
        case let .audio(message): return message
        }
    }
}

// The condition protects both properties read by the UI and the receiver queue.
final class SessionControl: @unchecked Sendable {
    private let condition = NSCondition()
    private var cancelled = false
    private var currentGain: Float
    private var currentAutoFind: Bool

    init(gain: Float = 1, autoFind: Bool = false) {
        currentGain = gain
        currentAutoFind = autoFind
    }

    var gain: Float {
        get {
            condition.lock()
            defer { condition.unlock() }
            return currentGain
        }
        set {
            condition.lock()
            currentGain = newValue
            condition.unlock()
        }
    }

    var autoFind: Bool {
        get {
            condition.lock()
            defer { condition.unlock() }
            return currentAutoFind
        }
        set {
            condition.lock()
            currentAutoFind = newValue
            condition.unlock()
        }
    }

    func cancel() {
        condition.lock()
        cancelled = true
        condition.broadcast()
        condition.unlock()
    }

    func check() throws {
        condition.lock()
        defer { condition.unlock() }
        if cancelled { throw CancellationError() }
    }

    func wait(_ seconds: TimeInterval) throws {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date(timeIntervalSinceNow: seconds)
        while !cancelled && condition.wait(until: deadline) {}
        if cancelled { throw CancellationError() }
    }
}

struct SavedDisplay: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var address: String
}

struct DisplayCredential {
    var display: SavedDisplay
    let token: String
}

struct DiscoveredDisplay: Identifiable, Equatable {
    let address: String
    let name: String
    let pairingID: UUID?
    var id: String { address }
}

struct StreamFormat: Equatable {
    let rate: Int
    let channels: Int
    let bits: Int

    init(header: Data) throws {
        guard header.count == 6 else { throw MicError.invalidFormat }
        let bytes = Array(header)
        rate = bytes.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        channels = Int(bytes[4])
        bits = Int(bytes[5])
        guard (8_000...384_000).contains(rate), (1...32).contains(channels),
              [16, 24, 32].contains(bits) else { throw MicError.invalidFormat }
    }

    var bytesPerSample: Int { bits / 8 }
    var chunkSize: Int { rate / 50 * channels * bytesPerSample }
}

struct MicProtocol {
    var port: UInt16 = 9777

    private struct Target {
        let fd: Int32
        let address: sockaddr_in
    }

    static func isIPv4(_ input: String) -> Bool { ipv4(input) != nil }

    static func validToken(_ token: String) -> Bool {
        token.utf8.count == 16 && token.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    // The signed reply identifies an already paired display even after its IP changes.
    func scan(manual: String = "", credentials: [DisplayCredential] = [], pairedOnly: Bool = false,
              control: SessionControl) throws -> [DiscoveredDisplay] {
        try control.check()
        let nonce = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        var requests = pairedOnly ? [] : [Data("MITVMIC?".utf8)]
        for entry in credentials {
            let mac = Self.proof("find \(nonce)", token: entry.token)
            requests.append(Data("MITVMIC-FIND? \(nonce) \(mac)".utf8))
        }
        guard !requests.isEmpty else { return [] }

        var targets = broadcastTargets()
        defer { targets.forEach { _ = Darwin.close($0.fd) } }
        if !manual.isEmpty {
            let address = try endpoint(manual)
            targets.append(Target(fd: try Self.openSocket(SOCK_DGRAM, IPPROTO_UDP), address: address))
        }
        guard !targets.isEmpty else { throw MicError.noNetwork }

        var displays: [String: DiscoveredDisplay] = [:]
        let started = Self.now
        let deadline = started + 1.55
        var nextSend = started
        var sentAny = false
        var sendError: Error?
        while Self.now < deadline {
            try control.check()
            if Self.now >= nextSend {
                for target in targets {
                    for request in requests {
                        do {
                            try Self.sendDatagram(request, to: target)
                            sentAny = true
                        } catch {
                            sendError = error
                        }
                    }
                }
                if !sentAny, let sendError { throw sendError }
                nextSend += 0.65
            }
            var polls = targets.map { pollfd(fd: $0.fd, events: Int16(POLLIN), revents: 0) }
            let ready = poll(&polls, nfds_t(polls.count), 80)
            if ready < 0 {
                if errno == EINTR { continue }
                throw MicError.network("扫描局域网", errno)
            }
            if ready == 0 { continue }
            // poll 的错误事件必须消费掉，否则会立即再次返回，形成忙循环。
            var failed: Set<Int32> = []
            for (index, event) in polls.enumerated() {
                if event.revents & Int16(POLLIN) != 0 {
                    guard let (reply, source) = try? Self.receiveDatagram(event.fd),
                          UInt16(bigEndian: source.sin_port) == port else { continue }
                    let address = Self.addressString(source.sin_addr)
                    if reply.hasPrefix("MITVMIC-FOUND ") {
                        let proof = String(reply.dropFirst("MITVMIC-FOUND ".count))
                        if let entry = credentials.first(where: {
                            Self.proof("found \(nonce) \(address)", token: $0.token) == proof
                        }) {
                            let display = DiscoveredDisplay(address: address, name: entry.display.name,
                                                            pairingID: entry.display.id)
                            if pairedOnly { return [display] }
                            displays[address] = display
                        }
                    } else if !pairedOnly, reply.hasPrefix("MITVMIC "), displays[address] == nil {
                        let name = String(reply.dropFirst("MITVMIC ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                        displays[address] = DiscoveredDisplay(address: address, name: name.isEmpty ? address : name,
                                                              pairingID: nil)
                    }
                } else if event.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 {
                    failed.insert(targets[index].fd)
                }
            }
            if !failed.isEmpty {
                for target in targets where failed.contains(target.fd) {
                    _ = Darwin.close(target.fd)
                }
                targets.removeAll { failed.contains($0.fd) }
                if targets.isEmpty { break }
            }
        }
        return displays.values.sorted { $0.address < $1.address }
    }

    func pair(address: String, computerName: String, control: SessionControl) throws -> String {
        let endpoint = try endpoint(address)
        let target = Target(fd: try Self.openSocket(SOCK_DGRAM, IPPROTO_UDP), address: endpoint)
        defer { _ = Darwin.close(target.fd) }

        let name = computerName.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(48)
        let request = Data("MITVMIC-PAIR? \(name)".utf8)
        let deadline = Self.now + 60
        var nextSend = Self.now
        while Self.now < deadline {
            try control.check()
            if Self.now >= nextSend {
                try Self.sendDatagram(request, to: target)
                nextSend = Self.now + 1
            }
            var event = pollfd(fd: target.fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&event, 1, 90)
            if ready < 0 {
                if errno == EINTR { continue }
                throw MicError.network("等待显示器响应", errno)
            }
            if ready == 0 { continue }
            if event.revents & Int16(POLLIN) == 0 {
                if event.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 {
                    throw MicError.network("等待显示器响应", ECONNREFUSED)
                }
                continue
            }
            guard let (reply, source) = try? Self.receiveDatagram(target.fd),
                  source.sin_addr.s_addr == endpoint.sin_addr.s_addr, source.sin_port == endpoint.sin_port else {
                continue
            }
            if reply == "MITVMIC-DENY" { throw MicError.pairingRejected }
            if reply.hasPrefix("MITVMIC-TOKEN ") {
                let token = String(reply.dropFirst("MITVMIC-TOKEN ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard Self.validToken(token) else { throw MicError.invalidToken }
                return token
            }
        }
        throw MicError.pairingTimeout
    }

    func stream(address: String, token: String, control: SessionControl,
                prepare: (StreamFormat) throws -> Void,
                receive: (Data) throws -> Void) throws {
        guard Self.validToken(token) else { throw MicError.invalidToken }
        let fd = try Self.openSocket(SOCK_STREAM, IPPROTO_TCP)
        defer { _ = Darwin.close(fd) }
        var enabled: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled)))
        _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled)))
        let endpoint = try endpoint(address)
        let connected = Self.withAddress(endpoint) { Darwin.connect(fd, $0, $1) }
        if connected < 0 {
            guard errno == EINPROGRESS else { throw MicError.network("连接显示器", errno) }
            try Self.waitFor(fd, Int16(POLLOUT), deadline: Self.now + 3, operation: "连接显示器", control: control)
            var socketError: Int32 = 0
            var size = socklen_t(MemoryLayout.size(ofValue: socketError))
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &size) == 0 else {
                throw MicError.network("查询连接", errno)
            }
            guard socketError == 0 else { throw MicError.network("连接显示器", socketError) }
        }
        try Self.writeAll(Data(token.utf8), to: fd, control: control)
        let tag = try Self.readExactly(4, from: fd, operation: "等待显示器握手", control: control)
        if tag == Data("TVNO".utf8) { throw MicError.tokenRejected }
        guard tag == Data("TVMC".utf8) else { throw MicError.invalidHandshake }
        let header = try Self.readExactly(6, from: fd, operation: "读取音频格式", control: control)
        let format = try StreamFormat(header: header)
        try control.check()
        try prepare(format)
        while true {
            let chunk = try Self.readExactly(format.chunkSize, from: fd, operation: "接收音频", control: control)
            try control.check()
            try receive(chunk)
        }
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private static func proof(_ message: String, token: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: Data(token.utf8)))
        return Data(mac).base64EncodedString()
    }

    private static func ipv4(_ text: String) -> in_addr? {
        var address = in_addr()
        return inet_pton(AF_INET, text, &address) == 1 ? address : nil
    }

    private static func addressString(_ address: in_addr) -> String {
        var address = address
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        _ = inet_ntop(AF_INET, &address, &buffer, socklen_t(buffer.count))
        return String(cString: buffer)
    }

    private func endpoint(_ input: String) throws -> sockaddr_in {
        guard let address = Self.ipv4(input) else { throw MicError.invalidAddress }
        return Self.endpoint(address, port: port)
    }

    private static func endpoint(_ address: in_addr, port: UInt16) -> sockaddr_in {
        var endpoint = sockaddr_in()
        endpoint.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        endpoint.sin_family = sa_family_t(AF_INET)
        endpoint.sin_port = port.bigEndian
        endpoint.sin_addr = address
        return endpoint
    }

    private static func withAddress<T>(_ endpoint: sockaddr_in,
                                       _ work: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var endpoint = endpoint
        return withUnsafePointer(to: &endpoint) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                work($0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private static func openSocket(_ type: Int32, _ proto: Int32) throws -> Int32 {
        let fd = socket(AF_INET, type, proto)
        guard fd >= 0 else { throw MicError.network("创建网络连接", errno) }
        if fcntl(fd, F_SETFL, O_NONBLOCK) < 0 {
            let error = errno
            _ = Darwin.close(fd)
            throw MicError.network("设置网络连接", error)
        }
        return fd
    }

    private func broadcastTargets() -> [Target] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let interfaces else { return [] }
        defer { freeifaddrs(interfaces) }

        var results: [Target] = []
        var seen: Set<UInt32> = []
        var current: UnsafeMutablePointer<ifaddrs>? = interfaces
        while let interface = current {
            let info = interface.pointee
            current = info.ifa_next
            let required = UInt32(IFF_UP | IFF_BROADCAST)
            guard info.ifa_flags & required == required, info.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let address = info.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                  let mask = info.ifa_netmask else { continue }
            let local = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let netmask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            guard seen.insert(local.s_addr).inserted, let fd = try? Self.openSocket(SOCK_DGRAM, IPPROTO_UDP) else { continue }
            var yes: Int32 = 1
            let option = setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
            let bound = Self.withAddress(Self.endpoint(local, port: 0)) { Darwin.bind(fd, $0, $1) }
            if option == 0, bound == 0 {
                let broadcast = in_addr(s_addr: local.s_addr | ~netmask.s_addr)
                results.append(Target(fd: fd, address: Self.endpoint(broadcast, port: port)))
            } else {
                _ = Darwin.close(fd)
            }
        }
        return results
    }

    private static func sendDatagram(_ data: Data, to target: Target) throws {
        let sent = withAddress(target.address) { pointer, length in
            data.withUnsafeBytes { sendto(target.fd, $0.baseAddress, $0.count, 0, pointer, length) }
        }
        guard sent == data.count else { throw MicError.network("发送局域网请求", errno) }
    }

    private static func receiveDatagram(_ fd: Int32) throws -> (String, sockaddr_in) {
        var storage = [UInt8](repeating: 0, count: 1024)
        var source = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = withUnsafeMutablePointer(to: &source) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(fd, &storage, storage.count, 0, $0, &length)
            }
        }
        guard count >= 0 else { throw MicError.network("读取局域网响应", errno) }
        return (String(decoding: storage.prefix(count), as: UTF8.self), source)
    }

    private static func waitFor(_ fd: Int32, _ events: Int16, deadline: TimeInterval,
                                operation: String, control: SessionControl) throws {
        while true {
            try control.check()
            let remaining = deadline - now
            guard remaining > 0 else { throw MicError.timeout(operation) }
            var event = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&event, 1, Int32(min(100, ceil(remaining * 1000))))
            if result > 0 { return }
            if result < 0, errno != EINTR { throw MicError.network(operation, errno) }
        }
    }

    private static func writeAll(_ data: Data, to fd: Int32, control: SessionControl) throws {
        var sent = 0
        let deadline = now + 3
        while sent < data.count {
            try waitFor(fd, Int16(POLLOUT), deadline: deadline, operation: "发送配对口令", control: control)
            let count = data.withUnsafeBytes { send(fd, $0.baseAddress!.advanced(by: sent), $0.count - sent, 0) }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw MicError.network("发送配对口令", errno)
            }
            guard count > 0 else { throw MicError.disconnect }
            sent += count
        }
    }

    private static func readExactly(_ count: Int, from fd: Int32, operation: String,
                                    control: SessionControl) throws -> Data {
        var data = Data(count: count)
        var offset = 0
        let deadline = now + 5
        while offset < count {
            try waitFor(fd, Int16(POLLIN), deadline: deadline, operation: operation, control: control)
            let received = data.withUnsafeMutableBytes { recv(fd, $0.baseAddress!.advanced(by: offset), count - offset, 0) }
            if received < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw MicError.network(operation, errno)
            }
            guard received > 0 else { throw MicError.disconnect }
            offset += received
        }
        return data
    }
}
