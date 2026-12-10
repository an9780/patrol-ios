import SwiftUI

// MARK: - 任务备注（照原版任务详情弹窗样式还原）

enum TaskRemarksScreen {
    static func draft(userID: String, unit: String, recordID: String) -> String {
        UserDefaults.standard.string(forKey: key(userID: userID, unit: unit, recordID: recordID)) ?? ""
    }

    static func saveDraft(_ text: String, userID: String, unit: String, recordID: String) {
        guard !recordID.isEmpty else { return }
        UserDefaults.standard.set(text, forKey: key(userID: userID, unit: unit, recordID: recordID))
    }

    private static func key(userID: String, unit: String, recordID: String) -> String {
        let identity = [userID, unit, recordID]
        let data = (try? JSONEncoder().encode(identity)) ?? Data()
        return "taskRemark." + data.base64EncodedString()
    }
}

struct TaskRemarksDialog: View {
    @EnvironmentObject var app: AppState
    let recordId: String
    @Binding var isPresented: Bool
    var onSaved: () -> Void = {}

    @State private var remarks = ""

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture { dismissDialog() }

            GeometryReader { geo in
                ScrollView(showsIndicators: false) {
                    VStack {
                        Spacer(minLength: 16)
                        dialogBody
                            .padding(.horizontal, 24)
                            .frame(maxWidth: 380)
                        Spacer(minLength: 16)
                    }
                    .frame(maxWidth: .infinity, minHeight: geo.size.height)
                }
            }
        }
        .keyboardDoneToolbar()
        .onAppear {
            remarks = TaskRemarksScreen.draft(userID: Net.shared.userid, unit: app.unit, recordID: recordId)
        }
    }

    @ViewBuilder
    private var dialogBody: some View {
        let card = VStack(spacing: 14) {
            HStack {
                Text("任务备注")
                    .font(.headline)
                    .foregroundStyle(.primary)
                Spacer()
                Button {
                    dismissDialog()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }

            ZStack(alignment: .topLeading) {
                remarksEditor
                    .font(.system(size: 15))
                    .foregroundColor(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(minHeight: 144, maxHeight: 188)
                if remarks.isEmpty {
                    Text("填写任务备注或未巡检说明…")
                        .font(.system(size: 15))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 16)
                        .allowsHitTesting(false)
                }
            }
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.black.opacity(0.06), lineWidth: 0.6)
            )

            HStack(spacing: 10) {
                Button {
                    dismissDialog()
                } label: {
                    Text("取消")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, minHeight: 42)
                        .background(Color(uiColor: .secondarySystemFill), in: Capsule())
                }
                .buttonStyle(TactilePressButtonStyle())

                Button {
                    save()
                } label: {
                    Text("保存备注")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 42)
                        .background(C.bar, in: Capsule())
                }
                .buttonStyle(TactilePressButtonStyle())
            }
        }
        .padding(18)

        if #available(iOS 26.0, *) {
            card.liquidGlassChrome(in: RoundedRectangle(cornerRadius: 24, style: .continuous), shadowOpacity: 0.22)
        } else {
            card
                .elevatedCard(
                    cornerRadius: 20,
                    borderColor: Color.black.opacity(0.06),
                    shadowOpacity: 0.20,
                    shadowRadius: 22,
                    shadowY: 10
                )
        }
    }

    @ViewBuilder
    private var remarksEditor: some View {
        if #available(iOS 16.0, *) {
            TextEditor(text: $remarks)
                .scrollContentBackground(.hidden)
        } else {
            TextEditor(text: $remarks)
        }
    }

    private func dismissDialog() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        withAnimation(.easeInOut(duration: 0.18)) {
            isPresented = false
        }
    }

    private func save() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        TaskRemarksScreen.saveDraft(remarks, userID: Net.shared.userid, unit: app.unit, recordID: recordId)
        Haptics.success()
        onSaved()
        app.show(remarks.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "备注已清空" : "备注已保存")
        withAnimation(.easeInOut(duration: 0.18)) {
            isPresented = false
        }
    }
}
