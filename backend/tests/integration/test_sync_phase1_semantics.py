from __future__ import annotations

from dataclasses import replace
from datetime import UTC, datetime, timedelta
from pathlib import Path

import pytest

from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.activity.application import Segment, Window
from lifeprism.contexts.activity.domain.classification import Label
from lifeprism.contexts.activity.infra.classification import ClassificationRepository
from lifeprism.contexts.activity.infra.review import ActivityReview
from lifeprism.contexts.custom_records.domain.model import Entry, RecordField, RecordType
from lifeprism.contexts.custom_records.infra.sqlite import (
    backfill_accepted_mobile_type_creations,
    record_mobile_type_creation,
)
from lifeprism.contexts.sync.domain import SYNC_PROTOCOL_VERSION, SyncChangesBatch
from lifeprism.contexts.sync.infra import SqliteSyncStore
from lifeprism.infra.config import Settings
from lifeprism.shared import (
    ExpectedVersion,
    InstanceId,
    MobileTypeCreationProof,
    RecordTypeDependencyHint,
    Sha256Hex,
    SyncApplyContext,
    SyncRow,
    UtcTimestamp,
    ValidationError,
    compute_mobile_type_creation_digest,
    format_utc_us,
)


class _MutableClock:
    def __init__(self, start: datetime | None = None) -> None:
        self._now = start or datetime(2026, 12, 30, 8, 0, 0, tzinfo=UTC)

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int = 1) -> None:
        self._now += timedelta(seconds=seconds)


def test_local_write_clears_received_from_peer_on_activity_categories_and_labels(
    tmp_path: Path,
) -> None:
    """Phase 1 §5.1: editing/removing categories or correcting labels clears received_from_peer."""
    clk = _MutableClock()
    s3_channel = InstanceId("s3:vault-1")
    old_win = InstanceId("win#old000000001")

    with AppContainer.build(
        Settings.for_testing(tmp_path / "win"), clock=clk, enable_diary_mirror=False
    ) as app:
        ts = format_utc_us(clk.now_utc())
        # Restore a category, child subcategory, activity, and label via windows_primary channel.
        act_id = "01950000-0000-7000-8000-00000000a001"
        restore_ctx = SyncApplyContext(
            peer_instance_id=old_win,
            trusted_role="windows_primary",
            channel_peer_id=s3_channel,
            source_scope="s3:vault-1",
            source_actor_id="slot:win-old",
            restore_mode=True,
        )
        batch = SyncChangesBatch(
            from_instance_id=old_win,
            max_seq=4,
            tables={
                "activity_categories": (
                    SyncRow(
                        table="activity_categories",
                        pk="cat-work",
                        payload={"parent_id": None, "name": "工作", "color": "#5B8FF9"},
                        created_at=ts,
                        updated_at=ts,
                        updated_by=old_win,
                        sync_seq=1,
                    ),
                    SyncRow(
                        table="activity_categories",
                        pk="cat-study",
                        payload={"parent_id": None, "name": "学习", "color": "#5AD8A6"},
                        created_at=ts,
                        updated_at=ts,
                        updated_by=old_win,
                        sync_seq=2,
                    ),
                ),
                "window_activity": (
                    SyncRow(
                        table="window_activity",
                        pk=act_id,
                        payload={
                            "app": "Code.exe",
                            "title": "main.py",
                            "started_at": "2026-12-30T07:00:00.000000Z",
                            "ended_at": "2026-12-30T07:30:00.000000Z",
                        },
                        created_at=ts,
                        updated_at=ts,
                        updated_by=old_win,
                        sync_seq=3,
                    ),
                ),
                "activity_labels": (
                    SyncRow(
                        table="activity_labels",
                        pk=act_id,
                        payload={
                            "category_id": "cat-work",
                            "subcategory_id": None,
                            "source": "model",
                        },
                        created_at=ts,
                        updated_at=ts,
                        updated_by=old_win,
                        sync_seq=4,
                    ),
                ),
            },
        )
        res = app.sync_store.apply_batch(batch, apply_context=restore_ctx)
        assert res.mutated == 4

        # Verify restored rows have received_from_peer == s3:vault-1 and ZERO activity_queue rows.
        with app.db.read() as conn:
            assert conn.execute("SELECT COUNT(*) FROM activity_queue").fetchone()[0] == 0
            assert conn.execute(
                "SELECT received_from_peer FROM activity_categories WHERE id='cat-work'"
            ).fetchone()[0] == str(s3_channel)
            assert conn.execute(
                "SELECT received_from_peer FROM activity_labels WHERE id=?", (act_id,)
            ).fetchone()[0] == str(s3_channel)

        clk.advance(5)
        cls_repo = ClassificationRepository(app.db)
        review = ActivityReview(cls_repo)

        # 1. Local save_category clears received_from_peer -> visible to s3_channel extraction!
        review.save_category("cat-work", None, "深度工作", "#5B8FF9", True)
        # 2. Local correct (_assign) clears received_from_peer!
        cls_repo.correct(act_id, Label("cat-study", None))
        # 3. Local remove_category clears received_from_peer on both tombstoned category and reassigned labels!
        clk.advance(5)
        review.remove_category("cat-study", Label("cat-work", None))

        with app.db.read() as conn:
            for cid in ("cat-work", "cat-study"):
                assert (
                    conn.execute(
                        "SELECT received_from_peer FROM activity_categories WHERE id=?", (cid,)
                    ).fetchone()[0]
                    is None
                )
            assert (
                conn.execute(
                    "SELECT received_from_peer FROM activity_labels WHERE id=?", (act_id,)
                ).fetchone()[0]
                is None
            )

        # Must be emitted back toward s3_channel (NOT suppressed as echo!).
        page = app.sync_store.get_changes_page(0, s3_channel)
        assert {r.pk for r in page.batch.rows_for("activity_categories")} == {
            "cat-work",
            "cat-study",
        }
        assert [r.pk for r in page.batch.rows_for("activity_labels")] == [act_id]


