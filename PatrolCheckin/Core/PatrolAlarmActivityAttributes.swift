#if canImport(ActivityKit)
import ActivityKit
import Foundation

/// 灵动岛与锁屏实时活动共享数据模型（由主 App 与 PatrolAlarmWidgets 扩展共同编译）
@available(iOS 16.2, *)
struct PatrolAlarmActivityAttributes: ActivityAttributes, Sendable {
    public struct ContentState: Codable, Hashable, Sendable {
        /// "exceedance"（数据超标） / "flatline"（数据同值） / "recovered"（已恢复正常）
        var kind: String
        /// 厂区名称（如 "那霍镇"）
        var plantName: String
        /// 主异常测点名称（如 "出水总氮"、"出水 COD"）
        var pointName: String
        /// 灵动岛右侧紧凑短标签（4~5 字以内，如 "总氮超标"、"COD同值"、"已恢复"）
        var compactTag: String
        /// 异常数值与标准详情（如 "峰值 17.2 mg/L · 一级A ≤15"）
        var detailText: String
        /// 恢复后的读数（仅恢复态显示，如 "13.8 mg/L"）
        var recoveredValue: String
        /// 异常开始时刻（供系统灵动岛零耗电原生计时）
        var startedAt: Date
        /// 当前未恢复异常总项数
        var ongoingCount: Int
        /// 是否已全部恢复正常
        var isRecovered: Bool
    }

    /// 活动标题（固定元数据）
    var title: String
}
#endif
