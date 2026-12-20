# ruff: noqa: RUF001
"""Read projections use the same application services as the desktop, without seeding."""

from __future__ import annotations

import operator
from collections import defaultdict
from dataclasses import asdict, dataclass
from datetime import UTC, date, datetime, time, timedelta
from itertools import product
from typing import cast

from lifeprism.adapters.agent.records.schema import OPTIONS, Access, Args
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.chat.application import RecordTarget
from lifeprism.contexts.custom_records.domain.model import Entry, RecordType, decode
from lifeprism.shared import (
    ConflictError,
    ValidationError,
    format_utc_us,
    parse_utc_us,
    sha256_text,
)

NAMES = {
    "diary": "日记",
    "mood": "心情",
    "custom": "自定义记录",
    "activity": "电脑活动",
    "values": "价值",
    "commitment": "承诺",
}
BODY_FIELDS = {
    "diary": "content_md",
    "mood": "content",
    "custom": "content_md",
    "activity": "title",
    "values": "essence",
    "commitment": "content",
}
SOURCES = {"commitment": "values", "type": "custom", "category": "activity"}


def require(condition: object, message: str) -> None:
    if not condition:
        raise ValidationError(message)


def ref(app: AppContainer, kind: str, key: str, version: int | str) -> str:
    body = f"{kind}:{key}"
    return body + ":" + sha256_text(f"{app.instance_id}/{body}/{version}")[:16]


def unpack(value: str, expected: str | None = None) -> tuple[str, str]:
    body, _, stamp = value.rpartition(":")
    kind, _, key = body.partition(":")
    require(
        key and stamp and (expected is None or kind == expected),
        "引用类型错误，请使用查询返回的 ref",
    )
    return kind, key


def check_ref(actual: str, expected: str) -> None:
    if actual != expected:
        raise ConflictError("记录已变化，请重新查询并让用户核对。不可直接覆盖。")


def local_day(ts: str) -> str:
    return parse_utc_us(ts).astimezone().date().isoformat()


def in_range(day: str, args: Args) -> bool:
    return args.get("start_date", "") <= day <= args.get("end_date", "9999-12-31")


def instant(day: date, hhmm: str) -> datetime:
    # Resolve each wall time separately to preserve DST boundaries.
    if hhmm == "24:00":
        day += timedelta(days=1)
        hhmm = "00:00"
    return datetime.combine(day, time.fromisoformat(hhmm)).astimezone(UTC)


def snippet(value: str, word: str, size: int = 180) -> str:
    if len(value) <= size:
        return value
    start = max(0, value.casefold().find(word.casefold()) - 36) if word else 0
    return (
        ("…" if start else "")
        + value[start : start + size]
        + ("…" if start + size < len(value) else "")
    )


@dataclass
class Row:
    target: RecordTarget
    stamp: str
    fields: Args
    text: str
    reference: str

    def item(self, word: str | None = None) -> Args:
        result: Args = {
            "source": self.target.source,
            "day": self.target.day,
            "ref": self.reference,
            **self.fields,
        }
        if self.text and word is not None:
            result["snippet"] = snippet(self.text, word)
        if "fields" in result:
            result["fields"] = {
                k: snippet(v, word or "") if isinstance(v, str) else v
                for k, v in self.fields["fields"].items()
            }
        return result


