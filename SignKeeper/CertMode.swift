// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import Security
import SideSign
import SwiftUI
import UniformTypeIdentifiers

/// 证书模式（0.6.7 批次3）：自备 .p12 + .mobileprovision 配对成
/// 证书条目存证书库，签装走证书+描述文件直签，不走 Apple ID
/// 申请描述文件流程；两阶段发送不变。
/// 边界：不内置任何第三方证书、不提供购买渠道；p12 原件与密码
/// 只存本机钥匙串（ThisDeviceOnly），不落明文文件、不进日志、
/// 不进整包备份。元数据（名称/团队/到期/类型）存 UserDefaults。

// MARK: - 签名方式

enum SignMode: String, CaseIterable {
    case appleID
    case certificate

    var title: String {
        switch self {
        case .appleID: return "个人 Apple 账号"
        case .certificate: return "自备证书"
        }
    }
    var detail: String {
        switch self {
        case .appleID:
            return "用自己的 Apple ID 登录，描述文件签装时现申请。免费 ID 约 7 天一续，付费约 1 年。"
        case .certificate:
            return "用你自己导入的 .p12 证书 + .mobileprovision 描述文件直接签名，不登录 Apple ID、不向苹果申请描述文件。有效期以证书和描述文件到期为准。"
        }
    }
}

enum SignModeStore {
    private static let key = "sk.signMode"
    static var current: SignMode {
        get {
            SignMode(rawValue: UserDefaults.standard.string(forKey: key) ?? "")
                ?? .appleID
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
    static var isCertificate: Bool { current == .certificate }
}

// MARK: - 证书条目

enum CertKind: String, Codable {
    case development   // 个人/开发
    case distribution  // 分发（Ad Hoc / App Store）
    case enterprise    // 企业（ProvisionsAllDevices）
    var title: String {
        switch self {
        case .development: return "个人/开发"
        case .distribution: return "分发"
        case .enterprise: return "企业"
        }
    }
}

struct CertEntry: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var kind: CertKind
    var teamID: String
    var teamName: String
    var certCommonName: String
    var certSerialTail: String
    var certExpiration: Date?
    var profileName: String
    var profileUUID: String
    /// 描述文件覆盖的 Bundle ID：精确值、通配（* 或 com.foo.*）
    var profileBundleID: String
    var profileExpiration: Date
    var provisionsAllDevices: Bool
    var deviceUDIDs: [String]
    /// p12 证书是否在描述文件 DeveloperCertificates 里（配对校验）
    var certInProfile: Bool
    var importedAt: Date

    var isWildcard: Bool {
        profileBundleID == "*" || profileBundleID.hasSuffix(".*")
    }
    /// 通配前缀（com.foo.* → com.foo.）；全通配返回空串
    var wildcardPrefix: String {
        profileBundleID == "*" ? "" : String(profileBundleID.dropLast())
    }
    var earliestExpiration: Date {
        min(profileExpiration, certExpiration ?? profileExpiration)
    }
    var isExpired: Bool { earliestExpiration <= Date() }

    /// Bundle ID 是否被描述文件覆盖（通配/精确）。
    func covers(bundleID: String) -> Bool {
        if profileBundleID == "*" { return true }
        if isWildcard { return bundleID.hasPrefix(wildcardPrefix)
            && bundleID.count > wildcardPrefix.count }
        return bundleID == profileBundleID
    }
    var bundleRuleText: String {
        if profileBundleID == "*" { return "通配（任意 Bundle ID）" }
        if isWildcard { return "通配（\(profileBundleID)）" }
        return "精确（仅 \(profileBundleID)）"
    }
}

/// 钥匙串里的秘密材料：p12 原件 + 密码 + 描述文件原件。
private struct CertSecret: Codable {
    var p12: Data
    var password: String
    var profile: Data
}

enum CertError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

@MainActor
final class CertStore: ObservableObject {
    static let shared = CertStore()
    private let entriesKey = "cert.entries.v1"
    private let currentKey = "cert.currentID.v1"
    private static let service = "com.iosjs520.signkeeper.certificate"

    @Published private(set) var entries: [CertEntry] = []
    @Published private(set) var currentID: String?

    private init() {
        if let data = UserDefaults.standard.data(forKey: entriesKey),
           let decoded = try? JSONDecoder().decode([CertEntry].self, from: data) {
            entries = decoded
        }
        currentID = UserDefaults.standard.string(forKey: currentKey)
        if let currentID, !entries.contains(where: { $0.id == currentID }) {
            self.currentID = entries.first?.id
        }
    }

