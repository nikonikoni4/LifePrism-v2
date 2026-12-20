from __future__ import annotations

import json
from collections.abc import Iterator
from datetime import datetime
from pathlib import Path
from typing import Any
from unittest.mock import patch

import pytest

from lifeprism.adapters.agent.records import RecordTool, business_tools
from lifeprism.adapters.agent.records.schema import Access
from lifeprism.adapters.agent.records.writes import decide
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.activity.application import Segment
from lifeprism.contexts.activity.domain import Window
from lifeprism.contexts.chat.application import DEFAULT_SESSION, Turn
from lifeprism.contexts.custom_records.domain.model import RecordField, RecordType
from lifeprism.infra.config import Settings
from lifeprism.shared import ConflictError, ExpectedVersion, ValidationError


@pytest.fixture
def app(tmp_path: Path) -> Iterator[AppContainer]:
    with AppContainer.build(Settings.for_testing(tmp_path)) as container:
        yield container


def begin(app: AppContainer, id: str = "t1", retry: str | None = None) -> Turn:
    return app.chat.begin(DEFAULT_SESSION, id, "模拟输入", None, retry)[0]


def call(app: AppContainer, turn: Turn, name: str, /, **args: Any) -> dict[str, Any]:
    tool = RecordTool(app, turn, name, Access.load(app))
    return json.loads(tool.call(args))


def test_read_filters_do_not_seed_and_scope_is_enforced(app: AppContainer) -> None:
    t = begin(app)
    before = app.db.current_sync_seq()
    for kind in ("mood_options", "record_types", "activity_categories"):
        call(app, t, "list_options", kind=kind)
    call(app, t, "search_records", keyword="任意词")
    call(app, t, "query_values_and_commitments")
    assert app.db.current_sync_seq() == before
    assert len(business_tools(app, t)) == 10
    app.preferences.write(
        "chat.record_access",
        Access(
            diary="read", mood="off", activity="off", custom="off", values="off"
        ).model_dump_json(),
    )
    tools = business_tools(app, t)
    assert [x.name for x in tools] == ["search_records", "get_record"]
    assert tools[0].parameters["properties"]["sources"]["items"]["enum"] == ["diary"]
    with pytest.raises(PermissionError):
        call(app, t, "search_records", sources=["mood"], keyword="无效")
    with pytest.raises(PermissionError):
        call(app, t, "write_diary", action="append", date="2026-12-18", content_md="被拒绝")
    with pytest.raises(PermissionError):
        call(app, t, "list_options", kind="record_types")
    assert app.db.current_sync_seq() == before


def test_diary_append_and_unique_replacement(app: AppContainer) -> None:
    t = begin(app)
    day = "2026-12-15"
    args = {"action": "append", "date": day, "content_md": "答辩。答辩。"}
    first = call(app, t, "write_diary", **args)
    assert first == call(app, t, "write_diary", **args)
    found = call(app, t, "search_records", sources=["diary"], start_date=day, end_date=day)
    assert found["items"][0]["ref"] == first["ref"]
    with pytest.raises(ValidationError):
        call(
            app, t, "write_diary", action="edit", ref=first["ref"], old_text="答辩", new_text="分享"
        )
    second = call(app, t, "write_diary", action="append", date=day, content_md="最后一段")
    with pytest.raises(ConflictError):
        call(
            app,
            t,
            "write_diary",
            action="edit",
            ref=first["ref"],
            old_text="答辩。答辩。",
            new_text="新",
        )
    edited = call(
        app, t, "write_diary", action="edit", ref=second["ref"], old_text="一段", new_text="一天"
    )
    detail = call(app, t, "get_record", ref=edited["ref"], max_chars=3)
    assert detail["truncated"]
    assert detail["text"] == "答辩。"
    assert detail["next_offset"] == 3
    assert "最后一天" not in str(detail)
    assert call(app, t, "get_record", ref=edited["ref"], field="content_md")["text"].endswith(
        "最后一天"
    )
    assert call(app, t, "get_record", ref=edited["ref"], offset=3)["text"] == "答辩。\n\n最后一天"
    assert app.record_actions.enrich(t).actions[-1].targets[0].key == day


def test_diary_rejects_overlapping_matches(app: AppContainer) -> None:
    t = begin(app)
    row = call(app, t, "write_diary", action="append", date="2026-12-17", content_md="哈哈哈")
    with pytest.raises(ValidationError):
        call(app, t, "write_diary", action="edit", ref=row["ref"], old_text="哈哈", new_text="笑")


