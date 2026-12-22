<p align="center"><img src="assets/icon-1024.png" width="128" alt="续签管家"></p>

<h1 align="center">续签管家 SignKeeper</h1>

<p align="center"><b>在 iPhone 上签名、安装、续签你的 App，不用连电脑。</b><br>
个人 Apple ID 免费签约 7 天一续，也可导入自备证书长期直装，两种模式随时切换。</p>

<p align="center"><b>免费开源 · AGPL-3.0</b> —— 源码就在本仓库，任何人可自行构建核对。</p>

<p align="center">
<a href="https://github.com/iosjs520/SignKeeper/releases"><img src="https://img.shields.io/github/v/release/iosjs520/SignKeeper?label=%E6%9C%80%E6%96%B0%E7%89%88%E6%9C%AC&color=2E3136" alt="最新版本"></a>
<a href="https://github.com/iosjs520/SignKeeper/releases"><img src="https://img.shields.io/github/downloads/iosjs520/SignKeeper/total?label=%E4%B8%8B%E8%BD%BD%E9%87%8F&color=2E3136" alt="下载量"></a>
<img src="https://img.shields.io/badge/iOS-17.4%2B-525D73" alt="iOS 17.4+">
<a href="LICENSE"><img src="https://img.shields.io/badge/License-AGPL--3.0-2E3136" alt="AGPL-3.0"></a>
<a href="https://t.me/iosjs520"><img src="https://img.shields.io/badge/Telegram-%E9%A2%91%E9%81%93-2E3136" alt="Telegram 频道"></a>
</p>

<p align="center">
<a href="https://github.com/iosjs520/SignKeeper/releases/latest">下载最新版本</a> ·
<a href="#核心功能">核心功能</a> ·
<a href="#签名模式对比">签名模式对比</a> ·
<a href="#开始使用">开始使用</a> ·
<a href="#本机回环配置">本机回环配置</a> ·
<a href="#常见问题">常见问题</a> ·
<a href="#从源码构建">从源码构建</a> ·
<a href="#许可证与致谢">许可证与致谢</a>
</p>

