import SwiftUI
import UIKit

// MARK: - 任务备注（照原版任务详情弹窗样式还原）

enum TaskRemarksScreen {
    private static let keyLock = NSLock()
    private static var keyCache: [String: String] = [:]

    static func draft(userID: String, unit: String, recordID: String) -> String {
        guard !recordID.isEmpty else { return "" }
        return UserDefaults.standard.string(forKey: key(userID: userID, unit: unit, recordID: recordID)) ?? ""
    }

    static func saveDraft(_ text: String, userID: String, unit: String, recordID: String) {
        guard !recordID.isEmpty else { return }
        let storageKey = key(userID: userID, unit: unit, recordID: recordID)
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            UserDefaults.standard.removeObject(forKey: storageKey)
        } else {
            UserDefaults.standard.set(text, forKey: storageKey)
        }
    }

    static func clearDraft(userID: String, unit: String, recordID: String) {
        guard !recordID.isEmpty else { return }
        UserDefaults.standard.removeObject(forKey: key(userID: userID, unit: unit, recordID: recordID))
    }

    private static func key(userID: String, unit: String, recordID: String) -> String {
        let lookup = "\(userID)\u{1F}\(unit)\u{1F}\(recordID)"
        keyLock.lock()
        if let cached = keyCache[lookup] {
            keyLock.unlock()
            return cached
        }
        keyLock.unlock()
        let identity = [userID, unit, recordID]
        let data = (try? JSONEncoder().encode(identity)) ?? Data()
        let encoded = "taskRemark." + data.base64EncodedString()
        keyLock.lock()
        if keyCache.count > 256 { keyCache.removeAll(keepingCapacity: true) }
        keyCache[lookup] = encoded
        keyLock.unlock()
        return encoded
    }
}

struct TaskRemarksDialog: View {
    @EnvironmentObject var app: AppState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let recordId: String
    var unitOverride: String = ""
    @Binding var isPresented: Bool
    var onSaved: () -> Void = {}

    @State private var remarks = ""
    @State private var initialRemarks = ""
    @State private var confirmDiscard = false
    @FocusState private var editorFocused: Bool

    private var effectiveUnit: String {
        unitOverride.isEmpty ? app.unit : unitOverride
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture { handleBackdropTap() }

            GeometryReader { geo in
                ScrollView(.vertical, showsIndicators: false) {
                    ZStack {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { handleBackdropTap() }
                        dialogBody
                            .frame(maxWidth: 380)
                            .padding(.horizontal, 24)
                            .padding(.vertical, 16)
                    }
                    .frame(minWidth: geo.size.width, maxWidth: geo.size.width, minHeight: geo.size.height)
                }
                .clipped()
            }
        }
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) {
            requestDismiss()
        }
        .keyboardDoneToolbar()
        .onAppear {
            let loaded = TaskRemarksScreen.draft(userID: Net.shared.userid, unit: effectiveUnit, recordID: recordId)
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
        let isCompact = verticalSizeClass == .compact
        let editorHeight: CGFloat = isCompact ? 92 : 144
        let card = VStack(spacing: 14) {
            Text("任务备注")
                .font(.headline)
                .foregroundStyle(C.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)

            ZStack(alignment: .topLeading) {
                TextEditor(text: $remarks)
                    .focused($editorFocused)
                    .hideScrollBackground()
                    .tint(C.barAccent)
                    .font(.body)
                    .foregroundColor(C.text)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(height: editorHeight)
                    .accessibilityLabel("任务备注")
                if remarks.isEmpty {
                    Text("填写任务备注或未巡检说明…")
                        .font(.body)
                        .foregroundColor(C.sub.opacity(0.8))
                        .padding(.horizontal, 15)
                        .padding(.vertical, 16)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .background(
                colorScheme == .dark ? Color(hex: 0x141416) : C.cardBg,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        editorFocused ? C.barAccent.opacity(0.65) : C.controlBorder,
                        lineWidth: editorFocused ? 1.2 : 0.65
                    )
            )

            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(spacing: 8) {
                        saveButton
                        cancelButton
                    }
                } else {
                    HStack(spacing: 10) {
                        cancelButton
                        saveButton
                    }
                }
            }
        }
        .padding(16)
        .background(
            // Non-interfering tap absorber behind foreground controls so taps inside the card margin
            // don't dismiss the modal while never competing with TextEditor focus gestures on iOS 15.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {}
        )

        if #available(iOS 26.0, *), AppDesignSystem.usesLiquidGlass {
            card.liquidGlassChrome(in: RoundedRectangle(cornerRadius: 24, style: .continuous), shadowOpacity: 0.22)
        } else {
            card.liquidGlassChrome(in: RoundedRectangle(cornerRadius: 22, style: .continuous), shadowOpacity: 0.22)
        }
    }

    private var cancelButton: some View {
        Button {
            requestDismiss()
        } label: {
            if #available(iOS 26.0, *), AppDesignSystem.usesLiquidGlass {
                Text("取消")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.80)
                    .foregroundStyle(C.text)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(Color(uiColor: .secondarySystemFill), in: Capsule())
                    .contentShape(Capsule())
            } else {
                Text("取消")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.80)
                    .foregroundStyle(C.text)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(
                        Color(uiColor: .secondarySystemFill),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(C.controlBorder, lineWidth: 0.65)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .buttonStyle(TactilePressButtonStyle(pressedScale: 0.97))
    }

    private var saveButton: some View {
        AdaptiveSubmitButton(
            title: "保存备注",
            height: 44,
            legacyHeight: 44,
            font: .subheadline.weight(.semibold),
            legacyCornerRadius: 12
        ) {
            save()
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
        let trimmedNow = remarks.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedInitial = initialRemarks.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedNow != trimmedInitial {
            editorFocused = false
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            confirmDiscard = true
        } else {
            dismissDialog()
        }
    }

    private func dismissDialog() {
        // Avoid synchronous `@FocusState` mutation in the same transaction as unmount (iOS 15 hang/crash).
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        if reduceMotion {
            isPresented = false
        } else {
            withAnimation(.easeInOut(duration: 0.18)) {
                isPresented = false
            }
        }
    }

    private func save() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        guard !recordId.isEmpty else {
            app.show("当前任务缺少编号，无法保存备注", style: .error)
            return
        }
        let isCleared = remarks.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let textToSave = isCleared ? "" : remarks
        remarks = textToSave
        TaskRemarksScreen.saveDraft(textToSave, userID: Net.shared.userid, unit: effectiveUnit, recordID: recordId)
        Haptics.success()
        onSaved()
        app.show(isCleared ? "备注已清空" : "备注已保存", style: .success)
        if reduceMotion {
            isPresented = false
        } else {
            withAnimation(.easeInOut(duration: 0.18)) {
                isPresented = false
            }
        }
    }
}