def activity_rows(app: AppContainer, args: Args, key: str | None) -> list[Row]:
    review = app.classification.review
    cats = {c.id: c for c in review.categories(seed_defaults=False)}
    cat = sub = None
    if args.get("uncategorized"):
        cat = ""
    if value := args.get("category_ref"):
        require(cat is None, "分类筛选冲突")
        _, cid = unpack(value, "category")
        selected = cats.get(cid)
        if not selected:
            raise ConflictError("分类已不存在")
        check_ref(ref(app, "category", cid, selected.name), value)
        cat = selected.parent_id or cid
        sub = cid if selected.parent_id else None
    start = args.get("start_time", "00:00")
    end = args.get("end_time", "24:00")
    require(start != end, "时间段不能为空")
    overnight = end < start
    first = date.fromisoformat(args["start_date"]) if "start_date" in args else None
    last = date.fromisoformat(args["end_date"]) if "end_date" in args else None
    lo = format_utc_us(instant(first, start)) if first else "0001-01-01T00:00:00.000000Z"
    hi = (
        format_utc_us(instant(last + timedelta(days=int(overnight)), end))
        if last
        else "9999-12-31T23:59:59.999999Z"
    )
    items, _ = review.logs(lo, hi, args.get("keyword", ""), cat, sub, "recent", -1, 0, key)
    rows: list[Row] = []
    for entry in items:
        if args.get("app") and args["app"].casefold() != entry.app.casefold():
            continue
        if args.get("title") and args["title"].casefold() not in entry.title.casefold():
            continue
        left, right = parse_utc_us(entry.started_at), parse_utc_us(entry.ended_at)
        day = left.astimezone().date() - timedelta(days=int(overnight))
        if first:
            day = max(day, first)
        until = right.astimezone().date()
        if last:
            until = min(until, last)
        while day <= until:
            # get_record resolves the entire source segment, even if a query clipped it.
            low = left if key else max(left, instant(day, start))
            high = right if key else min(right, instant(day + timedelta(days=int(overnight)), end))
            if high > low:
                fields: Args = {
                    "app": entry.app,
                    "start": low.astimezone().isoformat(),
                    "end": high.astimezone().isoformat(),
                    "seconds": (high - low).total_seconds(),
                    "category": cats[entry.category_id].name
                    if entry.category_id in cats
                    else "未分类",
                    "subcategory": cats[entry.subcategory_id].name
                    if entry.subcategory_id in cats
                    else "",
                }
                rows.append(
                    Row(
                        RecordTarget(
                            "activity", entry.id, low.astimezone().date().isoformat(), entry.app
                        ),
                        format_utc_us(low),
                        {**fields, "day": day.isoformat()},
                        entry.title,
                        ref(app, "activity", entry.id, entry.ended_at),
                    )
                )
            if key:
                break
            day += timedelta(days=1)
    return rows


def custom_types(app: AppContainer) -> dict[str, tuple[str, RecordType]]:
    result: dict[str, tuple[str, RecordType]] = {}
    for row in app.records_service.types(seed_defaults=False):
        schema = decode(row)
        if isinstance(schema, RecordType):
            result[row.pk] = (ref(app, "type", row.pk, row.sync_seq), schema)
    return result


def custom_rows(app: AppContainer, args: Args, key: str | None) -> list[Row]:
    types = custom_types(app)
    type_id = None
    conditions: list[Args] = args.get("filters", [])
    metrics: list[Args] = args.get("metrics", [])
    group_by: list[str] = args.get("group_by", [])
    fields: dict[str, str] = {}
    if selected := args.get("type_ref"):
        _, type_id = unpack(selected, "type")
        if type_id not in types:
            raise ConflictError("类型不存在")
        token, schema = types[type_id]
        check_ref(token, selected)
        fields = {f.field_key: f.kind for f in schema.fields}
    for c in conditions:
        kind = fields.get(c["field"])
        require(
            kind
            and (kind == "text") == isinstance(c["value"], str)
            and c["op"]
            in (("eq", "contains") if kind == "text" else ("eq", "gt", "gte", "lt", "lte")),
            "筛选条件与类型字段不匹配，请先查询类型",
        )
    for m in metrics:
        require(
            (m["op"] == "count" and "field" not in m)
            or (m["op"] != "count" and fields.get(m.get("field", "")) in ("integer", "float")),
            "统计请指定真实数值字段及 type_ref",
        )
    for group in group_by:
        require(
            group in ("day", "type")
            or (group.startswith("field:") and fields.get(group[6:]) == "text"),
            "分组维度无效",
        )
    compare: Args = {
        "eq": operator.eq,
        "contains": operator.contains,
        "gt": operator.gt,
        "gte": operator.ge,
        "lt": operator.lt,
        "lte": operator.le,
    }
    records = app.records_service
    if key:
        one = records.lookup("custom_records", key)
        data = [one] if one else []
    else:
        data = records.entries(-1, 0)
    rows: list[Row] = []
    for row in data:
        if type_id and row.payload["type_id"] != type_id:
            continue
        item = decode(row)
        if not isinstance(item, Entry) or item.type_id not in types:
            continue
        day = local_day(item.occurred_at)
        values = dict(item.fields)
        if not in_range(day, args) or not all(
            c["field"] in values and compare[c["op"]](values[c["field"]], c["value"])
            for c in conditions
        ):
            continue
        token, schema = types[item.type_id]
        rows.append(
            Row(
                RecordTarget("custom", row.pk, day, schema.name, item.type_id),
                item.occurred_at,
                {
                    "type": schema.name,
                    "type_ref": token,
                    "fields": values,
                    "time": parse_utc_us(item.occurred_at).astimezone().isoformat(),
                    "writable": item.source_kind == "manual",
                },
                item.content_md,
                ref(app, "custom", row.pk, row.sync_seq),
            )
        )
    return rows


