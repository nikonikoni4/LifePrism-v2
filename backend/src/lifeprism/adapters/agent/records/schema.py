# ruff: noqa: RUF001
"""Model-facing parameter contracts. Runtime validation is independent of provider schema support."""

from __future__ import annotations

from typing import Annotated, Any, Literal, NamedTuple

from pydantic import AfterValidator, Field, StringConstraints, field_validator, model_validator
from pydantic import ValidationError as SchemaError

from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.diary.domain import normalize_diary_content
from lifeprism.contexts.mood.domain import normalize_mood_content, normalize_tag_list
from lifeprism.infra.preferences import LocalModel
from lifeprism.shared import ValidationError, normalize_utc_us, parse_local_date

type Args = dict[str, Any]
type Mode = Literal["off", "read", "confirm", "direct"]
type Source = Literal["diary", "mood", "custom", "activity", "values"]
type Text = Annotated[str, Field(min_length=1, max_length=100000)]
type Ref = Annotated[str, Field(min_length=1, max_length=600)]
type Score = Annotated[int, Field(ge=0, le=100)]
type OccurredAt = Annotated[
    str,
    Field(description="带时区偏移的 ISO 8601 时间，新增时省略则用当前时间"),
    AfterValidator(normalize_utc_us),
]
type DiaryText = Annotated[Text, AfterValidator(normalize_diary_content)]


class Access(LocalModel):
    diary: Mode = "direct"
    mood: Mode = "direct"
    custom: Mode = "direct"
    activity: Literal["off", "read"] = "read"
    values: Literal["off", "read"] = "read"

    @classmethod
    def load(cls, app: AppContainer) -> Access:
        raw = app.preferences.read("chat.record_access")
        if raw is None:
            return cls()
        try:
            return cls.model_validate_json(raw)
        except SchemaError:
            return cls(diary="off", mood="off", custom="off", activity="off", values="off")

    def readable(self) -> list[str]:
        return [k for k, v in self.model_dump().items() if v != "off"]

    def mode(self, source: str) -> str:
        return self.model_dump().get(source, "off")

    def recheck(self, app: AppContainer) -> Access:
        """Apply revocations immediately. Only a new turn may gain access."""
        current = Access.load(app).model_dump()
        modes = ("off", "read", "confirm", "direct")
        return Access.model_validate(
            {
                key: min(mode, current[key], key=modes.index)
                for key, mode in self.model_dump().items()
            }
        )


class Page(LocalModel):
    keyword: Annotated[str, StringConstraints(strip_whitespace=True, max_length=256)] = ""
    limit: int = Field(default=20, ge=1, le=100)
    cursor: int = Field(default=0, ge=0)


class Period(Page):
    start_date: str | None = Field(default=None, description="本地日期 YYYY-MM-DD，含当天")
    end_date: str | None = Field(default=None, description="本地日期 YYYY-MM-DD，含当天")
    order: Literal["recent", "oldest"] = "recent"

    @model_validator(mode="after")
    def dates(self) -> Period:
        for day in (self.start_date, self.end_date):
            if day is not None:
                parse_local_date(day)
        if self.start_date and self.end_date and self.end_date < self.start_date:
            raise ValueError("结束日期早于开始日期")
        return self


class Search(Period):
    sources: list[Source] | None = Field(default=None, min_length=1, max_length=5)


class Detail(LocalModel):
    ref: Ref
    field: str | None = Field(
        default=None, description="省略时读取正文及结构化详情，指定文本字段键时只读该字段"
    )
    offset: int = Field(default=0, ge=0)
    max_chars: int = Field(default=2000, ge=1, le=12000)


class Options(Page):
    kind: Literal["record_types", "mood_options", "activity_categories"]


