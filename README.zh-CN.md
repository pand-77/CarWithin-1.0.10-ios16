# 熊猫车机互联（PandaCarPlay）

把 iPhone 变成一台无线 CarPlay 主机，画面直接投到车里那块熊猫 Linux 车机上；没有车机时也能在手机上预览、触控、调试。

原车机只支持亿连，插线麻烦、分辨率也被压得很低。这个 App 让 iPhone 自己扮演 CarPlay 接收端（iAP2 + AirPlay/RTSP），把画面按车机要求重新编码后，走车机的无线投屏通道推过去，触控再回传给 iPhone。

> 本项目基于 [CarWithin](https://github.com/xmz28/CarWithin)（AGPL-3.0）改造。与 Apple、熊猫车机厂商均无关联。

## 功能

- **无线 CarPlay 接收**：iPhone 直接扮演无线 CarPlay 主机，支持 iAP2 配件模拟、AirPlay/RTSP 视频通道，配对、认证、加密控制通道全部具备
- **车机投屏**：画面重新编码成 H.264 后推到熊猫 Linux 车机，整幅铺满、不分屏不补边
- **触控回传**：在车机屏幕上的点按、滑动、长按都会转成 HID 事件回给 iPhone，坐标按实际画面换算，点哪就是哪
- **手机预览**：首页车图区域就是实时画面，可以直接在上面滑动操作；没接车机时也能在手机上预览、调试
- **固定帧率**：严格按车机协商的帧率编码（通常 30fps），不做自动降档，画面不会因为降帧降码率发花
- **自动重连**：连接异常会自行恢复，不用手动重开
- **声音**：固定走车机蓝牙，不用在软件里切换输出
- **Wi-Fi 预设**：可以读取手机当前连接的 Wi-Fi 名称生成预设，换热点不用手输
- **检测更新**：先查国内镜像（Gitee），连不上再退 GitHub；有新版本可以直接在 App 内下载安装包，下完存进「文件」App
- **日志导出**：首页「反馈」按钮一键导出运行日志，方便排查问题

## 下载与安装

- 从本仓库的 [Releases](../../releases/latest) 下载 `PandaCarPlay-1.3.1-221-unsigned.ipa`（同名 `.sha256` 是校验值）；国内网络打不开 GitHub 的，可以用 Gitee 镜像：<https://gitee.com/cuiqiang1993/PandaCarPlay/releases>
- 也可以直接在 App 的「设置 - 检查更新」里下载，安装包会存到「文件」→「我的 iPhone」→「熊猫车机互联」
- 用支持 ipa 的侧载工具（Sideloadly / AltStore 等）按你自己的证书签名后安装，按设备提示完成开发者信任或开启开发者模式
- 系统支持范围：**iOS 16.0 以上、iOS 27.4 以下**（arm64 真机；模拟器没有 iAP2 与视频通道，跑不起来）
- App 使用 iOS 私有接口，系统升级后可能需要重新验证

## 编译

需要 Xcode 16.4 及以上，以及一份属于你自己的 **MFi 身份**（`certificate.p7b` / `leaf.cer` / `private.x963`）——接收端要靠它完成 iAP2 认证。仓库里不含任何身份文件（`App/MFi/` 已在 `.gitignore` 中）。

```bash
export DEVELOPER_DIR=/Applications/Xcode-16.4.0.app/Contents/Developer
xcodebuild -project TDSCarKit.xcodeproj -scheme TDSCarKit \
  -configuration Release -sdk iphoneos \
  -derivedDataPath /tmp/pandaDev CODE_SIGNING_ALLOWED=NO build
```

把三个文件放进 `App/MFi/`（该目录被忽略，不会进仓库），或者在 App 的 `Documents/IdentityImport/` 放同名文件由 App 自己导入。没有身份文件时 App 也能启动，只是起不来 CarPlay 会话，日志会提示「尚未导入有效的 MFi 身份」。

## 打包 ipa

```bash
mkdir -p Payload
cp -R /tmp/pandaDev/Build/Products/Release-iphoneos/TDSCarKit.app Payload/
cp App/MFi/{certificate.p7b,leaf.cer,private.x963} Payload/TDSCarKit.app/
strip -x Payload/TDSCarKit.app/TDSCarKit
strip -x Payload/TDSCarKit.app/PlugIns/PandaActivity.appex/PandaActivity
zip -qry -9 PandaCarPlay-unsigned.ipa Payload
```

## 使用

1. 手机连上车机热点，并在 App 内「设置 - WiFi 预设」里设置车机热点名称和密码
2. 首页点「启动」：手机开始监听 10922/10921/10920 并探测仪表，车机进入无线投屏等待页
3. 车机连上后画面出现在首页车图上，可直接在上面滑动操作
4. 如遇到无法出画面或者卡初始化界面，可以尝试长按车机电源键强制重启车机，手机系统设置内断开重连 WIFI，设置通用 CarPlay 内的「我的车」忽略这辆车，然后重试连接

车机协议端口约定：10922 信令、10921 控制、10920 视频、10923 音频、10930 探测。

## 目录结构

```
App/
  ReceiverViewController.swift   主界面、设置、连接状态机、自动重启
  NativeReceiver.swift           iAP2 配件模拟与 CarPlay 会话编排
  CfmotoOutput.swift             车机投屏输出：协商、编码、自动帧率、重连
  PxcConnection.swift            熊猫车机协议（探测 / 握手 / 逐帧拉取）
  EcpLink.swift                  亿连兼容模式（手机主动连车机）
  H264Surface.swift              显示层与触控坐标换算
Sources/TDSCarKitCore/           AirPlay / RTSP / FairPlay / HID 等底层实现
```

## 安全提示

源码仓库不含任何 MFi 身份或私钥，`App/MFi/`、`*.p7b`、`*.cer`、`*.x963` 都在 `.gitignore` 里。Release 中预编译好的 ipa 是给自签直装用的，里面带有构建者的身份文件；下载者请只用于个人安装测试，不要再转分发。

## 许可证

AGPL-3.0，见 [LICENSE](LICENSE)。第三方组件许可见 [THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt) 与 [LICENSES/](LICENSES/)。
