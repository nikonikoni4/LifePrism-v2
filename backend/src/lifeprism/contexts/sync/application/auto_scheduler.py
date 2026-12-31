"""Sample committed outbox versions. A rolled-back write can never wake a publisher."""

from __future__ import annotations

import threading
from collections.abc import Callable


class AutoSyncScheduler:
    def __init__(self, clock: Callable[[], float]) -> None:
        self.clock = clock
        self.pull_at = clock() + 3
        self.first: float | None = None
        self.edit_at = 0.0
        self.activity_at: float | None = None
        self.version = 0
        self.retry_at = 0.0
        self.failures = 0
        self.paused = False
        self.stop_event = threading.Event()
        self.thread: threading.Thread | None = None

    def reset(self) -> None:
        self.paused = False
        self.retry_at = 0
        self.failures = 0

    def tick(self, interactive: int, activity: int, run: Callable[[bool], None]) -> None:
        now = self.clock()
        if self.paused or now < self.retry_at:
            return
        if not interactive:
            self.first = None
        elif self.first is None or self.version != interactive:
            if self.first is None:
                self.first = now
            self.edit_at = min(now + 20, self.first + 120)
        self.version = interactive
        if not activity:
            self.activity_at = None
        elif self.activity_at is None:
            self.activity_at = now + 900
        push = (self.first is not None and now >= self.edit_at) or (
            self.activity_at is not None and now >= self.activity_at
        )
        if not push and now < self.pull_at:
            return
        try:
            run(push)
        except Exception as exc:
            self.failed(exc)
            return
        self.succeeded(pushed=push)

    def succeeded(self, *, pushed: bool) -> None:
        """Start fresh timing windows after either an automatic or a manual cycle."""
        self.reset()
        self.pull_at = self.clock() + 600
        if pushed:
            self.first = self.activity_at = None

    def failed(self, exc: Exception) -> None:
        code = str(getattr(exc, "code", ""))
        if not (
            isinstance(exc, (TimeoutError, ConnectionError))
            or code
            in {
                "S3_TRANSPORT_ERROR",
                "S3_STORAGE_ERROR",
                "S3_AMBIGUOUS_WRITE",
                "S3_NETWORK_ERROR",
                "S3_TRANSIENT_ERROR",
                "S3_TIMEOUT",
                "S3_SERVER_ERROR",
                "SYNC_BUSY",
                "S3_THROTTLED",
            }
            or getattr(exc, "retryable", False)
        ):
            self.paused = True
            return
        self.retry_at = self.clock() + (30, 120, 300, 900)[min(self.failures, 3)]
        self.failures += 1

    def start(self, poll: Callable[[], None]) -> None:
        if self.thread is not None:
            return
        self.stop_event.clear()

        def loop() -> None:
            while not self.stop_event.wait(1):
                try:
                    poll()
                except Exception as exc:
                    self.failed(exc)

        self.thread = threading.Thread(target=loop, name="lifeprism-auto-sync", daemon=True)
        self.thread.start()

    def stop(self) -> None:
        self.stop_event.set()
        if self.thread is not None:
            self.thread.join()
            self.thread = None
