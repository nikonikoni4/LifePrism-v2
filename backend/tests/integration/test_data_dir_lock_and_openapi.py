from __future__ import annotations

import asyncio
import json
import os
import subprocess
import sys
import threading
from pathlib import Path

import pytest
from fastapi import FastAPI

from lifeprism.adapters.http import (
    build_canonical_local_openapi,
    create_http_app,
    export_canonical_local_openapi_json,
)
from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import (
    DataDirLock,
    DataDirLockedError,
    Settings,
    UnsafeDataPathError,
    guard_not_real_user_data,
)
from lifeprism.runtime import BackendRuntime, RuntimeConfig, rotate_backend_tls_identity

REPO_ROOT = Path(__file__).resolve().parents[3]
CONTRACT_OPENAPI_PATH = REPO_ROOT / "contracts" / "local-api.openapi.json"
EXPORT_SCRIPT_PATH = REPO_ROOT / "scripts" / "export_local_openapi.py"


def test_data_dir_lock_blocks_concurrent_same_dir_and_path_alias_but_allows_distinct_dirs(
    tmp_path: Path,
) -> None:
    dir_a = tmp_path / "AlphaDir"
    dir_b = tmp_path / "BetaDir"
    settings_a = Settings.for_testing(dir_a, device_prefix="win-a")
    settings_b = Settings.for_testing(dir_b, device_prefix="win-b")

    with AppContainer.build(settings_a, enable_diary_mirror=False) as app_a:
        # Direct second open in same process fails immediately.
        with pytest.raises(DataDirLockedError):
            AppContainer.build(settings_a, enable_diary_mirror=False)

        # Path alias with `..` (and case difference on Windows/macOS) hits the exact same lock.
        alias_dir = dir_a / "sub" / ".."
        if os.name == "nt":
            alias_dir = tmp_path / "alphadir"
        with pytest.raises(DataDirLockedError):
            AppContainer.build(
                Settings.for_testing(alias_dir, device_prefix="win-alias"),
                enable_diary_mirror=False,
            )

        # Certificate rotation must obey the exact same directory lock.
        with pytest.raises(DataDirLockedError):
            rotate_backend_tls_identity(settings_a)

        # Independent data directories never block each other.
        with AppContainer.build(settings_b, enable_diary_mirror=False) as app_b:
            assert app_a.instance_id != app_b.instance_id

    # After clean close, reopening the directory succeeds immediately.
    with AppContainer.build(settings_a, enable_diary_mirror=False) as reopened:
        assert reopened.instance_id is not None


