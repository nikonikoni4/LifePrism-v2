from __future__ import annotations

import contextlib
import os
import uuid
from typing import Literal, cast

import pytest

from lifeprism.adapters.sync.s3_client import BotocoreS3Client
from lifeprism.contexts.sync.domain.s3_models import (
    S3AddressingStyle,
    S3Config,
    S3Credentials,
    S3PreconditionFailedError,
    S3TlsMode,
)

# Real S3 Provider Compatibility Matrix (AWS S3, Cloudflare R2, Aliyun OSS, Tencent COS, MinIO).
# Opt-in ONLY via environment variables so normal offline CI/unit runs never hit external networks.
# See docs/runbooks/s3-provider-compatibility-verification.md for full execution steps.

_PROVIDERS: tuple[str, ...] = ("AWS", "R2", "OSS", "COS", "MINIO")


def _load_live_provider(name: str) -> tuple[S3Config, S3Credentials] | None:
    prefix = f"LIFEPRISM_LIVE_S3_{name}_"
    endpoint = os.environ.get(prefix + "ENDPOINT")
    bucket = os.environ.get(prefix + "BUCKET")
    ak = os.environ.get(prefix + "ACCESS_KEY")
    sk = os.environ.get(prefix + "SECRET_KEY")
    if not (endpoint and bucket and ak and sk):
        return None
    region = os.environ.get(prefix + "REGION", "us-east-1")
    style = cast(S3AddressingStyle, os.environ.get(prefix + "ADDRESSING_STYLE", "path"))
    tls_mode = cast(S3TlsMode, os.environ.get(prefix + "TLS_MODE", "system"))
    ca_pem = os.environ.get(prefix + "CA_CERT_PEM")
    pin = os.environ.get(prefix + "PINNED_SHA256")
    key_prefix = os.environ.get(prefix + "PREFIX", "lifeprism-live-matrix")
    allow_http = os.environ.get(prefix + "ALLOW_LOOPBACK_HTTP", "").lower() == "true"
    cfg = S3Config(
        endpoint=endpoint,
        region=region,
        bucket=bucket,
        prefix=key_prefix,
        addressing_style=style,
        tls_mode=tls_mode,
        ca_cert_pem=ca_pem,
        pinned_cert_fingerprint=pin,
        allow_insecure_loopback_http=allow_http,
    )
    return cfg, S3Credentials(access_key_id=ak, secret_access_key=sk)


@pytest.mark.parametrize("provider", _PROVIDERS)
def test_live_s3_provider_compatibility_matrix(
    provider: Literal["AWS", "R2", "OSS", "COS", "MINIO"],
) -> None:
    loaded = _load_live_provider(provider)
    if loaded is None:
        pytest.skip(
            f"Set LIFEPRISM_LIVE_S3_{provider}_* env vars to run live {provider} acceptance"
        )

    cfg, creds = loaded
    client = BotocoreS3Client(cfg, creds)
    run_id = uuid.uuid4().hex
    created: list[str] = []
    try:
        # 1. Full conditional-write, race, Range+If-Match, and CompleteMultipartUpload probe
        report = client.probe_capabilities()
        assert report.writable
        assert not report.failed_checks, f"{provider} failed full protection probe: {report.detail}"

        # 2. Special Unicode/space/+/percent key round-trip
        special_key = f"live/{run_id}/a b+c%20中文~-_.lpe"
        put_res = client.put_object(special_key, b"unicode-ok", if_none_match="*")
        created.append(special_key)
        got = client.get_object(special_key, if_match=put_res.etag)
        assert got is not None
        assert got.body == b"unicode-ok"

        # 3. Multipart upload + ListParts resume + CompleteMultipartUpload If-None-Match: *
        mp_key = f"live/{run_id}/mp-5mib.lpb"
        uid = client.create_multipart_upload(mp_key)
        p1 = client.upload_part(mp_key, upload_id=uid, part_number=1, body=b"A" * (5 * 1024 * 1024))
        p2 = client.upload_part(mp_key, upload_id=uid, part_number=2, body=b"B" * 1024)
        listed = client.list_parts(mp_key, upload_id=uid)
        assert [p.part_number for p in listed] == [1, 2]
        client.complete_multipart_upload(mp_key, upload_id=uid, parts=[p1, p2], if_none_match="*")
        created.append(mp_key)

        uid_dup = client.create_multipart_upload(mp_key)
        p_dup = client.upload_part(mp_key, upload_id=uid_dup, part_number=1, body=b"dup")
        with pytest.raises(S3PreconditionFailedError):
            client.complete_multipart_upload(
                mp_key, upload_id=uid_dup, parts=[p_dup], if_none_match="*"
            )
        client.abort_multipart_upload(mp_key, upload_id=uid_dup)

        # 4. >1000 objects ListObjectsV2 pagination (opt-in when LIFEPRISM_LIVE_S3_FULL_BULK=1)
        if os.environ.get("LIFEPRISM_LIVE_S3_FULL_BULK") == "1":
            bulk_pfx = f"live/{run_id}/bulk/"
            for idx in range(1005):
                k = f"{bulk_pfx}{idx:04d}.bin"
                client.put_object(k, b"1")
                created.append(k)
            seen = 0
            tok: str | None = None
            while True:
                page = client.list_objects(bulk_pfx, continuation_token=tok)
                seen += len(page.objects)
                if not page.is_truncated:
                    break
                tok = page.next_continuation_token
            assert seen == 1005
    finally:
        for k in created:
            with contextlib.suppress(Exception):
                client.delete_object(k)
        client.close()
