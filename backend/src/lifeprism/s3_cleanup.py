"""Explicitly confirmed cleanup outside the append-only sync engine."""

from __future__ import annotations

import secrets
from typing import TYPE_CHECKING

from lifeprism.adapters.sync.s3_client import BotocoreS3Client
from lifeprism.contexts.sync.domain.s3_models import (
    DEVICE_ROSTER_REL_KEY,
    LPE2_MAX_ENVELOPE_LEN,
    LPE2_SIGNER_ADMIN,
    VAULT_HEADER_REL_KEY,
    S3PreconditionFailedError,
    VaultHeader,
)
from lifeprism.contexts.sync.domain.s3_wal import device_manifest_rel_key
from lifeprism.shared import ValidationError

if TYPE_CHECKING:
    from lifeprism.s3_service import S3Service


def _probe(client: BotocoreS3Client) -> None:
    path = "_probes/" + secrets.token_hex(20) + "/conditional-delete.bin"
    tag = client.put_object(path, secrets.token_bytes(32), if_none_match="*").etag
    if not tag:
        raise ValueError
    try:
        client.delete_if_unchanged(path, '"' + secrets.token_hex(16) + '"')
    except S3PreconditionFailedError:
        client.delete_if_unchanged(path, tag)
        if client.head_object(path) is None:
            return
    raise ValueError


def checked_inventory(service: S3Service, client: BotocoreS3Client) -> dict[str, str]:
    """Only authenticated objects of this vault. Never enumerate the entire bucket."""
    app = service.app
    st = app.s3_state_store.get_state()
    if (
        not st
        or not st.vault_id
        or not st.local_slot_id
        or not st.key_ref
        or st.remote_halt_reason
        or st.read_only_restore_only
    ):
        raise ValueError
    vault = st.vault_id
    material = app.s3_key_store.load(st.key_ref)
    cp = app.s3_state_store.get_roster_checkpoint(vault)
    if not material or material.vault_id != vault or not cp:
        raise ValueError
    devices = {d.slot_id: d.cert.device_pubkey_bytes for d in cp[0].verified_roster.devices}
    if not any(
        d.slot_id == st.local_slot_id and d.role == "windows_primary" and d.status == "active"
        for d in cp[0].verified_roster.devices
    ):
        raise ValueError
    header = client.get_object(VAULT_HEADER_REL_KEY, max_bytes=LPE2_MAX_ENVELOPE_LEN)
    if not header or not header.etag:
        raise ValueError
    vh = VaultHeader.from_bytes(header.body)
    if vh.vault_id != vault or vh.vault_admin_pubkey_bytes != material.admin_pubkey_32b:
        raise ValueError
    with app.db.read() as conn:
        verified = {
            str(r[0]): str(r[1])
            for r in conn.execute(
                "SELECT blinded_rel_key,remote_etag FROM s3_uploaded_blobs WHERE vault_id=? AND bucket_fingerprint=? AND full_verified=1",
                (vault, st.bucket_fingerprint),
            )
        }
    items: dict[str, str] = {}
    for prefix in ("devices/", "blobs/", "rosters/", "snapshots/"):
        token = None
        while True:
            page = client.list_objects(prefix, continuation_token=token)
            for entry in page.objects:
                name = entry.rel_key
                if not name.startswith(prefix) or not entry.etag or name in items:
                    raise ValueError
                if prefix == "blobs/" and name.endswith(".lpb"):
                    if verified.get(name) != entry.etag:
                        raise ValueError
                    items[name] = entry.etag
                elif name.endswith(".lpe"):
                    items[name] = entry.etag
            if not page.is_truncated:
                break
            if not page.next_continuation_token or page.next_continuation_token == token:
                raise ValueError
            token = page.next_continuation_token
    # A phone may have published since this PC last pulled. Never erase an unseen head.
    observed = {
        c.slot_id: c.observed_manifest_etag for c in app.s3_state_store.list_device_cursors(vault)
    }
    observed[st.local_slot_id] = st.local_manifest_etag
    for entry in cp[0].verified_roster.devices:
        if entry.status != "active":
            continue
        manifest = device_manifest_rel_key(entry.slot_id)
        if items.get(manifest) != observed.get(entry.slot_id):
            raise ValueError
    if not cp[1]:
        raise ValueError
    items[DEVICE_ROSTER_REL_KEY] = cp[1]
    for name, tag in items.items():
        if name.startswith("blobs/"):
            continue
        obj = client.get_object(name, if_match=tag, max_bytes=LPE2_MAX_ENVELOPE_LEN)
        if not obj or obj.etag != tag:
            raise ValueError
        info = service.crypto.parse_lpe2_header(obj.body)
        signer = (
            material.admin_pubkey_32b
            if info.signer_kind == LPE2_SIGNER_ADMIN
            else devices[info.signer_slot_id_hex]
        )
        service.crypto.open_lpe2(
            obj.body,
            vault_id=vault,
            rel_key=name,
            expected_signer_kind=info.signer_kind,
            expected_signer_slot_id_hex=info.signer_slot_id_hex,
            signer_pubkey_32b=signer,
            rdk=material.rdk_32b,
        )
    items[VAULT_HEADER_REL_KEY] = header.etag
    _probe(client)
    return items


def remove_checked(client: BotocoreS3Client, items: dict[str, str]) -> None:
    for name, tag in items.items():
        head = client.head_object(name)
        if not head or head.etag != tag:
            raise ValidationError("Old vault changed", code="S3_CHANGE_CLEANUP")
    for name, tag in items.items():
        client.delete_if_unchanged(name, tag)
        if client.head_object(name) is not None:
            raise ValidationError("Cleanup incomplete", code="S3_CHANGE_CLEANUP")