> [!IMPORTANT]
> 本项目免费开源（AGPL-3.0），源码与正式安装包都在本仓库。安装包请从本仓库 Releases 或 Telegram 频道 [@iosjs520](https://t.me/iosjs520) 获取，也可以按下方「从源码构建」自行编译；登录 Apple ID 只在 App 内进行，不要在任何网页填写你的 Apple ID 密码。

## 界面预览

| 首页 | 应用 | 导入 | 软件源 | 设置 |
|---|---|---|---|---|
| ![首页](screenshots/home.jpg) | ![应用](screenshots/apps.jpg) | ![导入](screenshots/import.jpg) | ![软件源](screenshots/sources.jpg) | ![设置](screenshots/settings.jpg) |

## 核心功能

| 功能 | 说明 |
|---|---|
| **双签名模式** | 个人 Apple ID（多账号池）与自备证书（证书库）平级共存，导入、软件源、续签全链路认当前模式，随时切换不丢数据。 |
| **两阶段签装续签** | 先联网准备（申请描述文件、签名、缓存已签包），再等回环通自动发送安装；到期提醒，临期一键续签。 |
| **软件源** | 兼容 AltStore / SideStore 通用 JSON 源，自定义添加，浏览、搜索、历史版本、更新检查，下载断点续传、校验后签装。 |
| **文件工作台** | 统一管理导入文件与处理队列，IPA / deb 查看与提取，下载中心集中看进度。 |
| **无线传输与备份** | WebDAV 无线传文件、连接远程网盘，AES-GCM 加密备份与还原。 |
| **多开副本与快照** | 同一 App 多开副本、槽位复用，升级前建快照，出问题回滚。 |
| **插件注入** | 导入 dylib / deb 插件注入目标 App 后签名安装。 |
| **签名与导入偏好** | 快捷安装自动化、文件自动化、默认改包配置、打包输出命名模板，一次设置长期生效。 |
| **隐私** | 账号材料只存本机钥匙串，密码不出手机，不经过任何服务器代签。 |

界面支持浅色与深色外观、强调色与桌面图标切换（6 款备选）。

## 签名模式对比

| 维度 | 个人 Apple ID | 自备证书 |
|---|---|---|
| **使用门槛** | 用你现有的免费 Apple ID 即可 | 自备 .p12 证书与描述文件导入 |
| **安装数量** | 受免费账号名额限制（同时 3 个） | 按证书权限，不限数量直装 |
| **有效期** | 约 7 天，到期在 App 内续签 | 按证书有效期，换证可批量重签 |
| **模式切换** | 随时导入证书升级 | 随时切回 ID 模式 |

## 开始使用

> 需要 iOS 17.4 或更新版本的 iPhone；首次安装需要电脑或其它签名工具帮忙装一次，之后签装续签全在手机上完成。

### 1. 下载安装包

前往 [Releases](https://github.com/iosjs520/SignKeeper/releases/latest) 下载最新版 `SignKeeper-*-unsigned.ipa`（未签名包）。

### 2. 首次安装

用电脑端签名工具（或你已有的签名方式）把 IPA 签名安装到 iPhone，并在「设置 › 通用 › VPN 与设备管理」里信任开发者。

### 3. 配对（只做一次）

- **iOS 27**：打开续签管家开始自配对 → 系统设置开发者模式最底部「与续签管家配对」输开机密码 → 通知弹出的 6 位码输回 App。
- **iOS 17.4–26**：电脑上用 iDevice Pair 生成配对文件，传到手机后在 App 内手动导入。

### 4. 添加签名身份并签装

连 Wi-Fi、开回环工具（见下），在「设置 › 签名身份」添加 Apple ID 或导入证书，然后从「导入」选 IPA 或从「软件源」下载，即可签名安装；到期前在首页一键续签。

## 本机回环配置

签装与续签时，App 需要把发往 `10.7.0.1` 的本机连接回环到系统服务，二选一：

- **平时不用代理工具**：装 LocalDevVPN 或 StosVPN，需要签装续签时开启即可，移动网络也可用。
- **平时常开代理工具**：把 `10.7.0.1/32` 纳入隧道回环后重连一次，挂着日常代理直接签装。注意：代理工具回环需连接 Wi-Fi，纯蜂窝下系统限制发送不了。

| 工具 | 配置 |
|---|---|
| Quantumult X | 配置文件 `[general]` 添加 `reflected_routes = 10.7.0.1/32` 并重连 |
| Shadowrocket（小火箭） | 设置 › 其它 › 开启「包含路由 10.7.0.1/32」，断开重连 |
| Clash Mi / Stash | 覆写配置添加 `tun.loopback-address: [10.7.0.1]` 并重连 |
| Surge | 开启增强模式，`[General]` 加 `tun-included-routes = %INSERT% 10.7.0.1/32`，`[IP Rewrite]` 加 `10.7.0.1 = reflect` |
| Loon | `[General]` 加 `include-tun = 10.7.0.1/32`，`[IP Rewrite]` 加 `10.7.0.1 = reflect` |
| Egern | 虚拟接口回流地址添加 `10.7.0.1` 保存重连 |
| sing-box | `tun` 入站添加 `"loopback_address": ["10.7.0.1"]` 并重连 |

App 内有一键自检，回环通了会明确提示。

## 常见问题

**免费 ID 和证书模式有什么区别？**
免费 ID 零门槛，约 7 天续签一次、同时最多装 3 个；证书模式按证书有效期长期有效、不限数量。两种模式可随时切换，已装应用与数据保留。

**为什么纯蜂窝下签装卡住？**
iOS 系统限制：代理工具回环在纯蜂窝下发不出去。连上 Wi-Fi（别人热点也算）即可；LocalDevVPN / StosVPN 不受此限。

**续签管家自己到期了怎么办？**
在到期前打开 App 续签自己即可；真过期了，用电脑或其它签名工具重装一次，数据还在。

**账号安全吗？**
Apple ID 登录与签名都在手机本地完成，账号材料存本机钥匙串，没有服务器代签，也不要把密码填到任何网页。

**软件源怎么加？**
「软件源」页添加 AltStore / SideStore 通用 JSON 源地址即可；也可以自己搭源，把 IPA 放到可下载地址、写一份 source.json 托管后添加。

## 从源码构建

需要 macOS + Xcode（部署目标 iOS 17.0，Swift 5）：

```bash
git clone https://github.com/iosjs520/SignKeeper.git
cd SignKeeper
./build.sh   # 产物 build/SignKeeper-unsigned.ipa（未签名）
```

也可以用 Xcode 直接打开 `SignKeeper.xcodeproj` 构建 `SignKeeper` scheme。

仓库布局：

| 路径 | 内容 |
|---|---|
| `SignKeeper/` | App 源码（SwiftUI） |
| `SignKeeper.xcodeproj` | Xcode 工程 |
| `Vendor/` | vendored 第三方组件（minimuxer、SideSign、AnisetteKit、CodeSignKit、GSACryptoKit、libdeflate），以本地 Swift 包引用；每个组件目录内有 `PROVENANCE.txt` 记录来源 commit 与修改说明 |
| `build.sh` | 命令行构建未签名 IPA |
| `.github/workflows/build.yml` | GitHub Actions 在 macOS 上构建未签名 IPA 并上传 artifact，任何人可自行构建比对 |

构建时 Swift Package Manager 会按各 `Package.swift` 钉版从上游下载
远程依赖（Unicorn、swift-crypto、ZIPFoundation 等二进制/源码包），
首次构建需要联网。产物是未签名 IPA，安装方式与 Releases 包相同
（见「开始使用」）；用自己的 Apple ID 签名时 Bundle ID 冲突会自动
加团队后缀，fork 发布请改名改图标（见下）。

## 许可证与致谢

本项目以 **AGPL-3.0-only** 开源，许可证全文见 [LICENSE](LICENSE)。
第三方组件的来源、版本、许可证与修改说明见
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) 与 [NOTICE.md](NOTICE.md)：
感谢 SideStore、AltStore、minimuxer、SideSign、AnisetteKit、idevice、
LocalDevVPN、siboot、Feather 等开源项目及其作者。

项目名「续签管家 / SignKeeper」与图标不随 AGPL 授权：fork 必须改名
改图标，不得冒充官方发布。

## 更多

- [全部历史发布](https://github.com/iosjs520/SignKeeper/releases)
- [Telegram 频道 @iosjs520](https://t.me/iosjs520)（更新通知与交流群入口）

续签管家与 Apple Inc. 无关，仅供在个人合法拥有或控制的 iOS 设备上自用签名。