def test_mobile_creation_candidate_stream_monotonic_pagination_and_strict_proofs(
    tmp_path: Path,
) -> None:
    """Phase 1 §5.2 & §5.3: independent mobile_type_creations stream prevents max_seq regression."""
    clk = _MutableClock()
    with (
        AppContainer.build(
            Settings.for_testing(tmp_path / "mobile"),
            clock=clk,
            enable_diary_mirror=False,
            local_sync_role="mobile_client",
        ) as mobile,
        AppContainer.build(
            Settings.for_testing(tmp_path / "win"),
            clock=clk,
            enable_diary_mirror=False,
            local_sync_role="windows_primary",
        ) as win,
    ):
        assert win.sync_engine.hello().protocol_version == SYNC_PROTOCOL_VERSION == 3

        # Mobile creates a UUIDv7 type at seq 5 (after some earlier writes) and records creation proof.
        for i in range(4):
            clk.advance(1)
            mobile.diary_service.save_diary(
                f"2026-12-0{i + 1}",
                f"day {i}",
                expected=ExpectedVersion.absent(mobile.instance_id),
            )
        clk.advance(1)
        type_pk = "01950000-0000-7000-8000-00000000b101"
        t_item = RecordType(
            "咖啡品鉴",
            "记录手冲",
            "Coffee",
            "#a16b44",
            "manual",
            False,
            1,
            (RecordField("bean", "豆子", "text", "", True, True),),
        )
        ts_create = format_utc_us(clk.now_utc())
        with mobile.db.transaction() as conn:
            orig_seq = mobile.db.next_sync_seq()
            assert orig_seq == 5
            orig_row = SyncRow(
                table="custom_record_types",
                pk=type_pk,
                payload=t_item.payload(),
                created_at=ts_create,
                updated_at=ts_create,
                updated_by=mobile.instance_id,
                sync_seq=orig_seq,
            )
            conn.execute(
                """INSERT INTO custom_record_types
                   (id, name, description, icon, color, source_kind, archived, sort_order, fields_json,
                    created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq)
                   VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, ?)""",
                (
                    orig_row.pk,
                    orig_row.payload["name"],
                    orig_row.payload["description"],
                    orig_row.payload["icon"],
                    orig_row.payload["color"],
                    orig_row.payload["source_kind"],
                    orig_row.payload["archived"],
                    orig_row.payload["sort_order"],
                    orig_row.payload["fields_json"],
                    str(orig_row.created_at),
                    str(orig_row.updated_at),
                    str(orig_row.updated_by),
                    orig_seq,
                ),
            )
            proof = record_mobile_type_creation(conn, orig_row)

        # Simulate Windows later modifying that type and syncing it back to mobile at seq ~40.
        for i in range(30):
            clk.advance(1)
            mobile.mood_service.create_entry(score=70, content=f"m{i}")

        clk.advance(10)
        win_ts = format_utc_us(clk.now_utc())
        win_edited_type = SyncRow(
            table="custom_record_types",
            pk=type_pk,
            payload=replace(
                t_item,
                name="精品咖啡品鉴",
                fields=(
                    *t_item.fields,
                    RecordField("roaster", "烘焙商", "text", "", True, False),
                ),
            ).payload(),
            created_at=ts_create,
            updated_at=win_ts,
            updated_by=win.instance_id,
            sync_seq=1,
        )
        pull_ctx = SyncApplyContext.for_lan_pull(
            peer_instance_id=win.instance_id,
            trusted_role="windows_primary",
        )
        res_pull = mobile.sync_store.apply_batch(
            SyncChangesBatch(
                from_instance_id=win.instance_id,
                max_seq=1,
                tables={"custom_record_types": (win_edited_type,)},
            ),
            apply_context=pull_ctx,
        )
        assert res_pull.mutated == 1
        assert mobile.sync_store.current_sync_seq() >= 36

        # 1. Extracting from seq 30 as mobile_client MUST NOT re-emit the Windows-modified row or regress max_seq!
        page_after_30 = mobile.sync_store.get_changes_page(
            30, InstanceId("s3:vault-1"), publish_role="mobile_client"
        )
        assert page_after_30.batch.rows_for("custom_record_types") == ()
        assert page_after_30.batch.creation_proofs == ()
        assert page_after_30.batch.max_seq == mobile.sync_store.current_sync_seq()

        # 2. Extracting from seq 0 as mobile_client yields the immutable original creation row at seq 5 + proof!
        page_from_0 = mobile.sync_store.get_changes_page(
            0, InstanceId("s3:vault-1"), publish_role="mobile_client"
        )
        emitted_types = page_from_0.batch.rows_for("custom_record_types")
        assert len(emitted_types) == 1
        assert emitted_types[0].sync_seq == 5
        assert emitted_types[0].payload["name"] == "咖啡品鉴"
        assert page_from_0.batch.creation_proofs == (proof,)

        # 3. Windows accepts initial mobile creation, then Windows edits it, then exact mobile replay is mutated=0!
        win_apply_1 = win.sync_store.apply_batch(
            SyncChangesBatch(
                from_instance_id=mobile.instance_id,
                max_seq=5,
                tables={"custom_record_types": (emitted_types[0],)},
                creation_proofs=(proof,),
            )
        )
        assert win_apply_1.mutated == 1
        stored_win = win.records_service.lookup("custom_record_types", type_pk)
        assert stored_win is not None
        win.records_service.save_type(
            type_pk,
            replace(t_item, name="Windows改名"),
            ExpectedVersion.active(win.instance_id, stored_win.sync_seq),
        )
        # Exact original creation replay -> idempotent mutated == 0 (pre-LWW)!
        replay_ok = win.sync_store.apply_batch(
            SyncChangesBatch(
                from_instance_id=mobile.instance_id,
                max_seq=6,
                tables={"custom_record_types": (emitted_types[0],)},
                creation_proofs=(proof,),
            )
        )
        assert replay_ok.mutated == 0
        assert win.records_service.lookup("custom_record_types", type_pk) is not None
        assert (
            win.records_service.lookup("custom_record_types", type_pk).payload["name"]  # type: ignore[union-attr]
            == "Windows改名"
        )

        # Tampered updated_at or tampered payload on replay -> rejected with WINDOWS_ONLY_TABLE!
        tampered = replace(emitted_types[0], updated_at=UtcTimestamp("2099-01-01T00:00:00.000000Z"))
        with pytest.raises(ValidationError) as exc_info:
            win.sync_store.apply_batch(
                SyncChangesBatch(
                    from_instance_id=mobile.instance_id,
                    max_seq=7,
                    tables={"custom_record_types": (tampered,)},
                    creation_proofs=(MobileTypeCreationProof.for_row(tampered),),
                )
            )
        assert exc_info.value.code == "WINDOWS_ONLY_TABLE"


