import SwiftUI

// MARK: - 任务备注（照 res/layout/activity_task_datail.xml 还原）

struct TaskRemarksScreen: View {
    @EnvironmentObject var app: AppState
    let recordId: String
    private var key: String {
        Self.key(userID: Net.shared.userid, unit: app.unit, recordID: recordId)
    }

    static func draft(userID: String, unit: String, recordID: String) -> String {
        UserDefaults.standard.string(forKey: key(userID: userID, unit: unit, recordID: recordID)) ?? ""
    }

    private static func key(userID: String, unit: String, recordID: String) -> String {
        let identity = [userID, unit, recordID]
        let data = (try? JSONEncoder().encode(identity)) ?? Data()
        return "taskRemark." + data.base64EncodedString()
    }

    @State private var remarks = ""
    @Environment(\.presentationMode) private var presentation

    var body: some View {
        VStack(spacing: 0) {
            BlueHeader(title: "巡检备注", back: { presentation.wrappedValue.dismiss() })

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("任务备注（本机草稿）")
                        .font(.system(size: 16, weight: .medium)).foregroundColor(.black)
                        .padding(.top, 14)

                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $remarks)
                            .font(.system(size: 15))
                            .padding(6)
                            .frame(height: 200)
                        if remarks.isEmpty {
                            Text("请输入巡检备注")
                                .font(.system(size: 15))
                                .foregroundColor(Color(hex: 0xC7C7CD))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 14)
                                .allowsHitTesting(false)
                        }
                    }
                    .overlay(RoundedRectangle(cornerRadius: 6)
                        .stroke(Color(hex: 0xDADDE2), lineWidth: 1))
                }
                .padding(.horizontal, 16)
            }

            // 底部操作栏：保存草稿 / 取消
            HStack(spacing: 12) {
                Button { save() } label: {
                    Text("保存草稿")
                        .font(.system(size: 16, weight: .medium)).foregroundColor(.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color(hex: 0x2748F1), in: RoundedRectangle(cornerRadius: 8))
                }
                Button { presentation.wrappedValue.dismiss() } label: {
                    Text("取消")
                        .font(.system(size: 16, weight: .medium)).foregroundColor(.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color(hex: 0x9FA2A3), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color.white, ignoresSafeAreaEdges: .bottom)
        }
        .background(Color.white)
        .navigationBarHidden(true)
        .keyboardDoneToolbar()
        .onAppear { remarks = UserDefaults.standard.string(forKey: key) ?? "" }
    }

    private func save() {
        guard !recordId.isEmpty else { return }
        UserDefaults.standard.set(remarks, forKey: key)
        app.show("草稿已保存到本机")
        presentation.wrappedValue.dismiss()
    }
}
