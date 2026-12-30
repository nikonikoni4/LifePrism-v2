from __future__ import annotations

import json
import math
import re
from dataclasses import asdict, dataclass
from typing import Any, Literal, cast

from lifeprism.shared import (
    RecordTypeDependencyHint,
    SyncRow,
    SyncScalar,
    ValidationError,
    canonical_json_value,
    lww_type_version_reached,
    parse_utc_us,
)

TYPES = "custom_record_types"
ENTRIES = "custom_records"
type Table = Literal["custom_record_types", "custom_records"]
type Value = str | int | float
type Source = Literal["manual", "external"]


def check(ok: bool, message: str) -> None:
    if not ok:
        raise ValidationError(message)


def encode(obj: object) -> str:
    return canonical_json_value(obj)


@dataclass(frozen=True, slots=True)
class RecordField:
    field_key: str
    display_name: str
    kind: Literal["text", "integer", "float"]
    unit: str
    active: bool
    highlight: bool

    def __post_init__(self) -> None:
        check(
            bool(re.fullmatch(r"[a-z][a-z0-9_]{0,63}", self.field_key))
            and self.field_key not in {"constructor", "prototype"},
            "字段标识无效",
        )
        check(bool(self.display_name.strip()) and len(self.display_name) <= 60, "请输入字段名")
        check(self.kind in ("text", "integer", "float"), "字段类型无效")
        check(
            type(self.unit) is str
            and len(self.unit) <= 20
            and (self.kind != "text" or not self.unit),
            "单位无效",
        )
        check(
            type(self.active) is bool
            and type(self.highlight) is bool
            and (self.active or not self.highlight),
            "已停用字段不能高亮",
        )

    def accepts(self, value: Value) -> bool:
        if self.kind == "text":
            return isinstance(value, str) and bool(value.strip())
        if type(value) is int:
            return abs(value) <= 9007199254740991
        return self.kind == "float" and type(value) is float and math.isfinite(value)


@dataclass(frozen=True, slots=True)
class RecordType:
    name: str
    description: str
    icon: str
    color: str
    source_kind: Source
    archived: bool
    sort_order: int
    fields: tuple[RecordField, ...]

    def __post_init__(self) -> None:
        check(bool(self.name.strip()) and len(self.name) <= 60, "类型名称不能为空或超过 60 字")
        check(
            len(self.description) <= 500 and bool(re.fullmatch("[a-zA-Z]{1,32}", self.icon)),
            "类型说明或图标无效",
        )
        check(bool(re.fullmatch("#[0-9a-fA-F]{6}", self.color)), "颜色无效")
        check(
            self.source_kind in ("manual", "external")
            and type(self.sort_order) is int
            and 0 <= self.sort_order <= 2147483647,
            "来源或顺序无效",
        )
        check(len({f.field_key for f in self.fields}) == len(self.fields), "字段标识重复")
        active = [f.display_name.strip() for f in self.fields if f.active]
        check(len(set(active)) == len(active), "字段名称重复")
        check(sum(f.highlight for f in self.fields) <= 2, "最多可高亮两个字段")

    def validate_change(self, previous: RecordType) -> None:
        current = {f.field_key: f for f in self.fields}
        check(self.source_kind == previous.source_kind, "不能修改类型来源")
        for old in previous.fields:
            new = current.get(old.field_key)
            if not new or new.kind != old.kind or (not old.active and new != old):
                raise ValidationError("请保留原字段标识与类型。改用停用并新建字段")

    def payload(self) -> dict[str, SyncScalar]:
        return dict(
            name=self.name,
            description=self.description,
            icon=self.icon,
            color=self.color,
            source_kind=self.source_kind,
            archived=int(self.archived),
            sort_order=self.sort_order,
            fields_json=encode([asdict(f) for f in self.fields]),
        )