def test_unverified_legacy_type_creation_quarantines_without_blocking_batch(tmp_path: Path) -> None:
    """Codex Round 2 micro-fix: valid proof colliding with unregistered local type quarantines cleanly."""
    clk = _MutableClock()
    peer = InstanceId("ios#legacy000001")
    with AppContainer.build(
        Settings.for_testing(tmp_path / "win"), clock=clk, enable_diary_mirror=False
    ) as win:
        ts = format_utc_us(clk.now_utc())
        type_pk = "01950000-0000-7000-8000-00000000c201"
        t_item = RecordType("旧类型", "", "Coffee", "#a16b44", "manual", False, 1, ())
        # Pre-existing local type that Windows already edited (NOT in accepted_mobile_type_creations).
        win.records_service.save_type(
            type_pk,
            replace(t_item, name="Windows已有版本"),
            ExpectedVersion.absent(win.instance_id),
        )
        # Mobile sends valid original creation proof + a valid diary row in the same batch.
        orig_row = SyncRow(
            table="custom_record_types",
            pk=type_pk,
            payload=t_item.payload(),
            created_at=ts,
            updated_at=ts,
            updated_by=peer,
            sync_seq=1,
        )
        diary_row = SyncRow(
            table="diary",
            pk="2026-12-30",
            payload={
                "content_md": "正常日记不被阻塞",
                "content_hash": "d" * 64,
                "word_count": 8,
                "dot_actor": str(peer),
                "dot_seq": 1,
                "version_json": '{"ios#legacy000001":1}',
            },
            created_at=ts,
            updated_at=ts,
            updated_by=peer,
            sync_seq=2,
        )
        # Fix exact sha256 for diary content
        from lifeprism.shared import sha256_text

        diary_row = replace(
            diary_row,
            payload={**diary_row.payload, "content_hash": str(sha256_text("正常日记不被阻塞"))},
        )
        res = win.sync_store.apply_batch(
            SyncChangesBatch(
                from_instance_id=peer,
                max_seq=2,
                tables={"custom_record_types": (orig_row,), "diary": (diary_row,)},
                creation_proofs=(MobileTypeCreationProof.for_row(orig_row),),
            )
        )
        # Diary applied cleanly, existing local type NOT overwritten, colliding type quarantined!
        assert res.mutated == 1
        assert res.quarantined_count == 1
        assert win.records_service.lookup("custom_record_types", type_pk).payload["name"] == (  # type: ignore[union-attr]
            "Windows已有版本"
        )
        assert win.diary_service.get_diary("2026-12-30") is not None
        quarantined = win.sync_store.list_deferred_rows(status="quarantined")
        assert len(quarantined) == 1
        assert quarantined[0].reason_code == "UNVERIFIED_LEGACY_TYPE_CREATION"
        assert quarantined[0].pk == type_pk


