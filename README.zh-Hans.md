[English](README.md) | 简体中文

# RecognizeMe

RecognizeMe 是一款运行在 Apple Silicon Mac 上的本地锁屏面容识别应用。

## 界面预览

![RecognizeMe 桌面录入界面总览](docs/screenshots/enrollment-desktop.jpg)

| 刘海录入 HUD | 配置引导窗口 |
| :---: | :---: |
| <img src="docs/screenshots/notch-enrollment-hud.png" alt="刘海录入 HUD" width="356"> | <img src="docs/screenshots/setup-window.png" alt="配置引导窗口" width="300"> |

![系统设置中的 RecognizeMe 偏好设置面板](docs/screenshots/system-settings.png)

## 系统要求

RecognizeMe 需要配备摄像头的 Apple Silicon Mac，以及 macOS 15 或更高版本。

在 macOS 26 及以上版本中，录入光环与引导按钮会使用原生 Liquid Glass 样式；macOS 15 会自动回退为视觉一致的半透明样式。

## 安装

可以从 [Releases 页面](https://github.com/RyouDYFZ/RecognizeMe/releases) 下载最新的 `.pkg` 安装包。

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

打开配置窗口（或在 **系统设置** > **RecognizeMe** 底部点击 **打开配置…**），依次完成以下几步：

1. 如希望开机后自动常驻，勾选 **登录时自动打开 RecognizeMe**。
2. 授予 **摄像头** 与 **无障碍** 权限。
3. 将你的 macOS 登录密码保存至本机钥匙串。
4. 按照屏幕上的头部姿态环录入 **主要人脸**；之后也可以按需再添加 1 组 **替用人脸**（例如戴眼镜或不同光线下的状态）。

### 锁屏解锁

Mac 锁屏后，RecognizeMe 会检查摄像头与无障碍权限、已录入模板以及钥匙串托管密码是否就绪。全部就绪时，屏幕刘海（无刘海屏幕为顶部边缘）会展开提示条并开启前置摄像头进行识别。

识别匹配后，RecognizeMe 会确认当前焦点位于 `loginwindow` 的密码框且输入框为空，再从本机钥匙串读取密码，以逐字符 Unicode 事件输入并按下回车完成解锁。如果检测到不匹配的人脸，提示条会静默水平抖动，并在解锁、熄屏或触发连续失败上限之前继续扫描；画面中无人脸时不会计入失败次数，超时后会自动关闭摄像头。

### 设置项

所有日常选项都在 **系统设置** > **RecognizeMe** 中管理：

| 设置项 | 说明 |
|---|---|
| **使用 RecognizeMe 解锁 Mac** | 锁屏识别代理总开关 |
| **主要人脸 / 替用人脸** | 点击可重新录入，悬停点击 `×` 可移除；移除主要人脸时，已录入的替用人脸会自动保留为主要人脸 |
| **密码** | 更改或移除保存在本机钥匙串中的登录密码 |
| **连续识别失败上限** | 连续不匹配次数达到上限（`1`–`10` 次，默认 `5` 次）后进入保护锁定，交还密码输入 |
| **锁屏无人脸安全超时** | 锁屏保持常亮且无人脸时自动关闭摄像头的时长（`1`、`2` 或 `5` 分钟，默认 `2` 分钟） |
| **模板渐进更新** | 可选在验证解锁后的短时间窗口内异步微调独立的进化模板，以适应外貌或环境光的缓慢变化 |

开启模板渐进更新时，最初录入的原始模板永远不会被覆写；如果候选更新与原始模板的相似度低于设定的防漂移阈值（`0.75`–`0.95`，默认 `0.85`），本次更新会被直接丢弃。你可以随时点击 **回滚原始模板**，清空进化模板并逐位恢复到最初录入的版本。

### 安全说明

RecognizeMe 的全部识别与存储都在本机离线完成，不连接任何远程服务器，也不会上传日志、崩溃报告或使用统计。录入时的原始人脸裁图仅存在于内存中，不会写入磁盘；落盘的只有经 AES-256-GCM 加密的模板文件。

解锁机制依赖从本机 macOS 钥匙串（`ThisDeviceOnly`，不同步 iCloud）读取你托管的登录密码并输入到锁屏密码框。它只是锁屏便利工具，不是 Touch ID、FileVault 或系统密码的替代品，也与 Apple 无任何关联。

## 常见问题

### 重启开机后的首次登录界面（FileVault / 预启动界面）不会自动识别

macOS 在首次输入密码进入桌面之前不会启动用户级后台代理。重启或完全注销后需要手动输入一次密码，进入系统后 RecognizeMe 会自动启动并接管之后的锁屏。

### 已经在密码框里打字时不会自动输入

为了避免覆盖手动输入或误输入到其他窗口，只要检测到密码框中已有字符或焦点不在 `loginwindow` 密码框，RecognizeMe 就会直接放弃注入。手动清空密码框或继续输完密码即可。

### 故障排查

如果更新系统或重装后锁屏不再弹出识别条，或识别成功但没有输入密码，通常是 macOS 的隐私权限记录失效所致。

1. 先锁屏再手动解锁一次，或注销重新登录。
2. 打开 **系统设置** > **RecognizeMe**，查看摄像头、无障碍、密码或保护锁定状态是否有异常提示。
3. 若因连续失败过多或疑似非活体攻击触发了 **保护锁定**，点击 **还原** 或手动输密码解锁一次即可解除。

#### 重置 macOS 摄像头与无障碍权限

```bash
tccutil reset Accessibility ryo.RecognizeMe
tccutil reset Camera ryo.RecognizeMe
```

也可以不用终端，手动操作：

1. 先退出 RecognizeMe。
2. 打开 **系统设置** > **隐私与安全性** > **辅助功能**，先关闭 RecognizeMe 的开关，再点左下角减号（`-`）将其移除。
3. 重新启动 RecognizeMe，按提示重新勾选权限。

## 查看状态与日志

可以在终端输出一份不含任何敏感信息的 JSON 状态快照（权限状态、已录入模板数、钥匙串密码是否已保存、保护锁定计数等）：

```bash
/Applications/RecognizeMe.app/Contents/MacOS/RecognizeMe --status
```

运行事件与模板进化记录以 JSONL 格式保存在 `~/Library/Application Support/RecognizeMe/`：

- `agent-events.jsonl`
- `template-evolution-audit.jsonl`

这两个文件均不记录密码、图像、人脸特征向量或匹配分值。

## 配置与数据存储位置

本地数据位于 `~/Library/Application Support/RecognizeMe/`：

- `settings.json` – **系统设置** > **RecognizeMe** 写入的配置
- `agent-status.json` – 后台代理上报的非敏感运行状态
- `Vault/` – 经 AES-256-GCM 加密的原始与进化人脸模板（`template_<UUID>_original.enc`、`template_<UUID>_evolved.enc`）

模板加密密钥、锁定状态和托管登录密码保存在本机 macOS 钥匙串的 `ryo.RecognizeMe.adjudicator.*` 命名空间下（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`、`kSecAttrSynchronizable = false`）。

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

项目没有第三方 Swift Package 依赖，但随附的 CoreML 模型权重（`Resources/Models/FacePrintArcFace.mlmodelc/weights/weight.bin`）通过 Git LFS 管理：

```bash
git clone https://github.com/RyouDYFZ/RecognizeMe.git
cd RecognizeMe
git lfs pull
```

`RecognizeMe.xcodeproj/project.xcproj` 使用 Xcode 27 JSON 工程格式和 macOS 26/27 SDK API，本地编译需要 Xcode 27 及以上版本：

```bash
xcodebuild -project RecognizeMe.xcodeproj -scheme RecognizeMe -configuration Release build
xcodebuild -project RecognizeMe.xcodeproj -scheme RecognizeMeSettings -configuration Release build
```

如需在本地打包统一 `.pkg` 安装包（输出至 `build/`）：

```bash
bash Packaging/build_pkg.sh
```

`build_pkg.sh` 默认使用本地 Apple Development 证书签名（也可导出 `DEVELOPER_ID_APP` / `DEVELOPER_ID_INSTALLER` / `NOTARY_PROFILE` 用于正式签名与公证）。本地没有签名证书时可附加 `--no-xcode-signing --allow-adhoc`；需要注意的是，ad-hoc 重签每次都会改变代码签名标识，会导致 macOS 要求重新授予摄像头/无障碍权限并重新授权钥匙串访问。

## 开源协议

RecognizeMe 基于 [GNU General Public License v3.0](LICENSE) 发布。
