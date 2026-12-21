from __future__ import annotations

from datetime import UTC, datetime, timedelta
from pathlib import Path

from fastapi.testclient import TestClient

from lifeprism.adapters.http import create_http_app
from lifeprism.bootstrap import AppContainer
from lifeprism.contexts.sync.domain import SyncChangesBatch
from lifeprism.infra.config import Settings
from lifeprism.shared import InstanceId, SyncRow, UtcTimestamp, format_utc_us


class _FakeClock:
    def __init__(self, start: datetime) -> None:
        self._now = start

    def now_utc(self) -> datetime:
        return self._now

    def advance(self, seconds: int) -> None:
        self._now += timedelta(seconds=seconds)


def test_time_blocks_http_crud_overlap_occ_and_validation(tmp_path: Path) -> None:
    clock = _FakeClock(datetime(2026, 12, 21, 2, 0, 0, tzinfo=UTC))
    settings = Settings.for_testing(tmp_path / "win", device_prefix="win")
    with AppContainer.build(settings, clock=clock, enable_diary_mirror=False) as app:
        http = create_http_app(app, allow_insecure_no_auth=True)
        client = TestClient(http, base_url="http://127.0.0.1")

        # Create block (uppercase hex normalized to lowercase, trimmed content, offset timestamp normalized)
        r_create = client.post(
            "/api/v1/time-blocks",
            json={
                "content": "  晨跑与早餐  ",
                "started_at": "2026-12-21T08:05:00+08:00",
                "ended_at": "2026-12-21T08:50:00+08:00",
                "color": "#A7F3D0",
            },
        )
        assert r_create.status_code == 201, r_create.text
        created = r_create.json()
        assert created["content"] == "晨跑与早餐"
        assert created["started_at"] == "2026-12-21T00:05:00.000000Z"
        assert created["ended_at"] == "2026-12-21T00:50:00.000000Z"
        assert created["color"] == "#a7f3d0"
        assert created["sync_seq"] >= 1
        block_id = created["id"]

        # Reject invalid range (ended_at <= started_at) and empty content
        r_bad_range = client.post(
            "/api/v1/time-blocks",
            json={
                "content": "无效时段",
                "started_at": "2026-12-21T09:00:00+08:00",
                "ended_at": "2026-12-21T09:00:00+08:00",
                "color": "#fecdd3",
            },
        )
        assert r_bad_range.status_code == 400
        assert r_bad_range.json()["code"] == "INVALID_TIME_BLOCK_RANGE"

        r_blank = client.post(
            "/api/v1/time-blocks",
            json={
                "content": "   ",
                "started_at": "2026-12-21T09:00:00+08:00",
                "ended_at": "2026-12-21T10:00:00+08:00",
                "color": "#fecdd3",
            },
        )
        assert r_blank.status_code == 400

        # Overlap query for local day 2026-12-21 (+08:00)
        start_ms = int(datetime(2026, 12, 20, 16, 0, 0, tzinfo=UTC).timestamp() * 1000)
        end_ms = int(datetime(2026, 12, 21, 16, 0, 0, tzinfo=UTC).timestamp() * 1000)
        r_list = client.get("/api/v1/time-blocks", params={"start": start_ms, "end": end_ms})
        assert r_list.status_code == 200
        listed = r_list.json()
        assert listed["total"] == 1
        assert listed["items"][0]["id"] == block_id

        # Update with valid OCC baseline
        clock.advance(60)
        r_patch = client.patch(
            f"/api/v1/time-blocks/{block_id}",
            json={
                "content": "晨跑 5km 与早餐",
                "color": "#bfdbfe",
                "expected_state": "active",
                "expected_sync_seq": created["sync_seq"],
                "expected_instance_id": created["instance_id"],
            },
        )
        assert r_patch.status_code == 200
        updated = r_patch.json()
        assert updated["content"] == "晨跑 5km 与早餐"
        assert updated["color"] == "#bfdbfe"
        assert updated["sync_seq"] > created["sync_seq"]

        # Stale OCC update returns 409 with in-transaction latest snapshot
        r_stale = client.patch(
            f"/api/v1/time-blocks/{block_id}",
            json={
                "content": "过期覆盖尝试",
                "expected_state": "active",
                "expected_sync_seq": created["sync_seq"],
                "expected_instance_id": created["instance_id"],
            },
        )
        assert r_stale.status_code == 409
        conflict_body = r_stale.json()
        assert conflict_body["code"] == "STALE_VERSION"
        assert conflict_body["conflict"]["latest"]["content"] == "晨跑 5km 与早餐"

        # Delete with fresh OCC baseline
        clock.advance(60)
        r_del = client.delete(
            f"/api/v1/time-blocks/{block_id}",
            params={
                "expected_state": "active",
                "expected_sync_seq": updated["sync_seq"],
                "expected_instance_id": updated["instance_id"],
            },
        )
        assert r_del.status_code == 204

        r_after = client.get("/api/v1/time-blocks", params={"start": start_ms, "end": end_ms})
        assert r_after.status_code == 200
        assert r_after.json()["total"] == 0


