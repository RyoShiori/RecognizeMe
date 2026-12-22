<div align="center">
  <p>
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/app-icon-dark.png">
      <source media="(prefers-color-scheme: light)" srcset="docs/app-icon-light.png">
      <img src="docs/app-icon-light.png" alt="RecognizeMe 应用图标" width="144" height="144">
    </picture>
  </p>
  <h1 align="center">RecognizeMe</h1>
  <p><a href="README.md">English</a> | 简体中文</p>
  <p>
    <a href="https://trendshift.io/repositories/392214?utm_source=trendshift-badge&amp;utm_medium=badge&amp;utm_campaign=badge-trendshift-392214" target="_blank" rel="noopener noreferrer">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="https://trendshift.io/api/badge/trendshift/repositories/392214/daily?language=Swift&amp;theme=dark"/>
        <img src="https://trendshift.io/api/badge/trendshift/repositories/392214/daily?language=Swift" alt="RyoShiori%2FRecognizeMe | Trendshift" width="250" height="55"/>
      </picture>
    </a>
  </p>
</div>

RecognizeMe 是一款运行在 Mac（支持 Apple Silicon 与 Intel 机型）上的本地锁屏面容识别应用。

## 界面预览

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Enrollment_Desktop_Dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/Enrollment_Desktop_Light.png">
  <img src="docs/screenshots/Enrollment_Desktop_Light.png" alt="RecognizeMe 桌面录入界面总览">
</picture>

| 刘海录入 HUD | 配置引导窗口 |
| :---: | :---: |
| <img src="docs/screenshots/Notch.png" alt="刘海录入 HUD" width="356"> | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Setup_Window_Dark.png"><source media="(prefers-color-scheme: light)" srcset="docs/screenshots/Setup_Window_Light.png"><img src="docs/screenshots/Setup_Window_Light.png" alt="配置引导窗口" width="300"></picture> |

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/System_Settings_Dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/System_Settings_Light.png">
  <img src="docs/screenshots/System_Settings_Light.png" alt="系统设置中的 RecognizeMe 偏好设置面板">
</picture>

## 系统要求

RecognizeMe 以 Universal 通用二进制形式原生支持 **Apple Silicon Mac（macOS 15 及以上）** 与 **Intel Mac（macOS 15–26；macOS 27 仅支持 Apple Silicon）**。优先使用内置摄像头（或 Apple 外接显示器摄像头）；在没有可用内置或 Apple 显示器摄像头的 Mac 上，可在应用内确认后使用受支持的物理外接摄像头。

在 macOS 26 及以上版本中，录入光环与引导按钮会使用原生 Liquid Glass 样式；macOS 15 会自动回退为视觉一致的半透明样式。

### 在 Intel Mac 上运行

Intel Mac 支持完整的人脸录入、双裁决锁屏解锁、神经网络活体防伪及双宿主设置界面；受硬件差异影响，部分行为与 Apple Silicon 存在如下区别（性能设计与真机验收清单详见 [Intel Mac 支持与验证指南](docs/intel-mac-support.md)）：

- **无神经网络引擎（ANE），使用 CPU/GPU 推理**：ArcFace 与 AntiSpoof 模型保持 `.all` 计算单元（Intel 上由 CPU + GPU 执行），配合锁屏预热、解锁态后台一次性计算缓存预编译（消除首次使用时的 GPU 着色器编译卡顿）、双显卡 Intel MacBook Pro 优先集显，以及有界的仲裁帧间隔延迟补偿与推理中宽限期，保障解锁体验流畅。
- **无 Apple Silicon SPU 环境光传感器（ALS）**：锁屏在场检测自动降级为仅交互唤醒（`interactionOnly`），摄像头保持关闭直至操作键盘、鼠标或触控板；开启 **锁屏后延迟解锁** 时同样需通过交互唤醒，不触发 ALS“离开→返回”检测。
- **暗光检测与 Edge Light**：录入亮度反馈与 Edge Light 暗光检测自动回退为摄像头曝光/帧亮度路径（出帧时生效）；若当前系统或机型缺少私有 `DisplayServices` 亮度符号，Edge Light 仍正常显示补光边框，仅跳过屏幕亮度临时拉升。
- **无物理刘海**：自动采用顶部悬浮胶囊（`floatingTopPill`）HUD 形态。
- **内置与外接摄像头**：内置 FaceTime HD 摄像头通过 `AppleCamera` DAL 或仅限 Intel 且严格限定 `'bltn'` 传输类型的 UVC/VDC 规则识别，建议通过 **导出日志…** 在 `diagnostics-summary.json` 中确认本机摄像头识别状态；同时支持经确认的物理外接摄像头。