    var current: CertEntry? {
        entries.first { $0.id == currentID } ?? entries.first
    }

    func entry(id: String?) -> CertEntry? {
        guard let id else { return nil }
        return entries.first { $0.id == id }
    }

    /// 落盘并回读校验（#27）：编码/写入失败返回 false，
    /// 调用方回滚内存状态并提示，不报假成功。
    @discardableResult
    private func persist() -> Bool {
        guard let data = try? JSONEncoder().encode(entries) else {
            return false
        }
        UserDefaults.standard.set(data, forKey: entriesKey)
        UserDefaults.standard.set(currentID, forKey: currentKey)
        return UserDefaults.standard.data(forKey: entriesKey) == data
    }

    @discardableResult
    func setCurrent(_ entry: CertEntry) -> String? {
        let previous = currentID
        currentID = entry.id
        guard persist() else {
            currentID = previous
            let text = "切换当前证书失败：未能落盘，当前证书保持原样。重启 App 后重试。"
            SharedLog.add("证书库", text)
            return text
        }
        SharedLog.add("证书库", "当前证书切换为「\(entry.name)」（\(entry.kind.title)）")
        return nil
    }

    /// 使用中（签装/批量重签）禁删（#29）；删失败如实返回。
    @discardableResult
    func delete(_ entry: CertEntry) -> String? {
        if SignInstallManager.shared.isBusy {
            return "正在签装/批量重签，等当前任务完成再删这套证书。"
        }
        let previousEntries = entries
        let previousCurrent = currentID
        entries.removeAll { $0.id == entry.id }
        if currentID == entry.id { currentID = entries.first?.id }
        guard persist() else {
            entries = previousEntries
            currentID = previousCurrent
            return "删除失败：证书库未能落盘，这套证书还在。重启 App 后重试。"
        }
        if !Self.deleteSecret(id: entry.id) {
            SharedLog.add("证书库",
                "证书「\(entry.name)」条目已删，但钥匙串材料没删掉（孤儿材料，不影响使用）。")
            return "条目已删，但钥匙串里的私钥材料没删掉。重启 App 后重新导入同套证书再删，可清掉它。"
        }
        SharedLog.add("证书库", "已删除证书「\(entry.name)」及其钥匙串材料")
        return nil
    }

    // MARK: 导入校验

    /// 校验 p12 密码、描述文件解析、证书与描述文件配对后入库。
    /// 同序列号+同描述文件重复导入 = 覆盖更新同一条目。
    @discardableResult
    func importCert(p12Data: Data, password: String,
                    profileData: Data, name: String) throws -> CertEntry {
        // 小文件大小上限（#65）：正常几 KB–几百 KB，误选大文件直接拒
        guard p12Data.count <= 5 * 1_048_576,
              profileData.count <= 5 * 1_048_576 else {
            throw CertError.message(
                "证书文件太大了（上限 5MB）：确认选的是 .p12 和 .mobileprovision 本体，不是 IPA/压缩包。")
        }
        let keyStore: KeyStore
        do {
            keyStore = try KeyStore(p12Data: p12Data,
                                    password: password.isEmpty ? nil : password)
        } catch {
            throw CertError.message(
                "p12 打不开：密码不对，或文件不是有效的 .p12 证书。确认密码后重试（密码只存本机钥匙串）。")
        }
        guard !keyStore.privateKey.isEmpty else {
            throw CertError.message(
                "这个 p12 里只有证书、没有私钥，签不了名。导出 p12 时要把私钥一起导出再导入。")
        }
        let profile: ProvisioningProfile
        do {
            profile = try ProvisioningProfile(data: profileData)
        } catch {
            throw CertError.message(
                "描述文件解析不了：确认选的是 .mobileprovision 文件，且没被改过。")
        }
        let dict = Self.profileDict(profileData)
        let allDevices = (dict?["ProvisionsAllDevices"] as? Bool) ?? false
        let certInProfile = profile.certificates.contains {
            $0.serialNumberHex.uppercased()
                == keyStore.certificate.serialNumberHex.uppercased()
        }
        if !profile.certificates.isEmpty && !certInProfile {
            throw CertError.message(
                "证书与描述文件不配对：描述文件里没有这张 p12 证书。p12 和 .mobileprovision 必须是同一套（同一团队、同一张证书签发的描述文件），换一套配对的再导入。")
        }
        let cn = keyStore.certificate.commonName
            ?? keyStore.certificate.subjectSummary
        let kind: CertKind
        if allDevices {
            kind = .enterprise
        } else if cn.lowercased().contains("distribution") {
            kind = .distribution
        } else {
            kind = .development
        }
        let serial = keyStore.certificate.serialNumberHex
        let id = "\(serial.uppercased())|\(profile.uuid.uuidString)"
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let entry = CertEntry(
            id: id,
            name: trimmed.isEmpty ? (profile.teamName.isEmpty ? cn : profile.teamName)
                : trimmed,
            kind: kind,
            teamID: profile.teamIdentifier,
            teamName: profile.teamName,
            certCommonName: cn,
            certSerialTail: String(serial.suffix(8)),
            certExpiration: keyStore.certificate.notAfter,
            profileName: profile.name,
            profileUUID: profile.uuid.uuidString,
            profileBundleID: profile.bundleIdentifier,
            profileExpiration: profile.expirationDate,
            provisionsAllDevices: allDevices,
            deviceUDIDs: profile.deviceIDs,
            certInProfile: certInProfile,
            importedAt: Date())
        try Self.saveSecret(CertSecret(p12: p12Data, password: password,
                                       profile: profileData), id: id)
        let previousEntries = entries
        let previousCurrent = currentID
        if let i = entries.firstIndex(where: { $0.id == id }) {
            entries[i] = entry
        } else {
            entries.append(entry)
        }
        if currentID == nil { currentID = id }
        guard persist() else {
            entries = previousEntries
            currentID = previousCurrent
            throw CertError.message(
                "证书材料已存钥匙串，但证书库未能落盘，重启后可能消失。重启 App 后重新导入一次。")
        }
        SharedLog.add("证书库",
            "已导入证书「\(entry.name)」（\(kind.title)，团队 \(entry.teamID)，描述文件到期 \(entry.profileExpiration.formatted(date: .abbreviated, time: .omitted))）")
        return entry
    }

