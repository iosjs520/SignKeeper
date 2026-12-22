// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI

/// 签名身份统一页（0.7.0）：Apple ID 账号池与自备证书库平级双模式。
/// 当前模式全局一份（sk.signMode），导入/软件源/文件工作台/续签
/// 全部读同一份；切换在这里、导入页顶部、设置一行入口处处一致。
struct SigningIdentityView: View {
    @AppStorage("sk.signMode") private var signModeRaw = SignMode.appleID.rawValue
    @ObservedObject private var accounts = AccountManager.shared
    @ObservedObject private var certs = CertStore.shared
    @ObservedObject private var store = SignedAppsStore.shared

    private var mode: SignMode { SignMode(rawValue: signModeRaw) ?? .appleID }

    var body: some View {
        List {
            Section {
                Picker("签名方式", selection: $signModeRaw) {
                    ForEach(SignMode.allCases, id: \.self) { candidate in
                        Text(candidate.title).tag(candidate.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                Text(mode.detail)
                    .font(.footnote).foregroundStyle(.secondary)
                currentSummary
            } header: {
                Text("当前签名方式")
            } footer: {
                Text("切换后导入、软件源、文件工作台签装和续签都按新方式走。续签换了签名团队时覆盖装可能被系统拒绝（需删旧 App，数据会没），签前会说明。")
            }

            Section("个人 Apple 账号") {
                if accounts.savedRecords.isEmpty {
                    Label("账号池为空，还没添加 Apple ID",
                          systemImage: "person.crop.circle.badge.plus")
                        .foregroundStyle(.secondary)
                }
                ForEach(accounts.savedRecords) { record in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(AccountStore.maskedEmail(record.email)
                                 + (record.isPrimary ? "（主 ID）" : ""))
                                .lineLimit(1).truncationMode(.middle)
                            Text("\(record.teamName ?? "团队") · "
                                 + ([1, 2].contains(record.teamTypeRaw ?? 3)
                                    ? "付费" : "免费")
                                 + " · 已签 \(store.usedSlots(accountID: record.id)) 个")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if record.tokenExpired {
                            Text("登录态过期").font(.footnote)
                                .foregroundStyle(SKPalette.warning)
                        } else {
                            Circle().fill(SKPalette.healthy)
                                .frame(width: 8, height: 8)
                        }
                    }
                }
                NavigationLink { AccountsView(embedded: true) } label: {
                    Label(accounts.savedRecords.isEmpty
                          ? "添加 Apple ID" : "管理账号池（添加/登录/移除）",
                          systemImage: "person.2")
                }
            }

            Section("自备证书") {
                if certs.entries.isEmpty {
                    Label("证书库为空，还没导入证书",
                          systemImage: "checkmark.seal")
                        .foregroundStyle(.secondary)
                }
                ForEach(certs.entries) { entry in
                    Button {
                        certs.setCurrent(entry)
                        signModeRaw = SignMode.certificate.rawValue
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name)
                                    .foregroundStyle(SKPalette.ink)
                                    .lineLimit(1).truncationMode(.middle)
                                Text("\(entry.kind.title) · 到期 \(entry.earliestExpiration.formatted(date: .abbreviated, time: .omitted))")
                                    .font(.footnote)
                                    .foregroundStyle(entry.isExpired
                                                     ? SKPalette.critical
                                                     : .secondary)
                            }
                            Spacer()
                            if certs.current?.id == entry.id {
                                Text("当前证书").font(SKText.badge)
                                    .foregroundStyle(SKPalette.healthy)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
                NavigationLink { CertLibraryView() } label: {
                    Label(certs.entries.isEmpty
                          ? "导入证书（.p12 + 描述文件）"
                          : "管理证书库（导入/状态检测/换证重签）",
                          systemImage: "checkmark.seal")
                }
            }
        }
        .skListStyle()
        .navigationTitle("签名身份")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { accounts.refreshSaved() }
        .onChange(of: signModeRaw) { _, newValue in
            let title = (SignMode(rawValue: newValue) ?? .appleID).title
            SharedLog.add("签名", "签名方式切换为「\(title)」")
        }
    }

    @ViewBuilder
    private var currentSummary: some View {
        if mode == .certificate {
            if let current = certs.current {
                Label("正在用证书「\(current.name)」签（\(current.kind.title)，到期 \(current.earliestExpiration.formatted(date: .abbreviated, time: .omitted))）",

                      systemImage: current.isExpired
                          ? "exclamationmark.triangle" : "checkmark.seal.fill")
                    .foregroundStyle(current.isExpired
                                     ? SKPalette.critical : SKPalette.healthy)
            } else {
                Label("证书模式但证书库为空：先在下面导入一套 p12 + 描述文件，或切回个人 Apple 账号。",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(SKPalette.warning)
            }
        } else if let primary = accounts.savedRecords.first(where: { $0.isPrimary })
                    ?? accounts.savedRecords.first {
            Label(primary.tokenExpired
                      ? "主 ID \(AccountStore.maskedEmail(primary.email)) 登录态过期，签装时尝试刷新（刷不了去账号池重新登录）"
                      : "正在用 \(AccountStore.maskedEmail(primary.email)) 签（账号池 \(accounts.savedRecords.count) 个 ID）",
                  systemImage: primary.tokenExpired
                      ? "exclamationmark.triangle" : "person.crop.circle.fill")
                .foregroundStyle(primary.tokenExpired
                                 ? SKPalette.warning : SKPalette.healthy)
        } else {
            Label("账号模式但账号池为空：先在下面添加 Apple ID，或切到自备证书导入证书。",
                  systemImage: "exclamationmark.triangle")
                .foregroundStyle(SKPalette.warning)
        }
    }
}

/// 一行签名身份入口（首页状态卡/设置/导入页共用）：只显示当前
/// 模式与材料状态，点开统一页，不再各页重复整块账号功能。
struct SigningIdentityRow: View {
    @AppStorage("sk.signMode") private var signModeRaw = SignMode.appleID.rawValue
    @ObservedObject private var accounts = AccountManager.shared
    @ObservedObject private var certs = CertStore.shared

    private var mode: SignMode { SignMode(rawValue: signModeRaw) ?? .appleID }

    var body: some View {
        NavigationLink { SigningIdentityView() } label: {
            SKListRow(icon: mode == .certificate
                          ? "checkmark.seal" : "person.crop.circle",
                      title: "签名身份",
                      subtitle: subtitle,
                      value: mode.title,
                      statusColor: statusColor,
                      showChevron: true)
        }
        .buttonStyle(.plain)
    }

    private var primaryRecord: AccountStore.Record? {
        accounts.savedRecords.first(where: { $0.isPrimary })
            ?? accounts.savedRecords.first
    }

    private var ready: Bool {
        mode == .certificate
            ? certs.current != nil && certs.current?.isExpired != true
            : primaryRecord != nil && primaryRecord?.tokenExpired != true
    }

    private var statusColor: Color {
        if ready { return SKPalette.healthy }
        // 主 ID 过期但静默刷新可能成功：警告色，不报死（#61）
        if mode != .certificate, primaryRecord?.tokenExpired == true {
            return SKPalette.warning
        }
        return SKPalette.critical
    }

    private var subtitle: String {
        if mode == .certificate {
            guard let current = certs.current else {
                return "证书库为空，点这里导入 p12 + 描述文件"
            }
            return "当前证书 \(current.name) · 到期 \(current.earliestExpiration.formatted(date: .abbreviated, time: .omitted))"
        }
        guard let primary = primaryRecord else {
            return "账号池为空，点这里添加 Apple ID 或导入证书"
        }
        return primary.tokenExpired
            ? "主 ID \(AccountStore.maskedEmail(primary.email)) 登录态过期，签装时尝试刷新"
            : "主 ID \(AccountStore.maskedEmail(primary.email)) · 账号池 \(accounts.savedRecords.count) 个"
    }
}