class Activity(Period):
    start_date: str | None = Field(...)
    end_date: str | None = Field(...)
    start_time: str = Field(default="00:00", pattern=r"^([01][0-9]|2[0-3]):[0-5][0-9]$")
    end_time: str = Field(default="24:00", pattern=r"^(([01][0-9]|2[0-3]):[0-5][0-9]|24:00)$")
    app: str | None = Field(default=None, description="应用名，忽略大小写精确匹配")
    title: str | None = Field(default=None, max_length=256, description="窗口标题包含的文字")
    category_ref: Ref | None = None
    uncategorized: bool = False
    metrics: list[Literal["count", "sum_seconds", "avg_seconds", "min_seconds", "max_seconds"]] = (
        Field(default=[])
    )
    group_by: list[Literal["day", "app", "category", "subcategory"]] = Field(default=[])


class Mood(Period):
    score_min: Score = 0
    score_max: Score = 100
    word: str | None = None
    factor: str | None = None
    metrics: list[Literal["count", "avg_score", "min_score", "max_score"]] = Field(default=[])
    group_by: list[Literal["day", "word", "factor"]] = Field(default=[])


class Condition(LocalModel):
    field: str
    op: Literal["eq", "contains", "gt", "gte", "lt", "lte"]
    value: str | int | float


class Metric(LocalModel):
    op: Literal["count", "sum", "avg", "min", "max"]
    field: str | None = None


class Custom(Period):
    type_ref: Ref | None = None
    filters: list[Condition] = Field(default=[], max_length=12)
    metrics: list[Metric] = Field(default=[], max_length=10)
    group_by: list[str] = Field(
        default=[], max_length=3, description="day、type 或 field:实际文本字段键"
    )


class Values(Period):
    scope: Literal["values", "commitments", "both"] = "both"
    status: Literal["active", "completed", "archived"] | None = None
    value_label: str | None = None
    include_scenarios: bool = True
    include_links: bool = True


class DiaryWrite(LocalModel):
    action: Literal["append", "edit"]
    date: str | None = None
    content_md: DiaryText | None = None
    ref: Ref | None = None
    old_text: DiaryText | None = None
    new_text: DiaryText | None = None


class MoodPatch(LocalModel):
    score: Score | None = None
    occurred_at: OccurredAt | None = None
    mood_words: list[Text] | None = None
    factors: list[Text] | None = None
    content: Annotated[str, AfterValidator(normalize_mood_content)] | None = None

    @field_validator("mood_words", "factors")
    @classmethod
    def tags(cls, value: list[str] | None) -> list[str] | None:
        return list(normalize_tag_list(value, "心情词或因素")) if value is not None else None


class MoodWrite(MoodPatch):
    action: Literal["create", "update"]
    ref: Ref | None = None
    patch: MoodPatch | None = None


class CustomPatch(LocalModel):
    fields: dict[str, str | int | float] | None = None
    occurred_at: OccurredAt | None = None
    content_md: Text | None = None


class CustomWrite(CustomPatch):
    action: Literal["create", "update"]
    type_ref: Ref | None = None
    ref: Ref | None = None
    patch: CustomPatch | None = None


OPTIONS = {"record_types": "custom", "mood_options": "mood", "activity_categories": "activity"}


class RecordSpec(NamedTuple):
    model: type[LocalModel]
    source: str
    description: str
    prompt_files: tuple[str, ...] = ("common/records",)


