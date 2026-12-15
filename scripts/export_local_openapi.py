from __future__ import annotations

import argparse
import sys
import tempfile
from pathlib import Path

from lifeprism.adapters.http import create_http_app
from lifeprism.adapters.http.openapi import export_canonical_local_openapi_json
from lifeprism.bootstrap import AppContainer
from lifeprism.infra.config import Settings

REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_OUTPUT = REPO_ROOT / "contracts" / "local-api.openapi.json"


def generate_local_openapi_text() -> str:
    with tempfile.TemporaryDirectory(prefix="lifeprism-openapi-") as tmp_dir:
        settings = Settings.for_testing(Path(tmp_dir), device_prefix="win-openapi")
        with AppContainer.build(settings, enable_diary_mirror=False) as container:
            app = create_http_app(container, allow_insecure_no_auth=True)
            return export_canonical_local_openapi_json(app)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Export deterministic LifePrism Local API OpenAPI JSON."
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=DEFAULT_OUTPUT,
        help="Destination path for OpenAPI JSON.",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        default=False,
        help="Verify destination file matches canonical OpenAPI output without modifying disk.",
    )
    args = parser.parse_args(argv)
    canonical = generate_local_openapi_text()

    if args.check:
        if not args.output.exists():
            sys.stderr.write(f"OpenAPI contract file missing: {args.output}\n")
            return 1
        existing = args.output.read_text(encoding="utf-8")
        if existing != canonical:
            sys.stderr.write(
                f"OpenAPI contract drift detected in {args.output}. "
                f"Run `uv --directory backend run python ../scripts/export_local_openapi.py`.\n"
            )
            return 1
        return 0

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(canonical, encoding="utf-8", newline="\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
