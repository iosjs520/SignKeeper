// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import SwiftUI

struct ProbeLogEntry: Codable, Identifiable {
    var id: UUID
    var date: Date
    var category: String
    var message: String
}

/// 事件日志：持久化到 UserDefaults，Intent / 后台任务 / 通知 / 导入共用。
final class ProbeLog: ObservableObject {
    static let shared = ProbeLog()
    private let key = "probe.log.entries.v1"
    private let maxEntries = 500

    @Published private(set) var entries: [ProbeLogEntry] = []
    private var persistWorkItem: DispatchWorkItem?

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([ProbeLogEntry].self, from: data) {
            entries = decoded
        }
    }

    func add(_ category: String, _ message: String) {
        let entry = ProbeLogEntry(id: UUID(), date: Date(), category: category, message: message)
        if Thread.isMainThread {
            append(entry)
        } else {
            DispatchQueue.main.async { [weak self] in self?.append(entry) }
        }
    }

    private func append(_ entry: ProbeLogEntry) {
        entries.insert(entry, at: 0)
        if entries.count > maxEntries { entries = Array(entries.prefix(maxEntries)) }
        schedulePersist()
    }

    /// 落盘节流（#66）：签装流程日志密集，每条全量编码写 UD 会
    /// 叠加在主线程路径上；1 秒内多次只合并写一次，后台编码。
    private func schedulePersist() {
        persistWorkItem?.cancel()
        let snapshot = entries
        let key = key
        let work = DispatchWorkItem {
            if let data = try? JSONEncoder().encode(snapshot) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
        persistWorkItem = work
        DispatchQueue.global(qos: .utility)
            .asyncAfter(deadline: .now() + 1, execute: work)
    }

    func clear() {
        persistWorkItem?.cancel()
        persistWorkItem = nil
        entries = []
        UserDefaults.standard.removeObject(forKey: key)
    }
}

struct ProbeLogView: View {
    @ObservedObject private var log = ProbeLog.shared
    @State private var confirmClear = false

    var body: some View {
        NavigationStack {
            List {
                if log.entries.isEmpty {
                    Text("暂无日志。添加 ID、签名安装、续签等操作都会在这里留带时间戳的记录（不含密码/验证码/token）。")
                        .foregroundStyle(.secondary)
                }
                ForEach(log.entries) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(entry.category)
                                .font(.caption.bold())
                                .lineLimit(1).fixedSize()
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Theme.caramel.opacity(0.18))
                                .clipShape(Capsule())
                            Text(entry.date.formatted(date: .abbreviated, time: .standard))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Text(entry.message).font(.subheadline)
                        .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                }
            }
            .skListStyle()
            .navigationTitle("日志")
            .toolbar {
                Button("清空", role: .destructive) { confirmClear = true }
                    .disabled(log.entries.isEmpty)
            }
            .confirmationDialog("清空全部日志？", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("清空", role: .destructive) { log.clear() }
                Button("取消", role: .cancel) {}
            }
        }
    }
}
