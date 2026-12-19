"""One scheduler per locked data directory. No database lock spans a model call."""

from __future__ import annotations

import sqlite3
import threading
import time
from collections.abc import Callable
from pathlib import Path

from lifeprism.contexts.activity.application.classification import classify
from lifeprism.contexts.activity.application.diagnostics import (
    REASONS,
    ClassificationItem,
    ClassificationRun,
)
from lifeprism.contexts.activity.infra.classification import PAGE, ClassificationRepository
from lifeprism.contexts.activity.infra.monitor import ClassificationMonitor, Execution
from lifeprism.contexts.activity.infra.review import ActivityReview
from lifeprism.infra.preferences import ClassificationSettings, ClassificationState, Preferences
from lifeprism.shared import ConflictError, ValidationError, format_utc_us
from lifeprism.shared.model_metrics import model_metrics

_KEY = "classification.v1"
_TRACE = "classification.trace.v1"


class ClassificationWorker:
    def __init__(
        self, prefs: Preferences, root: Path, complete: Callable[[str, Callable[[], bool]], str]
    ):
        self.monitor = ClassificationMonitor(prefs.db, root)
        self._manual = False
        self._trace = prefs.read(_TRACE) == "1"
        self._last_checked: str | None = None
        self._last: ClassificationRun | None = None
        self._monitor_error: str | None = None
        self.prefs = prefs
        self.repo = ClassificationRepository(prefs.db)
        self.review = ActivityReview(self.repo)
        self._complete = complete
        self._lock = threading.RLock()
        self._wake = threading.Event()
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None
        self._running = False
        self._error: str | None = None
        raw = prefs.read(_KEY)
        self._config = (
            ClassificationSettings.model_validate_json(raw)
            if raw
            else ClassificationSettings(
                enabled=False,
                minimum_seconds=10,
                long_seconds=600,
                interval_minutes=5,
                multipurpose=["chrome", "msedge", "firefox"],
            )
        )

    def set_trace(self, enabled: bool) -> ClassificationState:
        with self._lock:
            if self._running:
                raise ConflictError("请等待当前分类完成")
            with self.prefs.db.transaction():
                self.prefs.write(_TRACE, "1" if enabled else "0")
            self._trace = enabled
            return self.state()

    def state(self) -> ClassificationState:
        with self._lock:
            pending, failed, done, retrying = self.repo.counts()
            last = self._last
            result = None
            if last:
                result = (
                    (
                        f"缓存 {last.cached} 条 · AI 分类 {last.classified} 条 · 失败 {last.failed} 条"
                        + (f" · 无法判断 {last.abstained} 条" if last.abstained else "")
                        + (
                            f" · 跳过 {last.skipped + last.filtered} 条"
                            if last.skipped + last.filtered
                            else ""
                        )
                        + f" · {last.duration_ms / 1000:.1f} 秒"
                    )
                    if last.total
                    else "暂无符合条件的待分类活动"
                )
            return ClassificationState(
                config=self._config.model_copy(deep=True),
                running=self._running or self._manual,
                retrying=retrying,
                last_checked=self._last_checked,
                last_run=last.id if last else None,
                last_result=result,
                trace_enabled=self._trace,
                monitor_error=self._monitor_error,
                pending=pending,
                failed=failed,
                classified=done,
                error=self._error,
            )

    def configure(self, config: ClassificationSettings) -> ClassificationState:
        with self._lock:
            old = self._config
            if config == old:
                return self.state()
            with self.prefs.db.transaction():
                self.prefs.write(_KEY, config.model_dump_json())
                if (
                    (config.enabled and not old.enabled)
                    or old.minimum_seconds != config.minimum_seconds
                    or old.multipurpose != config.multipurpose
                ):
                    self.repo.requeue(include_filtered=True)
            # Even off -> on during one request must invalidate the old response.
            self._config = config.model_copy(deep=True)
            self._error = None
            self._wake.set()
            return self.state()

    def request_run(self, *, retry: bool) -> ClassificationState:
        with self._lock:
            if self._running or self._manual:
                raise ConflictError("正在处理窗口活动")
            if retry:
                if not self._config.enabled:
                    raise ConflictError("请先开启窗口自动分类")
                self.repo.requeue()
            self._manual = True
            self._wake.set()
            return self.state()

    def process(self) -> None:
        with self._lock:
            if self._running or self._stop.is_set():
                return
            self._running = True
            config = self._config
            started = time.monotonic()
            self._last_checked = format_utc_us(self.prefs.db.clock.now_utc())
            execution = Execution(self._last_checked, self._manual)
            self._manual = False
            tracing = self._trace

        def current() -> bool:
            return not self._stop.is_set() and self._config is config

        unavailable = threading.Event()

        def complete(prompt: str) -> str:
            if not current() or not config.enabled or unavailable.is_set():
                if stats := model_metrics.get():
                    stats.error = "DEFERRED" if unavailable.is_set() else "STOPPED"
                raise ValidationError("已停止分类")
            try:
                return self._complete(prompt, current)
            except (ValidationError, OSError):
                # The provider exhausted its transport retries. Defer remaining requests.
                unavailable.set()
                raise

        try:
            while current():
                with self._lock:
                    if not current():
                        return
                    batch = self.repo.take(config)
                execution.items.extend(batch.outcomes)
                batch.outcomes.clear()
                if batch.items:
                    unique = batch.unique()
                    execution.groups += len(unique)
                    try:
                        results = classify(
                            unique,
                            batch.tree,
                            batch.descriptions,
                            config.long_seconds,
                            complete,
                            batch.calls,
                            time.monotonic,
                            execution.trace if tracing else None,
                        )
                        with self._lock:
                            if not current():
                                execution.error = REASONS["STOPPED"]
                                execution.items.extend(
                                    ClassificationItem(item.id, "skipped", error="STOPPED")
                                    for item in batch.items
                                )
                                return
                            self.repo.finish(batch, results, config.interval_minutes)
                            execution.items.extend(batch.outcomes)
                    except Exception as exc:
                        code = "DATABASE" if isinstance(exc, sqlite3.Error) else "INTERNAL"
                        execution.items.extend(
                            ClassificationItem(item.id, "failed", error=code)
                            for item in batch.items
                        )
                        raise
                    finally:
                        execution.calls.extend(batch.calls)
                if batch.size < PAGE or unavailable.is_set():
                    return
        except Exception as exc:
            execution.error = REASONS["DATABASE" if isinstance(exc, sqlite3.Error) else "INTERNAL"]
            raise
        finally:
            try:
                self._record(execution, started)
            finally:
                with self._lock:
                    self._running = False

    def _record(self, execution: Execution, started: float) -> None:
        elapsed = round((time.monotonic() - started) * 1000)
        warning = None
        try:
            self.monitor.cleanup()
        except Exception:
            warning = "分类监控清理失败"
        if not execution.items and not execution.error and execution.trigger == "auto":
            if warning:
                with self._lock:
                    self._monitor_error = warning
            return
        summary = execution.summary(elapsed)
        try:
            self.monitor.save(summary, execution)
            if execution.raw and not summary.trace:
                warning = "原始轨迹写入失败"
        except Exception:
            warning = "分类监控写入失败。本次详情不可用"
        with self._lock:
            self._last = summary
            self._error = summary.error
            self._monitor_error = warning

    def _loop(self) -> None:
        while not self._stop.is_set():
            self._wake.clear()
            try:
                self.process()
            except Exception:
                # process() records the safe failure category. Never log raw exceptions.
                with self._lock:
                    self._error = self._error or "处理窗口活动失败。将在下个周期重试。"
            if not self._stop.is_set():
                self._wake.wait(self._config.interval_minutes * 60)

    def start(self) -> None:
        self._thread = threading.Thread(
            target=self._loop, name="lifeprism-classification", daemon=True
        )
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()
        self._wake.set()
        if self._thread:
            self._thread.join()
            self._thread = None
