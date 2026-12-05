import AppKit
import Foundation
import SwiftUI

struct ReceiverView: View {
    @ObservedObject var receiver: ReceiverModel
    @State private var confirmRemove = false

    private var statusColor: Color {
        switch receiver.phase {
        case .receiving: return .green
        case .failed: return .red
        case .pairing, .retrying: return .orange
        case .scanning, .connecting: return .accentColor
        case .idle: return .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            header
            HStack(alignment: .top, spacing: 16) {
                displaysCard
                microphoneCard
            }
            footer
        }
        .padding(24)
        .frame(minWidth: 740, minHeight: 476, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .alert("移除本机配对？", isPresented: $confirmRemove) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) { receiver.removeSelected() }
        } message: {
            Text("以后使用这台显示器时，需要在显示器上重新确认配对。")
        }
    }

    private var header: some View {
        HStack(spacing: 13) {
            Image(systemName: "mic.fill")
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 47, height: 47)
                .background(Color.accentColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 13))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("MiTvMic")
                    .font(.system(size: 28, weight: .semibold))
                Text("在 Mac 上使用显示器麦克风")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Label {
                Text(receiver.phase.title)
                    .font(.callout.weight(.medium))
            } icon: {
                if receiver.phase == .scanning || receiver.phase == .pairing || receiver.phase == .connecting {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 7, height: 7)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(statusColor.opacity(0.11), in: Capsule())
        }
    }

    private var displaysCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionTitle("显示器", icon: "display")
            VStack(alignment: .leading, spacing: 8) {
                Text("已配对")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                if receiver.displays.isEmpty {
                    Text("暂无配对")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                } else {
                    HStack {
                        Picker("已配对显示器", selection: $receiver.selectedID) {
                            if receiver.selectedID == nil {
                                Text("未选择").tag(Optional<UUID>.none)
                            }
                            ForEach(receiver.displays) { display in
                                Text("\(display.name)  ·  \(display.address)").tag(Optional(display.id))
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: .infinity)
                        Button {
                            confirmRemove = true
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .help("移除选中的配对")
                        .accessibilityLabel("移除选中的配对")
                    }
                    .disabled(receiver.busy)
                    Button("重新配对") { receiver.pairSelectedAgain() }
                        .disabled(receiver.busy || receiver.selected == nil)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    TextField("显示器 IPv4 地址（可选）", text: $receiver.manualAddress)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { receiver.scan() }
                    Button("扫描") { receiver.scan() }
                    Button("配对") { receiver.pairAtEnteredAddress() }
                        .disabled(receiver.trimmedAddress.isEmpty)
                }
                .disabled(receiver.busy)
                discoveryResults
            }
            Spacer(minLength: 0)
        }
        .padding(17)
        .frame(maxWidth: .infinity, minHeight: 300, maxHeight: .infinity, alignment: .topLeading)
        .background(cardBackground)
    }

    @ViewBuilder private var discoveryResults: some View {
        if receiver.found.isEmpty {
            Text("可扫描同一局域网，也可输入 IP 直接配对。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(receiver.found) { display in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(display.name).lineLimit(1)
                                Text(display.address)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if receiver.displays.contains(where: {
                                $0.id == display.pairingID || $0.address == display.address
                            }) {
                                Text("已配对").font(.caption).foregroundStyle(.secondary)
                            } else {
                                Button("配对") { receiver.pair(address: display.address, name: display.name) }
                                    .disabled(receiver.busy)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                    }
                }
            }
            .frame(maxHeight: 100)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.55),
                        in: RoundedRectangle(cornerRadius: 7))
        }
    }

    private var microphoneCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionTitle("麦克风", icon: "waveform")
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("BlackHole 2ch").font(.headline)
                    Text(receiver.blackHoleAvailable ? "虚拟麦克风可用" : "未检测到虚拟麦克风")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if !receiver.blackHoleAvailable {
                        HStack(spacing: 4) {
                            Text("安装：")
                            Text("brew install blackhole-2ch")
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if receiver.blackHoleAvailable {
                    Button("设为系统输入") { receiver.useSystemInput() }
                } else {
                    HStack(spacing: 8) {
                        Button("重新检测") { receiver.refreshAudioDevice() }
                        if let url = URL(string: "https://existential.audio/blackhole/") {
                            Link("下载 BlackHole", destination: url)
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("输入电平")
                        .font(.callout.weight(.medium))
                    Spacer()
                    if let format = receiver.format {
                        Text("\(format.rate.formatted(.number.grouping(.never))) Hz · \(format.channels) 声道 · \(format.bits) 位")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 4) {
                    let filled = Int(ceil(sqrt(Double(receiver.level)) * 22))
                    ForEach(0..<22) { index in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(index < filled ? (index >= 20 ? Color.orange : Color.green)
                                  : Color(nsColor: .separatorColor).opacity(0.48))
                    }
                }
                .frame(height: 13)
                .accessibilityLabel("输入电平")
                .accessibilityValue("\(Int(receiver.level * 100))%")
            }
            HStack(spacing: 9) {
                Slider(value: $receiver.gain, in: 0...3, step: 0.05) { Text("增益") }
                Text(receiver.gain.formatted(.number.precision(.fractionLength(2))) + "×")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            HStack {
                Toggle("自动查找并重连", isOn: Binding(
                    get: { receiver.autoReconnect },
                    set: { receiver.setAutoReconnect($0) }
                ))
                .disabled(receiver.selected == nil || receiver.phase == .scanning || receiver.phase == .pairing)
                .help("按当前显示器保存；断线后扫描局域网，跟随电视 IP 变化；关闭时只重连保存的地址")
                Spacer()
                if receiver.phase.isStreaming {
                    Button("停止接收") { receiver.stop() }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("开始接收") { receiver.start() }
                        .buttonStyle(.borderedProminent)
                        .disabled(receiver.busy || receiver.selected == nil || !receiver.blackHoleAvailable)
                }
            }
        }
        .padding(17)
        .frame(maxWidth: .infinity, minHeight: 300, maxHeight: .infinity, alignment: .topLeading)
        .background(cardBackground)
    }

    private var footer: some View {
        HStack(spacing: 9) {
            Image(systemName: receiver.phase == .failed ? "exclamationmark.circle" : "info.circle")
                .foregroundStyle(statusColor)
                .accessibilityHidden(true)
            Text(receiver.message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if receiver.phase == .scanning || receiver.phase == .pairing {
                Button("取消") { receiver.cancel() }
            }
        }
        .frame(minHeight: 24)
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 13)
            .fill(Color(nsColor: .controlBackgroundColor))
            .overlay {
                RoundedRectangle(cornerRadius: 13)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.62))
            }
    }

    private func sectionTitle(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.system(size: 16, weight: .semibold))
    }
}
