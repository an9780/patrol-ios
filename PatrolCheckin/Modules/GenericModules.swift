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
            for k in keys where !Net.str(d, k).isEmpty { return Net.str(d, k) }
            return ""
        }
        let title = pick(["name", "describe", "title", "problemcontent", "content",
                          "mpointName", "partsName", "label", "cameraName", "dictLabel"])
        let sub = pick(["unitName", "pSectionName", "processSectionName", "equipmentName",
                        "insdt", "begin_time", "stdt", "createTime", "remark"])
        let st = pick(["status", "state", "alarmLevel", "passstatus"])
        let rid = pick(["id", "taskId", "maintenanceId", "alarmId", "recordId"])
        return GenericRow(id: rid.isEmpty ? "row-\(index)" : rid,
                          title: title.isEmpty ? "记录 \(index + 1)" : title,
                          subtitle: sub, status: st, raw: d)
    }
}
