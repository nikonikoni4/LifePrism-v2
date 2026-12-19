"""Device-local classification history. All writes happen outside business transactions."""

from __future__ import annotations

import contextlib
import json
import re
import threading
from collections import Counter
from dataclasses import asdict
from datetime import timedelta
from pathlib import Path
from typing import Literal

from lifeprism.contexts.activity.application.diagnostics import (
    REASONS,
    STAGES,
    ClassificationDetail,
    ClassificationItem,
    ClassificationPage,
    ClassificationRun,
    ModelCall,
)
from lifeprism.infra.db import Database
from lifeprism.shared import ValidationError, format_utc_us, new_uuid7
from lifeprism.shared.model_metrics import ModelMetrics


class Execution:
    def __init__(self, started: str, manual: bool):
        self.id = new_uuid7()
        self.started = started
        self.trigger: Literal["auto", "manual"] = "manual" if manual else "auto"
        self.items: list[ClassificationItem] = []
        self.calls: list[ModelCall] = []
        self.groups = 0
        self.error: str | None = None
        self.raw: list[tuple[ModelCall, str, str]] = []
        self.lock = threading.Lock()

    def trace(self, call: ModelCall, prompt: str, text: str) -> None:
        with self.lock:
            self.raw.append((call, prompt, text))

    def summary(self, elapsed: int) -> ClassificationRun:
        counts = Counter(it.outcome for it in self.items)
        success = counts["model"] + counts["cache"]
        error = self.error or next(
            (call.reason() for call in self.calls if call.reason() and call.error != "DEFERRED"),
            None,
        )
        status: Literal["success", "partial", "failed", "skipped"] = "success"
        if self.error or counts["failed"]:
            status = "partial" if success else "failed"
        elif counts["skipped"] or counts["abstained"] or error:
            status = "partial" if success else "skipped"
        elif not success:
            status = "skipped"
        return ClassificationRun(
            self.id,
            self.started,
            self.trigger,
            status,
            elapsed,
            len(self.items),
            counts["cache"],
            counts["model"],
            counts["failed"],
            counts["filtered"],
            self.groups,
            counts["skipped"] + counts["waiting"],
            counts["abstained"],
            sum(c.metrics.attempts for c in self.calls),
            error,
            False,
        )


def _safe(path: Path) -> bool:
    return not path.is_symlink() and not path.is_junction()


