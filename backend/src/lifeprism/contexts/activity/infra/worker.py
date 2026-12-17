"""One scheduler per locked data directory. No database lock spans a model call."""

from __future__ import annotations

import threading
from collections.abc import Callable

from lifeprism.contexts.activity.application.classification import classify
from lifeprism.contexts.activity.infra.classification import PAGE, ClassificationRepository
from lifeprism.contexts.activity.infra.review import ActivityReview
from lifeprism.infra.preferences import ClassificationSettings, ClassificationState, Preferences
from lifeprism.shared import ConflictError, ValidationError

_KEY = "classification.v1"


class ClassificationWorker:
    def __init__(self, prefs: Preferences, complete: Callable[[str, Callable[[], bool]], str]):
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

    def state(self) -> ClassificationState:
        with self._lock:
            pending, failed, done = self.repo.counts()
            return ClassificationState(
                config=self._config.model_copy(deep=True),
                running=self._running,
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
            if retry:
                if not self._config.enabled:
                    raise ConflictError("请先开启窗口自动分类")
                if self._running:
                    raise ConflictError("正在处理窗口活动")
                self.repo.requeue()
            self._wake.set()
            return self.state()

    def process(self) -> None:
        with self._lock:
            if self._running or self._stop.is_set():
                return
            self._running = True
            self._error = None
            config = self._config

        def current() -> bool:
            return not self._stop.is_set() and self._config is config

        unavailable = threading.Event()

        def complete(prompt: str) -> str:
            if not current() or not config.enabled or unavailable.is_set():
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
                if batch.items:
                    results = classify(
                        batch.unique(),
                        batch.tree,
                        batch.descriptions,
                        config.long_seconds,
                        complete,
                    )
                    with self._lock:
                        if not current():
                            return
                        failed = self.repo.finish(batch, results, config.interval_minutes)
                        if failed:
                            self._error = "部分活动未能分类。请检查模型连接或返回格式。连续三次失败后可手动补分。"
                if batch.size < PAGE or unavailable.is_set():
                    return
        finally:
            with self._lock:
                self._running = False

    def _loop(self) -> None:
        while not self._stop.is_set():
            self._wake.clear()
            try:
                self.process()
            except Exception:
                # Never log prompts, responses or titles. Unfinished rows remain durable.
                with self._lock:
                    self._error = "处理窗口活动失败。将在下个周期重试。"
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
