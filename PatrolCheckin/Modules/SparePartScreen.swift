import SwiftUI

// MARK: - 备件（照 res/layout/item_equ_part.xml 还原）

struct SparePartRow: View {
    let name: String
    @Binding var quantity: String
    @Binding var checked: Bool

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("备件名称")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 3) {
                Text("数量")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                TextField("0", text: $quantity)
                    .font(.subheadline.monospacedDigit())
                    .keyboardType(.numberPad)
                    .padding(.horizontal, 8)
                    .frame(width: 68, height: 32)
                    .background(Color(uiColor: .secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.6)
                    )
            }

            Toggle("", isOn: $checked)
                .labelsHidden()
                .tint(C.bar)
        }
        .padding(12)
        .elevatedCard(
            cornerRadius: 14,
            borderColor: checked ? C.bar.opacity(0.28) : Color.black.opacity(0.045),
            borderWidth: 0.7,
            shadowRadius: 5
        )
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }
}

@MainActor
final class SparePartStore: ObservableObject {
    @Published var rows: [[String: Any]] = []
    @Published var loading = false
    @Published var error: String?

    func load(unit: String) async {
        loading = true
        do {
            let raw = try await Net.shared.query(
                "SIPAIIS_Equipment/sparepart/goodsClass/search.do",
                ["unit_id": unit, "name": "", "pid": "", "page": "1",
                 "rows": "50", "order": "asc", "sort": ""])
            if let a = raw as? [[String: Any]] { rows = a }
            else if let d = raw as? [String: Any] {
                if let a = d["rows"] as? [[String: Any]] { rows = a }
                else if let r = d["result"] as? [String: Any],
                        let a = r["rows"] as? [[String: Any]] { rows = a }
            }
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                self.error = error.localizedDescription
            }
        }
        loading = false
    }
}

struct SparePartScreen: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = SparePartStore()
    @State private var qty: [Int: String] = [:]
    @State private var picked: Set<Int> = []

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "备件", back: { dismiss() })

            if store.loading && store.rows.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if store.rows.isEmpty {
                VStack(spacing: 10) {
                    EmptyHint(text: store.error ?? "暂无备件")
                    if store.error != nil {
                        Button("重试") { Task { await store.load(unit: app.unit) } }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(store.rows.indices, id: \.self) { idx in
                            let d = store.rows[idx]
                            SparePartRow(
                                name: Net.str(d, "name"),
                                quantity: Binding(
                                    get: { qty[idx] ?? "" },
                                    set: { qty[idx] = $0 }),
                                checked: Binding(
                                    get: { picked.contains(idx) },
                                    set: { if $0 { picked.insert(idx) } else { picked.remove(idx) } }))
                            .id(Net.str(d, "id").isEmpty ? "sp-\(idx)" : Net.str(d, "id"))
                        }
                    }
                    .padding(.vertical, 4)
                }
                .softScrollEdges(.vertical)
                .refreshable { await store.load(unit: app.unit) }
                .background(C.bg)
            }
        }
        .background(C.bg.ignoresSafeArea(edges: .bottom))
        .navigationBarHidden(true)
        .keyboardDoneToolbar()
        .dismissKeyboardOnDrag()
        .task(id: app.unit) { await store.load(unit: app.unit) }
    }
}