def value_rows(app: AppContainer, args: Args) -> list[Row]:
    rows: list[Row] = []
    scope = args.get("scope", "both")
    if scope != "commitments" and not args.get("status"):
        universe = app.values_service.get_universe(seed_defaults=False)
        names = {v.value.id: v.value.keyword for v in universe.values}
        for group in universe.values:
            v = group.value
            if args.get("value_label") and args["value_label"] != v.keyword:
                continue
            fields: Args = {"keyword": v.keyword, "english": v.english}
            if args.get("include_scenarios", True):
                fields["scenarios"] = [
                    {
                        "kind": s.kind,
                        "context": s.context,
                        "commitment": s.commitment,
                        "practice": s.practice,
                    }
                    for s in group.scenarios
                ]
            if args.get("include_links", True):
                fields["links"] = [
                    names[link.to_value_id if v.id == link.from_value_id else link.from_value_id]
                    for link in universe.filaments
                    if v.id in (link.from_value_id, link.to_value_id)
                ]
            rows.append(
                Row(
                    RecordTarget("values", v.id, local_day(v.updated_at), v.keyword),
                    v.updated_at,
                    fields,
                    v.essence,
                    ref(app, "values", v.id, v.sync_seq),
                )
            )
    if scope != "values":
        for c in app.commitment_service.list_commitments(status=args.get("status")):
            if args.get("value_label") and args["value_label"] != c.value_label:
                continue
            rows.append(
                Row(
                    RecordTarget("commitment", c.id, local_day(c.updated_at), "承诺"),
                    c.updated_at,
                    {
                        "status": c.status,
                        "status_note": c.status_note,
                        "value_label": c.value_label,
                    },
                    c.content,
                    ref(app, "commitment", c.id, c.sync_seq),
                )
            )
    return rows


def contains_text(value: object, word: str) -> bool:
    if isinstance(value, dict):
        return any(contains_text(v, word) for v in cast(dict[str, object], value).values())
    if isinstance(value, list):
        return any(contains_text(v, word) for v in cast(list[object], value))
    return word in str(value).casefold()


