"""NVIDIA Cloud (NIM) OpenAI-compatible provider with multi-key fallback rotation.

Supports primary + fallback API keys (`NVIDIA_API_KEY` and `NVIDIA_API_KEY_1`..`NVIDIA_API_KEY_10`),
rotating to the next configured key when an attempt fails before any output with a rate-limit,
quota, auth, or transient server error.
"""

from __future__ import annotations

from typing import AsyncIterator, Sequence

import httpx

from ..redact import redact_provider_text
from ._http import sse_json
from .base import Frame, Message, ProviderError, StreamTiming, ToolSpec
from .openai_compatible import OpenAICompatibleProvider

_ROTATE_STATUSES = frozenset({401, 402, 403, 429, 500, 502, 503, 504})
_NON_ROTATABLE_MARKERS = (
    "invalid_request",
    "model_not_found",
    "model not found",
    "does not exist",
    "bad request",
    "unprocessable",
)


def _should_rotate(exc: ProviderError) -> bool:
    """Return True when rotating to a fallback key may succeed."""
    if exc.status_code is not None:
        return exc.status_code in _ROTATE_STATUSES
    lower = str(exc).lower()
    return not any(marker in lower for marker in _NON_ROTATABLE_MARKERS)


class NvidiaProvider(OpenAICompatibleProvider):
    """NVIDIA Cloud NIM provider that rotates through configured API keys on failure."""

    vendor = "nvidia"

    def __init__(self, model: str, keys: Sequence[str], base_url: str, *, reasoning_effort: str = ""):
        clean_keys = [k for k in keys if k]
        # Default to reasoning_effort="none" so Nemotron/Qwen thinking models respond fast
        # without burning max_tokens on reasoning_content.
        effort = reasoning_effort.strip() or "none"
        super().__init__(
            model,
            clean_keys[0] if clean_keys else None,
            base_url,
            vendor="nvidia",
            think_off=False,
            reasoning_effort=effort,
        )
        self._keys: list[str] = clean_keys
        self._key_index: int = 0
        self._drop_reasoning_effort: bool = False

    def payload(self, messages: list[Message], images: Sequence[Frame], max_tokens: int) -> dict:
        p = super().payload(messages, images, max_tokens)
        if self._drop_reasoning_effort:
            p.pop("reasoning_effort", None)
        return p

    async def _stream_once(
        self, url: str, headers: dict[str, str], payload: dict
    ) -> AsyncIterator[str]:
        async for ev in sse_json(
            url,
            headers=headers,
            payload=payload,
            timing=self.timing,
            base_url=self.base_url,
        ):
            if "error" in ev:
                err = ev["error"]
                msg = err.get("message", "") if isinstance(err, dict) else str(err)
                raise ProviderError(f"{self.vendor} error: {redact_provider_text(msg)[:200]}")
            for choice in ev.get("choices") or []:
                text = (choice.get("delta") or {}).get("content")
                if text:
                    self.timing.mark_token()
                    yield text
            usage = ev.get("usage")
            if usage:
                self.timing.input_tokens = usage.get("prompt_tokens")
                self.timing.output_tokens = usage.get("completion_tokens")

    async def stream(
        self,
        messages: list[Message],
        *,
        images: Sequence[Frame] = (),
        tools: Sequence[ToolSpec] = (),
        max_tokens: int = 800,
    ) -> AsyncIterator[str]:
        if not self.base_url:
            raise ProviderError("no base URL for nvidia")
        if not self._keys:
            raise ProviderError("no NVIDIA API key (set NVIDIA_API_KEY, or NVIDIA_API_KEY_1..NVIDIA_API_KEY_10)")

        payload = self.payload(messages, images, max_tokens)
        url = f"{self.base_url}/chat/completions"
        total = len(self._keys)
        start = self._key_index % total
        last_err: ProviderError | None = None

        for offset in range(total):
            idx = (start + offset) % total
            self._key = self._keys[idx]
            while True:
                self.timing = StreamTiming()
                yielded = False
                try:
                    async for text in self._stream_once(url, self.headers(), payload):
                        yielded = True
                        yield text
                    self.timing.mark_done()
                    self._key_index = idx
                    return
                except ProviderError as exc:
                    if not yielded and exc.status_code == 400 and "reasoning_effort" in payload:
                        # Some NVIDIA NIM models reject reasoning_effort; retry once without it.
                        self._drop_reasoning_effort = True
                        payload = dict(payload)
                        payload.pop("reasoning_effort", None)
                        continue
                    if yielded or not _should_rotate(exc):
                        raise
                    last_err = exc
                    break
                except (httpx.TimeoutException, httpx.TransportError) as exc:
                    if yielded:
                        raise
                    last_err = ProviderError(f"{self.vendor} connection error: {type(exc).__name__}")
                    break

        assert last_err is not None
        if total > 1:
            raise ProviderError(
                f"all {total} NVIDIA API keys failed; last error: {last_err}",
                status_code=last_err.status_code,
            )
        raise last_err


def create(model: str, config) -> NvidiaProvider:
    keys = [val for _, val in config.api_keys("nvidia")]
    return NvidiaProvider(
        model,
        keys,
        config.base_url("nvidia"),
        reasoning_effort=config.reasoning_effort,
    )
