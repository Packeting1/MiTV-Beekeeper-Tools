import AppKit
import Foundation
import ServiceManagement
import SwiftUI

// 界面结构与 Windows 版对齐：左侧「添加电视 / 选择电视 / 关于」三页，操作期间遮罩，底部提示条 5 秒后消失。
struct ReceiverView: View {
    private enum Page { case add, pick, about }

    @ObservedObject var receiver: ReceiverModel
    @State private var page: Page
    @State private var selectedFound: String?
    @State private var selectedPaired: UUID?
    private let ticker = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    private static let repoURL = URL(string: "https://github.com/Packeting1/MiTV-Beekeeper-Tools")!
    private static let blackHoleURL = URL(string: "https://existential.audio/blackhole/")!

    init(receiver: ReceiverModel) {
        _receiver = ObservedObject(wrappedValue: receiver)
        _page = State(initialValue: receiver.displays.isEmpty ? .add : .pick)
    }

    var body: some View {
        ZStack {
            HStack(spacing: 0) {
                sidebar
                Divider()
                ZStack(alignment: .topLeading) {
                    switch page {
                    case .add: addPage
                    case .pick: pickPage
                    case .about: aboutPage
                    }
                }
                .padding(EdgeInsets(top: 18, leading: 24, bottom: 8, trailing: 24))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .disabled(receiver.mask != nil)

            if let text = receiver.mask { maskView(text) }

            if let notice = receiver.notice {
                VStack {
                    Spacer()
                    noticeView(notice)
                }
                .padding(.bottom, 24)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .frame(width: 740, height: 500)
        .background(Color(nsColor: .windowBackgroundColor))
        .animation(.easeInOut(duration: 0.2), value: receiver.notice)
        .animation(.easeInOut(duration: 0.15), value: receiver.mask)
        .onAppear {
            receiver.refreshAudioDevice()
            receiver.refreshLoginItem()
            if receiver.updateState == .unchecked { receiver.checkUpdate(manual: false) }
        }
        .onReceive(ticker) { _ in
            receiver.refreshAudioDevice()
            receiver.refreshLoginItem()
        }
    }

    // MARK: 侧栏

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("MiTvMic")
                .font(.system(size: 17, weight: .semibold))
                .padding(.leading, 22)
            Text("电视麦克风")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .padding(.leading, 22)
                .padding(.top, 2)
                .padding(.bottom, 18)
            navButton("添加电视", .add)
            navButton("选择电视", .pick)
            navButton("关于", .about, badge: receiver.updateAvailable)
            Spacer()
        }
        .padding(.top, 18)
        .frame(width: 150)
        .frame(maxHeight: .infinity)
        .background(Color.primary.opacity(0.05))
    }

    private func navButton(_ title: String, _ target: Page, badge: Bool = false) -> some View {
        Button {
            page = target
        } label: {
            HStack(spacing: 5) {
                Text(title)
                if badge {
                    Circle().fill(Color.red).frame(width: 8, height: 8).offset(y: -4)
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, 18)
            .frame(height: 38)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(page == target ? Color.accentColor.opacity(0.18) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .foregroundStyle(page == target ? Color.primary : Color.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.bottom, 4)
    }

    // MARK: 通用部件

    private func pageHeader(_ title: String, _ hint: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 18, weight: .semibold))
            Text(hint)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 14)
    }

    private func columnHead(_ title: String, width: CGFloat? = nil) -> some View {
        Text(title)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .frame(width: width, alignment: .leading)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
    }

    private func listBox<Content: View>(height: CGFloat, @ViewBuilder _ content: () -> Content) -> some View {
        ScrollView {
            VStack(spacing: 1) { content() }
                .padding(2)
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(height: height)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
    }

    private func rowBackground(_ selected: Bool) -> Color {
        selected ? Color.accentColor.opacity(0.18) : Color.clear
    }

    // MARK: 添加电视

    private var addPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            pageHeader("添加电视", "扫描后选中一台电视并点击「配对」，再在电视上用遥控器选择「允许」")
            HStack(spacing: 0) {
                columnHead("名称")
                columnHead("地址", width: 150)
                columnHead("状态", width: 100)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
            listBox(height: 150) {
                ForEach(receiver.found) { display in foundRow(display) }
            }
            HStack(spacing: 8) {
                Text("无法扫描到电视时，请手动输入电视 IP")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                TextField("", text: $receiver.manualAddress)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { receiver.scan() }
                Button("扫描电视") { receiver.scan() }
                    .buttonStyle(.borderedProminent)
                Button("配对") { pairSelectedFound() }
                    .disabled(pairTarget == nil)
            }
            .padding(.top, 12)
        }
    }

    private func isPaired(_ display: DiscoveredDisplay) -> Bool {
        receiver.displays.contains { $0.id == display.pairingID || $0.address == display.address }
    }

    private var pairTarget: DiscoveredDisplay? {
        guard let id = selectedFound,
              let display = receiver.found.first(where: { $0.id == id }), !isPaired(display) else { return nil }
        return display
    }

    private func pairSelectedFound() {
        if let display = pairTarget { receiver.pair(address: display.address, name: display.name) }
    }

    private func foundRow(_ display: DiscoveredDisplay) -> some View {
        HStack(spacing: 0) {
            Text(display.name.isEmpty ? "电视" : display.name)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(display.address)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 150, alignment: .leading)
            Text(isPaired(display) ? "已配对" : "")
                .foregroundStyle(Color.accentColor)
                .frame(width: 100, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(rowBackground(selectedFound == display.id), in: RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .onTapGesture { selectedFound = display.id }
    }

    // MARK: 选择电视

    private var pickPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            pageHeader("选择电视", "右键点击电视可启用、停用、设置自动重连或删除配对。")
            HStack(spacing: 0) {
                columnHead("名称")
                columnHead("地址", width: 150)
                columnHead("状态", width: 100)
                columnHead("自动重连", width: 90)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
            listBox(height: 110) {
                ForEach(receiver.displays) { display in pairedRow(display) }
            }
            processCard
                .padding(.top, 18)
        }
    }

    private func pairedRow(_ display: SavedDisplay) -> some View {
        HStack(spacing: 0) {
            Text(ReceiverModel.title(display))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(display.address)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 150, alignment: .leading)
            Text(receiver.rowState(display))
                .foregroundStyle(Color.accentColor)
                .frame(width: 100, alignment: .leading)
            Text(receiver.reconnectState(display))
                .foregroundStyle(Color.accentColor)
                .frame(width: 90, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(rowBackground(selectedPaired == display.id), in: RoundedRectangle(cornerRadius: 5))
        .contentShape(Rectangle())
        .onTapGesture { selectedPaired = display.id }
        .contextMenu {
            let active = receiver.isActive(display.id)
            Button(active ? "停用" : "启用") {
                selectedPaired = display.id
                if active { receiver.deselect() } else { receiver.use(display.id) }
            }
            Toggle("自动查找并重连", isOn: Binding(
                get: { receiver.autoReconnect(display.id) },
                set: { _ in receiver.toggleAutoReconnect(display.id) }
            ))
            Button("删除配对", role: .destructive) { receiver.remove(display.id) }
        }
    }

    private var processStatusText: String {
        "后台进程：" + (receiver.serviceRunning ? "运行中" : "已停止")
            + "　虚拟声卡 \(BlackHoleDevice.name)：" + (receiver.blackHoleAvailable ? "可用" : "未安装")
    }

    private var processCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("后台进程")
                .font(.system(size: 13, weight: .semibold))
            HStack(spacing: 8) {
                Circle()
                    .fill(receiver.serviceRunning ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(processStatusText)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.top, 10)
            .padding(.leading, 4)
            if !receiver.linkLine.isEmpty {
                Text(receiver.linkLine)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
                    .padding(.leading, 20)
            }
            HStack(spacing: 16) {
                Toggle("开机自启（仅后台运行）", isOn: Binding(
                    get: { receiver.loginItemOn },
                    set: { receiver.setLoginItem($0) }
                ))
                Toggle("在菜单栏显示", isOn: $receiver.showMenuBar)
                    .help("后台运行时显示 MiTvMic 菜单栏图标")
                if receiver.loginItemStatus == .requiresApproval {
                    Button("打开登录项设置") { SMAppService.openSystemSettingsLoginItems() }
                }
            }
            .padding(.top, 10)
            .padding(.leading, 4)
            HStack(spacing: 10) {
                Text("麦克风增益")
                    .foregroundStyle(.secondary)
                Slider(value: $receiver.gain, in: 0...3, step: 0.05)
                    .frame(width: 160)
                Text(receiver.gain.formatted(.number.precision(.fractionLength(2))) + "×")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .leading)
                Spacer(minLength: 0)
            }
            .padding(.top, 10)
            .padding(.leading, 4)
            .help("放大或缩小输出到虚拟声卡的音量，默认 1.00×")
            HStack(spacing: 8) {
                Spacer()
                if !receiver.blackHoleAvailable {
                    Button("下载 BlackHole") { NSWorkspace.shared.open(Self.blackHoleURL) }
                    Button("重新检测") { receiver.refreshAudioDevice() }
                }
                if receiver.blackHoleAvailable, receiver.phase == .receiving, !receiver.blackHoleIsDefaultInput {
                    Button("设为默认麦克风") { receiver.useSystemInput() }
                        .help("把 \(BlackHoleDevice.name) 设为系统默认声音输入")
                }
                Button(receiver.serviceRunning ? "停止后台进程" : "启动后台进程") {
                    receiver.setServiceRunning(!receiver.serviceRunning)
                }
            }
            .padding(.top, 8)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)))
    }

    // MARK: 关于

    private var updateText: String {
        switch receiver.updateState {
        case .unchecked: return "尚未检查"
        case .checking: return "正在检查…"
        case .failed: return "检查失败"
        case .latest: return "已是最新版本"
        case let .available(version, _): return "发现新版本 \(version)"
        }
    }

    private var aboutPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            pageHeader("关于", "将小米电视的麦克风用作电脑麦克风")
            aboutLine { Text("当前版本：\(AppVersion.text)") }
            HStack(spacing: 14) {
                Text("更新状态：\(updateText)")
                    .foregroundStyle(.secondary)
                updateButton
            }
            .frame(minHeight: 36, alignment: .leading)
            aboutLine {
                Text("虚拟声卡驱动：")
                Link("BlackHole（Existential Audio）", destination: Self.blackHoleURL)
            }
            aboutLine {
                Text("项目地址：")
                Link("github.com/Packeting1/MiTV-Beekeeper-Tools", destination: Self.repoURL)
            }
            aboutLine { Text("贡献者：@sghcf") }
        }
    }

    @ViewBuilder private var updateButton: some View {
        if case let .available(_, url) = receiver.updateState {
            Button("前往下载") { NSWorkspace.shared.open(url) }
                .buttonStyle(.borderedProminent)
                .overlay(alignment: .topTrailing) {
                    Circle().fill(Color.red).frame(width: 10, height: 10).offset(x: 4, y: -4)
                }
        } else {
            Button("检查更新") { receiver.checkUpdate(manual: true) }
                .disabled(receiver.updateState == .checking)
        }
    }

    private func aboutLine<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 0) { content() }
            .foregroundStyle(.secondary)
            .frame(height: 24, alignment: .leading)
    }

    // MARK: 遮罩与提示条

    private func maskView(_ text: String) -> some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor).opacity(0.9)
            VStack(spacing: 16) {
                Text(text)
                    .font(.system(size: 16))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 520)
                if receiver.work == .pairing {
                    Button("取消") { receiver.cancelJob() }
                }
            }
        }
        .transition(.opacity)
    }

    private func noticeView(_ notice: ReceiverModel.Notice) -> some View {
        let tint = notice.ok ? Color.green : Color.red
        return Text(notice.text)
            .font(.system(size: 12.5))
            .multilineTextAlignment(.center)
            .frame(maxWidth: 520)
            .fixedSize(horizontal: true, vertical: true)
            .padding(.horizontal, 18)
            .padding(.vertical, 9)
            .background(tint.opacity(0.22), in: RoundedRectangle(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(tint.opacity(0.55)))
    }
}