def test_windows_activity_pure_sync_restore_has_zero_queue_and_label_side_effects(
    tmp_path: Path,
) -> None:
    """Phase 1 §5.4: restore window_activity never enqueues activity_queue or tombstones labels."""
    clk = _MutableClock()
    old_win = InstanceId("win#old000000002")
    with AppContainer.build(
        Settings.for_testing(tmp_path / "win"), clock=clk, enable_diary_mirror=False
    ) as win:
        ts = format_utc_us(clk.now_utc())
        act_id = "01950000-0000-7000-8000-00000000d101"
        restore_ctx = SyncApplyContext(
            peer_instance_id=old_win,
            trusted_role="windows_primary",
            channel_peer_id=InstanceId("s3:vault-1"),
            source_scope="s3:vault-1",
            source_actor_id="slot:win-old",
            restore_mode=True,
        )
        # Apply label FIRST, then window_activity SECOND (out-of-order arrival!).
        label_row = SyncRow(
            table="activity_labels",
            pk=act_id,
            payload={"category_id": "cat-work", "subcategory_id": None, "source": "model"},
            created_at=ts,
            updated_at=ts,
            updated_by=old_win,
            sync_seq=1,
        )
        act_row = SyncRow(
            table="window_activity",
            pk=act_id,
            payload={
                "app": "Code.exe",
                "title": "restored",
                "started_at": "2026-12-30T06:00:00.000000Z",
                "ended_at": "2026-12-30T06:30:00.000000Z",
            },
            created_at=ts,
            updated_at=ts,
            updated_by=old_win,
            sync_seq=2,
        )
        win.sync_store.apply_batch(
            SyncChangesBatch(
                from_instance_id=old_win, max_seq=1, tables={"activity_labels": (label_row,)}
            ),
            apply_context=restore_ctx,
        )
        win.sync_store.apply_batch(
            SyncChangesBatch(
                from_instance_id=old_win, max_seq=2, tables={"window_activity": (act_row,)}
            ),
            apply_context=restore_ctx,
        )
        with win.db.read() as conn:
            assert conn.execute("SELECT COUNT(*) FROM activity_queue").fetchone()[0] == 0
            lbl = conn.execute(
                "SELECT deleted_at, category_id FROM activity_labels WHERE id=?", (act_id,)
            ).fetchone()
            assert lbl is not None
            assert lbl["deleted_at"] is None
            assert lbl["category_id"] == "cat-work"

        # Meanwhile, local ActivityRepository.save() STILL enqueues into activity_queue!
        local_id = "01950000-0000-7000-8000-00000000d102"
        win.activity_repository.save(
            Segment(
                id=local_id,
                window=Window(app="Code.exe", title="local"),
                start=clk.now_utc() - timedelta(minutes=5),
                end=clk.now_utc(),
            )
        )
        with win.db.read() as conn:
            queued = [r[0] for r in conn.execute("SELECT id FROM activity_queue").fetchall()]
            assert queued == [local_id]
        win.activity_repository.delete([local_id])
        with win.db.read() as conn:
            assert conn.execute("SELECT COUNT(*) FROM activity_queue").fetchone()[0] == 0