    /// 签名材料（钥匙串取回）。缺失 = 条目与钥匙串不一致，中文报错。
    func materials(for entry: CertEntry) throws
        -> (keyStore: KeyStore, profile: ProvisioningProfile) {
        guard let secret = Self.loadSecret(id: entry.id) else {
            throw CertError.message(
                "证书「\(entry.name)」的私钥材料不在钥匙串里了（可能被系统清过）。删掉这条，重新导入 p12 + 描述文件。")
        }
        do {
            let keyStore = try KeyStore(
                p12Data: secret.p12,
                password: secret.password.isEmpty ? nil : secret.password)
            let profile = try ProvisioningProfile(data: secret.profile)
            return (keyStore, profile)
        } catch let e as CertError {
            throw e
        } catch {
            throw CertError.message(
                "证书「\(entry.name)」材料损坏，删掉后重新导入 p12 + 描述文件。")
        }
    }

    /// 吊销检测要用的叶子证书 DER。
    func leafCertificateDER(for entry: CertEntry) -> Data? {
        (try? materials(for: entry))?.keyStore.certificate.rawDER
    }

    static func profileDict(_ data: Data) -> [String: Any]? {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8)) else { return nil }
        let xml = data.subdata(in: start.lowerBound..<end.upperBound)
        return (try? PropertyListSerialization.propertyList(
            from: xml, format: nil)) as? [String: Any]
    }

    // MARK: 钥匙串底层

    private static func saveSecret(_ secret: CertSecret, id: String) throws {
        let data = try JSONEncoder().encode(secret)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] =
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw CertError.message("存钥匙串失败（\(status)），截图发回。")
        }
    }

    private static func loadSecret(id: String) -> CertSecret? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(CertSecret.self, from: data)
    }

    @discardableResult
    private static func deleteSecret(id: String) -> Bool {
        let status = SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id,
        ] as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

// MARK: - 状态检测

struct CertCheck: Identifiable {
    enum Level { case ok, warning, bad, unknown }
    var id: String { title }
    var title: String
    var detail: String
    var level: Level
}

enum CertStatus {
    /// 本机 UDID（配对文件/包内描述文件/账号材料，取不到为 nil）。
    @MainActor
    static var localUDID: String? { PairingManager.shared.storedDevice()?.udid }

