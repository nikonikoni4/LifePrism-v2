"""Gate recovery management with native Windows Hello. Protect LP2 with current-user DPAPI."""

from __future__ import annotations

import hashlib
import secrets
from contextlib import suppress
from pathlib import Path

from lifeprism.contexts.sync.infra.s3_keystore import protect_recovery, unprotect_recovery
from lifeprism.infra.s3_hello import read_legacy_copy
from lifeprism.infra.windows_consent import verify_user
from lifeprism.shared import ValidationError

_MAGIC = b"LP2-DPAPI-v2|"


class HelloRecovery:
    def __init__(self, root: Path) -> None:
        self.root = root / ".s3-hello"

    def unlock(self) -> VerifiedRecovery:
        return VerifiedRecovery(self)

    def path_for(self, vault: str, header: bytes) -> Path:
        return self.root / (vault + "-" + hashlib.sha256(header).hexdigest() + ".sealed")

    def present(self, vault: str) -> bool:
        return any(self.root.glob(vault + "-*.sealed"))

    def forget(self, vault: str, keep: bytes | None = None) -> None:
        for path in self.root.glob(vault + "-*.sealed"):
            if keep is None or path != self.path_for(vault, keep):
                path.unlink(missing_ok=True)


class VerifiedRecovery:
    """Scoped to one service operation. Never cache it on the service."""

    def __init__(self, store: HelloRecovery) -> None:
        verify_user()
        self.store = store

    @staticmethod
    def _context(vault: str, header: bytes) -> bytes:
        return vault.encode() + b"|" + hashlib.sha256(header).digest()

    def save(self, vault: str, header: bytes, rk: bytes) -> None:
        path = self.store.path_for(vault, header)
        # Keep the atomic replacement in this directory without extending an
        # already long vault-id + header-digest filename beyond Windows MAX_PATH.
        tmp = path.with_name("." + secrets.token_hex(12) + ".tmp")
        context = self._context(vault, header)
        try:
            self.store.root.mkdir(exist_ok=True)
            if len(rk) != 16:
                raise ValueError("Invalid recovery key")
            tmp.write_bytes(_MAGIC + protect_recovery(rk, context))
            data = tmp.read_bytes()
            if (
                not data.startswith(_MAGIC)
                or unprotect_recovery(data[len(_MAGIC) :], context) != rk
            ):
                raise ValueError("Failed recovery key readback")
            tmp.replace(path)
        except Exception:
            with suppress(OSError):
                tmp.unlink(missing_ok=True)
            raise ValidationError(
                "Cannot save encrypted key", code="S3_RECOVERY_SAVE_FAILED"
            ) from None

    def read(self, vault: str, header: bytes) -> bytes:
        try:
            data = self.store.path_for(vault, header).read_bytes()
            if data.startswith(_MAGIC):
                rk = unprotect_recovery(data[len(_MAGIC) :], self._context(vault, header))
                if len(rk) != 16:
                    raise ValueError("Invalid recovery key")
                return rk
            # v1 is exactly nonce(12) + encrypted LP2(16) + GCM tag(16).
            if len(data) != 44:
                raise ValueError("Invalid legacy copy")
            rk = read_legacy_copy((self.store.root / "credential").read_bytes(), data, header)
        except Exception:
            raise ValidationError("Original key required", code="S3_RECOVERY_REQUIRED") from None
        self.save(vault, header, rk)
        return rk
