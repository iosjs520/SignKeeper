# 第三方组件声明 / Third-Party Notices

续签管家（SignKeeper）本体以 **AGPL-3.0-only** 发布（见 [LICENSE](LICENSE)）。
本项目站在以下开源项目的肩膀上；每个 vendored 组件的目录内另有
`PROVENANCE.txt` 记录来源 commit 与本项目的修改说明，与本文件互为印证。
各组件仍归其原作者所有，按各自许可证授权；本文件不改变任何上游许可证。

## Vendored 组件（源码随本仓库分发，位于 `Vendor/`）

| 组件 | 来源 | 版本 / commit | 许可证 | 本地路径 |
|---|---|---|---|---|
| minimuxer | https://github.com/SideStore/minimuxer | `f7799c48a95a09ec4c94a8df58b0a55e0d8bb2bb`（develop） | AGPL-3.0（见其 LICENSE） | `Vendor/minimuxer` |
| SideSign | https://github.com/SideStore/SideSign | `752d1ef602aa792a432ffa1e71646dc1ecf7363c`（main） | GPL-3.0（上游仓库无 LICENSE 文件，README License 一节声明 GPL-3.0，如实登记） | `Vendor/SideSign` |
| AnisetteKit | https://github.com/mahee96/AnisetteKit | `db8b41022697b6c19be8a5f01a1ce834145a2a26`（main） | AGPL-3.0（LICENSE 为 AGPL-3.0 原文；README 另有 App Store 分发禁止 / 教育研究等附加表述，如实登记，本项目不上 App Store） | `Vendor/AnisetteKit` |
| CodeSignKit | https://github.com/mahee96/CodeSignKit | `d0c67710fda9a2646b9e829cb2cf443892728371`（main） | 同 AnisetteKit（AGPL-3.0 原文 + README 附加表述） | `Vendor/CodeSignKit` |
| GSACryptoKit | https://github.com/mahee96/GSACryptoKit | `eae2590eaf17fe98ce9c76b3ec2bd42b780eb123`（main） | 同 AnisetteKit（AGPL-3.0 原文 + README 附加表述） | `Vendor/GSACryptoKit` |
| libdeflate | https://github.com/SideStore/libdeflate | `da6c7dae03b78dc71af973664575e4209786fbfe`（master） | MIT（见其 COPYING，Copyright Eric Biggers / Google LLC） | `Vendor/libdeflate` |

### 各组件用途与修改说明

- **minimuxer**（AGPL-3.0）：自配对（WirelessPair）+ lockdown 设备通道。
  未修改上游代码；因上游 `Package.swift` 使用本地路径依赖
  （`Common`、`DeviceGateway`），以本地 Swift 包形式 vendored。
- **SideSign**（GPL-3.0）：Apple ID 登录（GSA + 双重认证）、开发者门户
  （团队 / 证书 / 设备 / App ID / 描述文件）、App 签名。
  修改：依赖改本地路径、删 CLI/测试与动态库产品；`debugLog` 改开关
  默认关；禁用从社区服务器下载苹果专有 ADI 库的 remoteODA 路径
  （fail-closed）；登录链多处修复（Content-Type、自称身份分段、lookup
  bag 端点、2FA 流程、远程 anisette 节点支持）；未签名 App
  entitlements 预埋；门户结果码 9401 映射。详见
  `Vendor/SideSign/PROVENANCE.txt`。
- **AnisetteKit**（AGPL-3.0）：本机 anisette 生成（Unicorn 模拟 ADI）。
  修改：删测试 target；`debugLog` 改开关默认关；clientInfo/UA 与
  provisioning 请求多处调整；provisioning session 失败销毁；
  rinfo 跨进程持久化。详见 `Vendor/AnisetteKit/PROVENANCE.txt`。
- **CodeSignKit**（AGPL-3.0）：X.509 / CSR / p12 等密码学与签名基础。
  修改：删 CLI/测试 target 与测试专用 OpenSSL 二进制目标。
- **GSACryptoKit**（AGPL-3.0）：GSA 登录 SRP 等加密。
  修改：删测试 target 与测试专用 OpenSSL 二进制目标。