    /// 证书自身状态（不针对某个 App）。
    @MainActor
    static func checks(for entry: CertEntry) -> [CertCheck] {
        var out: [CertCheck] = []
        let now = Date()
        if let expiry = entry.certExpiration {
            out.append(CertCheck(
                title: "证书到期",
                detail: expiry > now
                    ? "\(expiry.formatted(date: .abbreviated, time: .shortened))（剩 \(daysText(to: expiry))）"
                    : "已于 \(expiry.formatted(date: .abbreviated, time: .shortened)) 过期，签的 App 装不上/打不开，换新证书",
                level: expiry > now ? .ok : .bad))
        } else {
            out.append(CertCheck(title: "证书到期", detail: "证书里读不到到期时间",
                                 level: .unknown))
        }
        out.append(CertCheck(
            title: "描述文件到期",
            detail: entry.profileExpiration > now
                ? "\(entry.profileExpiration.formatted(date: .abbreviated, time: .shortened))（剩 \(daysText(to: entry.profileExpiration))）"
                : "已于 \(entry.profileExpiration.formatted(date: .abbreviated, time: .shortened)) 过期，重新生成描述文件再导入",
            level: entry.profileExpiration > now ? .ok : .bad))
        out.append(CertCheck(
            title: "Bundle ID 覆盖",
            detail: entry.bundleRuleText,
            level: .ok))
        out.append(CertCheck(
            title: "证书与描述文件配对",
            detail: entry.certInProfile
                ? "描述文件包含这张证书，配对"
                : "描述文件里没列证书，无法核对配对（签装时以系统校验为准）",
            level: entry.certInProfile ? .ok : .unknown))
        out.append(udidCheck(for: entry))
        return out
    }

    @MainActor
    static func udidCheck(for entry: CertEntry) -> CertCheck {
        if entry.provisionsAllDevices {
            return CertCheck(
                title: "本机 UDID",
                detail: "企业描述文件不限设备，本机可装（装后需在系统设置里信任企业证书）",
                level: .ok)
        }
        if entry.deviceUDIDs.isEmpty {
            return CertCheck(
                title: "本机 UDID",
                detail: "描述文件不含任何设备（多为 App Store 分发描述文件），不能直接装到本机，只能导出已签 IPA",
                level: .bad)
        }
        guard let udid = localUDID else {
            return CertCheck(
                title: "本机 UDID",
                detail: "描述文件含 \(entry.deviceUDIDs.count) 台设备，但本机 UDID 还读不到（先完成配对），无法核对本机在不在名单里",
                level: .unknown)
        }
        let inside = entry.deviceUDIDs.contains {
            $0.replacingOccurrences(of: "-", with: "").uppercased()
                == udid.replacingOccurrences(of: "-", with: "").uppercased()
        }
        return CertCheck(
            title: "本机 UDID",
            detail: inside
                ? "本机在描述文件的 \(entry.deviceUDIDs.count) 台设备名单里"
                : "本机不在描述文件设备名单里（名单 \(entry.deviceUDIDs.count) 台），装到本机会被系统拒绝。把本机 UDID 加进描述文件重新生成，或换一套含本机的证书",
            level: inside ? .ok : .bad)
    }

    /// 针对某个 App 的匹配说明（导入页提示/签前校验共用）。
    /// 返回 nil = 匹配可签；非 nil = 中文说明（硬伤或需自动处理）。
    @MainActor
    static func mismatchText(entry: CertEntry, bundleID: String,
                             exportOnly: Bool) -> String? {
        if entry.isExpired {
            return "证书「\(entry.name)」已过期（证书/描述文件到期 \(entry.earliestExpiration.formatted(date: .abbreviated, time: .omitted))），签了也装不上。换一张没过期的证书，或切回个人 Apple 账号模式。"
        }
        if !entry.covers(bundleID: bundleID) {
            if entry.isWildcard {
                return "描述文件是通配 \(entry.profileBundleID)，覆盖不了这个 App 的 Bundle ID「\(bundleID)」。改包定制里把 Bundle ID 改成 \(entry.wildcardPrefix) 开头，或换一张覆盖它的证书。"
            }
            return "描述文件是精确 ID，只覆盖「\(entry.profileBundleID)」，这个 App 是「\(bundleID)」。签装时会自动把 App 改成描述文件的 ID（独立数据容器，与原版数据不互通），扩展会被移除。"
        }
        if !exportOnly {
            let udid = udidCheck(for: entry)
            if udid.level == .bad { return udid.detail + "。" }
        }
        return nil
    }

    static func daysText(to date: Date) -> String {
        let days = Int(date.timeIntervalSinceNow / 86400)
        return days >= 1 ? "\(days) 天" : "不足 1 天"
    }
}

