"""Require one shared back policy wherever a SwiftUI destination hides system navigation."""

import re
import sys
from pathlib import Path

SOURCES = Path(__file__).resolve().parents[1] / "ios/App/Sources"
HELPER = Path("Components/InteractivePopGestureHelper.swift")
TABS = Path("Views/RootTabView.swift")

# Keep line numbers stable. Comments and strings must neither trip nor satisfy the rule.
NON_CODE = re.compile(r'//[^\n]*|/\*.*?\*/|""".*?"""|"(?:\\.|[^"\\])*"', re.S)
HIDE = re.compile(
    r"\.\s*(?:navigationBar(?:BackButton)?Hidden\s*\(\s*(?!\s*false\s*\))"
    r"|toolbar(?:Visibility)?\s*\(\s*\.hidden\s*,\s*for\s*:[^)]*\.navigationBar\b)"
)


def violations(path: Path, source: str) -> list[int]:
    code = NON_CODE.sub(lambda m: " " + "\n" * m[0].count("\n"), source)
    lines = []
    for hide in HIDE.finditer(code):
        prefix = code[: hide.start()].rstrip()
        if path == TABS and prefix.endswith("root()") and "toolbar" in hide[0]:
            continue
        if path == HELPER and prefix.endswith("self") and "toolbar" in hide[0]:
            continue
        lines.append(code.count("\n", 0, hide.start()) + 1)
    return lines


def main() -> int:
    files = sorted(SOURCES.rglob("*.swift"))
    if not files or not (SOURCES / HELPER).is_file():
        raise SystemExit("Missing iOS sources or shared navigation helper")
    failures = 0
    for file in files:
        path = file.relative_to(SOURCES)
        lines = violations(path, file.read_text(encoding="utf-8"))
        if lines:
            failures += 1
            sys.stderr.write(f"{path}:{lines[0]}: use .customBackNavigation() for custom headers\n")
    sys.stdout.write(
        f"iOS navigation: {failures} files bypassing back policy ({len(files)} Swift files checked)\n"
    )
    return int(failures != 0)


if __name__ == "__main__":
    raise SystemExit(main())
