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

            VStack(spacing: 0) {
                HStack {
                    Text("备注")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.black)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .frame(height: 44)
                .background(Color(hex: 0xF2F3F5))

                ZStack(alignment: .topLeading) {
                    remarksEditor
                        .font(.system(size: 15))
                        .foregroundColor(.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .frame(minHeight: 156, maxHeight: 196)
                    if remarks.isEmpty {
                        Text("填写内容")
                            .font(.system(size: 15))
                            .foregroundColor(Color(hex: 0xC7C7CD))
                            .padding(.horizontal, 15)
                            .padding(.vertical, 16)
                            .allowsHitTesting(false)
                    }
                }
                .background(Color.white)

                HStack(spacing: 12) {
                    Spacer()
                    Button {
                        dismissDialog()
                    } label: {
                        Text("关闭")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.white)
                            .frame(width: 72, height: 36)
                            .background(Color(hex: 0xE6786D), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)

                    Button {
                        save()
                    } label: {
                        Text("确定")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.white)
                            .frame(width: 72, height: 36)
                            .background(C.bar, in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 14)
                .background(Color.white)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .shadow(color: .black.opacity(0.22), radius: 20, y: 8)
            .padding(.horizontal, 28)
            .frame(maxWidth: 380)
        }
        .keyboardDoneToolbar()
        .onAppear {
            remarks = TaskRemarksScreen.draft(userID: Net.shared.userid, unit: app.unit, recordID: recordId)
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
