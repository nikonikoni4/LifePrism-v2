from datetime import UTC, datetime, timedelta
from pathlib import Path
from typing import Any
from uuid import uuid4

from fastapi.testclient import TestClient

from lifeprism.adapters.http import create_http_app
from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import Settings


class Clock:
    now = datetime(2026, 12, 7, 15, 59, tzinfo=UTC)

    def now_utc(self) -> datetime:
        return self.now


def test_local_habits(tmp_path: Path) -> None:
    settings = Settings.for_testing(tmp_path / "win", device_prefix="win")
    clock = Clock()
    url = "/api/v1/habits"
    with AppContainer.build(settings, clock=clock, enable_diary_mirror=False) as app:
        client = TestClient(
            create_http_app(app, allow_insecure_no_auth=True), base_url="http://127.0.0.1"
        )

        def read() -> dict[str, Any]:
            return client.get(url, params={"zone": "Asia/Shanghai"}).json()

        def send(action: str, status: int = 200, **extra: Any) -> dict[str, Any]:
            b = read()
            row: dict[str, Any] = b["cards"][0] if b["cards"] and action != "chain" else {}
            data = {
                "action": action,
                "today": b["today"],
                "instance_id": b["instance_id"],
                "zone": b["zone"],
                "request_id": str(uuid4()),
                "revision": row.get("revision", 0),
                "id": row.get("id", ""),
                **extra,
            }
            r = client.post(url, json=data)
            assert r.status_code == status, r.text
            return r.json()

        profile = dict(name="阅读", icon="book", minimum="", cue="", motivation="")
        create = send("save", profile=profile)
        key = create["cards"][0]["id"]
        rid = str(uuid4())
        tick = send("check", request_id=rid)
        assert send("check", request_id=rid, revision=create["cards"][0]["revision"]) == tick
        send("undo", 409, request_id=rid)
        send("undo", 409, revision=1)
        assert send("undo")["cards"][0]["lifetime"] == 0
        send("check")
        changed = send("save", profile=profile, frequency="weekend", confirmed=True)["cards"][0]
        assert not changed["due"]
        assert changed["lifetime"] == changed["challenge"]["count"] == 1
        send("chain", 400, name="重复", anchor="饭后", steps=[key, key])
        send("chain", name="晚间", anchor="饭后", steps=[key])
        assert read()["chains"][0]["steps"] == [key]
        clock.now += timedelta(minutes=1)
        send("undo", 409, today="2026-12-07")
        assert read()["today"] == "2026-12-08"
        clock.now += timedelta(days=6)
        send("backfill", 400, dates=["2026-12-08", "2026-12-07"])
        assert read()["cards"][0]["lifetime"] == 1
        send("backfill", dates=["2026-12-08", "2026-12-09"])
        clock.now += timedelta(days=7)
        assert read()["cards"][0]["challenge"]["status"] == "pending"
        assert send("backfill", dates=["2026-12-20"])["cards"][0]["challenge"]["level"] == 1
        assert send("pause")["cards"][0]["challenge"]["status"] == "paused"
        send("resume")
    with AppContainer.build(settings, clock=clock, enable_diary_mirror=False) as app:
        client = TestClient(
            create_http_app(app, allow_insecure_no_auth=True), base_url="http://127.0.0.1"
        )
        assert read()["cards"][0]["lifetime"] == 4
        clock.now += timedelta(days=21)
        send("check", 400)
        restarted = send("restart")["cards"][0]
        assert restarted["challenge"]["level"] == 1
        assert restarted["challenge"]["count"] == 0
        assert not restarted["eligible"]
        send("restart", 400)
        send("save", 400, profile=profile, frequency="custom", days=[], confirmed=True)
        send("save", 400, profile=profile, frequency="workdays")
        assert send("save", profile=profile, frequency="custom", days=[5, 1, 5], confirmed=True)[
            "cards"
        ][0]["plan"]["days"] == [1, 5]
        deleted = send("delete")
        assert deleted["cards"] == deleted["chains"] == []
        send("check", 409, id=key, revision=1)
