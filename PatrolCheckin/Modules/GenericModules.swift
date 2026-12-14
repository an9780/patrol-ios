import SwiftUI

// MARK: - 通用列表行数据结构

struct GenericRow: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let status: String
    let raw: [String: Any]

    static func from(_ d: [String: Any], index: Int) -> GenericRow {
        func cleanValue(_ raw: String) -> String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let low = trimmed.lowercased()
            if trimmed.isEmpty || low == "null" || low == "<null>" || low == "undefined" {
                return ""
            }
            if trimmed.hasPrefix("1900-01-01") || trimmed.hasPrefix("0000-") {
                return ""
            }
            return trimmed
        }
        func pick(_ keys: [String], excluding: String = "") -> String {
            for k in keys {
                let cleaned = cleanValue(Net.str(d, k))
                if !cleaned.isEmpty && cleaned != excluding { return cleaned }
            }
            return ""
        }
        let title = pick(["name", "docName", "documentName", "filename", "fileName", "equipmentName", "equipmentname",
                          "planName", "abnormityDescription", "describe", "title", "problemcontent",
                          "content", "comment", "mpointName", "partsName", "label", "cameraName", "dictLabel"])
        var sub = pick(["unitName", "pSectionName", "processSectionName", "equipmentName", "equipmentname",
                        "insdt", "begin_time", "stdt", "createTime", "remark"], excluding: title)
        if sub.count >= 16 {
            let chars = Array(sub)
            if chars[4] == "-", chars[7] == "-", chars[10] == "T",
               chars[0..<4].allSatisfy(\.isNumber),
               chars[5..<7].allSatisfy(\.isNumber),
               chars[8..<10].allSatisfy(\.isNumber) {
                sub = String(sub.replacingOccurrences(of: "T", with: " ").prefix(16))
            }
        }
        let st = pick(["status", "state", "alarmLevel", "passstatus"])
        let rid = pick(["id", "taskId", "maintenanceId", "alarmId", "recordId", "cameraIndexCode"])
        return GenericRow(id: rid.isEmpty ? "row-\(index)" : rid,
                          title: title.isEmpty ? "记录 \(index + 1)" : title,
                          subtitle: sub, status: st, raw: d)
    }
}
