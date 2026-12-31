"""Desktop Windows Hello via IUserConsentVerifierInterop, owned by the Electron HWND."""

from __future__ import annotations

import ctypes as c
import os
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from uuid import UUID

from lifeprism.shared import ValidationError

_CLASS = "Windows.Security.Credentials.UI.UserConsentVerifier"
_STATICS = "af4f3f91-564c-4ddc-b8b5-973447627c65"
_INTEROP = "39e050c3-4e74-441a-8dc0-b81104df949c"
_ASYNC_INFO = "00000036-0000-0000-c000-000000000046"
# IAsyncOperation<UserConsentVerificationResult> from the Windows SDK.
_RESULT = "fd596ffd-2318-558f-9dbe-d21df43764a5"
_ERRORS = {
    1: "S3_HELLO_UNAVAILABLE",
    2: "S3_HELLO_NOT_CONFIGURED",
    3: "S3_HELLO_DISABLED",
    4: "S3_HELLO_BUSY",
    5: "S3_HELLO_RETRIES",
    6: "S3_HELLO_CANCELLED",
}


def _check(hr: int) -> None:
    if hr < 0:
        raise OSError(hr, "Windows consent API failed")


def _result(code: int) -> None:
    if code != 0:
        raise ValidationError(
            "Windows verification incomplete", code=_ERRORS.get(code, "S3_HELLO_FAILED")
        )


if sys.platform == "win32":

    def _owner() -> int:
        user = c.WinDLL("user32")
        user.GetForegroundWindow.restype = c.c_void_p
        window: int | None = user.GetForegroundWindow()
        pid = c.c_uint32()
        if window:
            user.GetWindowThreadProcessId(c.c_void_p(window), c.byref(pid))
        if not window or not pid.value or str(pid.value) != os.environ.get("LIFEPRISM_DESKTOP_PID"):
            raise ValidationError("Focus LifePrism", code="S3_HELLO_FOCUS")
        return window

    def _call(obj: c.c_void_p, slot: int, *args: object) -> int:
        # The WinRT interfaces used here only take pointer-sized arguments.
        vtable = c.cast(obj, c.POINTER(c.POINTER(c.c_void_p)))[0]
        fn = c.WINFUNCTYPE(c.c_int32, c.c_void_p, *([c.c_void_p] * len(args)))(vtable[slot])
        return int(fn(obj, *args))

    def _consent(prompt: str | None) -> int:
        # None only checks availability. It can never authorize an operation.
        api = c.WinDLL("combase")
        with ExitStack() as stack:
            _check(api.RoInitialize(1))  # RO_INIT_MULTITHREADED
            stack.callback(api.RoUninitialize)

            def string(text: str) -> c.c_void_p:
                value = c.c_void_p()
                _check(
                    api.WindowsCreateString(
                        c.c_wchar_p(text), len(text.encode("utf-16-le")) // 2, c.byref(value)
                    )
                )
                stack.callback(api.WindowsDeleteString, value)
                return value

            def output() -> c.c_void_p:
                value = c.c_void_p()

                def release() -> None:
                    if value.value:
                        _call(value, 2)  # IUnknown.Release

                stack.callback(release)
                return value

            factory = output()
            iid = UUID(_STATICS if prompt is None else _INTEROP).bytes_le
            _check(api.RoGetActivationFactory(string(_CLASS), iid, c.byref(factory)))
            operation = output()
            if prompt is None:
                _check(_call(factory, 6, c.byref(operation)))  # CheckAvailabilityAsync
            else:
                _check(
                    _call(
                        factory,
                        6,
                        _owner(),
                        string(prompt),
                        UUID(_RESULT).bytes_le,
                        c.byref(operation),
                    )
                )

            info = output()
            _check(_call(operation, 0, UUID(_ASYNC_INFO).bytes_le, c.byref(info)))
            status = c.c_int32()
            deadline = time.monotonic() + (120 if prompt else 10)
            while True:
                _check(_call(info, 7, c.byref(status)))  # IAsyncInfo.Status
                if status.value != 0:
                    break
                if time.monotonic() >= deadline:
                    _call(info, 9)  # Cancel
                    raise ValidationError("Consent timed out", code="S3_HELLO_TIMEOUT")
                time.sleep(0.05)
            if status.value == 2:
                raise ValidationError("Cancelled", code="S3_HELLO_CANCELLED")
            if status.value != 1:
                raise ValidationError("Verification failed", code="S3_HELLO_FAILED")
            result = c.c_int32(-1)
            _check(_call(operation, 8, c.byref(result)))  # IAsyncOperation.GetResults
            return result.value

else:

    def _consent(prompt: str | None) -> int:
        raise ValidationError("Windows Hello unavailable", code="S3_HELLO_UNAVAILABLE")


def verify_user() -> None:
    # Use a fresh MTA thread, independent of the caller's COM apartment.
    try:
        with ThreadPoolExecutor(max_workers=1) as worker:
            _result(worker.submit(_consent, None).result())
            _result(
                worker.submit(_consent, "请验证身份以管理 LifePrism 云端同步和恢复密钥。").result()
            )
    except OSError:
        raise ValidationError("Windows verification failed", code="S3_HELLO_FAILED") from None
