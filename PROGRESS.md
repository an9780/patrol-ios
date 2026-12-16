# 进度记录（给后续轮次用）

## 已完成 1:1 界面（26 个）

| 界面 | 布局依据 | 文件 |
|---|---|---|
| 登录页 | activity_login.xml | AppShell.swift |
| 主框架 4 Tab | activity_main_app.xml | AppShell.swift |
| 今日巡检任务 | activity_pro_patrol_task_list.xml + item_pro_patrol_task_list.xml | PatrolScreen.swift |
| 任务详情 | activity_patrol_detail.xml + item_pro_point.xml | PatrolScreen.swift |
| 异常处理 5 页签 | fragment_fault.xml | FaultScreen.swift |
| 调度单列表 | item_schedule_sheet.xml | DispatchScreen.swift |
| 调度单详情 | activity_schedule_sheet_detail.xml | DispatchScreen.swift |
| 故障上报 | activity_new_fault.xml | FaultReportScreen.swift |
| 故障详情 | activity_new_fault_detail.xml | DetailScreens.swift |
| 报警列表 | item_alarm.xml | AlarmScreen.swift |
| 维保列表 | item_maintenance.xml | MaintainScreen.swift |
| 主页 | fragment_main.xml | HomeScreen.swift |
| 维保详情 | activity_maintain_detail.xml | DetailScreens.swift |
| 我的 | fragment_fifth.xml | MyScreen.swift |
| 知识库列表项 | item_knowledge.xml | MiscScreens.swift |
| 设备查询行 | item_equipment_class.xml | MiscScreens.swift |
| 工艺段树行 | item_nodes.xml | Pickers.swift |
| 历史任务 | item_history_task_log.xml | HistoryListScreen.swift |
| 图片补充 | activity_add_remark_image.xml | Pickers.swift |
| 人员选择 | item_selector_person.xml | Pickers.swift |
| 备件选择 | item_goods.xml | Pickers.swift |
| 测点列表 | item_measurepoint.xml | Pickers.swift |
| 测点历史 | activity_pointhistory.xml | PointHistoryScreen.swift |
| 维保填报 | activity_add_maintence_child.xml | ExtraScreens.swift |
| 故障审核 | activity_audit_maintenance.xml | DetailScreens.swift |
| 新建调度 | activity_add_schedule_sheet.xml | ExtraScreens.swift（已接：我的→新建调度） |

## 待做（按优先级）

1. **主页** — `fragment_main.xml`（200 行，含 moudle_main_title_bg 背景图、
   当前厂区栏、今日任务/未提交/已提交 三个计数、下方模块网格）
2. 维保详情 — `activity_maintain_detail.xml`
3. 排班详情 — `activity_schedule_sheet_detail.xml`（已在调度单做过类似）
4. 设置 — `activity_setting.xml`
5. 知识库 — `activity_knowledge*.xml`
6. 设备 — `activity_equ_card.xml` / `activity_equ_search.xml`
7. 工艺段 — `activity_nodes.xml`
8. 测点历史 — `activity_pointhistory.xml`
9. 历史任务 — `activity_history_task_log.xml` + `item_history_task_log.xml`
10. 人员选择 — `item_selector_person.xml`
11. 备件 — `item_goods.xml`
12. 图片补充 — `activity_add_remark_image.xml`
13. 设备卡 — `activity_equ_card.xml`
14. 设备巡检卡 — `activity_patrol_equ_detail.xml`
15. 任务备注 — `activity_task_datail.xml`

## 关键工具

- `tools/layout_spec.py` — Android XML → JSON 规格（自动解引用 color/dimen/drawable）
- `_sync.py` — 全量同步到 GitHub
- `_push3.py` — 只推指定文件（改少量文件时用这个）
- `_cm_start.py` / `_cm_poll.py` — Codemagic 触发与轮询（token 已写入）

## 构建

- Codemagic appId: `6b09b2ea0151aad40c37f254`，workflow `ios-unsigned`
- 单次约 2 分钟，成功后 `_cm_poll.py` 会下载 ipa
- 最新 ipa: `PatrolCheckin-unsigned.ipa`（含浅色模式修复）

## 已修问题

- 深色模式 → Info.plist `UIUserInterfaceStyle = Light`
- `UnevenRoundedRectangle`（iOS16）→ 自定义 `RoundCorners`（iOS13+）
- DispatchOrder 重复声明 statusText/dateText
- AppIcon 缺失 → 用原版 Logo 生成
- GitHub 排队 → 已加 concurrency；改用 Codemagic

## 数据现状（服务端）

- 那霍（黄彬威）、霞洞（谭亮）在 2026-11-27 / 11-28 均无巡检任务
- 黄彬威 异常处理 5 页签全为 0
- 谭亮：维修工单 2 条、异常处置 1 条、检修工单 0
- 调度单：那霍共 10 条，最新 11-19；两条 11-15 指派给黄彬威

## 关键坑（第 30 轮发现）

Release 构建会做 dead-code stripping：**没有被任何地方引用的 Swift 类型会被整个移除**，
不会报错、不会警告，但二进制里就是没有。

验证方法：解包 ipa，检查
  Payload/PatrolCheckin.app/PatrolCheckin 里是否含类型名字符串。

已验证：ScheduleCreateScreen 接线后（MyScreen → 新建调度）才出现在二进制中。
教训：每写一个界面必须同时接上入口，否则等于没做。

## 二进制符号审计（第 34 轮）

54 个 View 结构中 46 个已进包。
未进包（需接入口）：ChangePasswordScreen / FormView / RoutePickerSheet /
ScheduleDetailScreen / EndpointListScreen / WebScreen
已废弃：MoreScreen（被 MyScreen 取代）、PhotoStrip（被 PhotoGrid 取代）

## 第 39 轮最终审计

55 个 View 结构，50 个已进二进制。
未进包：FormView / RoutePickerSheet / WebScreen（内部组件/辅助页）
        MoreScreen / PhotoStrip（已废弃，被新实现取代）

最新 ipa：1,930,393 字节，Codemagic finished。

- 备件（item_equ_part.xml，SparePartScreen）✅ 已进包
- 排班审核（ScheduleAuditScreen）✅ 已进包，入口：排班管理长按
