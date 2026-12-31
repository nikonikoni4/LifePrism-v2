from __future__ import annotations

import base64
import ctypes
import json
import os
import sys
import threading
from ctypes import wintypes
from pathlib import Path
from typing import Any, cast, override

from lifeprism.contexts.sync.domain.s3_models import (
    S3KeyStoreUnavailableError,
    decode_strict_base64,
    encode_strict_base64,
)
from lifeprism.contexts.sync.domain.s3_wal import S3KeyMaterial, S3KeyStorePort
from lifeprism.shared import DataIntegrityError, ValidationError, require_identifier, sha256_text

_DPAPI_ENTROPY_PREFIX = b"LifePrism-S3-KeyStore-v1|"
_CRYPTPROTECT_UI_FORBIDDEN = 0x01


def _serialize_operational_key_material(material: S3KeyMaterial) -> bytes:
    """Serialize operational device key material (NEVER includes admin_seed_32b!)."""
    payload: dict[str, object] = {
        "vault_id": material.vault_id,
        "rdk_b64": encode_strict_base64(material.rdk_32b),
        "admin_pubkey_b64": encode_strict_base64(material.admin_pubkey_32b),
        "local_slot_id": material.local_slot_id,
        "device_seed_b64": (
            encode_strict_base64(material.device_seed_32b)
            if material.device_seed_32b is not None
            else None
        ),
        "device_pubkey_b64": (
            encode_strict_base64(material.device_pubkey_32b)
            if material.device_pubkey_32b is not None
            else None
        ),
    }
    return json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")


def _deserialize_operational_key_material(raw: bytes) -> S3KeyMaterial:
    try:
        parsed = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise DataIntegrityError(
            "Corrupt S3 key material payload", code="CORRUPT_KEY_MATERIAL"
        ) from exc
    if not isinstance(parsed, dict):
        raise DataIntegrityError("Invalid S3 key material root", code="CORRUPT_KEY_MATERIAL")
    obj = cast(dict[str, Any], parsed)
    if obj.get("admin_seed_b64") is not None:
        raise DataIntegrityError(
            "Persisted S3 key material must never carry admin_seed_b64",
            code="ADMIN_SEED_PERSISTENCE_FORBIDDEN",
        )
    return S3KeyMaterial(
        vault_id=str(obj["vault_id"]),
        rdk_32b=decode_strict_base64(str(obj["rdk_b64"]), "rdk_b64", expected_len=32),
        admin_pubkey_32b=decode_strict_base64(
            str(obj["admin_pubkey_b64"]), "admin_pubkey_b64", expected_len=32
        ),
        local_slot_id=str(obj["local_slot_id"]) if obj.get("local_slot_id") is not None else None,
        device_seed_32b=(
            decode_strict_base64(str(obj["device_seed_b64"]), "device_seed_b64", expected_len=32)
            if obj.get("device_seed_b64") is not None
            else None
        ),
        device_pubkey_32b=(
            decode_strict_base64(
                str(obj["device_pubkey_b64"]), "device_pubkey_b64", expected_len=32
            )
            if obj.get("device_pubkey_b64") is not None
            else None
        ),
    )


