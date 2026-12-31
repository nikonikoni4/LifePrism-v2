"""Windows platform WebAuthn PRF. Never use the PIN, or a cached verification flag."""

from __future__ import annotations

import hashlib
import secrets
import sys
from pathlib import Path

from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from fido2.client import DefaultClientDataCollector, WebAuthnClient
from fido2.webauthn import (
    AttestedCredentialData,
    AuthenticatorData,
    PublicKeyCredentialCreationOptions,
    PublicKeyCredentialRequestOptions,
)

from lifeprism.shared import ValidationError

_RP = "lifeprism.localhost"
_ORIGIN = "https://" + _RP


def _client() -> WebAuthnClient:
    if sys.platform != "win32":
        raise ValidationError("Windows Hello unavailable", code="S3_HELLO_UNAVAILABLE")
    from fido2.client.windows import WindowsClient

    return WindowsClient(DefaultClientDataCollector(_ORIGIN))


def _verified(data: AuthenticatorData) -> None:
    if (
        not data.is_user_verified()
        or not data.is_user_present()
        or data.is_backup_eligible()
        or data.rp_id_hash != hashlib.sha256(_RP.encode()).digest()
    ):
        raise ValidationError(
            "Device-bound user verification required", code="S3_HELLO_UNAVAILABLE"
        )


class HelloRecovery:
    def __init__(self, root: Path) -> None:
        self.root = root / ".s3-hello"

    def unlock(self) -> bytes:
        try:
            return self._assert(_client())
        except ValidationError:
            raise
        except Exception:
            raise ValidationError("Verification failed", code="S3_HELLO_FAILED") from None

    def _assert(self, client: WebAuthnClient) -> bytes:
        self.root.mkdir(exist_ok=True)
        path = self.root / "credential"
        if not path.exists():
            response = client.make_credential(
                PublicKeyCredentialCreationOptions.from_dict(
                    {
                        "rp": {"id": _RP, "name": "LifePrism"},
                        "user": {
                            "id": secrets.token_bytes(32),
                            "name": "LifePrism",
                            "displayName": "LifePrism 恢复密钥",
                        },
                        "challenge": secrets.token_bytes(32),
                        "pubKeyCredParams": [
                            {"type": "public-key", "alg": -7},
                            {"type": "public-key", "alg": -257},
                        ],
                        "authenticatorSelection": {
                            "authenticatorAttachment": "platform",
                            "userVerification": "required",
                            "residentKey": "discouraged",
                        },
                        "extensions": {"prf": {"eval": {"first": secrets.token_bytes(32)}}},
                    }
                )
            )
            data = response.response.attestation_object.auth_data
            _verified(data)
            if not data.credential_data:
                raise ValidationError("Missing platform credential", code="S3_HELLO_UNAVAILABLE")
            tmp = path.with_suffix(".tmp")
            tmp.write_bytes(data.credential_data)
            tmp.replace(path)
        cred = AttestedCredentialData(path.read_bytes())
        challenge = secrets.token_bytes(32)
        auth = client.get_assertion(
            PublicKeyCredentialRequestOptions.from_dict(
                {
                    "rpId": _RP,
                    "challenge": challenge,
                    "userVerification": "required",
                    "hints": ["client-device"],
                    "allowCredentials": [
                        {"type": "public-key", "id": cred.credential_id, "transports": ["internal"]}
                    ],
                    "extensions": {
                        "prf": {
                            "eval": {
                                "first": hashlib.sha256(
                                    b"LifePrism/LP2/v1" + cred.credential_id
                                ).digest()
                            }
                        }
                    },
                }
            )
        ).get_response(0)
        assertion = auth.response
        signed = assertion.authenticator_data
        _verified(signed)
        if (
            auth.raw_id != cred.credential_id
            or assertion.client_data.challenge != challenge
            or assertion.client_data.origin != _ORIGIN
            or assertion.client_data.type != "webauthn.get"
        ):
            raise ValidationError("Wrong credential", code="S3_HELLO_FAILED")
        cred.public_key.verify(signed + assertion.client_data.hash, assertion.signature)
        prf = auth.client_extension_results.prf
        if not prf or not prf.results or len(prf.results.first) != 32:
            raise ValidationError("Platform PRF unavailable", code="S3_HELLO_UNAVAILABLE")
        return bytes(prf.results.first)

    def _path(self, vault: str, header: bytes) -> Path:
        return self.root / (vault + "-" + hashlib.sha256(header).hexdigest() + ".sealed")

    def present(self, vault: str) -> bool:
        return any(self.root.glob(vault + "-*.sealed"))

    def save(self, vault: str, header: bytes, key: bytes, rk: bytes) -> None:
        self.root.mkdir(exist_ok=True)
        path = self._path(vault, header)
        nonce = secrets.token_bytes(12)
        tmp = path.with_suffix(".tmp")
        tmp.write_bytes(nonce + AESGCM(key).encrypt(nonce, rk, header))
        tmp.replace(path)
        if self.read(vault, header, key) != rk:
            raise ValidationError("Key not persisted", code="S3_HELLO_FAILED")

    def read(self, vault: str, header: bytes, key: bytes) -> bytes:
        try:
            data = self._path(vault, header).read_bytes()
            return AESGCM(key).decrypt(data[:12], data[12:], header)
        except Exception:
            raise ValidationError("Original key required", code="S3_RECOVERY_REQUIRED") from None

    def forget(self, vault: str, keep: bytes | None = None) -> None:
        for path in self.root.glob(vault + "-*.sealed"):
            if keep is None or path != self._path(vault, keep):
                path.unlink(missing_ok=True)
