// Generated from Windows record tools. See backend/tests/integration/test_agent_tool_contract.py.
import Foundation
import LifePrismShared

enum RecordOperation: String, CaseIterable, Sendable {
    case search_records
    case get_record
    case list_options
    case query_activity
    case query_mood
    case query_custom_records
    case query_values_and_commitments
    case write_diary
    case write_mood
    case write_custom_record

    var spec: (source: String, description: String, prompts: [String], schema: Data) {
        switch self {
        case .search_records:
            return ("", "跨模块按关键词找片段，或按日期查日记。统计请用模块查询。", ["common/records"],
                    Data(##"{"additionalProperties":false,"properties":{"keyword":{"maxLength":256,"type":"string"},"limit":{"maximum":100,"minimum":1,"type":"integer"},"cursor":{"minimum":0,"type":"integer"},"start_date":{"description":"本地日期 YYYY-MM-DD，含当天","type":"string"},"end_date":{"description":"本地日期 YYYY-MM-DD，含当天","type":"string"},"order":{"enum":["recent","oldest"],"type":"string"},"sources":{"items":{"enum":["diary","mood","custom","activity","values"],"type":"string"},"maxItems":5,"minItems":1,"type":"array"}},"type":"object"}"##.utf8))
        case .get_record:
            return ("", "按返回的 ref 获取一条记录的详情，长文本按字符 offset 续读。", ["common/records"],
                    Data(##"{"additionalProperties":false,"properties":{"ref":{"maxLength":600,"minLength":1,"type":"string"},"field":{"description":"省略时读取正文及结构化详情，指定文本字段键时只读该字段","type":"string"},"offset":{"minimum":0,"type":"integer"},"max_chars":{"maximum":12000,"minimum":1,"type":"integer"}},"required":["ref"],"type":"object"}"##.utf8))
        case .list_options:
            return ("", "读取自定义类型及字段键和单位、心情词和因素或活动分类。", ["common/records"],
                    Data(##"{"additionalProperties":false,"properties":{"keyword":{"maxLength":256,"type":"string"},"limit":{"maximum":100,"minimum":1,"type":"integer"},"cursor":{"minimum":0,"type":"integer"},"kind":{"enum":["record_types","mood_options","activity_categories"],"type":"string"}},"required":["kind"],"type":"object"}"##.utf8))
        case .query_activity:
            return ("activity", "按本地日期和每日时段查电脑活动。传 metrics 统计时长秒数，可按天、应用、分类分组。", ["common/records"],
                    Data(##"{"additionalProperties":false,"properties":{"keyword":{"maxLength":256,"type":"string"},"limit":{"maximum":100,"minimum":1,"type":"integer"},"cursor":{"minimum":0,"type":"integer"},"start_date":{"type":"string"},"end_date":{"type":"string"},"order":{"enum":["recent","oldest"],"type":"string"},"start_time":{"pattern":"^([01][0-9]|2[0-3]):[0-5][0-9]$","type":"string"},"end_time":{"pattern":"^(([01][0-9]|2[0-3]):[0-5][0-9]|24:00)$","type":"string"},"app":{"description":"应用名，忽略大小写精确匹配","type":"string"},"title":{"description":"窗口标题包含的文字","maxLength":256,"type":"string"},"category_ref":{"maxLength":600,"minLength":1,"type":"string"},"uncategorized":{"type":"boolean"},"metrics":{"items":{"enum":["count","sum_seconds","avg_seconds","min_seconds","max_seconds"],"type":"string"},"type":"array"},"group_by":{"items":{"enum":["day","app","category","subcategory"],"type":"string"},"type":"array"}},"required":["start_date","end_date"],"type":"object"}"##.utf8))
        case .query_mood:
            return ("mood", "查心情记录。传 metrics 统计百分制分数和条数，可按日期、词或因素分组。", ["common/records"],
                    Data(##"{"additionalProperties":false,"properties":{"keyword":{"maxLength":256,"type":"string"},"limit":{"maximum":100,"minimum":1,"type":"integer"},"cursor":{"minimum":0,"type":"integer"},"start_date":{"description":"本地日期 YYYY-MM-DD，含当天","type":"string"},"end_date":{"description":"本地日期 YYYY-MM-DD，含当天","type":"string"},"order":{"enum":["recent","oldest"],"type":"string"},"score_min":{"maximum":100,"minimum":0,"type":"integer"},"score_max":{"maximum":100,"minimum":0,"type":"integer"},"word":{"type":"string"},"factor":{"type":"string"},"metrics":{"items":{"enum":["count","avg_score","min_score","max_score"],"type":"string"},"type":"array"},"group_by":{"items":{"enum":["day","word","factor"],"type":"string"},"type":"array"}},"type":"object"}"##.utf8))
        case .query_custom_records:
            return ("custom", "按类型和字段筛选记录。传 metrics 汇总数值，先用 list_options 取得真实字段键和 type_ref。", ["common/records"],
                    Data(##"{"additionalProperties":false,"properties":{"keyword":{"maxLength":256,"type":"string"},"limit":{"maximum":100,"minimum":1,"type":"integer"},"cursor":{"minimum":0,"type":"integer"},"start_date":{"description":"本地日期 YYYY-MM-DD，含当天","type":"string"},"end_date":{"description":"本地日期 YYYY-MM-DD，含当天","type":"string"},"order":{"enum":["recent","oldest"],"type":"string"},"type_ref":{"maxLength":600,"minLength":1,"type":"string"},"filters":{"items":{"additionalProperties":false,"properties":{"field":{"type":"string"},"op":{"enum":["eq","contains","gt","gte","lt","lte"],"type":"string"},"value":{"anyOf":[{"type":"string"},{"type":"integer"},{"type":"number"}]}},"required":["field","op","value"],"type":"object"},"maxItems":12,"type":"array"},"metrics":{"items":{"additionalProperties":false,"properties":{"op":{"enum":["count","sum","avg","min","max"],"type":"string"},"field":{"type":"string"}},"required":["op"],"type":"object"},"maxItems":10,"type":"array"},"group_by":{"description":"day、type 或 field:实际文本字段键","items":{"type":"string"},"maxItems":3,"type":"array"}},"type":"object"}"##.utf8))
        case .query_values_and_commitments:
            return ("values", "只读查询价值、情境、关联和独立承诺及状态。", ["common/records"],
                    Data(##"{"additionalProperties":false,"properties":{"keyword":{"maxLength":256,"type":"string"},"limit":{"maximum":100,"minimum":1,"type":"integer"},"cursor":{"minimum":0,"type":"integer"},"start_date":{"description":"本地日期 YYYY-MM-DD，含当天","type":"string"},"end_date":{"description":"本地日期 YYYY-MM-DD，含当天","type":"string"},"order":{"enum":["recent","oldest"],"type":"string"},"scope":{"enum":["values","commitments","both"],"type":"string"},"status":{"enum":["active","completed","archived"],"type":"string"},"value_label":{"type":"string"},"include_scenarios":{"type":"boolean"},"include_links":{"type":"boolean"}},"type":"object"}"##.utf8))
        case .write_diary:
            return ("diary", "用户明确要求时，append 传 date 和 content_md，按日追加或新建。edit 仅传 ref、old_text 和 new_text，精确替换唯一片段，禁止整篇重写。", ["common/records", "common/writes", "common/diary"],
                    Data(##"{"additionalProperties":false,"properties":{"action":{"enum":["append","edit"],"type":"string"},"date":{"type":"string"},"content_md":{"maxLength":100000,"minLength":1,"type":"string"},"ref":{"maxLength":600,"minLength":1,"type":"string"},"old_text":{"maxLength":100000,"minLength":1,"type":"string"},"new_text":{"maxLength":100000,"minLength":1,"type":"string"}},"required":["action"],"type":"object"}"##.utf8))
        case .write_mood:
            return ("mood", "明确要求记录心情时 create 传 0～100 整数 score 等字段。update 只传 ref 和 patch 变更字段。", ["common/records", "common/writes"],
                    Data(##"{"additionalProperties":false,"properties":{"score":{"maximum":100,"minimum":0,"type":"integer"},"occurred_at":{"description":"带时区偏移的 ISO 8601 时间，新增时省略则用当前时间","type":"string"},"mood_words":{"items":{"maxLength":100000,"minLength":1,"type":"string"},"type":"array"},"factors":{"items":{"maxLength":100000,"minLength":1,"type":"string"},"type":"array"},"content":{"type":"string"},"action":{"enum":["create","update"],"type":"string"},"ref":{"maxLength":600,"minLength":1,"type":"string"},"patch":{"additionalProperties":false,"properties":{"score":{"maximum":100,"minimum":0,"type":"integer"},"occurred_at":{"description":"带时区偏移的 ISO 8601 时间，新增时省略则用当前时间","type":"string"},"mood_words":{"items":{"maxLength":100000,"minLength":1,"type":"string"},"type":"array"},"factors":{"items":{"maxLength":100000,"minLength":1,"type":"string"},"type":"array"},"content":{"type":"string"}},"type":"object"}},"required":["action"],"type":"object"}"##.utf8))
        case .write_custom_record:
            return ("custom", "用户要求记录时 create 传 type_ref 和 fields 或正文。update 只传记录 ref 和 patch，fields 按键合并。", ["common/records", "common/writes"],
                    Data(##"{"additionalProperties":false,"properties":{"fields":{"additionalProperties":{"anyOf":[{"type":"string"},{"type":"integer"},{"type":"number"}]},"type":"object"},"occurred_at":{"description":"带时区偏移的 ISO 8601 时间，新增时省略则用当前时间","type":"string"},"content_md":{"maxLength":100000,"minLength":1,"type":"string"},"action":{"enum":["create","update"],"type":"string"},"type_ref":{"maxLength":600,"minLength":1,"type":"string"},"ref":{"maxLength":600,"minLength":1,"type":"string"},"patch":{"additionalProperties":false,"properties":{"fields":{"additionalProperties":{"anyOf":[{"type":"string"},{"type":"integer"},{"type":"number"}]},"type":"object"},"occurred_at":{"description":"带时区偏移的 ISO 8601 时间，新增时省略则用当前时间","type":"string"},"content_md":{"maxLength":100000,"minLength":1,"type":"string"}},"type":"object"}},"required":["action"],"type":"object"}"##.utf8))
        }
    }
}
