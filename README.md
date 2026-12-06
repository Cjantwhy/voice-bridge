# VoiceBridge

把 iPhone 变成 Mac Studio 的低延迟虚拟麦克风（`VoiceBridge Mic`），用于 **Voxt** 等语音转文字软件或任何 macOS 录音应用。

## 核心特性

- **零第三方驱动依赖**：内置轻量级 CoreAudio HAL 虚拟麦克风驱动 `VoiceBridgeDriver.driver`，仅暴露一个干净的输入设备 `VoiceBridge Mic`（内部同步通道对系统声音输出列表隐藏）。
- **USB + Wi-Fi 双模直连**：
  - 插上 USB 数据线时自动优先走 `usbmuxd` 有线通道（零网络波动、延迟最低，同时给 iPhone 充电）。
  - 拔掉数据线后自动无缝回退到局域网 Wi-Fi（Bonjour 自动发现 + AWDL 点对点直连兜底 + 低延迟 UDP 音频流）。
- **常驻桌面麦体验**：48 kHz 单声道无损 PCM 传输，支持 iOS 后台与息屏收音，随时按 Voxt 快捷键零首字吞音；提供一键静音、硬件人声降噪 / 原始收音切换。
- **首次信任配对**：首次 Wi-Fi 连接需在 Mac 菜单栏核对 4 位配对码并点击“信任并连接”，之后自动免密秒连（通过 USB 连接会自动建立信任）。

---

## 快速开始

### 1. 安装虚拟麦克风驱动（Mac Studio）

在项目根目录执行（也可直接运行 `VoiceBridgeMac` 后在菜单栏面板点击“一键安装虚拟麦克风驱动”）：

```bash
./Scripts/install-driver.sh
```

安装完成后，打开 **系统设置 -> 声音 -> 输入**，确认能看到 **`VoiceBridge Mic`**。

### 2. 配置签名（可选，推荐）

```bash
cp Config/Local.xcconfig.example Config/Local.xcconfig
```

打开 `Config/Local.xcconfig`（已被 `.gitignore` 忽略），填入你的 Apple Team ID 与唯一的 Bundle Identifier 前缀；也可以直接在 Xcode 的 **Signing & Capabilities** 中选择你的 Team 并修改 Bundle Identifier。

### 3. 运行 Mac 菜单栏端 (`VoiceBridgeMac`)

1. 用 Xcode 打开 `VoiceBridge.xcodeproj`。
2. 顶部 Scheme 选择 **`VoiceBridgeMac`**，目标选择 **My Mac**，点击运行（⌘R）。
3. 菜单栏右上角会出现麦克风图标（无 Dock 图标）。
4. 在 **Voxt** 的麦克风输入设备中选择 **`VoiceBridge Mic`**。

### 4. 安装 iPhone 端 (`VoiceBridgeiOS`)

1. 用 USB 线将 iPhone 连接到 Mac（若首次连接请在手机上点击“信任此电脑”）。
2. 在 Xcode 中选择 **`VoiceBridgeiOS`** Scheme（若未配置 `Config/Local.xcconfig`，请在 Target **Signing & Capabilities** 中选择你的 Apple ID Team）。
3. 顶部运行目标选择你的 iPhone，点击运行（⌘R）安装到手机。
4. 首次打开 App 请允许 **麦克风** 与 **本地网络** 权限。

> 若使用免费个人 Apple ID 签名，每 7 天需要在 Xcode 重新点击一次运行以续签；若有付费开发者账号则为 1 年有效期。

#### 旧设备 / 越狱设备（如 iOS 16 的 iPhone 8 Plus）

新版 Xcode 已无法直接部署到 iOS 16 设备。若手机已越狱（如 palera1n）并在 Sileo 中装有 **AppSync Unified**，可用 USB 连接后运行：

```bash
./Scripts/install-ios-jailbroken.sh            # 编译、ldid 伪签名、安装并启动
./Scripts/install-ios-jailbroken.sh --udid <UDID>   # 连接多台设备时指定
./Scripts/install-ios-jailbroken.sh --ipa-only     # 只生成 build/ios-jailbroken/VoiceBridgeiOS.ipa（可用 TrollStore 安装）
```

依赖：`brew install ldid`、`pipx install pymobiledevice3`。伪签名安装不会 7 天过期。

---

## 卸载虚拟麦克风驱动

```bash
./Scripts/uninstall-driver.sh
```
