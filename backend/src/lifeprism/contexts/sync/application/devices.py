from __future__ import annotations

from dataclasses import replace

from lifeprism.contexts.sync.domain.devices import (
    LAN_DEVICE_SCOPE,
    LOCAL_DEVICE_SCOPE,
    DevicePlatform,
    KnownDevice,
    KnownDeviceRepository,
    LocalDeviceProfile,
    deduplicate_known_devices,
    format_device_label,
    normalize_default_device_name,
    validate_device_name,
    validate_device_platform,
)
from lifeprism.contexts.sync.domain.pairing import PairedPeer, PairedPeerRepository
from lifeprism.shared import (
    ClockPort,
    InstanceId,
    SyncRole,
    UnitOfWork,
    ValidationError,
    format_utc_us,
    require_identifier,
)


class DeviceIdentityService:
    """Manage local device display name and known-device name resolution without mutating sync_seq."""

    def __init__(
        self,
        *,
        repo: KnownDeviceRepository,
        pairing_repo: PairedPeerRepository,
        uow: UnitOfWork,
        clock: ClockPort,
        local_instance_id: InstanceId,
        local_platform: DevicePlatform = "windows",
        default_device_name: str | None = None,
    ) -> None:
        self._repo = repo
        self._pairing_repo = pairing_repo
        self._uow = uow
        self._clock = clock
        self._local_instance_id = local_instance_id
        self._local_platform: DevicePlatform = validate_device_platform(local_platform)
        fallback = "Windows PC" if self._local_platform == "windows" else "iPhone"
        self._default_name = normalize_default_device_name(default_device_name, fallback=fallback)

    @property
    def local_instance_id(self) -> InstanceId:
        return self._local_instance_id

    def refresh_local_instance_id(self, new_instance_id: InstanceId) -> None:
        self._local_instance_id = new_instance_id

    @property
    def local_platform(self) -> DevicePlatform:
        return self._local_platform

    def get_local_profile(self) -> LocalDeviceProfile:
        """Return the persisted local device name, lazily initializing from the default name."""
        stored = self._repo.get_local_device_name()
        if stored is not None:
            try:
                cleaned = validate_device_name(stored)
                return LocalDeviceProfile(
                    instance_id=self._local_instance_id,
                    device_name=cleaned,
                    platform=self._local_platform,
                )
            except ValueError:
                pass

        now = format_utc_us(self._clock.now_utc())
        with self._uow.transaction():
            self._repo.set_local_device_name(self._default_name)
            self._repo.upsert_known_device(
                KnownDevice(
                    scope=LOCAL_DEVICE_SCOPE,
                    instance_id=self._local_instance_id,
                    display_name=self._default_name,
                    platform=self._local_platform,
                    last_seen_at=now,
                    updated_at=now,
                )
            )
        return LocalDeviceProfile(
            instance_id=self._local_instance_id,
            device_name=self._default_name,
            platform=self._local_platform,
        )

    def rename_local_device(self, new_name: str) -> LocalDeviceProfile:
        """Update the local human-readable name without altering instance_id, cursors, or sync_seq."""
        try:
            cleaned = validate_device_name(new_name)
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_DEVICE_NAME") from exc

        now = format_utc_us(self._clock.now_utc())
        with self._uow.transaction():
            self._repo.set_local_device_name(cleaned)
            self._repo.upsert_known_device(
                KnownDevice(
                    scope=LOCAL_DEVICE_SCOPE,
                    instance_id=self._local_instance_id,
                    display_name=cleaned,
                    platform=self._local_platform,
                    last_seen_at=now,
                    updated_at=now,
                )
            )
        return LocalDeviceProfile(
            instance_id=self._local_instance_id,
            device_name=cleaned,
            platform=self._local_platform,
        )

    def record_paired_peer(
        self,
        peer: PairedPeer,
        *,
        platform: DevicePlatform = "unknown",
    ) -> KnownDevice:
        """Record a freshly paired peer in the LAN known-device directory."""
        checked_platform = validate_device_platform(platform)
        now = format_utc_us(self._clock.now_utc())
        entry = KnownDevice(
            scope=LAN_DEVICE_SCOPE,
            instance_id=peer.peer_instance_id,
            display_name=peer.display_name,
            platform=checked_platform,
            last_seen_at=peer.last_seen_at or now,
            updated_at=now,
        )
        with self._uow.transaction():
            return self._repo.upsert_known_device(entry)

    def record_lan_peer_profile(
        self,
        authenticated_peer: PairedPeer,
        *,
        reported_instance_id: str,
        device_name: str,
        platform: str,
    ) -> LocalDeviceProfile:
        """Authenticate and persist a paired LAN peer's display profile, returning our local profile.

        Enforces strict identity binding: `reported_instance_id` must match the authenticated
        Bearer token's `peer_instance_id`. `platform` is strictly display metadata, never authority.
        """
        try:
            checked_reported = InstanceId(require_identifier(reported_instance_id, "instance_id"))
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_DEVICE_PROFILE") from exc

        if checked_reported != authenticated_peer.peer_instance_id:
            raise ValidationError(
                "instance_id does not match the paired device bound to this token",
                code="PEER_INSTANCE_MISMATCH",
            )

        try:
            cleaned_name = validate_device_name(device_name)
            checked_platform = validate_device_platform(platform)
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_DEVICE_PROFILE") from exc

        now = format_utc_us(self._clock.now_utc())
        with self._uow.transaction():
            existing_peer = self._pairing_repo.get(authenticated_peer.peer_id)
            if existing_peer is not None and not existing_peer.is_revoked:
                self._pairing_repo.save(
                    replace(existing_peer, display_name=cleaned_name, last_seen_at=now)
                )
            self._repo.upsert_known_device(
                KnownDevice(
                    scope=LAN_DEVICE_SCOPE,
                    instance_id=authenticated_peer.peer_instance_id,
                    display_name=cleaned_name,
                    platform=checked_platform,
                    last_seen_at=now,
                    updated_at=now,
                )
            )
        return self.get_local_profile()

    def record_s3_device_name(
        self,
        *,
        vault_id: str,
        instance_id: InstanceId,
        device_name: str,
        role: SyncRole,
    ) -> KnownDevice:
        """Record an authenticated S3 device's display name under `s3:<vault_id>` scope."""
        checked_vault = require_identifier(vault_id, "vault_id")
        try:
            cleaned_name = validate_device_name(device_name)
        except ValueError as exc:
            raise ValidationError(str(exc), code="INVALID_DEVICE_NAME") from exc
        platform: DevicePlatform = (
            "windows"
            if role == "windows_primary"
            else ("ios" if str(instance_id).startswith("ios#") else "unknown")
        )
        now = format_utc_us(self._clock.now_utc())
        entry = KnownDevice(
            scope=f"s3:{checked_vault}",
            instance_id=instance_id,
            display_name=cleaned_name,
            platform=platform,
            last_seen_at=now,
            updated_at=now,
        )
        with self._uow.transaction():
            return self._repo.upsert_known_device(entry)

    def list_known_devices(self, *, scope: str | None = None) -> list[KnownDevice]:
        """List known devices, including local identity and legacy paired-peer fallbacks."""
        local_profile = self.get_local_profile()
        rows = list(self._repo.list_known_devices(scope=scope))

        if scope is None or scope == LOCAL_DEVICE_SCOPE:
            has_local = any(
                d.scope == LOCAL_DEVICE_SCOPE and d.instance_id == self._local_instance_id
                for d in rows
            )
            if not has_local:
                now = format_utc_us(self._clock.now_utc())
                rows.append(
                    KnownDevice(
                        scope=LOCAL_DEVICE_SCOPE,
                        instance_id=local_profile.instance_id,
                        display_name=local_profile.device_name,
                        platform=local_profile.platform,
                        last_seen_at=now,
                        updated_at=now,
                    )
                )

        if scope is None or scope == LAN_DEVICE_SCOPE:
            existing_lan_ids = {str(d.instance_id) for d in rows if d.scope == LAN_DEVICE_SCOPE}
            for peer in self._pairing_repo.list_all(include_revoked=True):
                if str(peer.peer_instance_id) in existing_lan_ids:
                    continue
                rows.append(
                    KnownDevice(
                        scope=LAN_DEVICE_SCOPE,
                        instance_id=peer.peer_instance_id,
                        display_name=peer.display_name,
                        platform="ios"
                        if str(peer.peer_instance_id).startswith("ios#")
                        else "unknown",
                        last_seen_at=peer.last_seen_at,
                        updated_at=peer.last_seen_at or peer.created_at,
                    )
                )
                existing_lan_ids.add(str(peer.peer_instance_id))

        return deduplicate_known_devices(rows)

    def resolve_display_label(self, instance_id: str) -> str:
        """Resolve an instance_id to a human-readable label with duplicate disambiguation."""
        return format_device_label(instance_id, self.list_known_devices())