def load_rows(app: AppContainer, source: str, args: Args, key: str | None = None) -> list[Row]:
    word = str(args.get("keyword", "")).casefold()
    if source == "activity":
        return activity_rows(app, args, key)
    if source == "diary":
        return [
            Row(
                RecordTarget("diary", d.date, d.date, "日记"),
                d.date,
                {},
                d.content_md,
                ref(app, "diary", d.date, d.sync_seq),
            )
            for d in app.diary_service.list_diaries(
                start_date=key or args.get("start_date"),
                end_date=key or args.get("end_date"),
                keyword=word,
            )
        ]
    if source == "mood":
        require(args.get("score_min", 0) <= args.get("score_max", 100), "心情分数范围错误")
        if key:
            one = app.mood_service.get_entry(key)
            moods = [one] if one else []
        else:
            moods = app.mood_service.list_entries(
                start_time=format_utc_us(instant(date.fromisoformat(args["start_date"]), "00:00"))
                if "start_date" in args
                else None,
                end_time=format_utc_us(
                    instant(date.fromisoformat(args["end_date"]), "24:00")
                    - timedelta(microseconds=1)
                )
                if "end_date" in args
                else None,
                keyword=word,
                mood_word=args.get("word"),
                factor=args.get("factor"),
            )
        return [
            Row(
                RecordTarget("mood", m.id, local_day(m.occurred_at), f"心情 {m.score} 分"),
                m.occurred_at,
                {
                    "score": m.score,
                    "word": list(m.mood_words),
                    "factor": list(m.factors),
                    "time": parse_utc_us(m.occurred_at).astimezone().isoformat(),
                },
                m.content,
                ref(app, "mood", m.id, m.sync_seq),
            )
            for m in moods
            if in_range(local_day(m.occurred_at), args)
            and args.get("score_min", 0) <= m.score <= args.get("score_max", 100)
        ]
    rows = custom_rows(app, args, key) if source == "custom" else value_rows(app, args)
    return [
        r
        for r in rows
        if (not key or r.target.key == key)
        and in_range(r.target.day, args)
        and (
            not word
            or word in r.text.casefold()
            or contains_text(
                [r.fields["type"], r.fields["fields"]] if source == "custom" else r.fields, word
            )
        )
    ]


def page(items: list[Args], args: Args) -> Args:
    start = args["cursor"]
    segment = items[start : start + args["limit"]]
    end = start + len(segment)
    return {
        "items": segment,
        "total": len(items),
        "truncated": end < len(items),
        "next_cursor": end if end < len(items) else None,
    }


def options(app: AppContainer, args: Args, access: Access) -> Args:
    kind = args["kind"]
    if OPTIONS[kind] not in access.readable():
        raise PermissionError
    items: list[Args] = []
    if kind == "record_types":
        for token, schema in custom_types(app).values():
            items.append(
                {
                    "type_ref": token,
                    "name": schema.name,
                    "description": schema.description,
                    "fields": [asdict(f) for f in schema.fields],
                    "archived": schema.archived,
                    "writable": access.custom in ("direct", "confirm")
                    and schema.source_kind == "manual"
                    and not schema.archived,
                }
            )
    elif kind == "activity_categories":
        cats = app.classification.review.categories(seed_defaults=False)
        names = {c.id: c.name for c in cats}
        items = [
            {
                "category_ref": ref(app, "category", c.id, c.name),
                "name": c.name,
                "enabled": c.enabled,
                "parent": names.get(c.parent_id or ""),
            }
            for c in cats
        ]
    else:
        items = [
            {"kind": "word", "name": w.name, "suggested_score": w.suggested_score}
            for w in app.mood_service.list_words(seed_defaults=False)
        ]
        items.extend(
            {"kind": "factor", "name": f.name}
            for f in app.mood_service.list_factors(seed_defaults=False)
        )
    return page([x for x in items if args["keyword"].casefold() in x["name"].casefold()], args)


def dimension(row: Row, dim: str) -> list[str]:
    if dim == "day":
        return [row.fields.get("day", row.target.day)]
    if dim.startswith("field:"):
        return [str(row.fields["fields"].get(dim[6:], ""))]
    value = row.fields[dim]
    if dim in ("word", "factor"):
        return value or [""]
    return [value]


