import SwiftUI

// MARK: - 通用列表行数据结构

struct GenericRow: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let status: String
    let raw: [String: Any]

    static func from(_ d: [String: Any], index: Int) -> GenericRow {
        func pick(_ keys: [String]) -> String {
            for k in keys {
                let raw = Net.str(d, k).trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty && raw.lowercased() != "null" && raw != "<null>" { return raw }
            }
            return ""
        }
        let title = pick(["name", "docName", "documentName", "filename", "fileName", "equipmentName",
                          "planName", "abnormityDescription", "describe", "title", "problemcontent",
                          "content", "comment", "mpointName", "partsName", "label", "cameraName", "dictLabel"])
        var sub = pick(["unitName", "pSectionName", "processSectionName", "equipmentName",
                        "insdt", "begin_time", "stdt", "createTime", "remark"])
        if sub.contains("T") && sub.count >= 16 && sub.prefix(4).allSatisfy(\.isNumber) {
            sub = String(sub.replacingOccurrences(of: "T", with: " ").prefix(16))
        }
        let st = pick(["status", "state", "alarmLevel", "passstatus"])
        let rid = pick(["id", "taskId", "maintenanceId", "alarmId", "recordId", "cameraIndexCode"])
        return GenericRow(id: rid.isEmpty ? "row-\(index)" : rid,
                          title: title.isEmpty ? "记录 \(index + 1)" : title,
                          subtitle: sub, status: st, raw: d)
    }
}
