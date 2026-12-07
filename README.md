# Panda · 熊猫 MINI 本机 CarPlay

iPhone 当 CarPlay 显示终端，把画面投到熊猫 MINI 车机（1024×496 / 1024×516，30 FPS，H.264）。

基于 [xmz28/CarWithin](https://github.com/xmz28/CarWithin) `v1.0.10`，只保留这一条链路；浏览器接收、HTTPS 接收页、蓝牙外设广播、车把按键、以及九号 / 台铃 / 极核等其它车型分支均已移除。

## 主要能力

- 启动 CarPlay：iPhone 与车机在同一 Wi-Fi，App 内点「启动 CarPlay」即在本机出画
- 车机投屏：ZEEHO 协议通道输出到熊猫 MINI，支持反控（触摸 / 方向盘键回传）
- 保活与重连：切后台用后台保活或画中画维持会话，回前台自动续画
- Wi-Fi 预设：常去网络的名称 / 密码可存，切换网络时不用重填
- 灵动岛进度（`ProjectionWidget`）

## iOS 16 收不到画面的原因

上游 `v1.0.10` 在 iOS 16 上卡在 `App/NativeReceiver.swift` 的 `SETUP` 处理：

```swift
guard state.cipher != nil, state.authenticated, let secret = state.verify?.mediaSecret else {
```

`state.authenticated` 只有收到 `POST /auth-setup` 才会置位，而 iOS 16 在已配对会话恢复时不再发这个请求，SETUP 就被判为「未验证」并抛错。修复是不再等 `auth-setup`，只要求 `cipher != nil`（Pair-Verify 完成、控制通道已加密）与 `mediaSecret`（媒体密钥已就绪）。

## 构建

1. 进 **Actions** → `build-unsigned-ipa` → **Run workflow**（push 到 main 也会自动跑）
2. 完成后在 **Artifacts** 下载 `CarWithin-ios16-unsigned`
3. 解压得到 `Payload/TDSCarKit.app`，自行打成 ipa 并签名

产物未签名。签名必须保留两项 entitlement，否则报 `-34018`，CarPlay 身份与 Wi-Fi 密码全部失效：

- `com.apple.developer.networking.wifi-info`
- `keychain-access-groups`（`TROLLTROLLTROLL.com.hanlinzhou.SameDeviceCarPlayPoC`）

TrollStore / ldid 自签最省事；企业签会整份替换 entitlements。

## 目录

- `src/` — 完整工程源码（App / Sources / ProjectionWidget / Tools）
- `src/Tools/generate_project.py` — 扫 `App/*.swift`、`Sources/TDSCarKitCore/**`、`ProjectionWidget` 重新生成 `TDSCarKit.xcodeproj`，构建前必跑（增删文件不需要手改工程）
- `.github/workflows/build.yml` — 放身份文件 → 生成工程 → xcodebuild → 出包；失败摘要推到 `ci-log` 分支
- `tools/stage_identity.py` — 从 `identity/*.b64` 还原 `certificate.p7b`、`leaf.cer`、`private.x963`
- `identity/*.b64` — 从 1.0.10 安装包提取的 CarPlay 身份文件（base64）

## 验证

装到 iOS 16 后看 App 内日志，应依次出现：

1. `Pair-Verify 已通过，已启用加密控制`
2. `SETUP 到达时尚未收到 auth-setup（iOS 16 行为），按已配对会话继续`
3. `已接受 CarPlay RECORD，正在等待视频`
4. `车机连接地址 …，PXC 握手及媒体协商通过`
