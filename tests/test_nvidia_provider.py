"""Tests for native NVIDIA Cloud (NIM) provider and 1-10 key fallback rotation."""

import asyncio
import json

import httpx
import pytest

from freefall.cli import _key_vendor, _vendor_has_key, doctor_fixes, selected_key_report, serve_notes
from freefall.config import Config
from freefall.decide import get_decider
from freefall.providers import _http, get_provider
from freefall.providers.base import Message, ProviderError
from freefall.redact import MARK, redact
from freefall.types import Frame

FRAME = Frame(b"jpg", 4, 2, 0.0)
MSGS = [Message("system", "sys"), Message("user", "do it")]


def sse(events):
    body = "".join(f"data: {json.dumps(e)}\n\n" for e in events) + "data: [DONE]\n\n"
    return httpx.Response(200, content=body.encode(), headers={"content-type": "text/event-stream"})


def collect(provider, images=(FRAME,)):
    async def go():
        return [c async for c in provider.stream(MSGS, images=images, max_tokens=50)]

    return asyncio.run(go())


@pytest.fixture
def mock(monkeypatch):
    seen = []

    def install(handler):
        def wrapped(request):
            seen.append(request)
            return handler(request)

        c = httpx.AsyncClient(transport=httpx.MockTransport(wrapped))
        monkeypatch.setattr(_http, "client", lambda base_url="": c)
        return seen

    return install


def _clear_nvidia_keys(monkeypatch):
    monkeypatch.delenv("NVIDIA_API_KEY", raising=False)
    for i in range(1, 11):
        monkeypatch.delenv(f"NVIDIA_API_KEY_{i}", raising=False)


def test_nvidia_config_loads_and_dedups_up_to_ten_keys(monkeypatch):
    _clear_nvidia_keys(monkeypatch)
    for i in range(1, 11):
        monkeypatch.setenv(f"NVIDIA_API_KEY_{i}", f"nvapi-testkeyslot{i:02d}abcdefgh")
    # Duplicate of slot 1 in NVIDIA_API_KEY should be deduplicated.
    monkeypatch.setenv("NVIDIA_API_KEY", "nvapi-testkeyslot01abcdefgh")

    keys = Config().api_keys("nvidia")
    assert len(keys) == 10
    assert keys[0] == ("NVIDIA_API_KEY", "nvapi-testkeyslot01abcdefgh")
    assert keys[1] == ("NVIDIA_API_KEY_2", "nvapi-testkeyslot02abcdefgh")
    assert keys[-1] == ("NVIDIA_API_KEY_10", "nvapi-testkeyslot10abcdefgh")


def test_nvidia_rotates_through_fallback_keys_and_stays_sticky(mock, monkeypatch):
    _clear_nvidia_keys(monkeypatch)
    for i in range(1, 6):
        monkeypatch.setenv(f"NVIDIA_API_KEY_{i}", f"nvapi-rotateslot{i:02d}abcdefg")

    def handler(req):
        auth = req.headers["authorization"]
        if auth.endswith("rotateslot01abcdefg"):
            return httpx.Response(429, json={"error": {"message": "rate limited", "code": 429}})
        if auth.endswith("rotateslot02abcdefg"):
            return httpx.Response(402, json={"error": {"message": "credits exhausted", "code": 402}})
        if auth.endswith("rotateslot03abcdefg"):
            return httpx.Response(503, json={"error": {"message": "upstream busy", "code": 503}})
        return sse([{"choices": [{"delta": {"content": "click 10 20\n"}}]}])

    seen = mock(handler)
    p = get_provider("nvidia:meta/llama-3.2-90b-vision-instruct", Config())
    assert "".join(collect(p)) == "click 10 20\n"
    assert [r.headers["authorization"].split()[-1] for r in seen] == [
        "nvapi-rotateslot01abcdefg",
        "nvapi-rotateslot02abcdefg",
        "nvapi-rotateslot03abcdefg",
        "nvapi-rotateslot04abcdefg",
    ]
    assert str(seen[0].url) == "https://integrate.api.nvidia.com/v1/chat/completions"

    # Next turn stays on slot 4 without retrying failed slots 1-3 first.
    seen.clear()
    assert "".join(collect(p)) == "click 10 20\n"
    assert [r.headers["authorization"].split()[-1] for r in seen] == ["nvapi-rotateslot04abcdefg"]