def test_mood_retry_and_complete_range(app: AppContainer) -> None:
    t = begin(app)
    m = call(app, t, "write_mood", action="create", score=82, mood_words=["轻松"], content="今天")
    app.chat.finish(DEFAULT_SESSION, t.run_id, "failed")
    t = begin(app, "t2", "t1")
    assert m == call(
        app, t, "write_mood", action="create", score=82, mood_words=["轻松"], content="今天"
    )
    assert len(app.mood_service.list_entries()) == 1
    call(app, t, "write_mood", action="update", ref=m["ref"], patch={"score": 68})
    call(app, t, "write_mood", action="create", score=12)
    assert call(app, t, "query_mood", word="轻松", score_min=65)["items"][0]["snippet"] == "今天"
    result = call(app, t, "query_mood", metrics=["count", "avg_score"], limit=1)
    assert result["groups"][0]["avg_score"]["value"] == 40
    assert result["groups"][0]["count"] == 2
    with pytest.raises(ValidationError):
        call(app, t, "write_mood", action="update", patch={"score": 70})
    with pytest.raises(ValidationError):
        call(app, t, "write_mood", action="create", score=110)
    with pytest.raises(ValidationError):
        call(app, t, "write_mood", action="update", ref=m["ref"], patch={"delete": True})
    with pytest.raises(ValidationError):
        call(app, t, "write_diary", action="edit", ref=m["ref"], old_text="a", new_text="b")
    assert len(app.mood_service.list_entries()) == 2


def test_custom_record_and_stats(app: AppContainer) -> None:
    t = begin(app)
    app.records_service.save_type(
        "reading",
        RecordType(
            "阅读",
            "",
            "Book",
            "#123456",
            "manual",
            False,
            0,
            (
                RecordField("book", "书名", "text", "", True, False),
                RecordField("occurred_at", "时代", "text", "", True, False),
                RecordField("pages", "页数", "integer", "页", True, True),
            ),
        ),
        ExpectedVersion.absent(app.instance_id),
    )
    typ = call(app, t, "list_options", kind="record_types", keyword="阅读")["items"][0]["type_ref"]
    new = call(
        app,
        t,
        "write_custom_record",
        action="create",
        type_ref=typ,
        fields={"book": "活着", "pages": 35},
        content_md="一段感受",
    )
    update = call(
        app,
        t,
        "write_custom_record",
        action="update",
        ref=new["ref"],
        patch={"fields": {"pages": 53}},
    )
    row = call(app, t, "get_record", ref=update["ref"])
    assert row["fields"] == {"book": "活着", "pages": 53}
    assert row["text"] == "一段感受"
    book = call(app, t, "get_record", ref=update["ref"], field="book", max_chars=1)
    assert book["text"] == "活"
    assert book["truncated"]
    assert "活着" not in str(book)
    assert "一段感受" not in str(book)
    with pytest.raises(ConflictError):
        call(
            app,
            t,
            "write_custom_record",
            action="update",
            ref=new["ref"],
            patch={"fields": {"pages": 40}},
        )
    call(app, t, "write_custom_record", action="create", type_ref=typ, fields={"book": "活着"})
    stats = call(
        app,
        t,
        "query_custom_records",
        type_ref=typ,
        metrics=[{"op": "sum", "field": "pages"}],
        group_by=["field:book"],
        limit=1,
    )
    assert stats["groups"][0]["sum_pages"] == {"value": 53, "unit": "页", "valid": 1, "missing": 1}
    assert (
        call(
            app,
            t,
            "query_custom_records",
            type_ref=typ,
            filters=[{"field": "pages", "op": "gte", "value": 50}],
        )["total"]
        == 1
    )
    assert call(app, t, "search_records", keyword="活着", limit=1)["next_cursor"] == 1
    assert not call(app, t, "search_records", keyword="type_ref")["items"]
    app.preferences.write("chat.record_access", Access(custom="confirm").model_dump_json())
    call(
        app, t, "write_custom_record", action="create", type_ref=typ, fields={"occurred_at": "明朝"}
    )
    assert "时代  明朝" in app.record_actions.enrich(t).actions[-1].preview
    app.preferences.write("chat.record_access", Access(custom="read").model_dump_json())
    assert not call(app, t, "list_options", kind="record_types", keyword="阅读")["items"][0][
        "writable"
    ]
    assert not call(app, t, "get_record", ref=update["ref"])["writable"]