def test_time_blocks_bidirectional_sync_lww_and_activity_isolation(tmp_path: Path) -> None:
    clock = _FakeClock(datetime(2026, 12, 21, 3, 0, 0, tzinfo=UTC))
    settings = Settings.for_testing(tmp_path / "win-sync", device_prefix="win")
    with AppContainer.build(settings, clock=clock, enable_diary_mirror=False) as app:
        ios_peer = InstanceId("ios#000000000042")
        ts_create = format_utc_us(clock.now_utc())
        remote_row = SyncRow(
            table="time_blocks",
            pk="01950000-0000-7000-8000-0000000000a1",
            payload={
                "content": "手机端记录的散步",
                "started_at": "2026-12-21T01:00:00.000000Z",
                "ended_at": "2026-12-21T02:00:00.000000Z",
                "color": "#bbf7d0",
            },
            created_at=ts_create,
            updated_at=ts_create,
            updated_by=ios_peer,
        )
        outcome = app.sync_store.apply_batch(
            SyncChangesBatch(
                from_instance_id=ios_peer,
                max_seq=1,
                tables={"time_blocks": (remote_row,)},
            )
        )
        assert outcome.mutated == 1

        fetched = app.time_block_service.get_block(remote_row.pk)
        assert fetched is not None
        assert fetched.content == "手机端记录的散步"
        assert fetched.color == "#bbf7d0"

        # Verify time_blocks NEVER leak into Windows activity logs/overview queries
        logs, total = app.classification.review.logs(
            "2026-12-21T00:00:00.000000Z",
            "2026-12-22T00:00:00.000000Z",
            category=None,
            sub=None,
            search="",
            order="oldest",
            limit=100,
            offset=0,
        )
        assert total == 0
        assert logs == []

        # Local edit on Windows advances sync_seq and extracts cleanly for iOS pull
        clock.advance(30)
        edited = app.time_block_service.update_block(remote_row.pk, content="江边散步 4km")
        batch = app.sync_store.get_changes_since(0, ios_peer)
        synced_blocks = batch.tables.get("time_blocks", ())
        assert len(synced_blocks) == 1
        assert synced_blocks[0].payload["content"] == "江边散步 4km"
        assert edited.sync_seq == synced_blocks[0].sync_seq

        # Remote tombstone with newer HLC beats local active row
        clock.advance(60)
        tomb_ts = UtcTimestamp(format_utc_us(clock.now_utc()))
        tomb_row = SyncRow(
            table="time_blocks",
            pk=remote_row.pk,
            payload=dict(synced_blocks[0].payload),
            created_at=ts_create,
            updated_at=tomb_ts,
            updated_by=ios_peer,
            deleted_at=tomb_ts,
        )
        app.sync_store.apply_batch(
            SyncChangesBatch(
                from_instance_id=ios_peer,
                max_seq=2,
                tables={"time_blocks": (tomb_row,)},
            )
        )
        assert app.time_block_service.get_block(remote_row.pk) is None
