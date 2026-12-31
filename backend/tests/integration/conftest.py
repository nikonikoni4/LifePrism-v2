"""Scoped fallback for hosts without Windows DPAPI. Windows exercises real DPAPI."""

import secrets
import sys

import pytest
from cryptography.hazmat.primitives.ciphers.aead import AESGCM


@pytest.fixture
def recovery_protection(monkeypatch: pytest.MonkeyPatch) -> None:
    if sys.platform == "win32":
        return
    cipher = AESGCM(secrets.token_bytes(32))

    def protect(data: bytes, context: bytes) -> bytes:
        nonce = secrets.token_bytes(12)
        return nonce + cipher.encrypt(nonce, data, context)

    def unprotect(data: bytes, context: bytes) -> bytes:
        return cipher.decrypt(data[:12], data[12:], context)

    monkeypatch.setattr("lifeprism.contexts.sync.infra.s3_recovery.protect_recovery", protect)
    monkeypatch.setattr("lifeprism.contexts.sync.infra.s3_recovery.unprotect_recovery", unprotect)
