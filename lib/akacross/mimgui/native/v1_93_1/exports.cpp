// Texture helpers for LuaJIT (mimgui's mimgui_exports.cpp). D3DX is looked up
// on first use, so the DLL imports no DirectX runtime.
#include <windows.h>
#include <d3d9.h>

#define MIMGUI_EXPORT extern "C" __declspec(dllexport)

typedef HRESULT(WINAPI *FromFileFn)(LPDIRECT3DDEVICE9, LPCSTR, LPDIRECT3DTEXTURE9 *);
typedef HRESULT(WINAPI *FromMemoryFn)(LPDIRECT3DDEVICE9, LPCVOID, UINT, LPDIRECT3DTEXTURE9 *);

static FromFileFn fromFile;
static FromMemoryFn fromMemory;

static bool LoadD3DX()
{
    static bool tried;
    if (tried)
        return fromFile && fromMemory;
    tried = true;
    for (int v = 43; v >= 24 && !fromFile; v--)
    {
        char name[32];
        wsprintfA(name, "d3dx9_%d.dll", v);
        HMODULE dll = LoadLibraryA(name);
        if (!dll)
            continue;
        fromFile = (FromFileFn)(void *)GetProcAddress(dll, "D3DXCreateTextureFromFileA");
        fromMemory = (FromMemoryFn)(void *)GetProcAddress(dll, "D3DXCreateTextureFromFileInMemory");
        if (!fromFile || !fromMemory)
        {
            fromFile = nullptr;
            fromMemory = nullptr;
            FreeLibrary(dll);
        }
    }
    return fromFile && fromMemory;
}

MIMGUI_EXPORT LPDIRECT3DTEXTURE9 ImGui_ImplDX9_CreateTextureFromFile(LPDIRECT3DDEVICE9 device, LPCSTR path)
{
    LPDIRECT3DTEXTURE9 tex = nullptr;
    if (!LoadD3DX() || fromFile(device, path, &tex) != D3D_OK)
        return nullptr;
    return tex;
}

MIMGUI_EXPORT LPDIRECT3DTEXTURE9 ImGui_ImplDX9_CreateTextureFromFileInMemory(LPDIRECT3DDEVICE9 device, LPCVOID src, UINT size)
{
    LPDIRECT3DTEXTURE9 tex = nullptr;
    if (!LoadD3DX() || fromMemory(device, src, size, &tex) != D3D_OK)
        return nullptr;
    return tex;
}

MIMGUI_EXPORT void ImGui_ImplDX9_ReleaseTexture(LPDIRECT3DTEXTURE9 tex)
{
    if (tex)
        tex->Release();
}

// The backends keep C++ linkage; cimguidx9.def exports these under the
// backend names LuaJIT declares.
#include "imgui.h"
#include "imgui_impl_dx9.h"
#include "imgui_impl_win32.h"

LRESULT ImGui_ImplWin32_WndProcHandler(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam);

extern "C" {
bool mimgui_Win32_Init(void *hwnd) { return ImGui_ImplWin32_Init(hwnd); }
void mimgui_Win32_Shutdown() { ImGui_ImplWin32_Shutdown(); }
void mimgui_Win32_NewFrame() { ImGui_ImplWin32_NewFrame(); }
LRESULT mimgui_Win32_WndProcHandler(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam)
{
    return ImGui_ImplWin32_WndProcHandler(hwnd, msg, wParam, lParam);
}
bool mimgui_DX9_Init(IDirect3DDevice9 *device) { return ImGui_ImplDX9_Init(device); }
void mimgui_DX9_Shutdown() { ImGui_ImplDX9_Shutdown(); }
void mimgui_DX9_NewFrame() { ImGui_ImplDX9_NewFrame(); }
void mimgui_DX9_RenderDrawData(ImDrawData *drawData) { ImGui_ImplDX9_RenderDrawData(drawData); }
void mimgui_DX9_InvalidateDeviceObjects() { ImGui_ImplDX9_InvalidateDeviceObjects(); }
bool mimgui_DX9_CreateDeviceObjects() { return ImGui_ImplDX9_CreateDeviceObjects(); }
}

// IM_ASSERT (imassert.h): each failing site once, to
// moonloader\logs\mimgui_1931_asserts.log, found from this DLL's path.
#include <stdio.h>
#include <string.h>

extern "C" void Mimgui_AssertFailed(const char *expr, const char *file, int line)
{
    static const char *seen[256];
    static int seenLines[256];
    static int count;
    for (int i = 0; i < count; i++)
        if (seenLines[i] == line && seen[i] == file)
            return;
    if (count < 256)
    {
        seen[count] = file;
        seenLines[count] = line;
        count++;
    }
    static char path[MAX_PATH];
    if (!path[0])
    {
        HMODULE self = nullptr;
        GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                           (LPCSTR)(void *)&Mimgui_AssertFailed, &self);
        GetModuleFileNameA(self, path, MAX_PATH);
        char *cut = strstr(path, "\\lib\\akacross\\mimgui\\");
        if (cut)
            strcpy(cut, "\\logs\\mimgui_1931_asserts.log");
        else
            strcpy(path, "mimgui_1931_asserts.log");
    }
    const char *base = strrchr(file, '/');
    base = base ? base + 1 : file;
    SYSTEMTIME t;
    GetLocalTime(&t);
    if (FILE *f = fopen(path, "a"))
    {
        fprintf(f, "%02d:%02d:%02d %s:%d IM_ASSERT(%s)\n", t.wHour, t.wMinute, t.wSecond, base, line, expr);
        fclose(f);
    }
}