@dataclass(frozen=True, slots=True)
class Entry:
    type_id: str
    source_kind: Source
    occurred_at: str
    content_md: str
    value_snapshot: str
    fields: tuple[tuple[str, Value], ...]

    def __post_init__(self) -> None:
        try:
            parse_utc_us(self.occurred_at)
        except ValueError as exc:
            raise ValidationError("发生时间无效") from exc
        check(
            bool(self.type_id.strip()) and self.source_kind in ("manual", "external"),
            "类型或来源无效",
        )
        check(len(self.content_md) <= 100000 and len(self.value_snapshot) <= 1000, "正文或快照过长")
        for key, value in self.fields:
            check(
                bool(re.fullmatch(r"[a-z][a-z0-9_]{0,63}", key))
                and (
                    type(value) is str
                    or (type(value) is int and abs(value) <= 9007199254740991)
                    or (type(value) is float and math.isfinite(value))
                ),
                "字段值无效",
            )

    def validate_fields(self, schema: RecordType, previous: Entry | None) -> None:
        check(schema.source_kind == self.source_kind, "来源不匹配")
        definitions = {f.field_key: f for f in schema.fields}
        old = dict(previous.fields) if previous else {}
        values = dict(self.fields)
        for key, value in self.fields:
            field = definitions.get(key)
            if field is None or not field.accepts(value):
                raise ValidationError(f"字段值与类型不匹配 {key}")
            if not field.active:
                check(old.get(key) == value, "停用的字段只读")
        for key, value in old.items():
            if key not in definitions or not definitions[key].active:
                check(values.get(key) == value, "请保留历史字段值")

    def payload(self) -> dict[str, SyncScalar]:
        return dict(
            type_id=self.type_id,
            source_kind=self.source_kind,
            occurred_at=self.occurred_at,
            content_md=self.content_md,
            value_snapshot=self.value_snapshot,
            fields_json=encode(dict(self.fields)),
        )


def decode(row: SyncRow) -> RecordType | Entry:
    data = dict(row.payload)
    try:
        raw = data.pop("fields_json")
        if not isinstance(raw, str):
            raise ValueError
        fields: object = json.loads(raw)
        if row.table == TYPES and isinstance(fields, list):
            flag = data.pop("archived")
            order = data.pop("sort_order")
            if type(flag) is not int or flag not in (0, 1) or type(order) is not int:
                raise ValueError
            text = _strings(data, {"name", "description", "icon", "color", "source_kind"})
            return RecordType(
                text["name"],
                text["description"],
                text["icon"],
                text["color"],
                cast(Source, text["source_kind"]),
                bool(flag),
                order,
                tuple(RecordField(**item) for item in cast(list[dict[str, Any]], fields)),
            )
        if row.table == ENTRIES and isinstance(fields, dict):
            text = _strings(
                data, {"type_id", "source_kind", "occurred_at", "content_md", "value_snapshot"}
            )
            return Entry(
                text["type_id"],
                cast(Source, text["source_kind"]),
                text["occurred_at"],
                text["content_md"],
                text["value_snapshot"],
                tuple(cast(dict[str, Value], fields).items()),
            )
    except (KeyError, ValueError, TypeError, AttributeError, RecursionError) as exc:
        raise ValidationError("自定义记录格式无效", code="INVALID_SYNC_ROW") from exc
    raise ValidationError("自定义记录格式无效", code="INVALID_SYNC_ROW")


def _strings(data: dict[str, SyncScalar], keys: set[str]) -> dict[str, str]:
    if data.keys() != keys or not all(isinstance(v, str) for v in data.values()):
        raise ValueError
    return cast(dict[str, str], data)


DependencyCheckStatus = Literal[
    "ok",
    "missing_type",
    "stale_type_schema",
    "invalid_field_value",
    "source_kind_mismatch",
]


@dataclass(frozen=True, slots=True)
class DependencyCheckResult:
    status: DependencyCheckStatus
    detail: str = ""
    quarantine: bool = False


def classify_record_dependency(
    entry: Entry,
    schema: RecordType | None,
    *,
    local_type_row: SyncRow | None = None,
    required_hint: RecordTypeDependencyHint | None = None,
) -> DependencyCheckResult:
    """Classify sync field dependency status without mislabeling bad values as stale schema."""
    if schema is None:
        return DependencyCheckResult("missing_type", "未知的记录类型", quarantine=False)
    if schema.source_kind != entry.source_kind:
        return DependencyCheckResult("source_kind_mismatch", "来源不匹配", quarantine=True)

    definitions = {f.field_key: f for f in schema.fields}
    unknown_keys: list[str] = []
    for key, value in entry.fields:
        definition = definitions.get(key)
        if definition is None:
            unknown_keys.append(key)
        elif not definition.accepts(value):
            return DependencyCheckResult(
                "invalid_field_value",
                f"字段值与类型不匹配 {key}",
                quarantine=True,
            )

    if unknown_keys:
        if (
            required_hint is not None
            and local_type_row is not None
            and lww_type_version_reached(local_type_row, required_hint)
        ):
            return DependencyCheckResult(
                "stale_type_schema",
                f"类型定义已达到声明版本但仍缺少字段 {unknown_keys[0]}",
                quarantine=True,
            )
        return DependencyCheckResult(
            "stale_type_schema",
            f"等待新版类型定义补齐字段 {unknown_keys[0]}",
            quarantine=False,
        )

    return DependencyCheckResult("ok")
