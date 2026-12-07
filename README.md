# CarWithin 1.0.10 · iOS 16 兼容构建

上游 [xmz28/CarWithin](https://github.com/xmz28/CarWithin) 的 `v1.0.10` 在 iOS 16 上收不到 CarPlay 画面，原因在 `App/NativeReceiver.swift` 的 `SETUP` 处理：

```swift
guard state.cipher != nil, state.authenticated, let secret = state.verify?.mediaSecret else {
```

`state.authenticated` 只有收到 `POST /auth-setup` 才会置位，而 iOS 16 在已配对会话恢复时不再发这个请求，于是 SETUP 被直接判为「未验证」并抛错。

修复方式是不再等 `auth-setup`，保留 `cipher != nil`（Pair-Verify 完成、控制通道已加密）与 `mediaSecret`（媒体密钥已就绪）两个必要条件。

**本仓库现在直接放完整源码（`src/`）**，不再在 CI 里 checkout 上游 + 跑 29 步锚点补丁。锚点补丁的痛点很明显：上游或前一步改动一个字就整条链断，本地改过的树也无法从脚本复原。`src/` 是基于 CarWithin 1.0.10、叠加 iOS 16 修复与熊猫 MINI 定制（1024×496 画布、A2DP 音频、反控、保活重连、九号输出整体移除）后的最终工程，构建时只做两件事：放身份文件、生成 Xcode 工程。

## 怎么用

1. 进 **Actions** → `build-unsigned-ipa` → **Run workflow**（push 到 main 也会自动跑）；
2. 构建完成后在 **Artifacts** 里下载 `CarWithin-ios16-unsigned`；
3. 解压得到 `Payload/TDSCarKit.app`，自行打包成 ipa 并签名。

## 签名注意

产物是未签名包。签名时必须保留两项 entitlement，否则会报 `-34018`，AirPlay 身份、HTTPS 私钥、Wi-Fi 密码全部失效：

- `com.apple.developer.networking.wifi-info`
- `keychain-access-groups`（`TROLLTROLLTROLL.com.hanlinzhou.SameDeviceCarPlayPoC`）

TrollStore / ldid 自签最省事；企业签会整份替换 entitlements。

## 目录

- `src/` — 完整工程源码（App / Sources / Tests / Tools / TDSCarKit.xcodeproj）
- `src/Tools/generate_project.py` — 从 `App/*.swift` 重新生成 `TDSCarKit.xcodeproj`，构建前必跑
- `.github/workflows/build.yml` — 放身份文件 → 生成工程 → xcodebuild → 出包
- `tools/stage_identity.py` — 从 `identity/*.b64` 还原 `certificate.p7b`、`leaf.cer`、`private.x963`
- `identity/*.b64` — 从 1.0.10 安装包提取的 CarPlay 身份文件（base64）

## 验证

装到 iOS 16 后看日志，应依次出现：

1. `Pair-Verify 已通过，已启用加密控制`
2. `SETUP 到达时尚未收到 auth-setup（iOS 16 行为），按已配对会话继续`
3. `已接受 CarPlay RECORD，正在等待视频`