def test_activity_midnight_and_values_read_only(app: AppContainer) -> None:
    t = begin(app)
    start = datetime.fromisoformat("2026-12-17T23:30:00").astimezone()
    end = datetime.fromisoformat("2026-12-18T01:30:00").astimezone()
    app.activity_repository.save(Segment("sample", Window("app", "答辩"), start, end))
    totals = call(
        app,
        t,
        "query_activity",
        start_date="2026-12-17",
        end_date="2026-12-17",
        start_time="23:45",
        end_time="01:00",
        group_by=["day"],
        metrics=["sum_seconds"],
    )
    assert totals["groups"][0]["sum_seconds"]["value"] == 4500
    assert "答辩" not in str(totals)
    value = app.values_service.create_value(keyword="测试价值", essence="慢下来")
    app.values_service.create_scenario(
        value_id=value.id, kind="role", context="老师", commitment="倾听"
    )
    app.commitment_service.create_commitment(content="每天散步", value_label="测试价值")
    seq = app.db.current_sync_seq()
    result = call(app, t, "query_values_and_commitments", value_label="测试价值")
    assert result["total"] == 2
    assert "倾听" in str(result)
    assert (
        call(app, t, "query_values_and_commitments", scope="commitments", status="active")["total"]
        == 1
    )
    assert app.db.current_sync_seq() == seq


def test_approval_is_bound_to_version_and_permission(app: AppContainer) -> None:
    t = begin(app)
    app.preferences.write("chat.record_access", Access(mood="confirm").model_dump_json())
    assert call(app, t, "write_mood", action="create", score=64)["status"] == "pending"
    assert not app.mood_service.list_entries()
    key = app.record_actions.enrich(t).actions[0].id
    t = app.chat.finish(DEFAULT_SESSION, t.run_id, "completed", answer="请确认")
    app.preferences.write("chat.record_access", Access(mood="off").model_dump_json())
    with pytest.raises(ConflictError):
        decide(app, t, key, True)
    app.preferences.write("chat.record_access", Access(mood="confirm").model_dump_json())
    assert decide(app, t, key, True).actions[0].status == "saved"
    assert decide(app, t, key, True).actions[0].status == "saved"
    assert len(app.mood_service.list_entries()) == 1
    t = begin(app, "t2")
    entry = call(app, t, "query_mood")["items"][0]
    call(app, t, "write_mood", action="update", ref=entry["ref"], patch={"score": 44})
    key = app.record_actions.enrich(t).actions[-1].id
    app.mood_service.update_entry(app.mood_service.list_entries()[0].id, score=57)
    assert decide(app, t, key, True).actions[-1].status == "conflict"
    assert app.mood_service.list_entries()[0].score == 57


def test_delayed_tool_after_cancellation_does_not_write(app: AppContainer) -> None:
    t = begin(app)
    app.chat.finish(DEFAULT_SESSION, t.run_id, "cancelled")
    with pytest.raises(ConflictError):
        call(app, t, "write_mood", action="create", score=89)
    assert not app.mood_service.list_entries()


def test_decision_keeps_time_of_original_request_and_cancellation(app: AppContainer) -> None:
    t = begin(app)
    app.preferences.write("chat.record_access", Access(mood="confirm").model_dump_json())
    before = datetime.fromisoformat("2026-10-07T12:00:00+00:00")
    with patch.object(app.db.clock, "now_utc", return_value=before):
        result = call(app, t, "write_mood", action="create", score=42)
        assert result == call(app, t, "write_mood", action="create", score=42)
        call(app, t, "write_mood", action="create", score=60)
    t = app.chat.finish(DEFAULT_SESSION, t.run_id, "completed", answer="请确认")
    first, second = app.record_actions.enrich(t).actions
    assert result["action_id"] == first.id
    assert decide(app, t, first.id, True).actions[0].status == "saved"
    assert decide(app, t, second.id, False).actions[1].status == "cancelled"
    assert decide(app, t, second.id, True).actions[1].status == "cancelled"
    [saved] = app.mood_service.list_entries()
    assert datetime.fromisoformat(saved.occurred_at) == before


def test_activity_detail_returns_whole_record_across_midnight(app: AppContainer) -> None:
    t = begin(app)
    start = datetime.fromisoformat("2026-12-17T23:30:00").astimezone()
    end = datetime.fromisoformat("2026-12-18T01:30:00").astimezone()
    app.activity_repository.save(Segment("late", Window("Reader", "晚间阅读"), start, end))
    result = call(app, t, "query_activity", start_date="2026-12-18", end_date="2026-12-18")
    assert result["items"][0]["seconds"] == 5400
    assert call(app, t, "get_record", ref=result["items"][0]["ref"])["seconds"] == 7200


