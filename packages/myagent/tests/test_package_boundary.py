import ast
from pathlib import Path


def test_kernel_is_independent():
    for path in (Path(__file__).parents[1] / "src" / "myagent").rglob("*.py"):
        for node in ast.walk(ast.parse(path.read_text("utf-8"))):
            if isinstance(node, ast.Import):
                modules = [item.name for item in node.names]
            elif isinstance(node, ast.ImportFrom):
                modules = [node.module or ""]
            else:
                continue
            assert all(not m.startswith("lifeprism") for m in modules), path