def test_deferred_queue_dual_watermarks_and_quarantine_isolation(tmp_path: Path) -> None:
    """Phase 1 §5.5: MISSING_TYPE/STALE_TYPE_SCHEMA defer, drain on parent, bad rows quarantine."""
    clk = _MutableClock()
    peer = InstanceId("ios#def000000001")
    with AppContainer.build(
        Settings.for_testing(tmp_path / "win"), clock=clk, enable_diary_mirror=False
    ) as win:
        ts1 = format_utc_us(clk.now_utc())
        type_pk = "01950000-0000-7000-8000-00000000e101"
        rec_missing_pk = "01950000-0000-7000-8000-00000000e201"
        rec_stale_pk = "01950000-0000-7000-8000-00000000e202"
        rec_bad_val_pk = "01950000-0000-7000-8000-00000000e203"

        # 1. Record arrives at seq 10 BEFORE its parent type exists -> deferred MISSING_TYPE!
        rec_missing = SyncRow(
            table="custom_records",
            pk=rec_missing_pk,
            payload=Entry(
                type_pk, "manual", str(ts1), "先到的记录", "", (("pages", 12),)
            ).payload(),
            created_at=ts1,
            updated_at=ts1,
            updated_by=peer,
            sync_seq=10,
        )
        rec_bad = SyncRow(
            table="custom_records",
            pk=rec_bad_val_pk,
            payload=Entry(
                type_pk, "manual", str(ts1), "坏字段值", "", (("pages", "not-an-int"),)
            ).payload(),
            created_at=ts1,
            updated_at=ts1,
            updated_by=peer,
            sync_seq=11,
        )
        r1 = win.sync_store.apply_batch(
            SyncChangesBatch(
                from_instance_id=peer,
                max_seq=12,
                tables={"custom_records": (rec_missing, rec_bad)},
            )
        )
        assert r1.mutated == 0
        assert r1.deferred_count == 2

        # Duplicate redelivery is completely idempotent (still 2 deferred rows, not 4!).
        win.sync_store.apply_batch(
            SyncChangesBatch(
                from_instance_id=peer,
                max_seq=12,
                tables={"custom_records": (rec_missing,)},
            )
        )
        assert len(win.sync_store.list_deferred_rows(status="pending")) == 2

        # Inbound watermark holds resolved_through_seq at min_unresolved - 1 = 9!
        wm1 = win.sync_store.get_inbound_watermark(f"lan_push:{peer}", str(peer))
        assert wm1.received_through_seq == 12
        assert wm1.resolved_through_seq == 9

        # 2. Parent type v1 arrives (has `pages` integer, does NOT yet have `rating` float).
        type_v1 = RecordType(
            "读书",
            "",
            "BookOpen",
            "#2B4C6F",
            "manual",
            False,
            1,
            (RecordField("pages", "页数", "integer", "页", True, True),),
        )
        type_v1_row = SyncRow(
            table="custom_record_types",
            pk=type_pk,
            payload=type_v1.payload(),
            created_at=ts1,
            updated_at=ts1,
            updated_by=peer,
            sync_seq=13,
        )
        r2 = win.sync_store.apply_batch(
            SyncChangesBatch(
                from_instance_id=peer,
                max_seq=13,
                tables={"custom_record_types": (type_v1_row,)},
                creation_proofs=(MobileTypeCreationProof.for_row(type_v1_row),),
            )
        )
        # Parent type committed (mutated +1), rec_missing drained cleanly (mutated +1),
        # rec_bad quarantined (quarantined +1) WITHOUT rolling back parent type or rec_missing!
        assert r2.mutated == 2
        assert r2.quarantined_count == 1
        assert win.records_service.lookup("custom_record_types", type_pk) is not None
        assert win.records_service.lookup("custom_records", rec_missing_pk) is not None
        assert win.records_service.lookup("custom_records", rec_bad_val_pk) is None
        q_rows = win.sync_store.list_deferred_rows(status="quarantined")
        assert len(q_rows) == 1
        assert q_rows[0].pk == rec_bad_val_pk
        assert q_rows[0].reason_code == "INVALID_FIELD_VALUE"

        # Watermark now reflects min_unresolved = 11 (the quarantined bad row) -> resolved == 10!
        wm2 = win.sync_store.get_inbound_watermark(f"lan_push:{peer}", str(peer))
        assert wm2.received_through_seq == 13
        assert wm2.resolved_through_seq == 10

        # 3. Record referencing future field `rating` with future hint defers STALE_TYPE_SCHEMA,
        #    then drains automatically when Windows saves type v2 with `rating`!
        clk.advance(5)
        ts2 = format_utc_us(clk.now_utc())
        future_hint = RecordTypeDependencyHint(
            table="custom_records",
            pk=rec_stale_pk,
            depends_on_table="custom_record_types",
            depends_on_pk=type_pk,
            type_updated_at=UtcTimestamp("2026-12-30T09:00:00.000000Z"),
            type_deleted_at=None,
            type_updated_by=win.instance_id,
            type_schema_digest=Sha256Hex("f" * 64),
        )
        rec_stale = SyncRow(
            table="custom_records",
            pk=rec_stale_pk,
            payload=Entry(
                type_pk, "manual", str(ts2), "新版字段记录", "", (("pages", 30), ("rating", 4.5))
            ).payload(),
            created_at=ts2,
            updated_at=ts2,
            updated_by=peer,
            sync_seq=14,
        )
        r3 = win.sync_store.apply_batch(
            SyncChangesBatch(
                from_instance_id=peer,
                max_seq=14,
                tables={"custom_records": (rec_stale,)},
                dependency_hints=(future_hint,),
            )
        )
        assert r3.deferred_count == 1
        pending = win.sync_store.list_deferred_rows(status="pending")
        assert len(pending) == 1
        assert pending[0].reason_code == "STALE_TYPE_SCHEMA"

        # Windows locally edits the type to add `rating` -> RecordsService.save_type triggers drain!
        cur_type = win.records_service.lookup("custom_record_types", type_pk)
        assert cur_type is not None
        win.records_service.save_type(
            type_pk,
            replace(
                type_v1,
                fields=(
                    *type_v1.fields,
                    RecordField("rating", "评分", "float", "分", True, False),
                ),
            ),
            ExpectedVersion.active(win.instance_id, cur_type.sync_seq),
        )
        assert win.records_service.lookup("custom_records", rec_stale_pk) is not None
        assert win.sync_store.list_deferred_rows(status="pending") == []

        # 4. Unknown field whose dependency_hint is ALREADY reached/surpassed quarantines immediately!
        rec_bogus_pk = "01950000-0000-7000-8000-00000000e204"
        current_type_now = win.records_service.lookup("custom_record_types", type_pk)
        assert current_type_now is not None
        reached_hint = RecordTypeDependencyHint(
            table="custom_records",
            pk=rec_bogus_pk,
            depends_on_table="custom_record_types",
            depends_on_pk=type_pk,
            type_updated_at=current_type_now.updated_at,
            type_deleted_at=None,
            type_updated_by=current_type_now.updated_by,
            type_schema_digest=current_type_now.canonical_hash(),
        )
        rec_bogus = SyncRow(
            table="custom_records",
            pk=rec_bogus_pk,
            payload=Entry(
                type_pk, "manual", str(ts2), "幽灵字段", "", (("nonexistent_field", "x"),)
            ).payload(),
            created_at=ts2,
            updated_at=ts2,
            updated_by=peer,
            sync_seq=15,
        )
        r4 = win.sync_store.apply_batch(
            SyncChangesBatch(
                from_instance_id=peer,
                max_seq=15,
                tables={"custom_records": (rec_bogus,)},
                dependency_hints=(reached_hint,),
            )
        )
        assert r4.quarantined_count == 1
        assert win.records_service.lookup("custom_records", rec_bogus_pk) is None


