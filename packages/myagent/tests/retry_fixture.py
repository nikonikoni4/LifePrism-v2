"""Offline provider failures and error policy for the kernel's waterfall tests."""


class LLMCallError(Exception):
    pass


class LLMRateLimitError(LLMCallError):
    pass


class LLMAuthError(LLMCallError):
    pass


class LLMRerty:
    async def request_error_event(self, payload, next_handler):
        if isinstance(payload.error_type, LLMRateLimitError):
            return {
                "decision": "backoff_retry",
                "policy": {"base_delay": 1.0, "multiplier": 2.0, "cap": 30.0},
            }
        return await next_handler()
