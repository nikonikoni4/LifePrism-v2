# ruff: noqa: RUF001
"""Commit a single version-bound business operation with its local receipt."""

from __future__ import annotations

import json
from dataclasses import dataclass, replace
from datetime import datetime
from typing import Any, cast

from lifeprism.adapters.agent.records.queries import check_ref, local_day, ref, require, unpack
from lifeprism.adapters.agent.records.schema import TOOLS, Access, Args
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.chat.application import RecordTarget, Turn
from lifeprism.contexts.custom_records.domain.model import Entry, RecordType, decode
from lifeprism.shared import (
    ConflictError,
    ExpectedVersion,
    ValidationError,
    format_utc_us,
    new_uuid7,
    normalize_utc_us,
    parse_local_date,
    sha256_text,
)


def dump(value: Any) -> str:
    return json.dumps(
        value, ensure_ascii=False, separators=(",", ":"), sort_keys=True, allow_nan=False
    )


@dataclass
class Change:
    target: RecordTarget
    token: str
    baseline: str
    preview: str
    unchanged: bool = False


def diary(app: AppContainer, args: Args, save: bool) -> Change:
    edit = args["action"] == "edit"
    day = unpack(args["ref"], "diary")[1] if edit else parse_local_date(args["date"])
    svc = app.diary_service
    snapshot = svc.get_diary_snapshot(day)
    baseline = ref(app, "diary", day, snapshot.sync_seq)
    if snapshot.resource_state == "deleted" or svc.list_conflicts(
        diary_date=day, unresolved_only=True
    ):
        raise ConflictError("当天日记已删除或存在冲突，请先在日记页面核对")
    current = snapshot.entry.content_md if snapshot.entry else ""
    if edit:
        check_ref(baseline, args["ref"])
        old, new = args["old_text"], args["new_text"]
        require(old.strip() != current.strip(), "只能更正日记中的局部片段，请勿替换整篇日记")
        require(
            old.strip()
            and new.strip()
            and old in current
            and current.find(old) == current.rfind(old),
            "请提供唯一匹配的原文和非空新文",
        )
        text = current.replace(old, new, 1)
        preview = f"{day} · 替换日记片段\n{old} → {new}"
    else:
        text = (current + "\n\n" if current else "") + args["content_md"]
        preview = f"{day} · 追加日记\n{args['content_md']}"
    seq = snapshot.sync_seq
    if save and current != text:
        seq = svc.save_diary(
            day, text, expected=snapshot.to_expected_version(), defer_drain=True
        ).entry.sync_seq
    return Change(
        RecordTarget("diary", day, day, "日记"),
        ref(app, "diary", day, seq),
        baseline,
        preview,
        text == current,
    )


LABELS = {
    "occurred_at": "时间",
    "content_md": "正文",
    "score": "分数",
    "mood_words": "心情词",
    "factors": "因素",
    "content": "备注",
}


def display(value: Any, *, timestamp: bool) -> str:
    if timestamp:
        return (
            datetime.fromisoformat(normalize_utc_us(value)).astimezone().strftime("%Y-%m-%d %H:%M")
        )
    if isinstance(value, list):
        return "、".join(cast(list[str], value)) or "无"
    return str(value) if value != "" else "空"


def describe(patch: Args, old: Args, labels: dict[str, str] | None = None) -> str:
    lines: list[str] = []
    for key, value in patch.items():
        timestamp = labels is None and key == "occurred_at"
        before = f"{display(old[key], timestamp=timestamp)} → " if key in old else ""
        label = (labels if labels is not None else LABELS).get(key, key)
        lines.append(f"{label}  {before}{display(value, timestamp=timestamp)}")
    return "\n".join(lines)


def mood(app: AppContainer, args: Args, save: bool) -> Change:
    svc = app.mood_service
    update = args["action"] == "update"
    patch: Args = args["patch"] if update else {k: v for k, v in args.items() if k != "action"}
    old: Args = {}
    baseline = ""
    if update:
        _, key = unpack(args["ref"], "mood")
        entry = svc.get_entry(key)
        if entry is None:
            raise ConflictError("心情记录不存在")
        baseline = ref(app, "mood", key, entry.sync_seq)
        check_ref(baseline, args["ref"])
        old = {
            "score": entry.score,
            "mood_words": list(entry.mood_words),
            "factors": list(entry.factors),
            "content": entry.content,
            "occurred_at": entry.occurred_at,
        }
    else:
        key = ""
    same = all(old.get(k) == v for k, v in patch.items())
    stamp = normalize_utc_us(
        patch.get("occurred_at", old.get("occurred_at", format_utc_us(app.db.clock.now_utc())))
    )
    token = baseline
    if save and not same:
        entry = svc.update_entry(key, **patch) if update else svc.create_entry(**patch)
        key = entry.id
        stamp = entry.occurred_at
        token = ref(app, "mood", key, entry.sync_seq)
    return Change(
        RecordTarget(
            "mood", key, local_day(stamp), f"心情 {patch.get('score', old.get('score'))} 分"
        ),
        token,
        baseline,
        describe(patch, old),
        same,
    )


