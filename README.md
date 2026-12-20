# 续签管家 SignKeeper

无电脑 Apple ID 签名工具：全程不用电脑、不越狱，用你自己的 Apple ID 在手机上签名安装与自动续签。免费开源，AGPL-3.0。

## 界面预览

| 首页 | 应用 | 导入 | 软件源 | 设置 |
| --- | --- | --- | --- | --- |
| ![首页](screenshots/home.jpg) | ![应用](screenshots/apps.jpg) | ![导入](screenshots/import.jpg) | ![软件源](screenshots/sources.jpg) | ![设置](screenshots/settings.jpg) |

## 首次安装（iOS 27+，无电脑）

路线：Quantumult X 回环 + a-Shell mini + siboot 引导，本机签直装，无网页弹窗，Apple ID 密码只在手机上输入、不出手机。

1. App Store 免费装 a-Shell mini；打开 Quantumult X 并连 Wi-Fi。
2. QX 配置 `[general]` 加一行 `reflected_routes = 10.7.0.1/32`（已有则跳过），保存后断开 QX 重连。
3. 运行「续签管家·首次安装」快捷指令，选菜单第 2 步，自动在 a-Shell mini 里运行 siboot 官方引导命令，本地网络权限点允许。
4. 配对：设置 → 隐私与安全性 → 开发者模式 → 最下面 Pair with siboot，输锁屏密码 + 6 位码。
5. 用小号 Apple ID 登录（不要用主力号），Install 页选 Custom .ipa，粘贴官方安装包链接，点 Install。
6. 桌面出现续签管家后打开（未受信任去设置 → 通用 → VPN 与设备管理信任团队），加账号、自配对，之后 QX 常开即可自动续签。

官方安装包（未签名，v0.7.1）：
https://github.com/iosjs520/SignKeeper/releases/download/v0.7.1/SignKeeper-0.7.1-unsigned.ipa
SHA256: 7f5e6f9b25c0b270ed42a0e5356a1360178c971e9022fc10060e3cf40d4dbb60

## 说明

- 免费 Apple ID：自签 App 7 天到期、每台设备同时最多 3 个，续签管家自动续签。
- 只从本仓库下载、只运行官方引导命令，谨防仿冒站盗 Apple ID。
- iOS 17.4–26 首次安装需电脑生成配对文件导入一次，之后无电脑。
- 源码与快捷指令陆续整理进本仓库；引导命令现借用 siboot（MIT）官方渠道。
