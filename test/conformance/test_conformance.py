"""Checks TagBot's observable behaviour against recorded results.

Set TAGBOT_PYTHON to test another implementation, which is started as
`$TAGBOT_PYTHON -m tagbot.action` or `$TAGBOT_PYTHON -m tagbot.local`. Set
TAGBOT_RECORD=1 to record new expected results.
"""

import json
import os
import shutil
import tempfile

from pathlib import Path
from typing import Any, Callable, Dict

import pytest

from .runner import HERE
from .scenarios import SCENARIOS
from .world import World


@pytest.mark.parametrize("name", SCENARIOS)
def test_scenario(name: str) -> None:
    if name.startswith("gpg") and not shutil.which("gpg") and not os.getenv("CI"):
        pytest.skip("needs gpg")
    scenario: Callable[[World], Dict[str, Any]] = SCENARIOS[name]
    # The socket of ssh-agent needs a short path.
    with tempfile.TemporaryDirectory(dir="/tmp", ignore_cleanup_errors=True) as root:
        world = World(Path(root), gitlab=name.startswith("gitlab"))
        try:
            result = scenario(world)
        finally:
            world.close()
    raw = result.pop("raw")
    if world.gitlab:
        # The log has workarounds for what python-gitlab does not support.
        del result["log"]
    reads = result.pop("reads")
    unexpected = [w for w in result["writes"] if w["status"] == 418]
    assert not unexpected, raw
    path = HERE / "expected" / f"{name}.json"
    if os.getenv("TAGBOT_RECORD"):
        text = json.dumps({**result, "reads": reads}, indent=2, ensure_ascii=False)
        path.write_text(text + "\n")
        return
    expected = json.loads(path.read_text())
    max_reads = expected.pop("reads")
    assert result == expected, raw
    # An implementation may save requests, but not make more of them.
    assert reads <= max_reads, raw