// MARK: - 吊销检测（在线，查不成如实标未知）

enum RevocationResult {
    case notRevoked(String)
    case revoked(String)
    case unknown(String)
    var text: String {
        switch self {
        case .notRevoked(let m), .revoked(let m), .unknown(let m): return m
        }
    }
    var level: CertCheck.Level {
        switch self {
        case .notRevoked: return .ok
        case .revoked: return .bad
        case .unknown: return .unknown
        }
    }
}

enum RevocationChecker {
    /// SecTrust + OCSP 吊销策略在线校验。证书链不完整（只有叶子）、
    /// 无网、响应方不可达时如实返回未知，绝不编造「未吊销」。
    static func check(leafDER: Data) async -> RevocationResult {
        guard let cert = SecCertificateCreateWithData(nil, leafDER as CFData)
        else {
            return .unknown("吊销状态未知：证书数据读不了，无法在线校验。")
        }
        let policies = [
            SecPolicyCreateBasicX509(),
            SecPolicyCreateRevocation(
                kSecRevocationOCSPMethod
                    | kSecRevocationRequirePositiveResponse),
        ]
        var trust: SecTrust?
        let status = SecTrustCreateWithCertificates(
            cert, policies as CFArray, &trust)
        guard status == errSecSuccess, let trust else {
            return .unknown("吊销状态未知：系统校验初始化失败（\(status)）。")
        }
        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            func finish(_ result: RevocationResult) {
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: result)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
                finish(.unknown(
                    "吊销状态未知：在线校验超时（网络或苹果响应方不可达），稍后重试。"))
            }
            SecTrustEvaluateAsyncWithError(
                trust, DispatchQueue.global(qos: .userInitiated)) {
                _, trusted, error in
                if trusted {
                    finish(.notRevoked(
                        "在线校验通过，未发现吊销（系统 OCSP 校验）。"))
                    return
                }
                let desc = error.map {
                    CFErrorCopyDescription($0) as String
                } ?? ""
                let code = error.map { CFErrorGetCode($0) } ?? 0
                if desc.lowercased().contains("revok") || code == -67820 {
                    finish(.revoked(
                        "证书已被吊销：用它签的 App 会打不开，换新证书批量重签。"))
                } else {
                    finish(.unknown(
                        "吊销状态未知：在线校验没得出结论（\(desc.isEmpty ? "证书链不完整或响应方不可达" : desc)）。不等于已吊销，也不保证未吊销；签装后打不开再换证。"))
                }
            }
        }
    }
}

// MARK: - 证书库 UI

struct CertLibraryView: View {
    @ObservedObject private var store = CertStore.shared
    @ObservedObject private var accounts = AccountManager.shared
    @State private var showImport = false

    var body: some View {
        List {
            Section {
                if store.entries.isEmpty {
                    EmptyGuide(
                        icon: "checkmark.seal",
                        title: "还没有自备证书",
                        detail: "导入你自己的 .p12 证书 + .mobileprovision 描述文件配成一套。续签管家不内置任何第三方证书，也不提供购买渠道。")
                }
                ForEach(store.entries) { entry in
                    NavigationLink { CertDetailView(entryID: entry.id) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: entry.kind == .enterprise
                                  ? "building.2" : "checkmark.seal")
                                .foregroundStyle(SKPalette.rowIcon)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(entry.name).font(SKText.rowTitle)
                                        .lineLimit(1).truncationMode(.middle)
                                    if store.current?.id == entry.id {
                                        Text("当前")
                                            .font(SKText.badge)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(SKPalette.surfaceSecondary,
                                                        in: Capsule())
                                    }
                                }
                                Text("\(entry.kind.title) · \(entry.teamName.isEmpty ? entry.teamID : entry.teamName) · 到期 \(entry.earliestExpiration.formatted(date: .abbreviated, time: .omitted))")
                                    .font(SKText.footnote).lineLimit(1)
                                    .foregroundStyle(entry.isExpired
                                                     ? SKPalette.critical
                                                     : SKPalette.inkTertiary)
                            }
                            Spacer()
                            Circle()
                                .fill(entry.isExpired ? SKPalette.critical
                                      : SKPalette.healthy)
                                .frame(width: 8, height: 8)
                        }
                    }
                }
                Button { showImport = true } label: {
                    Label("导入证书（.p12 + 描述文件）",
                          systemImage: "plus.circle")
                }
            } header: {
                Text("自备证书库")
            } footer: {
                Text("p12 私钥和密码只存本机钥匙串，不落明文文件、不上传、不进整包备份。删条目即删钥匙串材料。")
            }

        }
        .skListStyle()
        .navigationTitle("签名证书")
        .onAppear { accounts.refreshSaved() }
        .sheet(isPresented: $showImport) { CertImportView() }
        .onReceive(NotificationCenter.default.publisher(
            for: .skAppLockDismissSheets)) { _ in
            showImport = false
        }
    }
}

