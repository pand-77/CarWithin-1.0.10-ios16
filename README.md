# Panda · 熊猫 MINI 本机 CarPlay

iPhone 当 CarPlay 显示终端，把画面投到熊猫 MINI 车机（1024×496 / 1024×516，30 FPS，H.264）。

基于 [xmz28/CarWithin](https://github.com/xmz28/CarWithin) `v1.0.10`，只保留这一条链路；浏览器接收、HTTPS 接收页、蓝牙外设广播、车把按键、以及其它品牌车型分支均已移除。

## 主要能力

- 启动 CarPlay：iPhone 与车机在同一 Wi-Fi，App 内点「启动 CarPlay」即在本机出画
- 车机投屏：Panda 协议通道输出到熊猫 MINI，支持反控（触摸 / 方向盘键回传）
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

## 2026-12-30 修复版改动
- 签名：entitlements 真正打包，含 wifi-info、keychain-access-groups 及换壁纸所需四个私有权限。必须 TrollStore/ldid 签名并保留全部 entitlement；企业签会替换权限，壁纸和身份功能将失效。出包后用 codesign -d --entitlements - 验证。
- 删灵动岛全套；清死代码（旧 PandaOutput、InstrumentVideoCanvas、TailingConnection 空壳）；核心车机输出改名 PandaOutput。
- 触控真多指、坐标按面板尺寸、移动不打日志、快通道；连接手动 IP 保留、并行探测、缓存上次地址。
- 自愈：重启时间窗限流+成功清零、倒车 stall 重启接通、HEVC 日志、热状态降档（serious 20fps/critical 15fps）。
- 一键全断：禁重连→关 PiP→撤公告断媒体→摘端点→停保活释放音频→「已完全断开」。
- 画中画小窗保活：256×124 渲染、最小窗、后台自动启动、前台收回；固定 30fps、画布 1024×496。
- CarPlay 换壁纸：首页「壁纸」入口，浅/深双预览、相册选图裁剪、Set Light/Dark/Both、备份还原、恢复默认。
- UI：蓝色毛玻璃 + 大熊猫首页。
## 上车实测清单
冷启动首连计时；双指缩放地图；点屏幕四角；倒车切回 10 次；锁屏/后台 30 分钟看 PiP 保活；来电/Siri 后声音；停止后确认 CarPlay/Wi-Fi/声音全断；换壁纸浅/深/两者并恢复默认；午后长途 1 小时发热。