- **libdeflate**（MIT）：SideSign 流式 zip 压缩。无代码修改，
  仅 vendored 为本地路径包供 SideSign 以 path 依赖引用。

## 构建时远程获取的依赖（不随本仓库分发源码）

以下依赖由 Swift Package Manager 在构建时按各 `Package.swift` /
`Package.resolved` 钉版下载，许可证以各上游仓库为准：

| 组件 | 来源 | 版本 | 许可证（以上游为准） | 引入方 |
|---|---|---|---|---|
| Unicorn XCFramework（mahee96/unicorn） | https://github.com/mahee96/unicorn | 2.1.4-xcf-a53ddc9，SPM binaryTarget + checksum `52e4ac9e2d704c4941adc2c381df8706aabf673dc843611a90b33ad349d562db` | GPL-2.0（Unicorn Engine 本体） | AnisetteKit |
| swift-crypto | https://github.com/apple/swift-crypto | exact 4.3.1 | Apache-2.0 | SideSign / CodeSignKit / GSACryptoKit |
| swift-asn1 | https://github.com/apple/swift-asn1 | exact 1.6.0 | Apache-2.0 | CodeSignKit |
| ZIPFoundation | https://github.com/weichsel/ZIPFoundation | 0.9.20（Package.resolved 钉版） | MIT | minimuxer |
| RemotePairingKit（含 OpenSSL 产品） | https://github.com/mahee96/RemotePairingKit | main `e3f70d16c0c551540a533a39d540e78e5b0a60a8`（Package.resolved 钉版） | 以上游为准 | minimuxer / DeviceGateway |
| EMProxy.xcframework | https://github.com/SideStore/em_proxy | v0.9.3，binaryTarget + checksum | 以上游为准 | minimuxer（仅随库链接，本项目不用它开隧道） |
| IDevice.xcframework | https://github.com/SideStore/idevice | v0.1.68-ss-3e55c84，binaryTarget + checksum | 以上游为准 | minimuxer / DeviceGateway |
| libimobiledevice.xcframework | https://github.com/SideStore/libimobiledevice-xcframework | 1.4.0-ss-0f88f7b，binaryTarget + checksum | 以上游为准（LGPL 系列） | minimuxer / DeviceGateway |

> 登记说明：Unicorn 本体为 GPL-2.0，与本项目 AGPL-3.0 组合的兼容性
> 取决于上游授权口径（GPL-2.0-only 与 AGPL-3.0 的关系），在此如实
> 登记，供使用者自行评估；其余组件许可证与 AGPL-3.0 兼容或为宽松许可。

## 借原理独立实现（未复制代码）

以下项目的公开原理 / 行为描述为本项目实现提供了参照，代码为独立实现，
未复制其源码、资源与界面：SideStore、AltStore（机制参照，致谢
Riley Testut）、jkcoxson/LocalDevVPN 与 idevice（回环隧道与配对的公开
原理）、FrizzleM/siboot 与 SideInstaller（自配对流程的公开文档行为；
SideInstaller 为自定义非商用许可，本项目不 fork 其代码、不再分发其
官方包）、Feather（签名与修改选项的功能参照）。

## 红线

- 苹果 ADI 库等专有二进制**不打包**进本仓库或 IPA 再分发；运行时由
  用户设备从苹果官方 CDN（apps.mzstatic.com 的 Apple Music APK）以
  HTTP Range 只抽取所需两支库，校验后存 App 沙盒。SideSign 上游的
  remoteODA 下载路径已在 vendored 副本中禁用（fail-closed）。
- Apple ID 密码只在登录瞬间内存中使用，不落盘、不进日志；验证码、
  authToken、私钥同样不进日志。登录态 / 证书 / 描述文件只存本机
  钥匙串。

## 致谢

感谢 SideStore、AltStore、minimuxer、SideSign、AnisetteKit、idevice、
LocalDevVPN、siboot、Feather 等开源项目及其作者公开的原理与代码，
让无电脑 ID 签名这条路成为可能。本项目以 AGPL-3.0 回馈社区。