def test_nvidia_drops_reasoning_effort_on_400_and_retries(mock, monkeypatch):
    _clear_nvidia_keys(monkeypatch)
    monkeypatch.setenv("NVIDIA_API_KEY_1", "nvapi-drop01abcdefghijklmnop")

    def handler(req):
        body = json.loads(req.content)
        if "reasoning_effort" in body:
            return httpx.Response(400, json={"error": {"message": "unsupported field reasoning_effort"}})
        return sse([{"choices": [{"delta": {"content": "ok\n"}}]}])

    seen = mock(handler)
    p = get_provider("nvidia:nvidia/nemotron-3.5-super-vl-120b-a12b", Config())
    assert "".join(collect(p)) == "ok\n"
    assert len(seen) == 2
    assert json.loads(seen[0].content)["reasoning_effort"] == "none"
    assert "reasoning_effort" not in json.loads(seen[1].content)

    # Subsequent calls remember not to send reasoning_effort.
    seen.clear()
    assert "".join(collect(p)) == "ok\n"
    assert len(seen) == 1
    assert "reasoning_effort" not in json.loads(seen[0].content)


def test_nvidia_does_not_rotate_on_bad_request_or_after_output(mock, monkeypatch):
    _clear_nvidia_keys(monkeypatch)
    monkeypatch.setenv("NVIDIA_API_KEY_1", "nvapi-badreq01abcdefghijkl")
    monkeypatch.setenv("NVIDIA_API_KEY_2", "nvapi-badreq02abcdefghijkl")

    seen = mock(lambda r: httpx.Response(400, json={"error": {"message": "bad model"}}))
    p = get_provider("nvidia:nonexistent-model", Config())
    with pytest.raises(ProviderError, match="HTTP 400"):
        collect(p)
    assert len(seen) == 2  # initial attempt + 1 retry without reasoning_effort, never rotated to key 2

    # Once a token is yielded, a mid-stream failure must not retry on key 2 and duplicate text.
    seen.clear()
    body = (
        f"data: {json.dumps({'choices': [{'delta': {'content': 'move 1 2'}}]})}\n\n"
        f"data: {json.dumps({'error': {'message': 'stream interrupted'}})}\n\n"
    ).encode()
    mock_calls = []

    def stream_handler(r):
        mock_calls.append(r)
        return httpx.Response(200, content=body, headers={"content-type": "text/event-stream"})

    c = httpx.AsyncClient(transport=httpx.MockTransport(stream_handler))
    monkeypatch.setattr(_http, "client", lambda base_url="": c)
    with pytest.raises(ProviderError, match="stream interrupted"):
        collect(p)
    assert len(mock_calls) == 1


def test_nvidia_all_keys_failed_scrubs_secrets(mock, monkeypatch):
    _clear_nvidia_keys(monkeypatch)
    keys = [f"nvapi-exhausted{i:02d}abcdefgh" for i in range(1, 6)]
    for i, val in enumerate(keys, 1):
        monkeypatch.setenv(f"NVIDIA_API_KEY_{i}", val)

    mock(lambda r: httpx.Response(429, json={"error": {"message": f"quota hit for {r.headers['authorization']}"}}))
    p = get_provider("nvidia:meta/llama-3.2-90b-vision-instruct", Config())
    with pytest.raises(ProviderError) as exc:
        collect(p)
    msg = str(exc.value)
    assert "all 5 NVIDIA API keys failed" in msg
    assert MARK in msg
    for k in keys:
        assert k not in msg
    # Pattern also scrubs nvapi- tokens even when not in env.
    assert "nvapi-" not in redact("echoed nvapi-unconfiguredSecret123456")


def test_nvidia_missing_key_and_cli_aliases(monkeypatch):
    _clear_nvidia_keys(monkeypatch)
    assert _key_vendor("nvidia:m") == "nvidia"
    assert _key_vendor("nvidia-nim:m") == "nvidia"
    assert _key_vendor("structured:nvidia:m") == "nvidia"
    assert not _vendor_has_key(Config(), "nvidia:m")

    p = get_provider("nvidia-nim:m", Config())
    with pytest.raises(ProviderError, match="NVIDIA_API_KEY"):
        collect(p)

    cfg = Config(provider="nvidia:m", decider="structured:nvidia:m", stt="whisper-local")
    report_missing = "\n".join(selected_key_report(cfg, None, None))
    assert "NVIDIA_API_KEY | NVIDIA_API_KEY_1..NVIDIA_API_KEY_10" in report_missing
    fixes = doctor_fixes([], set(), set(), cfg)
    assert fixes

    monkeypatch.setenv("NVIDIA_API_KEY_3", "nvapi-slot3readyabcdefghij")
    assert _vendor_has_key(Config(), "nvidia:m")
    notes = serve_notes(Config(provider="nvidia:m", decider="local", stt="whisper-local"))
    assert "uses NVIDIA_API_KEY_3, from this environment" in notes[0]
    dec = get_decider("structured:nvidia:m", Config())
    assert dec.name == "structured:nvidia:m"
