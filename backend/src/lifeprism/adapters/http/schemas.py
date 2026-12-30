from __future__ import annotations

from dataclasses import dataclass
from typing import Annotated, Self

from pydantic import (
    BaseModel,
    ConfigDict,
    Field,
    StrictBool,
    StrictInt,
    StrictStr,
    model_validator,
)

from lifeprism.contexts.diary.application import DiaryDeleteResult, DiarySaveResult
from lifeprism.contexts.diary.domain import (
    DiaryConflictCopy,
    DiaryEntry,
    MirrorAction,
    MirrorStatus,
)
from lifeprism.contexts.media.domain import MediaAttachment, MediaKind
from lifeprism.contexts.mood.domain import MoodEntry, MoodFactor, MoodWord
from lifeprism.contexts.sync.application import PeerLiveActivity
from lifeprism.contexts.sync.domain import (
    MAX_DEVICE_NAME_LENGTH,
    MDNS_SERVICE_TYPE,
    SYNC_PROTOCOL_VERSION,
    DevicePlatform,
    KnownDevice,
    LocalDeviceProfile,
    PairedPeer,
    PairingChallenge,
    format_device_label,
)
from lifeprism.shared import ExpectedVersion, InstanceId, ResourceState

# Semantic OpenAPI time/date annotations (kept in adapter layer; runtime coercion unchanged).
LocalDateField = Annotated[
    str,
    Field(
        json_schema_extra={
            "format": "date",
            "x-timezone": "local",
            "description": "Local civil calendar date (YYYY-MM-DD).",
        }
    ),
]
StrictLocalDateField = Annotated[
    StrictStr,
    Field(
        json_schema_extra={
            "format": "date",
            "x-timezone": "local",
            "description": "Local civil calendar date (YYYY-MM-DD).",
        }
    ),
]
CanonicalUtcField = Annotated[
    str,
    Field(
        json_schema_extra={
            "format": "date-time",
            "x-timezone": "UTC",
            "description": "Canonical 27-char UTC timestamp (YYYY-MM-DDTHH:MM:SS.ffffffZ).",
        }
    ),
]
OffsetTimestampField = Annotated[
    StrictStr,
    Field(
        json_schema_extra={
            "format": "date-time",
            "x-timezone": "offset-or-UTC",
            "description": "Timezone-aware ISO-8601 timestamp (Z or ±HH:MM), normalized to canonical UTC.",
        }
    ),
]
OffsetTimestampStrField = Annotated[
    str,
    Field(
        json_schema_extra={
            "format": "date-time",
            "x-timezone": "offset-or-UTC",
            "description": "Timezone-aware ISO-8601 timestamp (Z or ±HH:MM), normalized to canonical UTC.",
        }
    ),
]
UtcEpochMsField = Annotated[
    int,
    Field(
        ge=0,
        le=253402300799999,
        json_schema_extra={
            "x-unit": "milliseconds",
            "x-timezone": "UTC",
            "description": "Unix epoch timestamp in UTC milliseconds.",
        },
    ),
]


class HealthResponse(BaseModel):
    status: str
    instance_id: str
    current_sync_seq: int
    sync_revisions: dict[str, int] = Field(default_factory=dict)
    registered_tables: list[str]
    mirror_enabled: bool
    mirror_pending_count: int = 0
    mirror_review_count: int = 0
    mirror_errors: dict[str, str]


class OccBaselineQuery(BaseModel):
    """Reusable mandatory OCC baseline query parameters for HTTP DELETE endpoints."""

    model_config = ConfigDict(extra="forbid")

    expected_state: ResourceState
    expected_sync_seq: int
    expected_instance_id: str

    @model_validator(mode="after")
    def _validate_occ_baseline(self) -> Self:
        self.to_expected_version()
        return self

    def to_expected_version(self) -> ExpectedVersion:
        return ExpectedVersion(
            instance_id=InstanceId(self.expected_instance_id),
            state=self.expected_state,
            sync_seq=self.expected_sync_seq,
        )


class DiarySaveRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    content_md: StrictStr
    expected_state: ResourceState
    expected_sync_seq: StrictInt
    expected_instance_id: StrictStr

    @model_validator(mode="after")
    def _validate_occ_baseline(self) -> Self:
        self.to_expected_version()
        return self

    def to_expected_version(self) -> ExpectedVersion:
        return ExpectedVersion(
            instance_id=InstanceId(self.expected_instance_id),
            state=self.expected_state,
            sync_seq=self.expected_sync_seq,
        )