class ClassificationMonitor:
    def __init__(self, db: Database, root: Path):
        self.db = db
        self.folder = root / "diagnostics" / "classification"
        self._next_cleanup = ""

    def _write_trace(self, run: ClassificationRun, execution: Execution) -> None:
        folder = self.folder / run.started_at[:10]
        for path in (self.folder.parent, self.folder, folder):
            if not _safe(path):
                raise OSError("Invalid diagnostic directory")
            path.mkdir(exist_ok=True)
        with (folder / (run.id + ".jsonl")).open("x", encoding="utf-8") as output:
            for call, prompt, response in execution.raw:
                output.write(
                    json.dumps(
                        {
                            "run_id": run.id,
                            "prompt": prompt,
                            "response": response,
                            "call": asdict(call),
                        },
                        ensure_ascii=False,
                    )
                    + "\n"
                )
        run.trace = True

    def cleanup(self) -> None:
        now = self.db.clock.now_utc()
        if format_utc_us(now) < self._next_cleanup:
            return
        cutoff = format_utc_us(now - timedelta(days=7))
        with self.db.transaction() as conn:
            conn.execute(
                "DELETE FROM classification_runs WHERE started_at<?",
                (format_utc_us(now - timedelta(days=30)),),
            )
            keep = {
                row[0]
                for row in conn.execute(
                    "SELECT id FROM classification_runs WHERE started_at>=?", (cutoff,)
                )
            }
        # A file in use must not block expiration of unrelated database rows.
        if _safe(self.folder.parent) and _safe(self.folder) and self.folder.exists():
            for day in self.folder.iterdir():
                if not (
                    re.fullmatch(r"\d{4}-\d{2}-\d{2}", day.name)
                    and day.name <= cutoff[:10]
                    and _safe(day)
                    and day.is_dir()
                ):
                    continue
                for path in day.glob("*.jsonl"):
                    if (
                        path.stem not in keep
                        and _safe(path)
                        and re.fullmatch(r"[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}", path.stem)
                    ):
                        path.unlink(missing_ok=True)
                if not any(day.iterdir()):
                    day.rmdir()
        self._next_cleanup = format_utc_us(now + timedelta(hours=1))

    def save(self, run: ClassificationRun, execution: Execution) -> None:
        if execution.raw:
            with contextlib.suppress(OSError, ValueError):
                self._write_trace(run, execution)
        with self.db.transaction() as conn:
            conn.execute(
                """INSERT INTO classification_runs
                (id,started_at,trigger,status,total,cached,classified,failed,abstained,requests,summary)
                VALUES (?,?,?,?,?,?,?,?,?,?,?)""",
                (
                    run.id,
                    run.started_at,
                    run.trigger,
                    run.status,
                    run.total,
                    run.cached,
                    run.classified,
                    run.failed,
                    run.abstained,
                    run.requests,
                    json.dumps(asdict(run)),
                ),
            )
            conn.executemany(
                "INSERT INTO classification_run_items VALUES (?,?,?,?)",
                (
                    (run.id, i, it.activity_id, json.dumps(asdict(it)))
                    for i, it in enumerate(execution.items)
                ),
            )
            conn.executemany(
                "INSERT INTO classification_model_calls VALUES (?,?,?)",
                (
                    (run.id, i, json.dumps(asdict(call)))
                    for i, call in enumerate(execution.calls)
                    if call.error not in ("DEFERRED", "STOPPED")
                ),
            )

    def page(
        self, start: str, end: str, trigger: str | None, status: str | None, offset: int, limit: int
    ) -> ClassificationPage:
        args = (start, end, trigger, trigger, status, status)
        with self.db.read() as conn:
            stats = conn.execute(
                """SELECT count(*),total(total),total(cached),total(classified),
                        total(failed),total(abstained),total(requests) FROM classification_runs
                        WHERE started_at>=? AND started_at<? AND (? IS NULL OR trigger=?) AND (? IS NULL OR status=?)""",
                args,
            ).fetchone()
            runs = [
                ClassificationRun(**json.loads(row[0]))
                for row in conn.execute(
                    """SELECT summary FROM classification_runs
                       WHERE started_at>=? AND started_at<? AND (? IS NULL OR trigger=?) AND (? IS NULL OR status=?)
                       ORDER BY started_at DESC,rowid DESC LIMIT ? OFFSET ?""",
                    (*args, limit, offset),
                )
            ]
        return ClassificationPage(runs, *(int(n) for n in stats))

    def detail(self, key: str) -> ClassificationDetail:
        with self.db.read() as conn:
            row = conn.execute(
                "SELECT summary FROM classification_runs WHERE id=?", (key,)
            ).fetchone()
            if not row:
                raise ValidationError("执行记录不存在或已过期")
            run = ClassificationRun(**json.loads(row[0]))
            run.trace = run.trace and run.started_at >= format_utc_us(
                self.db.clock.now_utc() - timedelta(days=7)
            )
            items: list[ClassificationItem] = []
            for row in conn.execute(
                """SELECT i.result,w.app,w.title,w.started_at FROM classification_run_items i
                 LEFT JOIN window_activity w ON i.activity_id=w.id AND w.deleted_at IS NULL
                 WHERE i.run_id=? ORDER BY i.position""",
                (key,),
            ):
                item = ClassificationItem(**json.loads(row[0]))
                item.app, item.title, item.started_at = row[1], row[2], row[3]
                items.append(item)
            calls: list[ModelCall] = []
            for row in conn.execute(
                "SELECT metrics FROM classification_model_calls WHERE run_id=? ORDER BY position",
                (key,),
            ):
                data = json.loads(row[0])
                calls.append(ModelCall(metrics=ModelMetrics(**data.pop("metrics")), **data))
        return ClassificationDetail(run, items, calls, REASONS, STAGES)