if sys.platform == "win32":

    class _DataBlob(ctypes.Structure):
        _fields_ = [
            ("cbData", wintypes.DWORD),
            ("pbData", ctypes.POINTER(ctypes.c_char)),
        ]

    _crypt32 = ctypes.WinDLL("crypt32", use_last_error=True)
    _kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)

    _crypt32.CryptProtectData.argtypes = [
        ctypes.POINTER(_DataBlob),
        wintypes.LPCWSTR,
        ctypes.POINTER(_DataBlob),
        wintypes.LPVOID,
        wintypes.LPVOID,
        wintypes.DWORD,
        ctypes.POINTER(_DataBlob),
    ]
    _crypt32.CryptProtectData.restype = wintypes.BOOL

    _crypt32.CryptUnprotectData.argtypes = [
        ctypes.POINTER(_DataBlob),
        ctypes.POINTER(wintypes.LPWSTR),
        ctypes.POINTER(_DataBlob),
        wintypes.LPVOID,
        wintypes.LPVOID,
        wintypes.DWORD,
        ctypes.POINTER(_DataBlob),
    ]
    _crypt32.CryptUnprotectData.restype = wintypes.BOOL

    _kernel32.LocalFree.argtypes = [wintypes.HLOCAL]
    _kernel32.LocalFree.restype = wintypes.HLOCAL

    def _dpapi_protect(plaintext: bytes, entropy: bytes) -> bytes:
        in_buf = ctypes.create_string_buffer(plaintext, len(plaintext))
        ent_buf = ctypes.create_string_buffer(entropy, len(entropy))
        in_blob = _DataBlob(len(plaintext), ctypes.cast(in_buf, ctypes.POINTER(ctypes.c_char)))
        ent_blob = _DataBlob(len(entropy), ctypes.cast(ent_buf, ctypes.POINTER(ctypes.c_char)))
        out_blob = _DataBlob()
        ok = _crypt32.CryptProtectData(
            ctypes.byref(in_blob),
            "LifePrism S3 Device Key",
            ctypes.byref(ent_blob),
            None,
            None,
            _CRYPTPROTECT_UI_FORBIDDEN,
            ctypes.byref(out_blob),
        )
        if not ok:
            err = ctypes.get_last_error()
            raise S3KeyStoreUnavailableError(
                f"Windows DPAPI CryptProtectData failed (win32 error {err})"
            )
        try:
            return ctypes.string_at(out_blob.pbData, out_blob.cbData)
        finally:
            if out_blob.pbData:
                _kernel32.LocalFree(out_blob.pbData)

    def _dpapi_unprotect(ciphertext: bytes, entropy: bytes) -> bytes:
        in_buf = ctypes.create_string_buffer(ciphertext, len(ciphertext))
        ent_buf = ctypes.create_string_buffer(entropy, len(entropy))
        in_blob = _DataBlob(len(ciphertext), ctypes.cast(in_buf, ctypes.POINTER(ctypes.c_char)))
        ent_blob = _DataBlob(len(entropy), ctypes.cast(ent_buf, ctypes.POINTER(ctypes.c_char)))
        out_blob = _DataBlob()
        ok = _crypt32.CryptUnprotectData(
            ctypes.byref(in_blob),
            None,
            ctypes.byref(ent_blob),
            None,
            None,
            _CRYPTPROTECT_UI_FORBIDDEN,
            ctypes.byref(out_blob),
        )
        if not ok:
            err = ctypes.get_last_error()
            raise S3KeyStoreUnavailableError(
                f"Windows DPAPI CryptUnprotectData failed (win32 error {err})"
            )
        try:
            return ctypes.string_at(out_blob.pbData, out_blob.cbData)
        finally:
            if out_blob.pbData:
                _kernel32.LocalFree(out_blob.pbData)
else:  # pragma: no cover - non-Windows fallback

    def _dpapi_protect(plaintext: bytes, entropy: bytes) -> bytes:
        _ = (plaintext, entropy)
        raise S3KeyStoreUnavailableError("Windows DPAPI is only available on win32")

    def _dpapi_unprotect(ciphertext: bytes, entropy: bytes) -> bytes:
        _ = (ciphertext, entropy)
        raise S3KeyStoreUnavailableError("Windows DPAPI is only available on win32")


