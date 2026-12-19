from __future__ import annotations

import json

from hypothesis import given
from hypothesis import strategies as st

from lifeprism.contexts.activity.application.classification import classify, decode
from lifeprism.contexts.activity.application.diagnostics import ModelCall
from lifeprism.contexts.activity.domain.classification import Category, Item, Label, clean

TREE = {
    "a": Category("a", "工作", None, "red"),
    "b": Category("b", "学习", None, "green"),
    "x": Category("x", "其他", "a", "red"),
}
ITEM = Item("row", 1, "chrome", "Title", 600, True)


@given(seconds=st.integers(0, 86400), title=st.text(max_size=80))
def test_cleanup_and_keys(seconds: int, title: str) -> None:
    browser = clean("a", 1, " CHROME.EXE ", title, seconds, 10, {"chrome"})
    if browser:
        assert seconds >= 10
        assert browser.title
        assert browser.key == ("chrome", browser.title.casefold())
        assert browser.branch(600) == ("long" if seconds >= 600 else "short")
    else:
        assert seconds < 10 or not title.strip() or "和另外" in title
    app = clean("b", 2, "Code.exe", title, seconds, 10, set())
    if seconds >= 10:
        assert app
        assert app.key == ("code", "")
        assert app.branch(600) == "single"
    else:
        assert app is None


@given(
    parent=st.sampled_from([None, "a", "b", "x", "unknown", 1]),
    child=st.sampled_from([None, "a", "x", "bad", "", 0]),
)
def test_only_current_batch_and_valid_tree(parent: object, child: object) -> None:
    text = json.dumps({"0": [parent, child], "unknown": ["a", "x"]})
    result = decode(text, [ITEM], TREE)
    if (parent == "a" and child in (None, "x")) or (parent == "b" and child is None):
        assert result == {"row": Label(str(parent), str(child) if child else None)}
    else:
        assert result == {}


def test_batches_and_partial_results() -> None:
    prompts: list[str] = []

    def answer(prompt: str) -> str:
        prompts.append(prompt)
        return '```json\n{"0":["a","x"],"1":["b","x"],"2":[],"3":null}\n```'

    items = [Item(str(i), i, "chrome", str(i), 10, True) for i in range(21)]
    assert classify(items, TREE, {"chrome": "browser"}, 600, answer) == {
        key: Label("a", "x") for key in ("0", "10", "20")
    }
    assert len(prompts) == 3
    assert not decode("bad json", [ITEM], TREE)


def test_partial_batch_distinguishes_abstention_and_invalid_classifications() -> None:
    items = [Item(str(i), i, "chrome", str(i), 10, True) for i in range(6)]
    call = ModelCall("short", [it.id for it in items])
    text = '{"0":["a","x"],"1":["b","x"],"2":[],"3":null,"4":["missing",null]}'
    assert decode(text, items, TREE, call) == {"0": Label("a", "x")}
    assert call.issues == {
        "1": "HIERARCHY",
        "2": "INVALID_SHAPE",
        "3": "ABSTAIN",
        "4": "UNKNOWN_ID",
        "5": "MISSING",
    }
