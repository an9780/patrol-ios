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
    @State private var initialRemarks = ""
    @State private var confirmDiscard = false
    @FocusState private var editorFocused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture { handleBackdropTap() }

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
                    .background(
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { handleBackdropTap() }
                    )
                }
                .dismissKeyboardOnDrag()
            }
        }
        .keyboardDoneToolbar()
        .onAppear {
            let loaded = TaskRemarksScreen.draft(userID: Net.shared.userid, unit: app.unit, recordID: recordId)
            remarks = loaded
            initialRemarks = loaded
        }
        .alert("放弃未保存的备注？", isPresented: $confirmDiscard) {
            Button("继续编辑", role: .cancel) {}
            Button("放弃", role: .destructive) { dismissDialog() }
        } message: {
            Text("当前备注内容尚未保存，关闭将丢失已修改的文字。")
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
                    requestDismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }
            .padding(.trailing, -10)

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
            .background(C.cardBg,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(C.cardHairline, lineWidth: 0.6)
            )

            AdaptiveGlassContainer(spacing: 10) {
                HStack(spacing: 10) {
                    Button {
                        requestDismiss()
                    } label: {
                        Text("取消")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .adaptiveGlassButton(prominent: false)

                    Button {
                        save()
                    } label: {
                        Text("保存备注")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .adaptiveGlassButton(prominent: true, tint: C.bar)
                }
            }
        }
        .padding(16)

        if #available(iOS 26.0, *) {
            card.liquidGlassChrome(in: RoundedRectangle(cornerRadius: 24, style: .continuous), shadowOpacity: 0.22)
        } else {
            card
                .elevatedCard(
                    cornerRadius: 20,
                    borderColor: C.cardHairline,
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
                .focused($editorFocused)
                .scrollContentBackground(.hidden)
        } else {
            TextEditor(text: $remarks)
                .focused($editorFocused)
        }
    }

    private func handleBackdropTap() {
        if editorFocused {
            editorFocused = false
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            return
        }
        requestDismiss()
    }

    private func requestDismiss() {
        if remarks != initialRemarks {
            editorFocused = false
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            confirmDiscard = true
        } else {
            dismissDialog()
        }
    }

    private func dismissDialog() {
        editorFocused = false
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