## 安装

可以从 [Releases 页面](https://github.com/RyouDYFZ/RecognizeMe/releases) 下载最新的 `.pkg` 安装包。每个版本均提供三种安装包产物（均附带同名 `.sha256` 校验文件）：

- `RecognizeMe-<version>-universal.pkg` — 通用安装包（支持 Apple Silicon 与 Intel Mac）
- `RecognizeMe-<version>-arm64.pkg` — Apple Silicon 专用安装包（设置宿主保留 `arm64e` 指针认证）
- `RecognizeMe-<version>-x86_64.pkg` — Intel 专用安装包（`x86_64`）

通过 Sparkle 自动更新时会自动匹配本机架构（Apple Silicon 通过 `appcast.xml` 推送 `-arm64.pkg`，Intel 通过 `appcast-x86_64.xml` 推送 `-x86_64.pkg`）。

安装包会同时安装以下两项内容：

- `/Applications/RecognizeMe.app`（后台锁屏识别代理与配置引导窗口）
- `/Library/PreferencePanes/RecognizeMe.prefPane`（位于 **系统设置** > **RecognizeMe** 的偏好设置面板）

全新安装完成后会自动弹出配置窗口。覆盖升级时会保留已有的人脸模板和钥匙串密码，并自动重启后台代理。

安装已签名公证的正式版后，可以通过以下命令确认签名状态：

```bash
spctl -a -vv /Applications/RecognizeMe.app
```

## 使用方法

### 首次配置

打开配置窗口（首次安装完成后会自动弹出，也可直接打开 RecognizeMe 应用，或在 **系统设置** > **RecognizeMe** 点击 **添加人脸**），依次完成以下几步：

1. 如希望开机后自动常驻，勾选 **登录时自动打开 RecognizeMe**。
2. 允许使用**摄像头**。在 macOS 27.3 及更高版本，打开**隐私与安全 > 系统与 App 保护覆盖**，选取 RecognizeMe，查看**控制整台 Mac 和所有 App**。自动解锁需要这项全量授权，因为锁屏时无法确认**先请求许可**的请求。保留**选取 App**时，可继续手动解锁。在较早版本中使用**无障碍**。
3. 将你的 macOS 登录密码保存至本机钥匙串。
4. 按照屏幕上的头部姿态环录入 **主要人脸**；之后也可以按需再添加 1 组 **替用人脸**（例如戴眼镜或不同光线下的状态）。

### 锁屏解锁

Mac 锁屏后，RecognizeMe 会检查摄像头和锁屏控制权限、已录入模板以及钥匙串托管密码是否就绪。全部就绪时，屏幕刘海（无刘海屏幕为顶部边缘）会展开提示条，并在检测到屏幕前有人活动或用户与设备交互之前保持摄像头关闭。

在支持环境光传感器（ALS）的设备上（MacBook 未合盖时的内置 ALS，或支持 ALS 的外接显示器），锁屏期间由只读 ALS 持续判定是否有人在屏幕面前：检测到人到达时自动开启摄像头进行人脸验证，离开后自动关闭摄像头，不再需要持续开启摄像头或设置空闲超时。在不支持可读 ALS 的设备（或合盖且无外接 ALS 的 MacBook）上，锁屏待机期间摄像头保持关闭，仅在用户操作键盘、鼠标或触控板时唤醒人脸识别。

默认开启 **锁屏后延迟解锁**：手动锁屏（快捷键、苹果菜单或触发角）时，如果人仍坐在屏幕前，RecognizeMe 不会立刻重新解锁，而是停留在关闭摄像头的待机状态，等待环境光传感器检测到你先离开再返回，或等待键盘、鼠标／触控板交互主动唤醒人脸识别。从睡眠唤醒或退出屏保进入锁屏时会直接开启摄像头进行验证，无需等待。如果你更习惯每次锁屏后立刻开启验证，可在 **系统设置** > **RecognizeMe** 中关闭该开关。

识别匹配后，RecognizeMe 会确认当前焦点位于 `loginwindow` 的密码框且输入框为空，再从本机钥匙串读取密码，以逐字符 Unicode 事件输入并按下回车完成解锁。如果检测到不匹配的人脸，提示条会静默水平抖动，并在解锁、人离开、熄屏或触发连续失败上限之前继续扫描；画面中无人脸时不会计入失败次数，无人活动时摄像头会自动关闭。

### 设置项

所有日常选项都在 **系统设置** > **RecognizeMe** 中管理：

| 设置项 | 说明 |
|---|---|
| **使用 RecognizeMe 解锁 Mac** | 锁屏识别代理总开关 |
| **锁屏后延迟解锁** | 默认开启。手动锁屏后保持关闭摄像头待机，待环境光传感器（未合盖内置 ALS 或外接显示器 ALS）检测到你离开再返回，或按键盘／操作鼠标与触控板时再唤醒识别，避免锁屏后立刻解锁；无 ALS 或合盖设备仅通过交互唤醒；睡眠唤醒仍直接启动验证 |
| **主要人脸 / 替用人脸** | 点击可重新录入，悬停点击 `×` 可移除；移除主要人脸时，已录入的替用人脸会自动保留为主要人脸 |
| **已批准的外接摄像头** | 显示录入时已批准的外接摄像头，可点击 **移除** 撤销批准 |
| **密码** | 更改或移除保存在本机钥匙串中的登录密码 |
| **连续识别失败上限** | 连续不匹配次数达到上限（`1`–`10` 次，默认 `5` 次）后进入保护锁定，交还密码输入 |
| **触控ID或密码重新认证超时** | 可选定期重新认证窗口（`关闭`、`15` / `30` / `45` 分钟、`1` 小时或 `4` 小时，默认 `关闭`）。开启后，从上次手动通过触控ID或密码解锁（含开机/重新登录）起超过设定时长，将暂停面容解锁（面容解锁不会重置计时），锁屏刘海仅显示指纹图标且不启动摄像头，直至再次用触控ID或密码验证 |
| **模板渐进更新** | 可选在验证解锁后的短时间窗口内异步微调独立的进化模板，以适应外貌或环境光的缓慢变化 |

开启模板渐进更新时，最初录入的原始模板永远不会被覆写；如果候选更新与原始模板的相似度低于设定的防漂移阈值（`0.75`–`0.95`，默认 `0.85`），本次更新会被直接丢弃。你可以随时点击 **回滚原始模板**，清空进化模板并逐位恢复到最初录入的版本。

### 安全说明

RecognizeMe 的全部人脸识别、活体防伪、模板加密与钥匙串托管都在本机离线完成，不会上传生物特征、日志、崩溃报告或使用统计。唯一的联网请求是通过 Sparkle 2 检查 GitHub Releases 上的 EdDSA 签名更新源（`appcast.xml`，启动时及每 24 小时后台检查，或点击 **系统设置** > **RecognizeMe** 底部的 **检查更新…** 手动触发；已关闭系统画像上报）。录入时的原始人脸裁图仅存在于内存中，不会写入磁盘；落盘的只有经 AES-256-GCM 加密的模板文件。

RecognizeMe 使用普通 2D RGB 摄像头视频，并结合内置 CoreML 神经网络活体防伪模型（`AntiSpoofLiveness`）、多帧一致性与静态帧冻结检测；但由于普通摄像头不含红外结构光深度传感器，无边框高清屏幕重放或高仿真 3D 面具仍可能带来物理仿冒风险。系统优先使用内置摄像头及 Apple 原厂外接显示器摄像头，无需额外确认；仅在两者均不可用且用户在录入时确认后，才允许使用受支持的物理外接摄像头。外接摄像头同样经过人脸匹配、活体防伪与密码注入校验，但外接源禁用解锁成功后的自动模板演进写入（`inferredDynamic`），仅保留识别失败后由用户手动输密码或触控ID解锁触发的确认写入（`confirmedDynamic`）。USB 摄像头标识符并非加密硬件身份，可能被其他设备复制；应用内确认页会提示该风险，且随时可在系统设置中撤销批准（详见 [外接摄像头安全策略](docs/external-camera-security.md)）。虚拟摄像头、连续互通相机、录屏来源、不支持的传输方式以及已断开或挂起的设备一律被拒绝。在携带描述文件签名时，密钥与托管登录密码保存在受安全隔区保护的 Data Protection 钥匙串（`ThisDeviceOnly`，不同步 iCloud），无描述文件的本地构建则回退至按应用签名隔离的本机登录钥匙串。它只是锁屏便利工具，不是 Touch ID、FileVault 或系统密码的替代品，也与 Apple 无任何关联。

## 常见问题

### 重启开机后的首次登录界面（FileVault / 预启动界面）不会自动识别

macOS 在首次输入密码进入桌面之前不会启动用户级后台代理。重启或完全注销后需要手动输入一次密码，进入系统后 RecognizeMe 会自动启动并接管之后的锁屏。

### 已经在密码框里打字时不会自动输入

为了避免覆盖手动输入或误输入到其他窗口，只要检测到用户正在手动输入密码或焦点不在 `loginwindow` 密码框，RecognizeMe 就会直接放弃注入（开启 **锁屏后延迟解锁** 时，单次用于触发解锁的按键会被自动清理，继续键入密码仍会立即避让）。手动清空密码框或继续输完密码即可。

### 故障排查

更新后，启动策略初始化失败和锁屏控制权限受限都可能使自动解锁停止，两种情况也可能同时出现。

1. 先锁屏再手动解锁一次，或注销重新登录。
2. 打开**系统设置 > RecognizeMe**，查看启动、锁定与权限提示。诊断包中的 `agentStatus.startupPolicyState` 标明启动阶段的状态。在 macOS 27.3 及更高版本，`permissions.protectionOverride` 记录实测的授权范围和模拟输入权限。用 `permissions.source` 核对采样来源。常驻进程报告自己的权限，独立命令行进程（`localProcess`）可能继承终端权限。限定授权时，导出窗口还可注明系统设置中显示的逐 App 规则。
3. 若因连续失败过多或活体防伪/静态重复帧检测触发了 **保护锁定**，点击 **还原** 或手动输密码解锁一次即可解除。

#### 在较早的 macOS 版本重置摄像头与无障碍权限

```bash
tccutil reset Accessibility ryo.RecognizeMe
tccutil reset Camera ryo.RecognizeMe
```

也可以不用终端，手动操作：

1. 先在“活动监视器”中退出 RecognizeMe。
2. 打开 **系统设置** > **隐私与安全性** > **辅助功能**，先关闭 RecognizeMe 的开关，再点左下角减号（`-`）将其移除。
3. 重新启动 RecognizeMe，按提示重新勾选权限。

## 查看状态与日志

可以在终端输出一份不含任何敏感信息的 JSON 状态快照（权限状态、已录入模板数、钥匙串密码是否已保存、保护锁定计数等）：

```bash
/Applications/RecognizeMe.app/Contents/MacOS/RecognizeMe --status
```

运行事件、录入诊断、活体防伪、模板进化与自动更新审计记录以 JSONL 格式保存在 `~/Library/Application Support/RecognizeMe/`：

- `agent-events.jsonl`
- `enrollment-audit.jsonl`
- `anti-spoof-audit.jsonl`
- `template-evolution-audit.jsonl`
- `update-audit.jsonl`

如需将上述脱敏日志、设置、硬件/传感器状态及近期 `ryo.RecognizeMe` 系统日志一键打包为可分享的 `.zip` 诊断包（自动排除 `Vault/`、钥匙串条目、摄像头图像并对主目录用户名脱敏），可在 **系统设置** > **RecognizeMe** 中点击 **导出日志…**，或在终端运行：

```bash
/Applications/RecognizeMe.app/Contents/MacOS/RecognizeMe --export-logs
```

这些文件均不记录密码、图像、人脸特征向量或原始匹配分值。

## 配置与数据存储位置

本地数据位于 `~/Library/Application Support/RecognizeMe/`：

- `settings.json` – **系统设置** > **RecognizeMe** 写入的配置
- `agent-status.json` – 后台代理上报的非敏感运行状态
- `Vault/` – 经 AES-256-GCM 加密的原始与进化人脸模板（`template_<UUID>_original.enc`、`template_<UUID>_evolved.enc`）

模板加密密钥、锁定状态和托管登录密码保存在本机 macOS 钥匙串的 `ryo.RecognizeMe.adjudicator.*` 命名空间下（`kSecAttrSynchronizable = false`；携带描述文件签名时启用 Data Protection 钥匙串 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`，无描述文件本地构建自动回退至本机登录钥匙串）。

### 预发布（Beta）更新渠道

RecognizeMe 默认仅接收正式版更新，设置界面中不提供预发布开关。如需通过 Sparkle 接收预发布测试版：

1. 打开设置文件 `~/Library/Application Support/RecognizeMe/settings.json`。
2. 将其中的 `"receivePrereleaseUpdates"` 从 `false` 改为 `true`（若文件中尚无该键，可在 JSON 对象中新增 `"receivePrereleaseUpdates": true`）并保存。
3. 在 RecognizeMe 设置中点击 **检查更新…**（或等待下一次自动检查），修改后无需重启 App 即可生效。

预发布测试版使用蓝色网格 Beta 图标并在版本号中标明 `-beta.N`（例如 `1.6.0-beta.1`）。若在 beta 版本下将 `"receivePrereleaseUpdates"` 改回 `false`，应用**不会降级**，而是继续停留在当前 beta 版本，并在下一个正式版发布后自动升级回正式版（图标同步自动恢复为正式版）。当 `settings.json` 缺失、损坏或键值非法时，RecognizeMe 会静默按 `false` 处理，正常走正式更新渠道。

## 卸载

打开 **系统设置** > **RecognizeMe**，点击底部的 **卸载 RecognizeMe…**。

输入一次管理员密码后，卸载流程会自动停止后台代理、注销登录项、退出系统设置、删除 `/Library/PreferencePanes/RecognizeMe.prefPane` 与 `/Applications/RecognizeMe.app`、清空 `~/Library/Application Support/RecognizeMe/` 及对应钥匙串条目，并移除安装包回执记录。

---

## 参与贡献

### 本地化

全部 40 种语言的字符串存放在 `RecognizeMeShared/Localizable.xcstrings`（应用显示名位于 `RecognizeMe/InfoPlist.xcstrings`）。

修改文案后，可以运行校验脚本检查所有语言的键完整度和占位符一致性：

```bash
python3 Tools/verify_localization.py
```

欢迎提交 PR 改进各语种翻译。

### 从源码构建（开发者）

项目通过 Swift Package Manager 引入 [Sparkle 2](https://github.com/sparkle-project/Sparkle)（`Package.resolved` 已锁定 `2.10.1`）；随附的人脸识别模型权重（`Resources/Models/FacePrintArcFace.mlmodelc/weights/weight.bin`）与 `Models/AntiSpoofLiveness` 活体模型子模块通过 Git LFS 管理：

```bash
git clone --recurse-submodules https://github.com/RyouDYFZ/RecognizeMe.git
cd RecognizeMe
git lfs pull
git submodule update --init --recursive
```

`RecognizeMe.xcodeproj/project.xcproj` 使用 Xcode 27 JSON 工程格式和 macOS 26/27 SDK API，因此从源码编译需要运行 **Xcode 27 及以上版本的 Apple Silicon 构建机**（Xcode 27 仅支持在 Apple Silicon 上安装运行）。构建产物为 **Universal 通用二进制**（`RecognizeMe.app` 包含 `arm64 + x86_64`；`RecognizeMe.prefPane` 与 `RecognizeMe Settings.app` 包含 `arm64 + arm64e + x86_64`）。Intel 真机测试与交叉编译基准工具流程见 [Intel Mac 支持与验证指南](docs/intel-mac-support.md)：

```bash
xcodebuild -project RecognizeMe.xcodeproj -scheme RecognizeMe -configuration Release build
xcodebuild -project RecognizeMe.xcodeproj -scheme RecognizeMeSettings -configuration Release build
```

如需在本地打包统一 `.pkg` 安装包（输出至 `build/`）：

```bash
bash Packaging/build_pkg.sh
```

`build_pkg.sh` 默认使用本地 Apple Development 证书签名（也可导出 `DEVELOPER_ID_APP` / `DEVELOPER_ID_INSTALLER` / `NOTARY_PROFILE` 用于正式签名与公证）。本地没有签名证书时可附加 `--no-xcode-signing --allow-adhoc`；需要注意的是，ad-hoc 重签每次都会改变代码签名标识，会导致 macOS 要求重新授予摄像头/无障碍权限并重新授权钥匙串访问。

## 许可说明

RecognizeMe 采用**分组件许可方案**（逐路径明细见 [LICENSES.md](LICENSES.md)）：

| 组件 | 许可协议 | 说明 |
|---|---|---|
| **RecognizeMe 应用、设置面板与脚本源码**（`RecognizeMe/`、`RecognizeMeSettings/`、`RecognizeMeShared/`、`Packaging/`、`Tools/`、`Models/AntiSpoofLiveness/scripts/`） | [`GPL-3.0-only`](LICENSE) | Ryo（`RyouDYFZ`）自有源代码（版权所有 © 2026 Ryo） |
| **活体防伪模型权重 `AntiSpoofLiveness`**（`Models/AntiSpoofLiveness/*.mlpackage`） | [自定义非商业研究许可](Models/AntiSpoofLiveness/LICENSE) ＋ `Apache-2.0` 结构声明 | **非 GPL-3.0。** 基于 `timm` `tf_efficientnetv2_b0.in1k`（ImageNet-1K 预训练）在 **CelebA-Spoof** 非商业数据集上微调 |
| **人脸识别模型权重 `FacePrintArcFace`**（`Resources/Models/FacePrintArcFace.mlmodelc`） | [MIT 模型代码 ＋ WebFace4M 学术/非商业条款](Resources/Models/LICENSE.md) | **非 GPL-3.0。** 转换自 [`minchul/cvlface_adaface_ir50_webface4m`](https://huggingface.co/minchul/cvlface_adaface_ir50_webface4m)（`mk-minchul/CVLface`，Copyright © 2022 Minchul Kim） |
| **内置交互动画、音效、字形图标与系统对照文案** | 权利归上游权利人所有（排除在 GPL-3.0 之外） | 权利归 Apple Inc. / Alcove 所有，仅作个人非商业研究与学习保留 |
| **`Sparkle` 自动更新框架**（SPM：`sparkle-project/Sparkle`） | [MIT ＋ 第三方宽松许可声明](Resources/Licenses/Sparkle-LICENSE.txt) | 内嵌 macOS 自动更新框架（兼容 GPL-3.0） |

**整体发行版非商用声明**：因随附上述两份非商业研究权重及非 GPL 参考资产，**含权重与参考资产的整体发行版不可商用**；仅自有源代码本身适用 `GPL-3.0-only`，他人 fork 用于商业用途**必须自行替换两份模型权重及全部非 GPL 参考资产**。