def test_data_dir_lock_enforces_cross_process_exclusion_and_releases_on_crash(
    tmp_path: Path,
) -> None:
    data_dir = tmp_path / "cross-proc"
    holder_script = """
import os, sys
from pathlib import Path
from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import Settings

settings = Settings.for_testing(Path(sys.argv[1]), device_prefix="win-holder")
app = AppContainer.build(settings, enable_diary_mirror=False)
print("LOCKED", flush=True)
cmd = sys.stdin.readline().strip()
if cmd == "crash":
    os._exit(99)
app.close()
"""
    env = dict(os.environ)
    env.pop("PYTEST_CURRENT_TEST", None)
    holder = subprocess.Popen(
        [sys.executable, "-c", holder_script, str(data_dir)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
    )
    try:
        assert holder.stdout is not None
        ready_lines: list[str] = []

        def _read_ready() -> None:
            assert holder.stdout is not None
            ready_lines.append(holder.stdout.readline().strip())

        reader = threading.Thread(target=_read_ready, daemon=True)
        reader.start()
        reader.join(timeout=15)
        assert not reader.is_alive(), "Timed out waiting for cross-process lock holder startup"
        ready_line = ready_lines[0] if ready_lines else ""
        assert ready_line == "LOCKED", (
            f"Holder failed to start: {holder.stderr.read() if holder.stderr else ''}"
        )

        # Second process (this test process) must fail immediately without waiting or breaking lock.
        with pytest.raises(DataDirLockedError):
            AppContainer.build(
                Settings.for_testing(data_dir, device_prefix="win-second"),
                enable_diary_mirror=False,
            )

        # Simulate abrupt crash (os._exit): kernel must immediately release the OS lock.
        assert holder.stdin is not None
        holder.stdin.write("crash\n")
        holder.stdin.flush()
        rc = holder.wait(timeout=10)
        assert rc == 99
    finally:
        if holder.poll() is None:
            holder.kill()
            holder.wait(timeout=5)

    # Lock file remains on disk, yet acquiring succeeds cleanly because OS lock is free.
    assert (data_dir / ".lifeprism.lock").exists()
    with AppContainer.build(
        Settings.for_testing(data_dir, device_prefix="win-recovered"),
        enable_diary_mirror=False,
    ) as recovered:
        assert recovered.instance_id is not None


def test_local_openapi_export_is_deterministic_across_hash_seeds_and_matches_contract(
    tmp_path: Path,
) -> None:
    settings = Settings.for_testing(tmp_path, device_prefix="win-spec")
    with AppContainer.build(settings, enable_diary_mirror=False) as container:
        app = create_http_app(container, allow_insecure_no_auth=True)
        in_proc_json = export_canonical_local_openapi_json(app)

    parsed = json.loads(in_proc_json)
    assert (
        parsed["paths"]["/api/v1/media/blobs/{sha256}"]["get"]["operationId"] == "get_blob_by_hash"
    )
    assert (
        parsed["paths"]["/api/v1/media/blobs/{sha256}"]["head"]["operationId"]
        == "head_blob_by_hash"
    )
    assert (
        parsed["paths"]["/api/v1/media/{attachment_id}/content"]["get"]["operationId"]
        == "get_media_content"
    )
    assert (
        parsed["paths"]["/api/v1/media/{attachment_id}/content"]["head"]["operationId"]
        == "head_media_content"
    )

    outputs: list[str] = []
    for seed in ("1", "2"):
        out_file = tmp_path / f"openapi-{seed}.json"
        env = dict(os.environ)
        env["PYTHONHASHSEED"] = seed
        env.pop("PYTEST_CURRENT_TEST", None)
        proc = subprocess.run(
            [sys.executable, str(EXPORT_SCRIPT_PATH), "--output", str(out_file)],
            capture_output=True,
            text=True,
            env=env,
            check=False,
        )
        assert proc.returncode == 0, f"export failed (seed={seed}): {proc.stderr}"
        outputs.append(out_file.read_text(encoding="utf-8"))

    assert outputs[0] == outputs[1] == in_proc_json
    assert CONTRACT_OPENAPI_PATH.exists(), "contracts/local-api.openapi.json must be checked in"
    assert CONTRACT_OPENAPI_PATH.read_text(encoding="utf-8") == in_proc_json


def test_real_user_data_guard_blocks_desktop_package_name(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    fake_appdata = tmp_path / "Roaming"
    fake_appdata.mkdir()
    monkeypatch.setenv("APPDATA", str(fake_appdata))
    with pytest.raises(UnsafeDataPathError):
        guard_not_real_user_data(fake_appdata / "lifeprism-desktop" / "data")


def test_runtime_stop_waits_for_inflight_mirror_retry_worker_before_releasing_dir_lock(
    tmp_path: Path,
) -> None:
    """P1-08 / LC-07: DataDirLock must stay held until an in-flight mirror worker thread exits."""
    settings = Settings.for_testing(tmp_path / "rt-lock", device_prefix="win-rt")
    worker_entered = threading.Event()
    release_worker = threading.Event()
    worker_finished = threading.Event()
    lock_held_during_worker: list[bool] = []

    async def _run() -> None:
        cfg = RuntimeConfig(
            settings=settings,
            sync_enabled=False,
            mdns_enabled=False,
            enable_diary_mirror=True,
            mirror_retry_interval_s=0.01,
            local_port=0,
        )
        runtime = BackendRuntime(cfg)
        await runtime.start()
        container = runtime.container
        assert container is not None
        assert container.diary_mirror is not None

        def _slow_retry_due() -> object:
            worker_entered.set()
            release_worker.wait(timeout=5.0)
            lock_held_during_worker.append(container.is_data_dir_locked)
            worker_finished.set()
            return type("Report", (), {"errors": {}})()

        container.diary_mirror.retry_due = _slow_retry_due  # type: ignore[method-assign]
        assert await asyncio.to_thread(worker_entered.wait, 5.0), "mirror worker never entered"

        stop_task = asyncio.create_task(runtime.stop())
        # Give stop() plenty of time to finish uvicorn shutdown and attempt container.close().
        await asyncio.sleep(0.8)
        assert not stop_task.done(), "runtime.stop() closed container before mirror worker finished"
        assert not worker_finished.is_set()
        assert container.is_data_dir_locked

        release_worker.set()
        await asyncio.wait_for(stop_task, timeout=5.0)
        assert worker_finished.is_set()
        assert lock_held_during_worker == [True]
        assert not container.is_data_dir_locked

    asyncio.run(_run())


def test_data_dir_lock_distinguishes_non_lock_os_error(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    """P2-08: Non-contention OS errors must not be misclassified as DataDirLockedError."""
    import ctypes
    import errno

    import lifeprism.infra.config.lock as lock_mod

    if sys.platform == "win32":

        class _FakeKernel32:
            def LockFileEx(self, *_args: object) -> int:
                ctypes.set_last_error(5)  # ERROR_ACCESS_DENIED (not lock contention)
                return 0

        monkeypatch.setattr(lock_mod, "_KERNEL32", _FakeKernel32())
    else:

        def _fake_flock(_fd: int, _op: int) -> None:
            raise OSError(errno.EIO, "Simulated I/O error")

        monkeypatch.setattr(lock_mod.fcntl, "flock", _fake_flock)

    lock_path = tmp_path / "io-err" / ".lifeprism.lock"
    with pytest.raises(OSError, match=r"LockFileEx failed|Simulated I/O error") as exc_info:
        DataDirLock.acquire(lock_path)
    assert not isinstance(exc_info.value, DataDirLockedError)


def test_openapi_canonicalizer_fails_if_known_media_duplicate_pair_changes() -> None:
    """CT-02: Canonicalizer must verify known GET/HEAD duplicate pairs still match upstream."""
    fake_app = FastAPI()

    @fake_app.get("/api/v1/media/blobs/{sha256}", operation_id="unique_get_blob")
    def _g1() -> dict[str, str]:
        return {}

    @fake_app.head("/api/v1/media/blobs/{sha256}", operation_id="unique_head_blob")
    def _h1() -> None:
        return None

    @fake_app.get("/api/v1/media/{attachment_id}/content", operation_id="unique_get_content")
    def _g2() -> dict[str, str]:
        return {}

    @fake_app.head("/api/v1/media/{attachment_id}/content", operation_id="unique_head_content")
    def _h2() -> None:
        return None

    with pytest.raises(ValueError, match="known media duplicate"):
        build_canonical_local_openapi(fake_app)