def test_placeholder_seed_replacement_and_edited_protection(tmp_path: Path) -> None:
    """Phase 1 §5.6: intact placeholders replace cleanly on restore; edited/deleted ones stay protected."""
    clk = _MutableClock(datetime(2026, 12, 30, 12, 0, 0, tzinfo=UTC))
    old_win = InstanceId("win#old000000003")

    with AppContainer.build(
        Settings.for_testing(tmp_path / "new_win"), clock=clk, enable_diary_mirror=False
    ) as win:
        # Cold-start Windows seeds quick-note and default activity_categories with newer wall clock (12:00).
        starter_types = win.records_service.types(seed_defaults=True)
        assert [t.pk for t in starter_types] == ["quick-note"]
        cls_repo = ClassificationRepository(win.db)
        review = ActivityReview(cls_repo)
        review.categories(seed_defaults=True)

        # Customize local `enabled=0` on `cat-work` (local preference only, NOT a synced business edit)
        # and add a stale outbox item for placeholder `quick-note` and `cat-work`.
        with win.db.transaction() as conn:
            conn.execute("UPDATE activity_categories SET enabled = 0 WHERE id = 'cat-work'")
        win.sync_outbox.record_pending(
            destination_key="s3:vault-1",
            table_name="custom_record_types",
            pk="quick-note",
            sync_seq=starter_types[0].sync_seq,
            priority="interactive",
        )
        # User genuinely edits `cat-study` and deletes `cat-entertainment` (cascading child!).
        review.save_category("cat-study", None, "本地已编辑学习", "#5AD8A6", True)
        review.remove_category("cat-entertainment", None)

        # Now restore OLDER historical cloud state (08:00 < 12:00!) with restore_mode=True.
        hist_ts = UtcTimestamp("2026-01-15T08:00:00.000000Z")
        hist_del = UtcTimestamp("2026-02-01T08:00:00.000000Z")
        restore_ctx = SyncApplyContext(
            peer_instance_id=old_win,
            trusted_role="windows_primary",
            channel_peer_id=InstanceId("s3:vault-1"),
            source_scope="s3:vault-1",
            source_actor_id="slot:win-old",
            restore_mode=True,
        )
        restore_batch = SyncChangesBatch(
            from_instance_id=old_win,
            max_seq=5,
            tables={
                "custom_record_types": (
                    SyncRow(
                        table="custom_record_types",
                        pk="quick-note",
                        payload=RecordType(
                            "历史随手记",
                            "云端旧描述",
                            "NotebookPen",
                            "#437765",
                            "manual",
                            False,
                            0,
                            (),
                        ).payload(),
                        created_at=hist_ts,
                        updated_at=hist_del,
                        updated_by=old_win,
                        deleted_at=hist_del,
                        sync_seq=1,
                    ),
                ),
                "activity_categories": (
                    SyncRow(
                        table="activity_categories",
                        pk="cat-work",
                        payload={"parent_id": None, "name": "云端历史工作", "color": "#112233"},
                        created_at=hist_ts,
                        updated_at=hist_ts,
                        updated_by=old_win,
                        sync_seq=2,
                    ),
                    SyncRow(
                        table="activity_categories",
                        pk="cat-study",
                        payload={"parent_id": None, "name": "云端旧学习", "color": "#5AD8A6"},
                        created_at=hist_ts,
                        updated_at=hist_ts,
                        updated_by=old_win,
                        sync_seq=3,
                    ),
                    SyncRow(
                        table="activity_categories",
                        pk="subcat-entertainment-other",
                        payload={
                            "parent_id": "cat-entertainment",
                            "name": "云端旧子分类",
                            "color": "#F6BD16",
                        },
                        created_at=hist_ts,
                        updated_at=hist_ts,
                        updated_by=old_win,
                        sync_seq=4,
                    ),
                ),
            },
        )
        seq_before = win.sync_store.current_sync_seq()
        win.sync_store.apply_batch(restore_batch, apply_context=restore_ctx)

        # 1. Intact `quick-note` placeholder was replaced by historical tombstone + fresh local sync_seq!
        qn = win.records_service.lookup("custom_record_types", "quick-note")
        assert qn is None
        deleted_types = win.records_service.deleted_types()
        assert len(deleted_types) == 1
        assert str(deleted_types[0].created_at) == str(hist_ts)
        assert deleted_types[0].sync_seq > seq_before
        # Stale placeholder outbox entry was purged!
        assert win.sync_outbox.list_pending("s3:vault-1") == []

        # 2. Intact `cat-work` placeholder replaced, preserving local `enabled=0` and remote `created_at`!
        with win.db.read() as conn:
            cw = conn.execute(
                "SELECT name, enabled, created_at, sync_seq FROM activity_categories WHERE id='cat-work'"
            ).fetchone()
            assert cw["name"] == "云端历史工作"
            assert cw["enabled"] == 0
            assert cw["created_at"] == str(hist_ts)
            assert cw["sync_seq"] > seq_before

            # 3. User-edited `cat-study` and cascade-deleted `subcat-entertainment-other` were NOT overwritten!
            cs = conn.execute(
                "SELECT name FROM activity_categories WHERE id='cat-study'"
            ).fetchone()
            assert cs["name"] == "本地已编辑学习"
            sub = conn.execute(
                "SELECT deleted_at FROM activity_categories WHERE id='subcat-entertainment-other'"
            ).fetchone()
            assert sub["deleted_at"] is not None