_WRITE_PROMPTS = ("common/records", "common/writes")
TOOLS: dict[str, RecordSpec] = {
    "search_records": RecordSpec(
        Search, "", "跨模块按关键词找片段，或按日期查日记。统计请用模块查询。"
    ),
    "get_record": RecordSpec(
        Detail, "", "按返回的 ref 获取一条记录的详情，长文本按字符 offset 续读。"
    ),
    "list_options": RecordSpec(
        Options, "", "读取自定义类型及字段键和单位、心情词和因素或活动分类。"
    ),
    "query_activity": RecordSpec(
        Activity,
        "activity",
        "按本地日期和每日时段查电脑活动。传 metrics 统计时长秒数，可按天、应用、分类分组。",
    ),
    "query_mood": RecordSpec(
        Mood,
        "mood",
        "查心情记录。传 metrics 统计百分制分数和条数，可按日期、词或因素分组。",
    ),
    "query_custom_records": RecordSpec(
        Custom,
        "custom",
        "按类型和字段筛选记录。传 metrics 汇总数值，先用 list_options 取得真实字段键和 type_ref。",
    ),
    "query_values_and_commitments": RecordSpec(
        Values,
        "values",
        "只读查询价值、情境、关联和独立承诺及状态。",
    ),
    "write_diary": RecordSpec(
        DiaryWrite,
        "diary",
        "用户明确要求时，append 传 date 和 content_md，按日追加或新建。edit 仅传 ref、old_text 和 new_text，精确替换唯一片段，禁止整篇重写。",
        (*_WRITE_PROMPTS, "common/diary"),
    ),
    "write_mood": RecordSpec(
        MoodWrite,
        "mood",
        "明确要求记录心情时 create 传 0～100 整数 score 等字段。update 只传 ref 和 patch 变更字段。",
        _WRITE_PROMPTS,
    ),
    "write_custom_record": RecordSpec(
        CustomWrite,
        "custom",
        "用户要求记录时 create 传 type_ref 和 fields 或正文。update 只传记录 ref 和 patch，fields 按键合并。",
        _WRITE_PROMPTS,
    ),
}


def available(access: Access) -> list[str]:
    allowed = access.readable()
    return [
        name
        for name, spec in TOOLS.items()
        if (spec.source in allowed if spec.source else allowed)
        and (name != "list_options" or any(s in allowed for s in OPTIONS.values()))
        and (not name.startswith("write_") or access.mode(spec.source) in ("confirm", "direct"))
    ]


def parse(name: str, raw: Args) -> Args:
    try:
        data = TOOLS[name].model.model_validate(raw).model_dump(exclude_none=True)
    except SchemaError as exc:
        first = exc.errors(include_input=False, include_url=False)[0]
        loc = ".".join(map(str, first["loc"]))
        raise ValidationError(f"请检查工具参数 {loc}（{first['msg']}）") from None
    if name == "query_activity" and not (data.get("start_date") and data.get("end_date")):
        raise ValidationError("请提供起止日期")
    if name.startswith("write_"):
        action = data["action"]
        keys = set(data) - {"action"}
        valid = False
        if action == "update":
            valid = keys == {"ref", "patch"} and bool(data["patch"])
        elif action == "edit":
            valid = keys == {"ref", "old_text", "new_text"}
        elif action == "append":
            valid = keys == {"date", "content_md"} and bool(data["content_md"].strip())
        elif not keys.intersection({"ref", "patch"}):
            valid = (
                "score" in keys
                if name == "write_mood"
                else "type_ref" in keys and bool(data.get("fields") or data.get("content_md"))
            )
        if not valid:
            raise ValidationError(
                "动作与参数不符。修改必须用原记录 ref 和变更内容，不能回退为新增。"
            )
    elif data.get("group_by") and (
        not data.get("metrics") or len(set(data["group_by"])) != len(data["group_by"])
    ):
        raise ValidationError("分组需要指定统计指标且维度不能重复")
    return data


def parameters(name: str, access: Access) -> Args:
    schema = TOOLS[name].model.model_json_schema()
    defs = schema.pop("$defs", {})

    def expand(node: Args) -> Args:
        if "$ref" in node:
            return expand(defs[node["$ref"].split("/")[-1]])
        out: Args = {k: v for k, v in node.items() if k not in ("title", "default")}
        if "anyOf" in out:
            variants = [
                expand(option) for option in out.pop("anyOf") if option.get("type") != "null"
            ]
            if len(variants) == 1:
                out.update(variants[0])
            else:
                out["anyOf"] = variants
        if "properties" in out:
            out["properties"] = {k: expand(v) for k, v in out["properties"].items()}
        if "items" in out:
            out["items"] = expand(out["items"])
        return out

    result = expand(schema)
    if name == "search_records":
        result["properties"]["sources"]["items"]["enum"] = access.readable()
    if name == "list_options":
        result["properties"]["kind"]["enum"] = [
            k for k, v in OPTIONS.items() if v in access.readable()
        ]
    return result
