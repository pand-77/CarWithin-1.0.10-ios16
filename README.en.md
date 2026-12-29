# PandaCarPlay

**English** · [简体中文](README.md)

Turn an iPhone into a wireless CarPlay head unit and cast the picture to the Panda Linux head unit in the car. Without a head unit you can still preview, touch and debug right on the phone.

The stock head unit only supports EasyConnect over a cable, and the picture gets squeezed to a low resolution. This app makes the iPhone itself act as a wireless CarPlay receiver (iAP2 + AirPlay/RTSP), re-encodes the picture as required by the head unit and pushes it through the head unit's wireless casting channel; touches are fed back to the iPhone.

> Based on [CarWithin](https://github.com/xmz28/CarWithin) (AGPL-3.0). Not affiliated with Apple or the head unit vendor.

## Features

- **Wireless CarPlay receiver**: iAP2 accessory emulation, AirPlay/RTSP video channel, pairing, authentication and encrypted control channel
- **Casting to the head unit**: re-encodes to H.264 and pushes to the Panda Linux head unit, full screen, no split view or padding
- **Touch feedback**: taps, swipes and long presses on the head unit screen are sent back to the iPhone as HID events
- **Phone preview**: the car area on the home page is the live picture and accepts touches
- **Fixed frame rate**: encodes at the frame rate negotiated with the head unit, no automatic downscaling
- **Auto reconnect**, **audio over the head unit's Bluetooth**, **Wi-Fi presets**, **in-app update download** (Gitee mirror first, GitHub as fallback) and **log export**

## Download and install

- Download `PandaCarPlay-1.3.1-221-unsigned.ipa` from [Releases](../../releases/latest) (the matching `.sha256` is the checksum). If GitHub is unreachable, use the Gitee mirror: <https://gitee.com/cuiqiang1993/PandaCarPlay/releases>
- Sign it with your own certificate using an ipa-capable sideloading tool (Sideloadly / AltStore etc.), then trust the developer certificate or enable developer mode
- Requires **iOS 16.0 or later, below iOS 27.4** (arm64 device; the simulator has no iAP2 or video channel)
- The app uses private iOS interfaces, so a system update may require re-verification

## License

AGPL-3.0. See [LICENSE](LICENSE).
