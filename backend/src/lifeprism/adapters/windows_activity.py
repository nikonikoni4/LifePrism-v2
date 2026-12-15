"""Session-local Win32 sampling. No hooks, key contents or process activity signals."""

from __future__ import annotations

import ctypes as c
import sys
from ctypes import wintypes as w
from pathlib import PureWindowsPath

from lifeprism.contexts.activity.application import Sample
from lifeprism.contexts.activity.domain import InputClock, Window
from lifeprism.shared import ClockPort


class _Device(c.Structure):
    _fields_ = [("page", w.USHORT), ("usage", w.USHORT), ("flags", w.DWORD), ("target", w.HWND)]


class _Header(c.Structure):
    _fields_ = [("kind", w.DWORD), ("size", w.DWORD), ("device", w.HANDLE), ("param", w.WPARAM)]


def input_tick(tick: int, last32: int) -> int:
    """Lift a wrapping MSG.time DWORD into GetTickCount64's domain."""
    return tick - ((tick - last32) & 0xFFFFFFFF)


class WindowsActivitySource:
    def __init__(self, clock: ClockPort):
        if sys.platform != "win32":
            raise OSError("Foreground activity requires Windows")
        self._clock = clock
        self._input = InputClock()
        self._target: int | None = None
        self._user = u = c.WinDLL("user32", use_last_error=True)
        self._kernel = k = c.WinDLL("kernel32", use_last_error=True)
        handle, dword = c.c_void_p, c.c_uint32
        k.GetTickCount64.restype = c.c_uint64
        u.CreateWindowExW.argtypes = [
            dword,
            w.LPCWSTR,
            w.LPCWSTR,
            dword,
            c.c_int,
            c.c_int,
            c.c_int,
            c.c_int,
            w.HWND,
            w.HMENU,
            w.HINSTANCE,
            w.LPVOID,
        ]
        u.CreateWindowExW.restype = w.HWND
        u.DestroyWindow.argtypes = [w.HWND]
        u.RegisterRawInputDevices.argtypes = [c.POINTER(_Device), w.UINT, w.UINT]
        u.PeekMessageW.argtypes = [c.POINTER(w.MSG), w.HWND, w.UINT, w.UINT, w.UINT]
        u.GetRawInputData.argtypes = [handle, w.UINT, w.LPVOID, c.POINTER(w.UINT), w.UINT]
        u.DefWindowProcW.argtypes = [w.HWND, w.UINT, w.WPARAM, w.LPARAM]
        u.DefWindowProcW.restype = w.LPARAM
        u.OpenInputDesktop.argtypes = [dword, c.c_int, dword]
        u.OpenInputDesktop.restype = handle
        u.GetUserObjectInformationW.argtypes = [handle, c.c_int, handle, dword, c.POINTER(dword)]
        u.CloseDesktop.argtypes = [handle]
        u.GetForegroundWindow.restype = handle
        u.GetWindowThreadProcessId.argtypes = [handle, c.POINTER(dword)]
        u.GetWindowTextW.argtypes = [handle, c.c_wchar_p, c.c_int]
        k.OpenProcess.argtypes = [dword, c.c_int, dword]
        k.OpenProcess.restype = handle
        k.QueryFullProcessImageNameW.argtypes = [handle, dword, c.c_wchar_p, c.POINTER(dword)]
        k.CloseHandle.argtypes = [handle]

    def _register(self, target: int | None) -> None:
        flags = 0x100 if target else 1  # RIDEV_INPUTSINK / RIDEV_REMOVE
        devices = (_Device * 2)(_Device(1, 2, flags, target), _Device(1, 6, flags, target))
        if not self._user.RegisterRawInputDevices(devices, 2, c.sizeof(_Device)):
            raise c.WinError(c.get_last_error())

    def close(self) -> None:
        if self._target is not None:
            try:
                self._register(None)
            finally:
                self._user.DestroyWindow(self._target)
                self._target = None

    def _drain_input(self) -> None:
        # The message-only HWND, registration and queue must belong to the worker.
        if self._target is None:
            hwnd = self._user.CreateWindowExW(0, "STATIC", "", 0, 0, 0, 0, 0, -3, None, None, None)
            if not hwnd:
                raise c.WinError(c.get_last_error())
            try:
                self._register(hwnd)
            except OSError:
                self._user.DestroyWindow(hwnd)
                raise
            self._target = hwnd

        message = w.MSG()
        packet = c.create_string_buffer(128)
        header = _Header.from_buffer(packet)
        offset = c.sizeof(_Header)
        # Bound each drain even on high-rate mice. Never decode key codes or mouse positions.
        for _ in range(10000):
            if not self._user.PeekMessageW(c.byref(message), self._target, 0xFF, 0xFF, 1):
                break
            try:
                size = w.UINT(c.sizeof(packet))
                count = self._user.GetRawInputData(
                    message.lParam, 0x10000003, packet, c.byref(size), offset
                )
                if count < offset:
                    continue
                tick = input_tick(int(self._kernel.GetTickCount64()), message.time)
                if header.kind == 0:
                    self._input.mouse(tick, device=bool(header.device))
                elif header.kind == 1 and header.device and count >= offset + 4:
                    # RAWKEYBOARD.Flags (RI_KEY_BREAK), ignoring repeating make events.
                    flags = w.USHORT.from_buffer(packet, offset + 2).value
                    self._input.key(tick, released=bool(flags & 1))
            finally:
                self._user.DefWindowProcW(
                    self._target, message.message, message.wParam, message.lParam
                )

    def _unlocked(self) -> bool:
        # Fail closed on the lock screen, UAC secure desktop or inaccessible session.
        desktop = self._user.OpenInputDesktop(0, False, 0x0001)  # DESKTOP_READOBJECTS
        if not desktop:
            return False
        try:
            name = c.create_unicode_buffer(256)
            size = c.c_uint32()
            ok = self._user.GetUserObjectInformationW(
                desktop,
                2,
                name,
                c.sizeof(name),
                c.byref(size),  # UOI_NAME
            )
            return bool(ok) and name.value.casefold() == "default"
        finally:
            self._user.CloseDesktop(desktop)

    def _window(self) -> Window | None:
        hwnd = self._user.GetForegroundWindow()
        if not hwnd:
            return None
        pid = c.c_uint32()
        if not self._user.GetWindowThreadProcessId(hwnd, c.byref(pid)):
            return None
        process = self._kernel.OpenProcess(0x1000, False, pid.value)  # QUERY_LIMITED_INFORMATION
        if not process:
            return None
        try:
            path = c.create_unicode_buffer(32768)
            length = c.c_uint32(len(path))
            if not self._kernel.QueryFullProcessImageNameW(process, 0, path, c.byref(length)):
                return None
            app = PureWindowsPath(path.value).name
        finally:
            self._kernel.CloseHandle(process)
        title = c.create_unicode_buffer(4097)
        self._user.GetWindowTextW(hwnd, title, len(title))
        if self._user.GetForegroundWindow() != hwnd or not app:
            return None
        # Titles can end in a truncated UTF-16 surrogate.
        return Window(
            app[:260].encode(errors="replace").decode(),
            title.value.encode(errors="replace").decode(),
        )

    def sample(self, *, active: bool, timeout_ms: int) -> Sample:
        self._drain_input()
        tick = int(self._kernel.GetTickCount64())
        utc = self._clock.now_utc()
        last = self._input.last
        window = None
        if last is not None and (active or tick - last < timeout_ms) and self._unlocked():
            window = self._window()
        return Sample(tick, last if last is not None else tick - timeout_ms, window, utc)
