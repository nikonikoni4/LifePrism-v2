from __future__ import annotations

import os
import sys
from dataclasses import dataclass
from pathlib import Path

from lifeprism.shared.validation import require_ascii_device_prefix

_PROTECTED_APP_NAMES = (
    "LifePrism",
    "LifePrism-Desktop",
    "LifeWatch-AI",
    "LifeWatch",
    "lifeprism",
    "lifeprism-desktop",
    "lifewatch-ai",
    "lifewatch",
)


class UnsafeDataPathError(RuntimeError):
    """Raised when a dev/test path resolves inside an OS real user data directory."""


def _strip_win_extended_prefix(raw: str) -> str:
    if raw.startswith(("\\\\?\\UNC\\", "\\\\?\\unc\\")):
        return "\\\\" + raw[8:]
    if raw.startswith("\\\\?\\"):
        return raw[4:]
    return raw


def _resolve_clean(path: Path) -> Path:
    stripped = Path(_strip_win_extended_prefix(str(path)))
    resolved = stripped.expanduser().resolve()
    return Path(_strip_win_extended_prefix(str(resolved)))


def canonical_path_key(path: Path) -> str:
    text = os.path.normpath(str(_resolve_clean(path)))
    if os.name == "nt" or sys.platform == "darwin":
        return text.casefold()
    return text


def _is_same_or_child(candidate_key: str, root_key: str) -> bool:
    if candidate_key == root_key:
        return True
    prefix = root_key if root_key.endswith(os.sep) else root_key + os.sep
    return candidate_key.startswith(prefix)


def _default_protected_roots() -> tuple[list[Path], list[Path]]:
    """Return (protected_subtrees, protected_exact_bases)."""
    subtrees: list[Path] = []
    exact_bases: list[Path] = []
    for env_var in ("APPDATA", "LOCALAPPDATA", "XDG_DATA_HOME"):
        val = os.environ.get(env_var)
        if val:
            base = Path(val)
            exact_bases.append(base)
            subtrees.extend(base / name for name in _PROTECTED_APP_NAMES)

    home = Path.home()
    for base in (
        home / "AppData" / "Roaming",
        home / "AppData" / "Local",
        home / "Library" / "Application Support",
        home / ".local" / "share",
    ):
        exact_bases.append(base)
        subtrees.extend(base / name for name in _PROTECTED_APP_NAMES)
    return subtrees, exact_bases


def guard_not_real_user_data(
    path: Path,
    *,
    extra_protected_roots: tuple[Path, ...] = (),
) -> Path:
    """Refuse paths that resolve inside real OS personal data directories."""
    clean = _resolve_clean(path)
    candidate_key = canonical_path_key(clean)
    subtrees, exact_bases = _default_protected_roots()

    for root in [*subtrees, *extra_protected_roots]:
        if _is_same_or_child(candidate_key, canonical_path_key(root)):
            raise UnsafeDataPathError(f"Refusing to access protected real user data path: {clean}")
    for base in exact_bases:
        if candidate_key == canonical_path_key(base):
            raise UnsafeDataPathError(f"Refusing to use bare OS user data root directly: {clean}")
    return clean


@dataclass(frozen=True, slots=True)
class AppPaths:
    """Resolved local filesystem layout for a single LifePrism backend instance."""

    data_dir: Path

    @property
    def db_path(self) -> Path:
        return self.data_dir / "lifeprism.db"

    @property
    def lock_path(self) -> Path:
        return self.data_dir / ".lifeprism.lock"

    @property
    def diary_dir(self) -> Path:
        return self.data_dir / "diary"

    @property
    def mirror_recovery_dir(self) -> Path:
        return self.data_dir / "mirror_recovery"

    @property
    def media_dir(self) -> Path:
        return self.data_dir / "media"

    @property
    def screenshots_dir(self) -> Path:
        return self.data_dir / "screenshots"

    @property
    def agent_dir(self) -> Path:
        return self.data_dir / "agent"

    @property
    def agents_md_path(self) -> Path:
        return self.agent_dir / "AGENTS.md"

    @property
    def tls_dir(self) -> Path:
        return self.data_dir / "tls"

    @property
    def tls_cert_path(self) -> Path:
        return self.tls_dir / "sync_host.crt"

    @property
    def tls_key_path(self) -> Path:
        return self.tls_dir / "sync_host.key"

    def ensure_dirs(self) -> None:
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self.diary_dir.mkdir(parents=True, exist_ok=True)
        self.media_dir.mkdir(parents=True, exist_ok=True)
        self.screenshots_dir.mkdir(parents=True, exist_ok=True)
        self.agent_dir.mkdir(parents=True, exist_ok=True)
        self.tls_dir.mkdir(parents=True, exist_ok=True)


@dataclass(frozen=True, slots=True)
class Settings:
    """Explicit backend configuration constructed at the composition root (no global singleton)."""

    paths: AppPaths
    device_prefix: str = "win"
    allow_real_user_data: bool = False

    def __post_init__(self) -> None:
        require_ascii_device_prefix(self.device_prefix, "device_prefix")
        if self.allow_real_user_data and os.environ.get("PYTEST_CURRENT_TEST"):
            raise UnsafeDataPathError(
                "Refusing allow_real_user_data=True while running under pytest"
            )
        clean_dir = (
            _resolve_clean(self.paths.data_dir)
            if self.allow_real_user_data
            else guard_not_real_user_data(self.paths.data_dir)
        )
        object.__setattr__(self, "paths", AppPaths(data_dir=clean_dir))

    @classmethod
    def for_local_dev(cls, repo_root: Path, *, device_prefix: str = "win-dev") -> Settings:
        """Create isolated development settings rooted in repo .local/."""
        return cls(paths=AppPaths(data_dir=repo_root / ".local"), device_prefix=device_prefix)

    @classmethod
    def for_testing(cls, tmp_dir: Path, *, device_prefix: str = "win-test") -> Settings:
        """Create isolated test settings with strict real-user-data guard enforced."""
        return cls(
            paths=AppPaths(data_dir=tmp_dir),
            device_prefix=device_prefix,
            allow_real_user_data=False,
        )