def test_turn_cannot_gain_access_while_model_is_responding(app: AppContainer) -> None:
    t = begin(app)
    app.mood_service.create_entry(score=82, content="未授权的本轮搜索")
    initial = Access(mood="off", diary="confirm")
    app.preferences.write("chat.record_access", initial.model_dump_json())
    search = RecordTool(app, t, "search_records", initial)
    diary = RecordTool(app, t, "write_diary", initial)
    app.preferences.write("chat.record_access", Access().model_dump_json())
    assert json.loads(search.call({"keyword": "本轮搜索"}))["total"] == 0
    with pytest.raises(PermissionError):
        search.call({"keyword": "本轮搜索", "sources": ["mood"]})
    args = {"action": "append", "date": "2026-12-18", "content_md": "待确认"}
    assert json.loads(diary.call(args))["status"] == "pending"
    assert not app.diary_service.get_diary("2026-12-18")
    app.preferences.write("chat.record_access", Access(diary="off").model_dump_json())
    with pytest.raises(PermissionError):
        diary.call(args)


def test_diary_edit_is_local_and_blank_search_does_not_return_history(app: AppContainer) -> None:
    t = begin(app)
    day = "2026-12-19"
    text = "第一段\n第二段"
    saved = call(app, t, "write_diary", action="append", date=day, content_md=text)
    with pytest.raises(ValidationError):
        call(app, t, "write_diary", action="edit", ref=saved["ref"], old_text=text, new_text="替换")
    assert call(app, t, "get_record", ref=saved["ref"])["text"] == text
    with pytest.raises(ValidationError):
        call(app, t, "search_records", keyword="   ")


def test_mood_confirmation_validates_and_normalizes_before_preview(app: AppContainer) -> None:
    t = begin(app)
    saved = call(app, t, "write_mood", action="create", score=82, mood_words=["平静"])
    app.preferences.write("chat.record_access", Access(mood="confirm").model_dump_json())
    with pytest.raises(ValidationError):
        call(app, t, "write_mood", action="create", score=73, factors=["   "])
    result = call(
        app,
        t,
        "write_mood",
        action="update",
        ref=saved["ref"],
        patch={"mood_words": [" 平静 ", "平静"]},
    )
    assert result["status"] == "unchanged"
    assert not any(a.status == "pending" for a in app.record_actions.enrich(t).actions)
    assert len(app.mood_service.list_entries()) == 1


def test_activity_title_filter_is_independent_of_app_name(app: AppContainer) -> None:
    t = begin(app)
    start = datetime.fromisoformat("2026-12-17T13:00:00").astimezone()
    end = datetime.fromisoformat("2026-12-17T14:00:00").astimezone()
    app.activity_repository.save(Segment("one", Window("Reader", "Book"), start, end))
    args = {"start_date": "2026-12-17", "end_date": "2026-12-17"}
    assert call(app, t, "query_activity", **args, title="reader")["total"] == 0
    filtered = call(app, t, "query_activity", **args, app="Reader", title="booK")
    assert filtered["items"][0]["seconds"] == 3600


def test_transcript_is_not_a_record_source_or_an_editable_field(app: AppContainer) -> None:
    t = begin(app)
    app.records_service.types()
    typ = call(app, t, "list_options", kind="record_types")["items"][0]["type_ref"]
    saved = call(
        app, t, "write_custom_record", action="create", type_ref=typ, content_md="手动输入"
    )
    key = app.records_service.entries(1, 0)[0].pk
    media = app.media_service
    audio = media.attach_bytes(
        owner_type="custom_record",
        owner_id=key,
        data=b"synthetic",
        media_kind="audio",
        ext="m4a",
        mime_type="audio/mp4",
    )
    before = media.update_transcript(audio.id, "仅附件可见")
    assert not call(app, t, "search_records", keyword="仅附件可见")["items"]
    assert "仅附件可见" not in str(call(app, t, "get_record", ref=saved["ref"]))
    with pytest.raises(ValidationError):
        call(app, t, "search_records", sources=["transcript"], keyword="仅附件可见")
    with pytest.raises(ValidationError):
        call(
            app,
            t,
            "write_custom_record",
            action="update",
            ref=saved["ref"],
            patch={"transcripts": {audio.id: "尝试修改"}},
        )
    call(
        app,
        t,
        "write_custom_record",
        action="update",
        ref=saved["ref"],
        patch={"content_md": "更新正文"},
    )
    assert media.list_for_owner("custom_record", key) == [before]