def test_versioned_publish_outbox_and_lan_relay_enqueue(tmp_path: Path) -> None:
    """Phase 1 §5.7: confirm_through_seq preserves concurrent newer writes; LAN push enqueues relay."""
    clk = _MutableClock()
    dest = "s3:vault-abc"
    with AppContainer.build(
        Settings.for_testing(tmp_path / "win"), clock=clk, enable_diary_mirror=False
    ) as win:
        # Inject active destination provider on a store sharing the same DB.
        store_with_dest = SqliteSyncStore(
            win.db,
            adapters=win.sync_store.registered_adapters,
            outbox_store=win.sync_outbox,
            outbox_destinations_provider=lambda: (dest,),
        )
        # Concurrent write at seq 100 and seq 101: confirming 100 keeps 101!
        win.sync_outbox.record_pending(
            destination_key=dest,
            table_name="diary",
            pk="2026-12-29",
            sync_seq=100,
            priority="interactive",
        )
        win.sync_outbox.record_pending(
            destination_key=dest,
            table_name="diary",
            pk="2026-12-30",
            sync_seq=101,
            priority="interactive",
        )
        removed = win.sync_outbox.confirm_through_seq(dest, 100)
        assert removed == 1
        remaining = win.sync_outbox.list_pending(dest)
        assert [(i.pk, i.sync_seq) for i in remaining] == [("2026-12-30", 101)]

        # Valid LAN push automatically records a `lan_relay` outbox item for active S3 destination!
        peer = InstanceId("ios#relay000001")
        ts = format_utc_us(clk.now_utc())
        mood_row = SyncRow(
            table="mood_entries",
            pk="01950000-0000-7000-8000-00000000f101",
            payload={
                "score": 88,
                "mood_words_json": "[]",
                "factors_json": "[]",
                "content": "来自手机",
                "occurred_at": str(ts),
            },
            created_at=ts,
            updated_at=ts,
            updated_by=peer,
            sync_seq=1,
        )
        store_with_dest.apply_batch(
            SyncChangesBatch(
                from_instance_id=peer,
                max_seq=1,
                tables={"mood_entries": (mood_row,)},
            )
        )
        pending = win.sync_outbox.list_pending(dest)
        relay_items = [i for i in pending if i.pk == mood_row.pk]
        assert len(relay_items) == 1
        assert relay_items[0].priority == "lan_relay"