def aggregate(app: AppContainer, source: str, rows: list[Row], args: Args) -> Args:
    dims: list[str] = args["group_by"]
    groups: dict[tuple[str, ...], list[Row]] = defaultdict(list)
    for row in rows:
        for key in product(*(dimension(row, dim) for dim in dims)):
            groups[key].append(row)
    units: dict[str, str] = {"seconds": "秒", "score": "分"}
    if source == "custom" and "type_ref" in args:
        _, tid = unpack(args["type_ref"], "type")
        units = {f.field_key: f.unit for f in custom_types(app)[tid][1].fields}
    output: list[Args] = []
    for group, group_rows in groups.items():
        # A single activity may straddle two daily windows. Count it once per group.
        values: dict[str, Args] = {}
        for r in group_rows:
            if source == "activity":
                totals = values.setdefault(r.target.key, {"seconds": 0.0})
                totals["seconds"] += r.fields["seconds"]
            else:
                values[r.target.key] = r.fields["fields"] if source == "custom" else r.fields
        stats: Args = {"by": dict(zip(dims, group, strict=True)), "count": len(values)}
        for metric in args["metrics"]:
            if isinstance(metric, str):
                op, _, field = metric.partition("_")
                label = metric
            else:
                op = metric["op"]
                field = metric.get("field", "")
                label = op + "_" + field
            if op == "count":
                continue
            nums: list[float] = [v[field] for v in values.values() if field in v]
            stats[label] = {
                "value": (
                    {
                        "min": min(nums),
                        "max": max(nums),
                        "sum": sum(nums),
                        "avg": sum(nums) / len(nums),
                    }[op]
                    if nums
                    else None
                ),
                "valid": len(nums),
                "missing": len(values) - len(nums),
                "unit": units.get(field, ""),
            }
        output.append(stats)
    result = page(output, args)
    result["groups"] = result.pop("items")
    if source == "activity":
        result["coverage"] = "无活动记录时不能区分空闲、锁屏与未采集。"
    return result


def query(
    app: AppContainer, name: str, args: Args, access: Access
) -> tuple[Args, list[RecordTarget]]:
    if name == "list_options":
        return options(app, args, access), []
    if name == "get_record":
        value = args["ref"]
        kind, key = unpack(value)
        source = SOURCES.get(kind, kind)
        if source not in access.readable() or kind not in NAMES:
            raise PermissionError
        for row in load_rows(app, source, {}, key):
            if row.reference != value:
                continue
            if source == "custom" and access.custom == "read":
                row.fields["writable"] = False
            field = args.get("field")
            text = row.text
            detail = row.item()
            if field:
                data: Args = row.fields.get("fields", row.fields)
                if field in data:
                    require(isinstance(data[field], str), "没有对应的文本字段")
                    text = data[field]
                else:
                    require(field == BODY_FIELDS[kind], "没有对应的文本字段")
                # A field-specific read must not also return the unpaged value or other text.
                detail = {k: detail[k] for k in ("source", "day", "ref")}
                detail["field"] = field
            offset = args["offset"]
            part = text[offset : offset + args["max_chars"]]
            more = offset + len(part) < len(text)
            return {
                **detail,
                "text": part,
                "truncated": more,
                "next_offset": offset + len(part) if more else None,
            }, [row.target]
        raise ConflictError("引用已过期或记录不存在，请重新查询")
    sources: list[str]
    if name == "search_records":
        sources = args.get("sources", access.readable())
        require(
            args.get("keyword") or args.get("start_date") or args.get("end_date"),
            "请指定关键词或日期",
        )
    else:
        sources = [
            {
                "query_mood": "mood",
                "query_activity": "activity",
                "query_custom_records": "custom",
                "query_values_and_commitments": "values",
            }[name]
        ]
    if not set(sources).issubset(access.readable()):
        raise PermissionError
    rows = [row for source in dict.fromkeys(sources) for row in load_rows(app, source, args)]
    if access.custom == "read":
        for row in rows:
            if row.target.source == "custom":
                row.fields["writable"] = False
    rows.sort(
        key=lambda r: (r.target.day, r.stamp, r.target.key), reverse=args.get("order") != "oldest"
    )
    if args.get("metrics"):
        result = aggregate(app, sources[0], rows, args)
        day = args.get("start_date", rows[-1].target.day if rows else "")
        return result, [RecordTarget(sources[0], "", day, NAMES[sources[0]] + "统计")]
    start = args["cursor"]
    shown = rows[start : start + args["limit"]]
    result = page([r.item(args["keyword"]) for r in shown], {**args, "cursor": 0})
    more = start + len(shown) < len(rows)
    result.update(total=len(rows), truncated=more, next_cursor=start + len(shown) if more else None)
    return result, [row.target for row in shown]
