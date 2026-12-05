# MiTvMic for Mac

在 Mac 上接收 REDMI G Pro 27U 的麦克风音频。客户端兼容 MiTV Beekeeper Tools 的 MicStream，支持局域网扫描、IPv4 手动配对、实时电平、增益和断线重连。

## 使用

1. 在显示器的快捷设置里打开「专业功能 → 麦克风推流」。Mac 和显示器需要连在同一局域网。
2. 打开 `dist/MiTvMic for Mac.app`。macOS 首次提示本地网络权限时选择「允许」。点「扫描」，或输入显示器的 IPv4 地址。点击「配对」后，在显示器上用遥控器选「允许」。
3. 选中已配对的显示器，点「开始接收」。在会议或录音软件的麦克风菜单里选择 **BlackHole 2ch**，也可以在 MiTvMic 里点「设为系统输入」。

关闭窗口后，MiTvMic 会留在 macOS 菜单栏，正在接收的音频和断线重连会继续运行。点菜单栏的麦克风图标可以重新打开窗口、开始或停止接收。选择「退出 MiTvMic」或在主窗口按 ⌘Q 可以结束接收并退出应用。

需要开机自启时，在麦克风菜单中勾选「登录时启动」。下次登录 Mac 后，MiTvMic 会在菜单栏中待命，点「开始接收」即可收音。若菜单显示「待允许」，可从菜单打开 macOS 的登录项设置。

应用需要 macOS 13 或更高版本和 [BlackHole 2ch](https://existential.audio/blackhole/)。配对口令保存在 Mac 钥匙串。「断线时重连」作用于当前接收会话。

如果更新后提示无法读取旧配对口令，在应用里选中显示器，点「重新配对」，再用遥控器在显示器上选「允许」。这一步在显示器上确认即可。

当前 MicStream 发送端同一时间只向一台电脑推流。如果 Mac 和 Windows 同时开启接收，双方可能在重连时互相抢占。需要切换电脑时，可以先在当前客户端停止接收。

## 本地构建

安装 Xcode Command Line Tools 后运行 `bash build.sh`，会生成同时支持 Apple Silicon 和 Intel 的本地签名应用。设置 `MITVMIC_SIGN_IDENTITY` 可以指定本机已有的签名身份。

## 上游

协议与接收流程参考 [MiTV Beekeeper Tools · MiTvMic v2026.11.27](https://github.com/Packeting1/MiTV-Beekeeper-Tools/releases/tag/mitvmic-v2026.11.27)。本项目采用 [GPL-3.0](../../LICENSE)。
