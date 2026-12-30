from __future__ import annotations

import io
import json
from base64 import b64encode
from collections.abc import Awaitable, Callable
from typing import Any, Literal

import segno
from fastapi import APIRouter, Request, Response
from pydantic import Field

from lifeprism.adapters.http.routes_sync_admin import ContainerDep, SyncHostInfoDep
from lifeprism.adapters.http.schemas import UtcEpochMsField
from lifeprism.contexts.activity.application.diagnostics import (
    ClassificationDetail,
    ClassificationPage,
)
from lifeprism.contexts.activity.domain.classification import Label
from lifeprism.contexts.chat.application.monitor import MonitorPage
from lifeprism.infra.preferences import (
    CaptureSettings,
    CaptureState,
    ClassificationSettings,
    ClassificationState,
    LocalModel,
    ModelSnapshot,
    ModelUpdate,
    Probe,
    ProbeResult,
    SyncHistory,
    disk_usage,
)
from lifeprism.shared import ConflictError, ValidationError
from lifeprism.shared.time import epoch_ns_to_utc, format_utc_us

router = APIRouter(prefix="/api/v1/settings", tags=["settings"])


class MonitorFilter(LocalModel):
    start: UtcEpochMsField
    end: UtcEpochMsField
    model: str | None = Field(default=None, min_length=1, max_length=160)
    tool: str | None = Field(default=None, min_length=1, max_length=128)
    offset: int = Field(default=0, ge=0, le=2147483647)
    limit: int = Field(default=15, ge=1, le=50)


@router.post("/agent-monitor")
def agent_monitor(body: MonitorFilter, container: ContainerDep) -> MonitorPage:
    if body.start >= body.end:
        raise ValidationError("查询结束时间必须晚于开始时间")
    return container.chat_monitor.page(
        format_utc_us(epoch_ns_to_utc(body.start * 1000000)),
        format_utc_us(epoch_ns_to_utc(body.end * 1000000)),
        body.model,
        body.tool,
        body.offset,
        body.limit,
    )


@router.get("/models")
def get_models(container: ContainerDep) -> ModelSnapshot:
    return container.models.snapshot()


@router.put("/models")
def update_models(body: ModelUpdate, container: ContainerDep) -> ModelSnapshot:
    return container.models.save(body)


@router.post("/models/probe")
def probe_models(body: Probe, container: ContainerDep) -> ProbeResult:
    return container.models.probe(body)


@router.get("/capture")
def capture(request: Request) -> CaptureState:
    read: Callable[[], CaptureState] | None = request.app.state.capture_reader
    if not read:
        raise ConflictError("采集运行时不可用")
    return read()


@router.put("/capture")
async def configure_capture(body: CaptureSettings, request: Request) -> CaptureState:
    write: Callable[[CaptureSettings], Awaitable[CaptureState]] | None = (
        request.app.state.capture_writer
    )
    if not write:
        raise ConflictError("采集运行时不可用")
    return await write(body)


class StorageUsage(LocalModel):
    database_bytes: int
    media_bytes: int
    screenshot_bytes: int
    diary_directory: str


class ClassificationFilter(LocalModel):
    start: UtcEpochMsField
    end: UtcEpochMsField
    trigger: Literal["auto", "manual"] | None
    status: Literal["success", "failed", "skipped", "partial"] | None
    offset: int = Field(ge=0, le=2147483647)
    limit: int = Field(ge=1, le=50)


class RunKey(LocalModel):
    id: str = Field(pattern=r"^[a-f0-9-]{36}$")


class TraceSetting(LocalModel):
    enabled: bool


@router.post("/classification/monitor")
def classification_monitor(
    body: ClassificationFilter, container: ContainerDep
) -> ClassificationPage:
    if body.start >= body.end:
        raise ValidationError("查询结束时间必须晚于开始时间")
    return container.classification.monitor.page(
        format_utc_us(epoch_ns_to_utc(body.start * 1000000)),
        format_utc_us(epoch_ns_to_utc(body.end * 1000000)),
        body.trigger,
        body.status,
        body.offset,
        body.limit,
    )


@router.post("/classification/detail")
def classification_detail(body: RunKey, container: ContainerDep) -> ClassificationDetail:
    return container.classification.monitor.detail(body.id)


@router.put("/classification/trace")
def classification_trace(body: TraceSetting, container: ContainerDep) -> ClassificationState:
    return container.classification.set_trace(body.enabled)


@router.get("/classification")
def classification(container: ContainerDep) -> ClassificationState:
    return container.classification.state()


@router.put("/classification")
def configure_classification(
    body: ClassificationSettings, container: ContainerDep
) -> ClassificationState:
    return container.classification.configure(body)


@router.post("/classification/run")
def run_classification(container: ContainerDep) -> ClassificationState:
    return container.classification.request_run(retry=False)


@router.post("/classification/retry")
def retry_classification(container: ContainerDep) -> ClassificationState:
    return container.classification.request_run(retry=True)


class ManualLabel(LocalModel):
    category_id: str
    subcategory_id: str | None


@router.put("/classification/labels/{activity_id}")
def correct_activity(activity_id: str, body: ManualLabel, container: ContainerDep) -> ManualLabel:
    container.classification.repo.correct(activity_id, Label(body.category_id, body.subcategory_id))
    return body


@router.get("/storage")
def storage_usage(container: ContainerDep) -> StorageUsage:
    paths = container.settings.paths
    size = 0
    for suffix in ("", "-wal", "-shm"):
        try:
            size += paths.db_path.with_name(paths.db_path.name + suffix).stat().st_size
        except FileNotFoundError:
            continue
    return StorageUsage(
        database_bytes=size,
        media_bytes=disk_usage(paths.media_dir),
        screenshot_bytes=disk_usage(paths.screenshots_dir),
        diary_directory=str(paths.diary_dir),
    )


@router.get("/history")
def sync_history(container: ContainerDep) -> SyncHistory:
    raw = container.preferences.history()
    if not raw.events:
        return raw
    known = container.device_identity.list_known_devices()
    from lifeprism.contexts.sync.domain import format_device_label

    resolved_events = [
        ev.model_copy(update={"device": format_device_label(ev.device_id, known)})
        if ev.device_id is not None
        else ev
        for ev in raw.events
    ]
    return SyncHistory(events=resolved_events)


class PairingImage(LocalModel):
    png: str
    url: str
    pair_code: str
    expires_at: str


@router.post("/pair")
def pairing_image(
    container: ContainerDep, sync_host_info: SyncHostInfoDep, response: Response, address: str
) -> PairingImage:
    host = sync_host_info
    if not host or not host.enabled or not host.tls_fingerprint or not host.port:
        raise ConflictError("局域网同步服务未开启")
    if address not in host.lan_addresses:
        raise ValidationError("请选择本机局域网地址")
    challenge = container.pairing_service.create_challenge(
        ttl_seconds=300, cert_fingerprint=host.tls_fingerprint
    )
    authority = f"[{address}]" if ":" in address else address
    url = f"https://{authority}:{host.port}"
    payload = json.dumps(
        dict(
            url=url,
            pair_code=challenge.pair_code,
            cert_fingerprint=host.tls_fingerprint,
            host_instance_id=str(container.instance_id),
        ),
        separators=(",", ":"),
    )
    image = io.BytesIO()
    qr: Any = segno.make_qr(payload)
    qr.save(image, kind="png", scale=5)
    response.headers["Cache-Control"] = "no-store"
    return PairingImage(
        png=b64encode(image.getvalue()).decode("ascii"),
        url=url,
        pair_code=challenge.pair_code,
        expires_at=challenge.expires_at,
    )
