import SwiftUI

// MARK: - 备件（照 res/layout/item_equ_part.xml 还原）

struct SparePartRow: View {
    let name: String
    @Binding var quantity: String
    @Binding var checked: Bool

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("名称：")
                        .font(.system(size: 13)).foregroundColor(Color(hex: 0x858585))
                    Text(name)
                        .font(.system(size: 14)).foregroundColor(.black)
                        .padding(5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity)

                VStack(alignment: .leading, spacing: 0) {
                    Text("数量：")
                        .font(.system(size: 13)).foregroundColor(Color(hex: 0x858585))
                    VStack(spacing: 0) {
                        TextField("", text: $quantity)
                            .font(.system(size: 14))
                            .keyboardType(.numberPad)
                            .padding(5)
                            .frame(height: 28)
                        Rectangle().fill(C.grayText).frame(height: 1)
                    }
                    .frame(height: 29)
                }
                .frame(maxWidth: .infinity)

                Toggle("", isOn: $checked)
                    .labelsHidden()
            }
            .padding(5)
            .background(RoundedRectangle(cornerRadius: 3).fill(Color.white))
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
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
