-- 64-bit: installed over lib/akacross/mimgui/v1_72's win32.lua (install-mods.sh). ImGui 1.72 and its
-- backend are built into ReSAMP's MoonLoader, so there is no DLL. This is the one ReSAMP ships.
-- This file is part of mimgui project
-- Licensed under the MIT License
-- Copyright (c) 2024, FYP <https://github.com/THE-FYP>

local mod = {}
local ffi = require 'ffi'

-- moonloader: the dpi from the game, no user32 or shcore on linux
ffi.cdef [[
    typedef unsigned long DWORD;
    typedef void *HWND, *HMONITOR, *HDC;
    typedef unsigned int UINT;
    typedef long HRESULT;
    typedef const char *LPCTSTR;
    typedef const void *LPCVOID;
    typedef signed __int64 INT64, *PINT64;
    typedef unsigned int UINT_PTR, *PUINT_PTR;
    typedef int LONG_PTR, *PLONG_PTR;
    typedef UINT_PTR WPARAM;
    typedef LONG_PTR LPARAM;
    typedef LONG_PTR LRESULT;

    float ImGui_ImplWin32_GetDpiScale(HWND hwnd);
]]

function mod.GetDpiScaleForMonitor(monitor)
    return ffi.C.ImGui_ImplWin32_GetDpiScale(nil)
end

function mod.GetDpiScaleForWindow(hwnd)
    return ffi.C.ImGui_ImplWin32_GetDpiScale(hwnd)
end

return mod