def test_backfill_accepted_mobile_type_creations_verifies_strictly(tmp_path: Path) -> None:
    """Startup backfill only registers verifiable unmodified legacy mobile types."""
    clk = _MutableClock()
    paired_ios = InstanceId("ios#paired000001")
    unpaired_ios = InstanceId("ios#stranger0001")
    with AppContainer.build(
        Settings.for_testing(tmp_path / "win"), clock=clk, enable_diary_mirror=False
    ) as win:
        ts = format_utc_us(clk.now_utc())
        later = UtcTimestamp("2026-12-30T09:00:00.000000Z")
        valid_pk = "01950000-0000-7000-8000-00000000f201"
        modified_pk = "01950000-0000-7000-8000-00000000f202"
        stranger_pk = "01950000-0000-7000-8000-00000000f203"
        t_payload = RecordType(
            "旧手机类型", "", "Coffee", "#a16b44", "manual", False, 1, ()
        ).payload()

        with win.db.transaction() as conn:
            conn.execute(
                "DELETE FROM local_meta WHERE key = 'accepted_mobile_type_creations_backfill_v1'"
            )
            for pk, upd, actor in (
                (valid_pk, ts, paired_ios),
                (modified_pk, later, paired_ios),
                (stranger_pk, ts, unpaired_ios),
            ):
                conn.execute(
                    """INSERT INTO custom_record_types
                       (id, name, description, icon, color, source_kind, archived, sort_order, fields_json,
                        created_at, updated_at, updated_by, deleted_at, received_from_peer, sync_seq)
                       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, ?)""",
                    (
                        pk,
                        t_payload["name"],
                        t_payload["description"],
                        t_payload["icon"],
                        t_payload["color"],
                        t_payload["source_kind"],
                        t_payload["archived"],
                        t_payload["sort_order"],
                        t_payload["fields_json"],
                        str(ts),
                        str(upd),
                        str(actor),
                        win.db.next_sync_seq(),
                    ),
                )

        inserted = backfill_accepted_mobile_type_creations(
            win.db, known_peer_instance_ids={str(paired_ios)}
        )
        assert inserted == 1
        # Second call is idempotent no-op.
        assert (
            backfill_accepted_mobile_type_creations(
                win.db, known_peer_instance_ids={str(paired_ios)}
            )
            == 0
        )

        with win.db.read() as conn:
            rows = conn.execute(
                "SELECT type_pk, event_digest FROM accepted_mobile_type_creations"
            ).fetchall()
            assert [r["type_pk"] for r in rows] == [valid_pk]
            expected_row = SyncRow(
                table="custom_record_types",
                pk=valid_pk,
                payload=t_payload,
                created_at=ts,
                updated_at=ts,
                updated_by=paired_ios,
            )
            assert rows[0]["event_digest"] == str(compute_mobile_type_creation_digest(expected_row))