struct CertImportView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var p12URL: URL?
    @State private var profileURL: URL?
    @State private var password = ""
    @State private var name = ""
    @State private var picking: PickKind?
    @State private var errorText: String?
    @State private var importing = false
    @State private var importGeneration = 0
    @State private var importedWarning: String?

    private enum PickKind: Identifiable {
        case p12, profile
        var id: String { self == .p12 ? "p12" : "profile" }
        var types: [UTType] {
            switch self {
            case .p12:
                return [UTType(filenameExtension: "p12") ?? .data]
            case .profile:
                return [UTType(filenameExtension: "mobileprovision") ?? .data]
            }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { picking = .p12 } label: {
                        Label(p12URL?.lastPathComponent ?? "选择 .p12 证书文件",
                              systemImage: "key")
                            .lineLimit(1).truncationMode(.middle)
                    }
                    SecureField("p12 密码（没有密码留空）", text: $password)
                    Button { picking = .profile } label: {
                        Label(profileURL?.lastPathComponent
                              ?? "选择 .mobileprovision 描述文件",
                              systemImage: "doc.badge.gearshape")
                            .lineLimit(1).truncationMode(.middle)
                    }
                    TextField("给这套证书起个名（可留空）", text: $name)
                } header: {
                    Text("导入一套证书")
                } footer: {
                    Text("p12 和描述文件必须配对（描述文件由同一张证书签发）。导入时校验密码和配对，并显示到期与覆盖范围；已过期会明确警告且不设为当前证书，覆盖范围签装时再判断。私钥和密码只存本机钥匙串。")
                }
                .disabled(importing)
                Section {
                    Text("企业证书提醒：企业证书只能用于企业内部分发。滥用（给公众签装）会被苹果吊销，签过的 App 全部打不开；来路不明的证书还可能被原主随时吊销。只导入你自己有权使用的证书。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let errorText {
                    Section {
                        Label(errorText, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(SKPalette.critical)
                            .font(.subheadline)
                    }
                }
                if let importedWarning {
                    Section {
                        Label(importedWarning,
                              systemImage: "exclamationmark.triangle")
                            .foregroundStyle(SKPalette.warning)
                            .font(.subheadline)
                        Button("知道了") { dismiss() }
                    }
                }
                Section {
                    StatefulButton(title: importing ? "校验导入中…" : "校验并导入",
                                   icon: "checkmark.seal",
                                   state: importing ? .running
                                       : (p12URL != nil && profileURL != nil
                                          ? .idle : .disabled)) {
                        doImport()
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 16,
                                              bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }
            .skListStyle()
            .navigationTitle("导入证书")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        // 取消后异步完成不导入/不切模式（#29）
                        importGeneration += 1
                        importing = false
                        dismiss()
                    }
                }
            }
            .onDisappear { importGeneration += 1 }
            .fileImporter(isPresented: Binding(
                get: { picking != nil },
                set: { if !$0 { picking = nil } }),
                allowedContentTypes: picking?.types ?? [.data]) { result in
                defer { picking = nil }
                guard case .success(let url) = result else { return }
                if picking == .p12 { p12URL = url } else { profileURL = url }
            }
        }
    }

    private func doImport() {
        guard let p12URL, let profileURL, !importing else { return }
        importing = true
        errorText = nil
        importedWarning = nil
        importGeneration += 1
        let generation = importGeneration
        let pwd = password
        let entryName = name
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let p12Data = try Self.readScoped(p12URL)
                let profileData = try Self.readScoped(profileURL)
                DispatchQueue.main.async {
                    // 已取消/已离开：不完成导入、不切模式（#29）
                    guard generation == importGeneration else { return }
                    do {
                        let entry = try CertStore.shared.importCert(
                            p12Data: p12Data, password: pwd,
                            profileData: profileData, name: entryName)
                        importing = false
                        if entry.isExpired {
                            // 过期明确警告（#57）：已入库但不设当前、
                            // 不切证书模式，免得签装才发现装不上。
                            importedWarning = "已导入「\(entry.name)」，但它已过期（证书/描述文件到期 \(entry.earliestExpiration.formatted(date: .abbreviated, time: .omitted))），签了也装不上。没有设为当前证书、没有切换模式；换一套没过期的再导入。"
                            return
                        }
                        if let warning = CertStore.shared.setCurrent(entry) {
                            importedWarning = warning
                            return
                        }
                        // 导入即切到证书模式，省得用户再去找开关
                        SignModeStore.current = .certificate
                        if !entry.certInProfile {
                            importedWarning = "已导入并设为当前证书。注意：描述文件里没列这张证书，无法核对配对，覆盖范围 \(entry.bundleRuleText)；签装时以系统校验为准。"
                            return
                        }
                        dismiss()
                    } catch {
                        importing = false
                        errorText = error.localizedDescription
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard generation == importGeneration else { return }
                    importing = false
                    errorText = error.localizedDescription
                }
            }
        }
    }

    private static func readScoped(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // 读前查大小（#65），误选大文件不整份进内存
        let size = (try? url.resourceValues(
            forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= 5 * 1_048_576 else {
            throw CertError.message(
                "「\(url.lastPathComponent)」太大了（上限 5MB）：确认选的是证书/描述文件本体。")
        }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw CertError.message(
                "文件读不了：\(error.localizedDescription)。把文件先存到文件 App 再选。")
        }
    }
}