class DiaryResponse(BaseModel):
    date: LocalDateField
    content_md: str
    content_hash: str
    word_count: int
    created_at: CanonicalUtcField
    updated_at: CanonicalUtcField
    updated_by: str
    sync_seq: int
    instance_id: str

    @classmethod
    def from_entity(cls, entry: DiaryEntry, *, instance_id: InstanceId) -> DiaryResponse:
        return cls(
            date=str(entry.date),
            content_md=entry.content_md,
            content_hash=entry.content_hash,
            word_count=entry.word_count,
            created_at=str(entry.created_at),
            updated_at=str(entry.updated_at),
            updated_by=str(entry.updated_by),
            sync_seq=entry.sync_seq,
            instance_id=str(instance_id),
        )


class DiarySaveResponse(DiaryResponse):
    mirror_status: MirrorStatus
    mirror_error_code: str | None = None
    mirror_error: str | None = None

    @classmethod
    def from_result(
        cls,
        result: DiarySaveResult,
        *,
        instance_id: InstanceId,
    ) -> DiarySaveResponse:
        entry = result.entry
        return cls(
            date=str(entry.date),
            content_md=entry.content_md,
            content_hash=entry.content_hash,
            word_count=entry.word_count,
            created_at=str(entry.created_at),
            updated_at=str(entry.updated_at),
            updated_by=str(entry.updated_by),
            sync_seq=entry.sync_seq,
            instance_id=str(instance_id),
            mirror_status=result.mirror.status,
            mirror_error_code=result.mirror.error_code,
            mirror_error=result.mirror.error,
        )


class DiaryDeleteResponse(BaseModel):
    date: LocalDateField
    deleted: bool
    resource_state: ResourceState
    sync_seq: int
    instance_id: str
    deleted_at: CanonicalUtcField | None = None
    mirror_status: MirrorStatus = "disabled"
    mirror_error_code: str | None = None
    mirror_error: str | None = None

    @classmethod
    def from_result(cls, result: DiaryDeleteResult) -> DiaryDeleteResponse:
        return cls(
            date=str(result.date),
            deleted=result.deleted,
            resource_state=result.resource_state,
            sync_seq=result.sync_seq,
            instance_id=str(result.instance_id),
            deleted_at=str(result.deleted_at) if result.deleted_at is not None else None,
            mirror_status=result.mirror.status,
            mirror_error_code=result.mirror.error_code,
            mirror_error=result.mirror.error,
        )


class DiaryConflictResponse(BaseModel):
    id: str
    diary_date: LocalDateField
    content_md: str
    content_hash: str
    source_device: str
    source_device_label: str | None = None
    source_updated_at: CanonicalUtcField
    resolved_at: CanonicalUtcField | None
    is_resolved: bool
    created_at: CanonicalUtcField
    updated_at: CanonicalUtcField

    @classmethod
    def from_entity(
        cls,
        conflict: DiaryConflictCopy,
        *,
        source_device_label: str | None = None,
    ) -> DiaryConflictResponse:
        return cls(
            id=conflict.id,
            diary_date=str(conflict.diary_date),
            content_md=conflict.content_md,
            content_hash=conflict.content_hash,
            source_device=str(conflict.source_device),
            source_device_label=source_device_label,
            source_updated_at=str(conflict.source_updated_at),
            resolved_at=str(conflict.resolved_at) if conflict.resolved_at is not None else None,
            is_resolved=conflict.is_resolved,
            created_at=str(conflict.created_at),
            updated_at=str(conflict.updated_at),
        )


class MirrorReconcileRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    date: StrictLocalDateField | None = None
    force: StrictBool = False


class MirrorReconcileResponse(BaseModel):
    actions: dict[str, MirrorAction]
    errors: dict[str, str]


class MediaAttachmentResponse(BaseModel):
    id: str
    owner_type: str
    owner_id: str
    sha256: str
    media_kind: MediaKind
    ext: str
    mime_type: str
    size_bytes: int
    sort_order: int
    transcript_text: str | None
    created_at: CanonicalUtcField
    updated_at: CanonicalUtcField
    updated_by: str
    deleted_at: CanonicalUtcField | None
    sync_seq: int

    @classmethod
    def from_entity(cls, item: MediaAttachment) -> MediaAttachmentResponse:
        return cls(
            id=item.id,
            owner_type=item.owner_type,
            owner_id=item.owner_id,
            sha256=str(item.sha256),
            media_kind=item.media_kind,
            ext=item.ext,
            mime_type=item.mime_type,
            size_bytes=item.size_bytes,
            sort_order=item.sort_order,
            transcript_text=item.transcript_text,
            created_at=str(item.created_at),
            updated_at=str(item.updated_at),
            updated_by=str(item.updated_by),
            deleted_at=str(item.deleted_at) if item.deleted_at is not None else None,
            sync_seq=item.sync_seq,
        )


