"""Test the platform boundary without touching a user authenticator."""

import hashlib
import json
import secrets
import sys
from pathlib import Path
from unittest.mock import MagicMock, patch

import pytest
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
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

from lifeprism.contexts.sync.infra.s3_recovery import HelloRecovery
from lifeprism.infra.windows_consent import verify_user
from lifeprism.shared import ValidationError


@pytest.mark.usefixtures("recovery_protection")
def test_migrate_legacy_passkey_once(tmp_path: Path) -> None:
    hello = HelloRecovery(tmp_path)
    secret = ec.generate_private_key(ec.SECP256R1())
    cred = AttestedCredentialData.create(
        bytes(16), secrets.token_bytes(32), ES256.from_cryptography_key(secret.public_key())
    )
    flags = AuthenticatorData.FLAG.UV | AuthenticatorData.FLAG.UP
    rp_hash = hashlib.sha256(b"lifeprism.localhost").digest()
    platform = MagicMock()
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
    hello.root.mkdir()
    (hello.root / "credential").write_bytes(cred)
    rk = secrets.token_bytes(16)
    vault = secrets.token_hex(16)
    nonce = secrets.token_bytes(12)
    path = hello.path_for(vault, b"header")
    original = nonce + AESGCM(prf).encrypt(nonce, rk, b"header")
    path.write_bytes(original)
    with (
        patch("lifeprism.infra.s3_hello._client", return_value=platform),
        patch("lifeprism.contexts.sync.infra.s3_recovery.verify_user"),
    ):
        access = hello.unlock()
        flags = AuthenticatorData.FLAG.UP
        with pytest.raises(ValidationError, match="Original key required"):
            access.read(vault, b"header")
        assert path.read_bytes() == original
        flags |= AuthenticatorData.FLAG.UV
        with (
            patch(
                "lifeprism.contexts.sync.infra.s3_recovery.unprotect_recovery", side_effect=OSError
            ),
            pytest.raises(ValidationError, match="Cannot save"),
        ):
            access.read(vault, b"header")
        assert path.read_bytes() == original
        assert access.read(vault, b"header") == rk
        assert path.read_bytes() != original
        platform.get_assertion.reset_mock()
        assert hello.unlock().read(vault, b"header") == rk
        platform.get_assertion.assert_not_called()
        platform.make_credential.assert_not_called()
        assert all(rk not in file.read_bytes() for file in hello.root.iterdir())


@pytest.mark.usefixtures("recovery_protection")
def test_recovery_atomic_save_near_windows_path_limit(tmp_path: Path) -> None:
    vault = secrets.token_hex(16)
    header = b"test header"
    width = len(str(HelloRecovery(tmp_path).path_for(vault, header)).encode("utf-16-le")) // 2
    root = tmp_path / ("x" * max(1, 249 - width))
    root.mkdir()
    store = HelloRecovery(root)
    rk = secrets.token_bytes(16)
    with patch("lifeprism.contexts.sync.infra.s3_recovery.verify_user"):
        store.unlock().save(vault, header, rk)
        assert store.unlock().read(vault, header) == rk
    assert not list(store.root.glob("*.tmp"))


def test_local_verification_never_creates_a_passkey(tmp_path: Path) -> None:
    hello = HelloRecovery(tmp_path)
    with (
        patch("lifeprism.infra.s3_hello._client") as passkeys,
        patch("lifeprism.infra.windows_consent._consent", side_effect=[0, 0]) as verify,
    ):
        passkeys.return_value.make_credential.side_effect = OSError("NTE_NOT_SUPPORTED")
        hello.unlock()
        assert verify.call_count == 2
        assert verify.call_args_list[0].args[0] is None
        assert "LifePrism" in verify.call_args_list[1].args[0]
        passkeys.assert_not_called()
        assert not (hello.root / "credential").exists()


@pytest.mark.parametrize(
    ("results", "code"),
    [
        ([1], "S3_HELLO_UNAVAILABLE"),
        ([2], "S3_HELLO_NOT_CONFIGURED"),
        ([3], "S3_HELLO_DISABLED"),
        ([0, 4], "S3_HELLO_BUSY"),
        ([0, 5], "S3_HELLO_RETRIES"),
        ([0, 6], "S3_HELLO_CANCELLED"),
        ([0, 99], "S3_HELLO_FAILED"),
        ([0, OSError()], "S3_HELLO_FAILED"),
    ],
)
def test_consent_fails_closed(tmp_path: Path, results: list[object], code: str) -> None:
    hello = HelloRecovery(tmp_path)
    with (
        patch("lifeprism.infra.windows_consent._consent", side_effect=results) as consent,
        patch("lifeprism.contexts.sync.infra.s3_recovery.unprotect_recovery") as decrypt,
        pytest.raises(ValidationError) as error,
    ):
        hello.unlock()
    assert error.value.code == code
    assert consent.call_count == len(results)
    decrypt.assert_not_called()
    assert not hello.root.exists()


@pytest.mark.usefixtures("recovery_protection")
def test_sealed_recovery_is_bound_to_vault_and_header(tmp_path: Path) -> None:
    store = HelloRecovery(tmp_path)
    rk = secrets.token_bytes(16)
    with patch("lifeprism.infra.windows_consent._consent", return_value=0) as consent:
        store.unlock().save("foo", b"header", rk)
        assert HelloRecovery(tmp_path).unlock().read("foo", b"header") == rk
        assert consent.call_count == 4
        data = store.path_for("foo", b"header").read_bytes()
        assert rk not in data
        for vault, header in [("bar", b"header"), ("foo", b"other")]:
            store.path_for(vault, header).write_bytes(data)
            with pytest.raises(ValidationError, match="Original key required"):
                store.unlock().read(vault, header)


@pytest.mark.skipif(sys.platform != "win32", reason="Windows only")
def test_desktop_consent_requires_foreground_owner(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("LIFEPRISM_DESKTOP_PID", raising=False)
    with pytest.raises(ValidationError) as exc:
        verify_user()
    assert exc.value.code in {
        "S3_HELLO_FOCUS",
        "S3_HELLO_UNAVAILABLE",
        "S3_HELLO_NOT_CONFIGURED",
        "S3_HELLO_DISABLED",
        "S3_HELLO_BUSY",
    }
