"""Test the platform boundary without touching a user authenticator."""

import hashlib
import json
import secrets
from pathlib import Path
from unittest.mock import MagicMock, patch

import pytest
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from fido2.cose import ES256
from fido2.ctap2.extensions import (
    AuthenticatorExtensionsPRFOutputs,
    AuthenticatorExtensionsPRFValues,
)
from fido2.utils import websafe_encode
from fido2.webauthn import (
    AttestedCredentialData,
    AuthenticationExtensionsClientOutputs,
    AuthenticationResponse,
    AuthenticatorAssertionResponse,
    AuthenticatorData,
    CollectedClientData,
    PublicKeyCredentialRequestOptions,
)

from lifeprism.infra.s3_hello import HelloRecovery
from lifeprism.shared import ValidationError


def test_device_bound_assertion_and_sealed_key(tmp_path: Path) -> None:
    hello = HelloRecovery(tmp_path)
    secret = ec.generate_private_key(ec.SECP256R1())
    cred = AttestedCredentialData.create(
        bytes(16), secrets.token_bytes(32), ES256.from_cryptography_key(secret.public_key())
    )
    flags = AuthenticatorData.FLAG.UV | AuthenticatorData.FLAG.UP
    rp_hash = hashlib.sha256(b"lifeprism.localhost").digest()
    platform = MagicMock()
    platform.make_credential.return_value.response.attestation_object.auth_data = AuthenticatorData(
        rp_hash + bytes([flags | AuthenticatorData.FLAG.AT]) + bytes(4) + cred
    )
    prf = secrets.token_bytes(32)

    def get(options: PublicKeyCredentialRequestOptions) -> MagicMock:
        client_data = CollectedClientData(
            json.dumps(
                {
                    "type": "webauthn.get",
                    "challenge": websafe_encode(options.challenge),
                    "origin": "https://lifeprism.localhost",
                }
            ).encode()
        )
        auth_data = AuthenticatorData(rp_hash + bytes([flags]) + bytes(4))
        assertion = AuthenticatorAssertionResponse(
            client_data=client_data,
            authenticator_data=auth_data,
            signature=secret.sign(auth_data + client_data.hash, ec.ECDSA(hashes.SHA256())),
        )
        selected = MagicMock()
        selected.get_response.return_value = AuthenticationResponse(
            raw_id=cred.credential_id,
            response=assertion,
            client_extension_results=AuthenticationExtensionsClientOutputs(
                {
                    "prf": AuthenticatorExtensionsPRFOutputs(
                        results=AuthenticatorExtensionsPRFValues(first=prf)
                    )
                }
            ),
        )
        return selected

    platform.get_assertion.side_effect = get
    with patch("lifeprism.infra.s3_hello._client", return_value=platform):
        rk = secrets.token_bytes(16)
        vault = secrets.token_hex(16)
        hello.save(vault, b"header", hello.unlock(), rk)
        assert hello.read(vault, b"header", hello.unlock()) == rk
        assert platform.get_assertion.call_count == 2
        platform.make_credential.assert_called_once()
        assert all(rk not in path.read_bytes() for path in hello.root.iterdir())
        with pytest.raises(ValidationError, match="Original key required"):
            hello.read(vault, b"header", secrets.token_bytes(32))
        flags = AuthenticatorData.FLAG.UP
        with pytest.raises(ValidationError, match="Device-bound"):
            hello.unlock()
        platform.get_assertion.side_effect = OSError
        with pytest.raises(ValidationError, match="Verification failed"):
            hello.unlock()
