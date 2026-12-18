import pytest

from myagent.text import run_text_turn


@pytest.mark.asyncio
async def test_turn_keeps_order_and_forwards_deltas():
    messages = []

    async def stream(items):
        messages.extend(items)
        yield "one"
        yield " two"

    parts = []
    final = await run_text_turn(
        model="demo",
        system="identity",
        history=[("first", "reply")],
        prompt="next",
        stream=stream,
        emit=parts.append,
    )
    assert parts == ["one", " two"]
    assert final == "one two"
    assert messages == [
        {"role": role, "content": content}
        for role, content in [
            ("system", "identity"),
            ("user", "first"),
            ("assistant", "reply"),
            ("user", "next"),
        ]
    ]