def custom(app: AppContainer, args: Args, save: bool) -> Change:
    svc = app.records_service
    previous: Entry | None = None
    baseline = ""
    expected = ExpectedVersion.absent(app.instance_id)
    if args["action"] == "update":
        _, key = unpack(args["ref"], "custom")
        row = svc.lookup("custom_records", key)
        if not row:
            raise ConflictError("记录不存在")
        item = decode(row)
        if not isinstance(item, Entry) or item.source_kind != "manual":
            raise PermissionError
        previous = item
        type_id = item.type_id
        baseline = ref(app, "custom", key, row.sync_seq)
        check_ref(baseline, args["ref"])
        expected = ExpectedVersion.active(app.instance_id, row.sync_seq)
        patch: Args = args["patch"]
    else:
        key = new_uuid7()
        _, type_id = unpack(args["type_ref"], "type")
        patch = {k: v for k, v in args.items() if k not in ("action", "type_ref")}
    schema_row = svc.lookup("custom_record_types", type_id)
    if not schema_row:
        raise ConflictError("记录类型不存在，请重新查询")
    schema = decode(schema_row)
    if not isinstance(schema, RecordType) or schema.source_kind != "manual":
        raise PermissionError
    type_ref = ref(app, "type", type_id, schema_row.sync_seq)
    if not previous:
        check_ref(type_ref, args["type_ref"])
        require(not schema.archived, "记录类型已归档")
    old_fields = dict(previous.fields) if previous else {}
    merged = {**old_fields, **patch.get("fields", {})}
    stamp = normalize_utc_us(
        patch.get(
            "occurred_at",
            previous.occurred_at if previous else format_utc_us(app.db.clock.now_utc()),
        )
    )
    content = patch.get("content_md", previous.content_md if previous else "")
    changed = Entry(
        type_id,
        "manual",
        stamp,
        content,
        previous.value_snapshot if previous else "",
        tuple(merged.items()),
    )
    changed.validate_fields(schema, previous)
    require(merged or content.strip() or previous, "请填写正文或字段")
    token = baseline
    if save and changed != previous:
        saved = svc.save_entry(key, changed, expected, [], {}, None)
        token = ref(app, "custom", key, saved.sync_seq)
    labels = {f.field_key: f.display_name for f in schema.fields}
    old = (
        {"content_md": previous.content_md, "occurred_at": previous.occurred_at} if previous else {}
    )
    info = describe({k: v for k, v in patch.items() if k != "fields"}, old)
    values = describe(patch.get("fields", {}), old_fields, labels)
    preview = "\n".join(v for v in (schema.name, info, values) if v)
    return Change(
        RecordTarget("custom", key, local_day(stamp), schema.name, type_id),
        token,
        baseline + type_ref,
        preview,
        changed == previous,
    )


WRITERS = {"write_diary": diary, "write_mood": mood, "write_custom_record": custom}


def receipt(change: Change) -> Args:
    return {
        "status": "unchanged" if change.unchanged else "saved",
        "ref": change.token,
        "day": change.target.day,
    }


def drain(app: AppContainer, change: Change) -> None:
    if change.target.source == "diary" and not change.unchanged and app.diary_mirror:
        app.diary_mirror.drain_date(change.target.day)


def pending_receipt(key: str) -> Args:
    return {"status": "pending", "action_id": key, "instruction": "等待用户点击确认，尚未保存。"}


def write(app: AppContainer, turn: Turn, name: str, args: Args, access: Access) -> Args:
    store = app.record_actions
    fingerprint = sha256_text(name + dump(args))
    with app.db.transaction():
        store.require_running(turn)
        mode = access.recheck(app).mode(TOOLS[name].source)
        if mode not in ("direct", "confirm"):
            raise PermissionError
        prior = store.lookup(turn, fingerprint=fingerprint)
        if prior:
            return json.loads(prior.result) if prior.result else pending_receipt(prior.id)
        # Bind an implicit "now" before showing a preview, without changing the retry key.
        if mode == "confirm" and args["action"] == "create" and "occurred_at" not in args:
            args = {**args, "occurred_at": format_utc_us(app.db.clock.now_utc())}
        # Evaluate the same changes without writing when the user needs to approve.
        change = WRITERS[name](app, args, mode == "direct")
        if mode == "confirm" and not change.unchanged:
            key = store.add(
                turn,
                name,
                "pending",
                [],
                fingerprint=fingerprint,
                pending=dump(
                    {"args": args, "baseline": change.baseline, "preview": change.preview}
                ),
            )
            return pending_receipt(key)
        result = receipt(change)
        store.add(
            turn,
            name,
            result["status"],
            [change.target],
            fingerprint=fingerprint,
            result=dump(result),
        )
    drain(app, change)
    return result


def decide(app: AppContainer, turn: Turn, key: str, approve: bool) -> Turn:
    store = app.record_actions
    change: Change | None = None
    with app.db.transaction():
        found = store.lookup(turn, key=key)
        if not found:
            raise ValidationError("找不到待确认操作")
        if found.pending and found.status == "pending":
            if not approve:
                store.resolve(key, "cancelled", [], dump({"status": "cancelled", "action_id": key}))
            else:
                if Access.load(app).mode(TOOLS[found.name].source) not in ("confirm", "direct"):
                    raise ConflictError("当前模块未开放写入")
                pending = json.loads(found.pending)
                writer = WRITERS[found.name]
                try:
                    prepared = writer(app, pending["args"], False)
                    check_ref(prepared.baseline, pending["baseline"])
                    change = writer(app, pending["args"], True)
                except (ConflictError, PermissionError, ValidationError, ValueError):
                    store.resolve(
                        key, "conflict", [], dump({"status": "conflict", "action_id": key})
                    )
                else:
                    result = {**receipt(change), "action_id": key}
                    store.resolve(key, result["status"], [change.target], dump(result))
    if change:
        drain(app, change)
    return store.enrich(replace(turn, actions=[]))