struct CertDetailView: View {
    let entryID: String
    @ObservedObject private var store = CertStore.shared
    @ObservedObject private var installer = SignInstallManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var revocation: RevocationResult?
    @State private var checkingRevocation = false
    @State private var confirmDelete = false
    @State private var showBatch = false
    @State private var actionMessage: String?

    private var entry: CertEntry? { store.entry(id: entryID) }

    var body: some View {
        List {
            if let entry {
                Section {
                    row("名称", entry.name)
                    row("类型", entry.kind.title)
                    row("团队", "\(entry.teamName.isEmpty ? "—" : entry.teamName)（\(entry.teamID)）")
                    row("证书", entry.certCommonName)
                    row("序列号尾段", "…\(entry.certSerialTail)")
                    row("描述文件", entry.profileName)
                    row("当前证书", store.current?.id == entry.id ? "是" : "否")
                }
                Section("状态检测") {
                    ForEach(CertStatus.checks(for: entry)) { check in
                        checkRow(check)
                    }
                    if let revocation {
                        checkRow(CertCheck(title: "吊销检测（在线）",
                                           detail: revocation.text,
                                           level: revocation.level))
                    }
                    Button {
                        checkRevocation(entry)
                    } label: {
                        Label(checkingRevocation ? "在线校验中…"
                              : "检测吊销状态（联网）",
                              systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .disabled(checkingRevocation)
                }
                Section {
                    if store.current?.id != entry.id {
                        Button {
                            actionMessage = store.setCurrent(entry)
                        } label: {
                            Label("设为当前证书", systemImage: "checkmark.circle")
                        }
                        .disabled(installer.isBusy)
                    }
                    if let actionMessage {
                        Text(actionMessage).font(.footnote)
                            .foregroundStyle(SKPalette.warning)
                    }
                    Button {
                        showBatch = true
                    } label: {
                        Label("换证批量重签已签应用",
                              systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(installer.isBusy)
                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Label("删除这套证书", systemImage: "trash")
                    }
                    .disabled(installer.isBusy)
                } footer: {
                    Text("换证批量重签：用这套证书把选中的已签 App 逐个重签装（进处理队列，失败不中断其余）。换团队覆盖装可能被系统拒绝，那时需删旧 App 再装，数据会没——批量前先想清楚。")
                }
                if installer.isBusy || !installer.statusText.isEmpty
                    || installer.errorText != nil {
                    Section("处理进度") {
                        ForEach(installer.steps) { step in
                            HStack {
                                Text(step.title)
                                Spacer()
                                Text(step.detail).font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        if !installer.statusText.isEmpty {
                            Text(installer.statusText).font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        if let error = installer.errorText {
                            Text(error).font(.subheadline)
                                .foregroundStyle(SKPalette.critical)
                        }
                        if installer.awaitingLoopbackSwitch {
                            Button("先停下，稍后发送（已签包已缓存）") {
                                installer.cancelWaiting()
                            }
                        }
                    }
                }
            } else {
                Section {
                    EmptyGuide(icon: "checkmark.seal", title: "证书已删除",
                               detail: "这条证书不在库里了，返回证书库重新导入。")
                }
            }
        }
        .skListStyle()
        .navigationTitle(entry?.name ?? "证书")
        .navigationBarTitleDisplayMode(.inline)
        .alert("删除这套证书？", isPresented: $confirmDelete) {
            Button("删除", role: .destructive) {
                if let entry {
                    if let warning = store.delete(entry) {
                        actionMessage = warning
                    } else {
                        dismiss()
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删本机证书库和钥匙串里的私钥材料。用它签的 App 不受影响，但到期后无法再用它续签（除非重新导入）。")
        }
        .sheet(isPresented: $showBatch) {
            if let entry { BatchResignView(entry: entry) }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .skAppLockDismissSheets)) { _ in
            showBatch = false; confirmDelete = false
        }
    }

    private func checkRevocation(_ entry: CertEntry) {
        guard let der = store.leafCertificateDER(for: entry) else {
            revocation = .unknown("吊销状态未知：证书材料不在钥匙串，无法在线校验。")
            return
        }
        checkingRevocation = true
        Task {
            revocation = await RevocationChecker.check(leafDER: der)
            checkingRevocation = false
            SharedLog.add("证书库", "「\(entry.name)」吊销检测：\(revocation?.text ?? "")")
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title).foregroundStyle(.secondary).fixedSize()
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
                .lineLimit(2).truncationMode(.middle)
                .textSelection(.enabled)
        }
    }

    private func checkRow(_ check: CertCheck) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: iconName(check.level))
                .foregroundStyle(color(check.level))
            VStack(alignment: .leading, spacing: 2) {
                Text(check.title)
                Text(check.detail).font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
    private func iconName(_ level: CertCheck.Level) -> String {
        switch level {
        case .ok: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .bad: return "xmark.circle.fill"
        case .unknown: return "questionmark.circle.fill"
        }
    }
    private func color(_ level: CertCheck.Level) -> Color {
        switch level {
        case .ok: return SKPalette.healthy
        case .warning: return SKPalette.warning
        case .bad: return SKPalette.critical
        case .unknown: return SKPalette.inkTertiary
        }
    }
}

/// 换证批量重签选 App 页：逐个进处理队列，失败不中断其余。
struct BatchResignView: View {
    let entry: CertEntry
    @ObservedObject private var signed = SignedAppsStore.shared
    @ObservedObject private var installer = SignInstallManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String> = []
    @State private var started = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(signed.records) { app in
                        Button {
                            if selected.contains(app.bundleID) {
                                selected.remove(app.bundleID)
                            } else {
                                selected.insert(app.bundleID)
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: selected.contains(app.bundleID)
                                      ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected.contains(app.bundleID)
                                                     ? SKPalette.accent
                                                     : SKPalette.inkTertiary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(app.name)
                                        .foregroundStyle(SKPalette.ink)
                                    Text(app.isSelf ? "续签管家自己（换证覆盖装可能被拒，慎选）"
                                         : "到期 \(app.profileExpiration.formatted(date: .abbreviated, time: .omitted))")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("用「\(entry.name)」重签哪些 App")
                } footer: {
                    Text("逐个重签装并进处理队列看状态，某个失败不中断其余。两阶段不变：先签名准备，再等回环发送。")
                }
                if started {
                    Section("进度") {
                        if !installer.statusText.isEmpty {
                            Text(installer.statusText).font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        if let error = installer.errorText {
                            Text(error).font(.subheadline)
                                .foregroundStyle(SKPalette.critical)
                        }
                        Text("细状态在设置 → 文件与传输 → 处理队列。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section {
                    StatefulButton(
                        title: installer.isBusy ? "批量重签中…"
                            : "开始批量重签（\(selected.count) 个）",
                        icon: "arrow.triangle.2.circlepath",
                        state: installer.isBusy ? .running
                            : (selected.isEmpty ? .disabled : .idle)) {
                        started = true
                        let apps = signed.records.filter {
                            selected.contains($0.bundleID)
                        }
                        Task {
                            await installer.batchResign(cert: entry, apps: apps)
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 16,
                                              bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }
            .skListStyle()
            .navigationTitle("换证批量重签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                if selected.isEmpty {
                    selected = Set(signed.records.filter { !$0.isSelf }
                        .map(\.bundleID))
                }
            }
        }
    }
}
