from __future__ import annotations

from collections.abc import Sequence
from dataclasses import dataclass
from typing import Literal, Protocol

from lifeprism.contexts.sync.domain.pairing import validate_display_name
from lifeprism.shared import (
    InstanceId,
    UtcTimestamp,
    parse_utc_us,
    require_identifier,
    require_valid_utf8,
)

MAX_DEVICE_NAME_LENGTH = 64
LOCAL_DEVICE_SCOPE = "local"
LAN_DEVICE_SCOPE = "lan"

DevicePlatform = Literal["windows", "ios", "unknown"]
_ALLOWED_PLATFORMS = frozenset({"windows", "ios", "unknown"})


def validate_device_name(raw: str) -> str:
    """Validate and trim a user-editable local device name (1..64 Unicode scalars)."""
    require_valid_utf8(raw, "device_name")
    cleaned = raw.strip()
    if not cleaned:
        raise ValueError("设备名称不能为空")
    if len(cleaned) > MAX_DEVICE_NAME_LENGTH:
        raise ValueError(f"设备名称长度不能超过 {MAX_DEVICE_NAME_LENGTH} 个字符")
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in cleaned):
        raise ValueError("设备名称不能包含控制字符")
    return cleaned


def validate_device_platform(raw: str) -> DevicePlatform:
    """Validate a display-only platform label (never used for write authority)."""
    if raw not in _ALLOWED_PLATFORMS:
        raise ValueError(f"Invalid device platform: {raw!r}")
    if raw == "windows":
        return "windows"
    if raw == "ios":
        return "ios"
    return "unknown"


def normalize_default_device_name(raw: str | None, *, fallback: str) -> str:
    """Sanitize a system-supplied hostname/device label into a valid 1..64 scalar name."""
    checked_fallback = validate_device_name(fallback)
    if raw is None:
        return checked_fallback
    try:
        require_valid_utf8(raw, "device_name")
    except ValueError:
        return checked_fallback
    sanitized = "".join(" " if (ord(ch) < 32 or ord(ch) == 127) else ch for ch in raw).strip()
    if not sanitized:
        return checked_fallback
    clipped = sanitized[:MAX_DEVICE_NAME_LENGTH].strip()
    return clipped if clipped else checked_fallback


def short_instance_suffix(instance_id: str) -> str:
    """Extract a concise stable disambiguator suffix from an instance_id."""
    text = instance_id.strip()
    if "#" in text:
        suffix = text.split("#", 1)[1]
        if suffix:
            return suffix[:6]
    return text[:6]


@dataclass(frozen=True, slots=True)
class LocalDeviceProfile:
    """Mutable human-readable identity metadata attached to an immutable instance_id."""

    instance_id: InstanceId
    device_name: str
    platform: DevicePlatform

    def __post_init__(self) -> None:
        require_identifier(str(self.instance_id), "LocalDeviceProfile instance_id")
        cleaned = validate_device_name(self.device_name)
        if cleaned != self.device_name:
            raise ValueError("LocalDeviceProfile device_name must be trimmed")
        validate_device_platform(self.platform)


@dataclass(frozen=True, slots=True)
class KnownDevice:
    """Local-only cached mapping from an instance_id to its human-readable name within a scope."""

    scope: str
    instance_id: InstanceId
    display_name: str
    platform: DevicePlatform
    updated_at: UtcTimestamp
    last_seen_at: UtcTimestamp | None = None

    def __post_init__(self) -> None:
        scope_cleaned = require_identifier(self.scope, "KnownDevice scope")
        if scope_cleaned != self.scope or len(self.scope) > 128:
            raise ValueError("KnownDevice scope must be a trimmed identifier <= 128 chars")
        require_identifier(str(self.instance_id), "KnownDevice instance_id")
        # Allow reading legacy <=128-char paired peer labels while new edits enforce <=64.
        cleaned = validate_display_name(self.display_name)
        if cleaned != self.display_name:
            raise ValueError("KnownDevice display_name must be trimmed")
        validate_device_platform(self.platform)
        parse_utc_us(self.updated_at)
        if self.last_seen_at is not None:
            parse_utc_us(self.last_seen_at)


def _scope_priority(scope: str) -> int:
    if scope == LOCAL_DEVICE_SCOPE:
        return 0
    if scope == LAN_DEVICE_SCOPE:
        return 1
    return 2


def deduplicate_known_devices(devices: Sequence[KnownDevice]) -> list[KnownDevice]:
    """Select one canonical display record per instance_id, preferring local > lan > latest."""
    best: dict[str, KnownDevice] = {}
    for item in devices:
        key = str(item.instance_id)
        prev = best.get(key)
        if prev is None:
            best[key] = item
            continue
        item_rank = (
            _scope_priority(item.scope),
            -1 if str(item.updated_at) > str(prev.updated_at) else 0,
        )
        prev_rank = (
            _scope_priority(prev.scope),
            -1 if str(prev.updated_at) > str(item.updated_at) else 0,
        )
        if item_rank < prev_rank:
            best[key] = item
    return sorted(
        best.values(),
        key=lambda d: (_scope_priority(d.scope), d.display_name.casefold(), str(d.instance_id)),
    )


def format_device_label(instance_id: str, known_devices: Sequence[KnownDevice]) -> str:
    """Resolve an instance_id to a human-readable label, disambiguating duplicate names."""
    canonical = deduplicate_known_devices(known_devices)
    by_id = {str(d.instance_id): d for d in canonical}
    target = by_id.get(instance_id)
    if target is None:
        return instance_id
    duplicates = sum(
        1 for d in canonical if d.display_name.casefold() == target.display_name.casefold()
    )
    if duplicates > 1:
        return f"{target.display_name} ({short_instance_suffix(instance_id)})"
    return target.display_name


class KnownDeviceRepository(Protocol):
    """Outbound persistence port for local device name and scoped known-device directory."""

    def get_local_device_name(self) -> str | None: ...

    def set_local_device_name(self, name: str) -> None: ...

    def upsert_known_device(self, device: KnownDevice) -> KnownDevice: ...

    def list_known_devices(self, *, scope: str | None = None) -> list[KnownDevice]: ...
