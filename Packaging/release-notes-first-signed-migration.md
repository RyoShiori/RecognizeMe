## 迁移须知（首个 Developer ID 正式签名版必填）

- **`v1.0.0` 旧版用户**（尚未内置 Sparkle）：请手动下载本版正式签名 PKG 安装一次。
- **已内置 Sparkle 的旧 ad-hoc 版用户**：可通过 Sparkle 收到本版更新并由引导式 PKG 安装（如遇非标准安装路径提示失败，手动下载 PKG 安装即可）。
- **一次性权限重授**：由于代码签名身份已从 ad-hoc 正式切换为 Apple Developer ID，安装完成后需把**辅助功能**与**摄像头**权限重新授予一次，并重新允许一次钥匙串访问。

此后所有更新将由 Sparkle 自动完成（EdDSA 验签＋苹果公证），macOS 隐私授权（TCC）与钥匙串凭据将跨更新自动保留，无需再次授权。这是一次性迁移代价，属于正常行为，并非安装异常。

---

## Migration Notice (First Developer ID Signed & Notarized Release)

- **Users on `v1.0.0`** (prior to Sparkle integration): Please manually download and install this signed `.pkg` release once.
- **Users on earlier ad-hoc builds with Sparkle**: You can update via Sparkle's guided `.pkg` installer (or download and install the `.pkg` manually if installed outside `/Applications`).
- **One-time permission re-grant**: Because the code-signing identity has switched from ad-hoc to a verified Apple Developer ID, please re-grant **Accessibility** and **Camera** permissions in **System Settings > Privacy & Security** and re-authorize Keychain access once after upgrading.

After this one-time migration, all future updates are delivered via Sparkle (verified with EdDSA and Apple notarization), and macOS TCC permissions and Keychain credentials will persist across updates automatically.