class WindowsDpapiS3KeyStore(S3KeyStorePort):
    """Windows DPAPI-encrypted operational S3 device key store (zero admin_seed_32b persistence)."""

    def __init__(self, root_dir: Path) -> None:
        self._root = root_dir.resolve()
        self._root.mkdir(parents=True, exist_ok=True)
        self._lock = threading.RLock()

    def _path_for(self, key_ref: str) -> Path:
        checked = require_identifier(key_ref, "key_ref")
        digest = str(sha256_text(checked))
        return self._root / f"{digest}.dpapi"

    def _entropy_for(self, key_ref: str) -> bytes:
        return _DPAPI_ENTROPY_PREFIX + key_ref.encode("utf-8")

    @override
    def save(self, key_ref: str, material: S3KeyMaterial) -> None:
        checked = require_identifier(key_ref, "key_ref")
        raw = bytearray(_serialize_operational_key_material(material))
        try:
            protected = _dpapi_protect(bytes(raw), self._entropy_for(checked))
        finally:
            for i in range(len(raw)):
                raw[i] = 0
        with self._lock:
            target = self._path_for(checked)
            tmp = target.with_suffix(".dpapi.tmp")
            try:
                tmp.write_bytes(protected)
                os.replace(tmp, target)
            except OSError as exc:
                tmp.unlink(missing_ok=True)
                raise S3KeyStoreUnavailableError(
                    f"Failed persisting DPAPI key file: {exc}"
                ) from exc

    @override
    def load(self, key_ref: str) -> S3KeyMaterial | None:
        checked = require_identifier(key_ref, "key_ref")
        with self._lock:
            target = self._path_for(checked)
            if not target.exists():
                return None
            try:
                protected = target.read_bytes()
            except OSError as exc:
                raise S3KeyStoreUnavailableError(f"Failed reading DPAPI key file: {exc}") from exc
        plain = bytearray(_dpapi_unprotect(protected, self._entropy_for(checked)))
        try:
            return _deserialize_operational_key_material(bytes(plain))
        finally:
            for i in range(len(plain)):
                plain[i] = 0

    @override
    def delete(self, key_ref: str) -> None:
        checked = require_identifier(key_ref, "key_ref")
        with self._lock:
            target = self._path_for(checked)
            if target.exists():
                try:
                    size = target.stat().st_size
                    if size > 0:
                        target.write_bytes(b"\x00" * size)
                except OSError:
                    pass
                target.unlink(missing_ok=True)


def load_legacy_file_keystore_entry(
    legacy_root: Path, key_ref: str
) -> tuple[Path, S3KeyMaterial] | None:
    """Read a legacy Phase 3 `.key.json` entry (stripping any legacy admin_seed_b64) for migration."""
    checked = require_identifier(key_ref, "key_ref")
    digest = str(sha256_text(checked))
    path = legacy_root.resolve() / f"{digest}.key.json"
    if not path.exists():
        return None
    try:
        obj = cast(dict[str, Any], json.loads(path.read_text(encoding="utf-8")))
        material = S3KeyMaterial(
            vault_id=str(obj["vault_id"]),
            rdk_32b=base64.b64decode(str(obj["rdk_b64"]), validate=True),
            admin_pubkey_32b=base64.b64decode(str(obj["admin_pubkey_b64"]), validate=True),
            local_slot_id=(
                str(obj["local_slot_id"]) if obj.get("local_slot_id") is not None else None
            ),
            device_seed_32b=(
                base64.b64decode(str(obj["device_seed_b64"]), validate=True)
                if obj.get("device_seed_b64") is not None
                else None
            ),
            device_pubkey_32b=(
                base64.b64decode(str(obj["device_pubkey_b64"]), validate=True)
                if obj.get("device_pubkey_b64") is not None
                else None
            ),
        )
        return path, material
    except (OSError, ValueError, KeyError, ValidationError) as exc:
        raise DataIntegrityError(
            f"Legacy key file unreadable or invalid: {exc}",
            code="LEGACY_KEYSTORE_CORRUPT",
        ) from exc


def wipe_and_unlink_legacy_key_file(path: Path) -> None:
    """Best-effort overwrite and delete a migrated legacy `.key.json` file."""
    if not path.exists():
        return
    try:
        size = path.stat().st_size
        if size > 0:
            path.write_bytes(b"\x00" * size)
    except OSError:
        pass
    path.unlink(missing_ok=True)


def protect_connection(data: bytes) -> bytes:
    return _dpapi_protect(data, b"LifePrism-S3-connection-v1")


def unprotect_connection(data: bytes) -> bytes:
    return _dpapi_unprotect(data, b"LifePrism-S3-connection-v1")


def protect_recovery(data: bytes, context: bytes) -> bytes:
    return _dpapi_protect(data, b"LifePrism-S3-LP2-v2|" + context)


def unprotect_recovery(data: bytes, context: bytes) -> bytes:
    return _dpapi_unprotect(data, b"LifePrism-S3-LP2-v2|" + context)
