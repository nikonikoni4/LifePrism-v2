"""Read-only compatibility with v1 Windows WebAuthn/PRF recovery copies."""

from __future__ import annotations

import hashlib
import secrets
import sys

from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from fido2.client import DefaultClientDataCollector, WebAuthnClient
from fido2.webauthn import (
    AttestedCredentialData,
    AuthenticatorData,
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


def read_legacy_copy(credential: bytes, data: bytes, header: bytes) -> bytes:
    cred = AttestedCredentialData(credential)
    key = _legacy_key(_client(), cred)
    return AESGCM(key).decrypt(data[:12], data[12:], header)


def _legacy_key(client: WebAuthnClient, cred: AttestedCredentialData) -> bytes:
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