class MediaDeleteResponse(BaseModel):
    id: str
    deleted: bool


class UpdateTranscriptRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    transcript_text: StrictStr | None


class UpdateSortOrderRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    sort_order: StrictInt


class MoodEntryCreateRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    id: StrictStr | None = None
    score: StrictInt
    mood_words: list[StrictStr] = []
    factors: list[StrictStr] = []
    content: StrictStr = ""
    occurred_at: OffsetTimestampField | None = None


class MoodEntryUpdateRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    score: StrictInt | None = None
    mood_words: list[StrictStr] | None = None
    factors: list[StrictStr] | None = None
    content: StrictStr | None = None
    occurred_at: OffsetTimestampField | None = None


class MoodEntryResponse(BaseModel):
    id: str
    score: int
    mood_words: list[str]
    factors: list[str]
    content: str
    occurred_at: CanonicalUtcField
    created_at: CanonicalUtcField
    updated_at: CanonicalUtcField
    updated_by: str
    sync_seq: int

    @classmethod
    def from_entity(cls, entry: MoodEntry) -> MoodEntryResponse:
        return cls(
            id=entry.id,
            score=entry.score,
            mood_words=list(entry.mood_words),
            factors=list(entry.factors),
            content=entry.content,
            occurred_at=str(entry.occurred_at),
            created_at=str(entry.created_at),
            updated_at=str(entry.updated_at),
            updated_by=str(entry.updated_by),
            sync_seq=entry.sync_seq,
        )


class MoodDeleteResponse(BaseModel):
    id: str
    deleted: bool


class MoodWordCreateRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    name: StrictStr
    icon: StrictStr = "Sparkles"
    color: StrictStr = "#94a3b8"
    suggested_score: StrictInt = 50
    sort_order: StrictInt | None = None


class MoodWordUpdateRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    name: StrictStr | None = None
    icon: StrictStr | None = None
    color: StrictStr | None = None
    suggested_score: StrictInt | None = None
    sort_order: StrictInt | None = None


class MoodWordResponse(BaseModel):
    id: str
    name: str
    icon: str
    color: str
    suggested_score: int
    sort_order: int
    created_at: CanonicalUtcField
    updated_at: CanonicalUtcField
    sync_seq: int

    @classmethod
    def from_entity(cls, word: MoodWord) -> MoodWordResponse:
        return cls(
            id=word.id,
            name=word.name,
            icon=word.icon,
            color=word.color,
            suggested_score=word.suggested_score,
            sort_order=word.sort_order,
            created_at=str(word.created_at),
            updated_at=str(word.updated_at),
            sync_seq=word.sync_seq,
        )


class MoodFactorCreateRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    name: StrictStr
    sort_order: StrictInt | None = None


class MoodFactorUpdateRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    name: StrictStr | None = None
    sort_order: StrictInt | None = None


class MoodFactorResponse(BaseModel):
    id: str
    name: str
    sort_order: int
    created_at: CanonicalUtcField
    updated_at: CanonicalUtcField
    sync_seq: int

    @classmethod
    def from_entity(cls, factor: MoodFactor) -> MoodFactorResponse:
        return cls(
            id=factor.id,
            name=factor.name,
            sort_order=factor.sort_order,
            created_at=str(factor.created_at),
            updated_at=str(factor.updated_at),
            sync_seq=factor.sync_seq,
        )


class MoodLexiconReorderRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    ordered_ids: list[StrictStr]


class KnownDeviceResponse(BaseModel):
    scope: str
    instance_id: str
    display_name: str
    resolved_label: str
    platform: DevicePlatform
    last_seen_at: CanonicalUtcField | None
    updated_at: CanonicalUtcField

    @classmethod
    def from_domain(
        cls,
        device: KnownDevice,
        *,
        all_devices: list[KnownDevice],
    ) -> KnownDeviceResponse:
        return cls(
            scope=device.scope,
            instance_id=str(device.instance_id),
            display_name=device.display_name,
            resolved_label=format_device_label(str(device.instance_id), all_devices),
            platform=device.platform,
            last_seen_at=str(device.last_seen_at) if device.last_seen_at is not None else None,
            updated_at=str(device.updated_at),
        )


class DeviceIdentityResponse(BaseModel):
    instance_id: str
    device_name: str
    platform: DevicePlatform
    known_devices: list[KnownDeviceResponse]

    @classmethod
    def from_domain(
        cls,
        profile: LocalDeviceProfile,
        known_devices: list[KnownDevice],
    ) -> DeviceIdentityResponse:
        return cls(
            instance_id=str(profile.instance_id),
            device_name=profile.device_name,
            platform=profile.platform,
            known_devices=[
                KnownDeviceResponse.from_domain(d, all_devices=known_devices) for d in known_devices
            ],
        )


class UpdateDeviceNameRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    device_name: StrictStr = Field(min_length=1, max_length=MAX_DEVICE_NAME_LENGTH)


class PairingChallengeCreateRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    ttl_seconds: StrictInt = 300
    cert_fingerprint: StrictStr | None = None


class PairingChallengeResponse(BaseModel):
    pair_code: str
    host_instance_id: str
    protocol_version: int
    expires_at: CanonicalUtcField
    cert_fingerprint: str | None

    @classmethod
    def from_domain(cls, challenge: PairingChallenge) -> PairingChallengeResponse:
        return cls(
            pair_code=challenge.pair_code,
            host_instance_id=str(challenge.host_instance_id),
            protocol_version=challenge.protocol_version,
            expires_at=str(challenge.expires_at),
            cert_fingerprint=(
                str(challenge.cert_fingerprint) if challenge.cert_fingerprint is not None else None
            ),
        )


class PairedPeerResponse(BaseModel):
    peer_id: str
    peer_instance_id: str
    display_name: str
    created_at: CanonicalUtcField
    last_seen_at: CanonicalUtcField | None
    last_hello_at: CanonicalUtcField | None = None
    last_sync_at: CanonicalUtcField | None = None
    last_activity_at: CanonicalUtcField | None = None
    last_remote_ip: str | None = None
    is_online: bool = False
    revoked_at: CanonicalUtcField | None
    is_revoked: bool

    @classmethod
    def from_domain(
        cls,
        peer: PairedPeer,
        *,
        activity: PeerLiveActivity | None = None,
        is_online: bool = False,
    ) -> PairedPeerResponse:
        return cls(
            peer_id=peer.peer_id,
            peer_instance_id=str(peer.peer_instance_id),
            display_name=peer.display_name,
            created_at=str(peer.created_at),
            last_seen_at=str(peer.last_seen_at) if peer.last_seen_at is not None else None,
            last_hello_at=(
                str(activity.last_hello_at)
                if activity is not None and activity.last_hello_at is not None
                else None
            ),
            last_sync_at=(
                str(activity.last_sync_at)
                if activity is not None and activity.last_sync_at is not None
                else None
            ),
            last_activity_at=(
                str(activity.last_activity_at)
                if activity is not None and activity.last_activity_at is not None
                else None
            ),
            last_remote_ip=activity.last_remote_ip if activity is not None else None,
            is_online=is_online and not peer.is_revoked,
            revoked_at=str(peer.revoked_at) if peer.revoked_at is not None else None,
            is_revoked=peer.is_revoked,
        )


@dataclass(frozen=True, slots=True)
class SyncHostRuntimeInfo:
    """Read-only runtime snapshot of the LAN Sync Host injected into local Electron API."""

    enabled: bool
    port: int | None = None
    tls_fingerprint: str | None = None
    mdns_service_type: str = MDNS_SERVICE_TYPE
    mdns_service_name: str | None = None
    lan_addresses: tuple[str, ...] = ()
    error_code: str | None = None
    error_detail: str | None = None


class SyncHostInfoResponse(BaseModel):
    host_instance_id: str
    protocol_version: int
    enabled: bool
    port: int | None
    tls_fingerprint: str | None
    mdns_service_type: str
    mdns_service_name: str | None
    lan_addresses: list[str]
    error_code: str | None = None
    error_detail: str | None = None

    @classmethod
    def from_runtime(
        cls,
        *,
        host_instance_id: str,
        info: SyncHostRuntimeInfo | None,
    ) -> SyncHostInfoResponse:
        if info is None:
            return cls(
                host_instance_id=host_instance_id,
                protocol_version=SYNC_PROTOCOL_VERSION,
                enabled=False,
                port=None,
                tls_fingerprint=None,
                mdns_service_type=MDNS_SERVICE_TYPE,
                mdns_service_name=None,
                lan_addresses=[],
                error_code=None,
                error_detail=None,
            )
        return cls(
            host_instance_id=host_instance_id,
            protocol_version=SYNC_PROTOCOL_VERSION,
            enabled=info.enabled,
            port=info.port,
            tls_fingerprint=info.tls_fingerprint,
            mdns_service_type=info.mdns_service_type,
            mdns_service_name=info.mdns_service_name,
            lan_addresses=list(info.lan_addresses),
            error_code=info.error_code,
            error_detail=info.error_detail,
        )
