// The DX9 and Win32 backends of a newer mimgui under the names its dx9.lua declares, for 64-bit MoonLoader (ReSAMP):
// drawing, textures, the cursor and the window's state come from the game through host.h, there is no D3D9 device and
// the device and window handles are unused. Built once per Dear ImGui version by build.sh.
#include "host.h"
#include "imgui.h"
#include "imgui_internal.h"
#include "mimgui_cursor.h"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <stdio.h>
#include <string.h>
#include <vector>

#define MIMGUI_EXPORT extern "C" __declspec(dllexport)

static const MimguiHost* Host()
{
    static const MimguiHost* s_pHost;
    if (!s_pHost)
        if (HMODULE plugin = GetModuleHandleA("moonloader.dll2"))
            if (MimguiGetHostProc getHost = (MimguiGetHostProc)(void*)GetProcAddress(plugin, "Mimgui_GetHost"))
                s_pHost = getHost(MIMGUI_HOST_VERSION);
    return s_pHost;
}

// one per ImGui context (each script has its own)
struct PlatformData
{
    uint64_t time;
    bool focused;
};

static PlatformData* GetPlatformData()
{
    return ImGui::GetCurrentContext() ? (PlatformData*)ImGui::GetIO().BackendPlatformUserData : nullptr;
}

// the context the pointer is over: its shape goes before the arrow the others ask for, while it still draws
static ImGuiContext* s_pCursorOwner;
static uint64_t s_cursorOwnerTime;
static const uint64_t CURSOR_OWNER_TIMEOUT = 100000000; // 0.1 s

// ---------------------------------------------------------------- platform

MIMGUI_EXPORT bool ImGui_ImplWin32_Init(void* hwnd)
{
    const MimguiHost* host = Host();
    if (!host)
        return false;
    ImGuiIO& io = ImGui::GetIO();
    IMGUI_CHECKVERSION();
    PlatformData* data = IM_NEW(PlatformData)();
    data->time = host->GetNanoseconds();
    data->focused = true;
    io.BackendPlatformUserData = data;
    io.BackendPlatformName = "moonloader";
    io.BackendFlags |= ImGuiBackendFlags_HasMouseCursors | ImGuiBackendFlags_HasSetMousePos;
    ImGuiViewport* viewport = ImGui::GetMainViewport();
    viewport->PlatformHandle = viewport->PlatformHandleRaw = hwnd;
    return true;
}

MIMGUI_EXPORT void ImGui_ImplWin32_Shutdown()
{
    PlatformData* data = GetPlatformData();
    if (!data)
        return;
    if (s_pCursorOwner == ImGui::GetCurrentContext())
        s_pCursorOwner = nullptr;
    ImGuiIO& io = ImGui::GetIO();
    io.BackendPlatformName = nullptr;
    io.BackendPlatformUserData = nullptr;
    io.BackendFlags &= ~(ImGuiBackendFlags_HasMouseCursors | ImGuiBackendFlags_HasSetMousePos);
    ImGui::GetPlatformIO().ClearPlatformHandlers();
    IM_DELETE(data);
}

static void UpdateKeyModifiers(ImGuiIO& io)
{
    const uint32_t modifiers = Host()->GetModifiers();
    io.AddKeyEvent(ImGuiMod_Ctrl, (modifiers & 1) != 0);
    io.AddKeyEvent(ImGuiMod_Shift, (modifiers & 2) != 0);
    io.AddKeyEvent(ImGuiMod_Alt, (modifiers & 4) != 0);
}

MIMGUI_EXPORT void ImGui_ImplWin32_NewFrame()
{
    const MimguiHost* host = Host();
    PlatformData* data = GetPlatformData();
    IM_ASSERT(data != nullptr && "no platform backend");
    if (!data)
        return;
    ImGuiIO& io = ImGui::GetIO();

    int32_t width = 0, height = 0;
    host->GetScreenSize(&width, &height);
    io.DisplaySize = ImVec2((float)width, (float)height);

    const uint64_t now = host->GetNanoseconds();
    io.DeltaTime = (float)((double)(now - data->time) / 1e9);
    if (io.DeltaTime <= 0.0f) // imgui asserts on a zero step
        io.DeltaTime = 1.0f / 1000.0f;
    data->time = now;

    const bool focused = host->IsFocused();
    if (focused != data->focused)
        io.AddFocusEvent(focused); // drops the keys held as the window lost it
    data->focused = focused;
    if (focused)
    {
        if (io.WantSetMousePos)
            host->SetCursorPos((int32_t)io.MousePos.x, (int32_t)io.MousePos.y);
        int32_t x = 0, y = 0;
        host->GetCursorPos(&x, &y);
        io.AddMousePosEvent((float)x, (float)y);
        UpdateKeyModifiers(io);
    }
    else
        io.AddMousePosEvent(-FLT_MAX, -FLT_MAX);
    Mimgui_ClearWindowCursors();
}

// ReSAMP's shapes are 1.72's, which had no wait and progress ones before the last
static int32_t HostCursor(ImGuiMouseCursor cursor)
{
    switch (cursor)
    {
        case ImGuiMouseCursor_TextInput: return 1;
        case ImGuiMouseCursor_ResizeAll: return 2;
        case ImGuiMouseCursor_ResizeNS: return 3;
        case ImGuiMouseCursor_ResizeEW: return 4;
        case ImGuiMouseCursor_ResizeNESW: return 5;
        case ImGuiMouseCursor_ResizeNWSE: return 6;
        case ImGuiMouseCursor_Hand: return 7;
        case ImGuiMouseCursor_NotAllowed: return 8;
        default: return 0;
    }
}

// after Render, once a frame
MIMGUI_EXPORT void ImGui_ImplWin32_UpdateMouseCursorFrameEnd()
{
    if (!GetPlatformData())
        return;
    const MimguiHost* host = Host();
    ImGuiContext* context = ImGui::GetCurrentContext();
    ImGuiIO& io = ImGui::GetIO();
    const uint64_t now = host->GetNanoseconds();
    if (s_pCursorOwner && now - s_cursorOwnerTime > CURSOR_OWNER_TIMEOUT)
        s_pCursorOwner = nullptr;
    if ((io.ConfigFlags & ImGuiConfigFlags_NoMouseCursorChange) || io.MouseDrawCursor || ImGui::GetMouseCursor() == ImGuiMouseCursor_None)
    {
        if (s_pCursorOwner == context)
            s_pCursorOwner = nullptr;
        return;
    }
    if (!host->ClaimCursor())
        return;
    if (io.WantCaptureMouse)
    {
        s_pCursorOwner = context;
        s_cursorOwnerTime = now;
        host->SetCursorShape(HostCursor(Mimgui_GetHoveredWindowCursor()));
        return;
    }
    if (s_pCursorOwner == context)
        s_pCursorOwner = nullptr;
    if (!s_pCursorOwner)
        host->SetCursorShape(0);
}

// what dx9.lua's MultiByteToWideChar did: a WM_CHAR byte, in the server's charset, as unicode. The plugin's own export
MIMGUI_EXPORT uint32_t ImGui_ImplWin32_CharToUnicode(uint32_t character)
{
    typedef uint32_t (*Proc)(uint32_t);
    static Proc s_proc = (Proc)(void*)GetProcAddress(GetModuleHandleA("moonloader.dll2"), "ImGui_ImplWin32_CharToUnicode");
    return s_proc ? s_proc(character) : character;
}

static ImGuiKey GetKey(uint32_t vk, int32_t lparam)
{
    const bool extended = (lparam & (1 << 24)) != 0;
    if (vk >= '0' && vk <= '9')
        return (ImGuiKey)(ImGuiKey_0 + (vk - '0'));
    if (vk >= 'A' && vk <= 'Z')
        return (ImGuiKey)(ImGuiKey_A + (vk - 'A'));
    if (vk >= VK_F1 && vk <= VK_F24)
        return (ImGuiKey)(ImGuiKey_F1 + (vk - VK_F1));
    if (vk >= VK_NUMPAD0 && vk <= VK_NUMPAD9)
        return (ImGuiKey)(ImGuiKey_Keypad0 + (vk - VK_NUMPAD0));
    switch (vk)
    {
        case VK_TAB: return ImGuiKey_Tab;
        case VK_LEFT: return ImGuiKey_LeftArrow;
        case VK_RIGHT: return ImGuiKey_RightArrow;
        case VK_UP: return ImGuiKey_UpArrow;
        case VK_DOWN: return ImGuiKey_DownArrow;
        case VK_PRIOR: return ImGuiKey_PageUp;
        case VK_NEXT: return ImGuiKey_PageDown;
        case VK_HOME: return ImGuiKey_Home;
        case VK_END: return ImGuiKey_End;
        case VK_INSERT: return ImGuiKey_Insert;
        case VK_DELETE: return ImGuiKey_Delete;
        case VK_BACK: return ImGuiKey_Backspace;
        case VK_SPACE: return ImGuiKey_Space;
        case VK_RETURN: return extended ? ImGuiKey_KeypadEnter : ImGuiKey_Enter;
        case VK_ESCAPE: return ImGuiKey_Escape;
        case VK_CAPITAL: return ImGuiKey_CapsLock;
        case VK_SCROLL: return ImGuiKey_ScrollLock;
        case VK_NUMLOCK: return ImGuiKey_NumLock;
        case VK_SNAPSHOT: return ImGuiKey_PrintScreen;
        case VK_PAUSE: return ImGuiKey_Pause;
        case VK_DECIMAL: return ImGuiKey_KeypadDecimal;
        case VK_DIVIDE: return ImGuiKey_KeypadDivide;
        case VK_MULTIPLY: return ImGuiKey_KeypadMultiply;
        case VK_SUBTRACT: return ImGuiKey_KeypadSubtract;
        case VK_ADD: return ImGuiKey_KeypadAdd;
        case VK_SHIFT: return ((lparam >> 16) & 0xFF) == 0x36 ? ImGuiKey_RightShift : ImGuiKey_LeftShift;
        case VK_CONTROL: return extended ? ImGuiKey_RightCtrl : ImGuiKey_LeftCtrl;
        case VK_MENU: return extended ? ImGuiKey_RightAlt : ImGuiKey_LeftAlt;
        case VK_LSHIFT: return ImGuiKey_LeftShift;
        case VK_RSHIFT: return ImGuiKey_RightShift;
        case VK_LCONTROL: return ImGuiKey_LeftCtrl;
        case VK_RCONTROL: return ImGuiKey_RightCtrl;
        case VK_LMENU: return ImGuiKey_LeftAlt;
        case VK_RMENU: return ImGuiKey_RightAlt;
        case VK_LWIN: return ImGuiKey_LeftSuper;
        case VK_RWIN: return ImGuiKey_RightSuper;
        case VK_APPS: return ImGuiKey_Menu;
        // the game sends no layout: a us keyboard's
        case VK_OEM_7: return ImGuiKey_Apostrophe;
        case VK_OEM_COMMA: return ImGuiKey_Comma;
        case VK_OEM_MINUS: return ImGuiKey_Minus;
        case VK_OEM_PERIOD: return ImGuiKey_Period;
        case VK_OEM_2: return ImGuiKey_Slash;
        case VK_OEM_1: return ImGuiKey_Semicolon;
        case VK_OEM_PLUS: return ImGuiKey_Equal;
        case VK_OEM_4: return ImGuiKey_LeftBracket;
        case VK_OEM_5: return ImGuiKey_Backslash;
        case VK_OEM_6: return ImGuiKey_RightBracket;
        case VK_OEM_3: return ImGuiKey_GraveAccent;
        case VK_OEM_102: return ImGuiKey_Oem102;
        case VK_BROWSER_BACK: return ImGuiKey_AppBack;
        case VK_BROWSER_FORWARD: return ImGuiKey_AppForward;
        default: return ImGuiKey_None;
    }
}

// dx9.lua's WPARAM, LPARAM and LRESULT are 32 bits
MIMGUI_EXPORT int32_t ImGui_ImplWin32_WndProcHandler(void* hwnd, uint32_t msg, uint32_t wparam, int32_t lparam)
{
    if (!GetPlatformData())
        return 0;
    ImGuiIO& io = ImGui::GetIO();
    switch (msg)
    {
        case WM_MOUSEMOVE:
            io.AddMousePosEvent((float)(int16_t)LOWORD(lparam), (float)(int16_t)HIWORD(lparam));
            return 0;
        case WM_LBUTTONDOWN:
        case WM_LBUTTONDBLCLK: io.AddMouseButtonEvent(0, true); return 0;
        case WM_RBUTTONDOWN:
        case WM_RBUTTONDBLCLK: io.AddMouseButtonEvent(1, true); return 0;
        case WM_MBUTTONDOWN:
        case WM_MBUTTONDBLCLK: io.AddMouseButtonEvent(2, true); return 0;
        case WM_XBUTTONDOWN:
        case WM_XBUTTONDBLCLK: io.AddMouseButtonEvent(HIWORD(wparam) == XBUTTON1 ? 3 : 4, true); return 0;
        case WM_LBUTTONUP: io.AddMouseButtonEvent(0, false); return 0;
        case WM_RBUTTONUP: io.AddMouseButtonEvent(1, false); return 0;
        case WM_MBUTTONUP: io.AddMouseButtonEvent(2, false); return 0;
        case WM_XBUTTONUP: io.AddMouseButtonEvent(HIWORD(wparam) == XBUTTON1 ? 3 : 4, false); return 0;
        case WM_MOUSEWHEEL: io.AddMouseWheelEvent(0.0f, (float)(int16_t)HIWORD(wparam) / (float)WHEEL_DELTA); return 0;
        case WM_MOUSEHWHEEL: io.AddMouseWheelEvent(-(float)(int16_t)HIWORD(wparam) / (float)WHEEL_DELTA, 0.0f); return 0;
        case WM_KEYDOWN:
        case WM_SYSKEYDOWN:
        case WM_KEYUP:
        case WM_SYSKEYUP:
        {
            const bool down = msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN;
            UpdateKeyModifiers(io); // before the key, for its chord
            const ImGuiKey key = GetKey(wparam, lparam);
            if (key != ImGuiKey_None)
            {
                io.AddKeyEvent(key, down);
                io.SetKeyEventNativeData(key, (int)wparam, (lparam >> 16) & 0xFF);
            }
            return 0;
        }
        case WM_CHAR:
            if (wparam > 0 && wparam < 0x10000)
                io.AddInputCharacterUTF16((ImWchar16)wparam);
            return 0;
    }
    return 0;
}

// ---------------------------------------------------------------- renderer

static void ResetRenderState(const ImDrawList*, const ImDrawCmd*)
{
    Host()->ResetState();
}
// the game's 2d textures are always filtered
static void SetSampler(const ImDrawList*, const ImDrawCmd*)
{
}

MIMGUI_EXPORT bool ImGui_ImplDX9_Init(void* device)
{
    if (!Host())
        return false;
    ImGuiIO& io = ImGui::GetIO();
    io.BackendRendererUserData = (void*)Host();
    io.BackendRendererName = "moonloader";
    io.BackendFlags |= ImGuiBackendFlags_RendererHasVtxOffset | ImGuiBackendFlags_RendererHasTextures;
    ImGuiPlatformIO& platform = ImGui::GetPlatformIO();
    platform.Renderer_TextureMaxWidth = platform.Renderer_TextureMaxHeight = 4096;
    platform.DrawCallback_ResetRenderState = ResetRenderState;
    platform.DrawCallback_SetSamplerLinear = SetSampler;
    platform.DrawCallback_SetSamplerNearest = SetSampler;
    return true;
}

static void* CreateGameTexture(ImTextureData* tex)
{
    IM_ASSERT(tex->Format == ImTextureFormat_RGBA32);
    static std::vector<uint32_t> argb;
    const size_t count = (size_t)tex->Width * tex->Height;
    argb.resize(count);
    const uint32_t* abgr = (const uint32_t*)tex->GetPixels();
    for (size_t i = 0; i < count; i++)
        argb[i] = (abgr[i] & 0xFF00FF00) | ((abgr[i] & 0xFF) << 16) | ((abgr[i] >> 16) & 0xFF);
    return Host()->CreateTexture(tex->Width, tex->Height, argb.data());
}

static void UpdateTexture(ImTextureData* tex)
{
    void* old = (void*)(intptr_t)tex->TexID;
    if (tex->Status == ImTextureStatus_WantCreate || tex->Status == ImTextureStatus_WantUpdates)
    {
        // new glyphs come as a whole new texture: the game has no partial ones. It keeps the old until the gpu is done
        void* texture = CreateGameTexture(tex);
        if (!texture)
            return;
        tex->SetTexID((ImTextureID)(intptr_t)texture);
        tex->SetStatus(ImTextureStatus_OK);
        if (old)
            Host()->ReleaseTexture(old);
    }
    else if (tex->Status == ImTextureStatus_WantDestroy)
    {
        if (old)
            Host()->ReleaseTexture(old);
        tex->SetTexID(ImTextureID_Invalid);
        tex->SetStatus(ImTextureStatus_Destroyed);
    }
}

MIMGUI_EXPORT void ImGui_ImplDX9_InvalidateDeviceObjects()
{
    if (!ImGui::GetCurrentContext() || !ImGui::GetIO().BackendRendererUserData)
        return;
    for (ImTextureData* tex : ImGui::GetPlatformIO().Textures)
        if (tex->RefCount == 1)
        {
            tex->SetStatus(ImTextureStatus_WantDestroy);
            UpdateTexture(tex);
        }
}

MIMGUI_EXPORT bool ImGui_ImplDX9_CreateDeviceObjects()
{
    return ImGui::GetCurrentContext() && ImGui::GetIO().BackendRendererUserData;
}

MIMGUI_EXPORT void ImGui_ImplDX9_Shutdown()
{
    if (!ImGui::GetCurrentContext() || !ImGui::GetIO().BackendRendererUserData)
        return;
    ImGui_ImplDX9_InvalidateDeviceObjects();
    ImGuiIO& io = ImGui::GetIO();
    io.BackendRendererName = nullptr;
    io.BackendRendererUserData = nullptr;
    io.BackendFlags &= ~(ImGuiBackendFlags_RendererHasVtxOffset | ImGuiBackendFlags_RendererHasTextures);
    ImGui::GetPlatformIO().ClearRendererHandlers();
}

MIMGUI_EXPORT void ImGui_ImplDX9_NewFrame()
{
}

// a triangle's corner while it's cut to the clip rectangle
struct ClipVertex
{
    float x, y, u, v;
    float color[4];
};

static ClipVertex MakeClipVertex(const ImDrawVert& vertex, const ImVec2& origin)
{
    ClipVertex out;
    out.x = vertex.pos.x - origin.x;
    out.y = vertex.pos.y - origin.y;
    out.u = vertex.uv.x;
    out.v = vertex.uv.y;
    for (int i = 0; i < 4; i++)
        out.color[i] = (float)((vertex.col >> (i * 8)) & 0xFF);
    return out;
}

// one side of the rectangle (Sutherland-Hodgman): what lies past bound on the axis is cut off, the kept side's sign
static int ClipPolygon(const ClipVertex* in, int count, ClipVertex* out, int axis, float bound, float side)
{
    int n = 0;
    for (int i = 0; i < count; i++)
    {
        const ClipVertex& a = in[i];
        const ClipVertex& b = in[(i + 1) % count];
        const float da = ((axis ? a.y : a.x) - bound) * side;
        const float db = ((axis ? b.y : b.x) - bound) * side;
        if (da >= 0.0f)
            out[n++] = a;
        if ((da >= 0.0f) != (db >= 0.0f))
        {
            const float t = da / (da - db);
            ClipVertex& c = out[n++];
            c.x = a.x + (b.x - a.x) * t;
            c.y = a.y + (b.y - a.y) * t;
            c.u = a.u + (b.u - a.u) * t;
            c.v = a.v + (b.v - a.v) * t;
            for (int k = 0; k < 4; k++)
                c.color[k] = a.color[k] + (b.color[k] - a.color[k]) * t;
        }
    }
    return n;
}

static void SetVertex(MimguiHostVertex& out, float x, float y, float u, float v, uint32_t abgr)
{
    // imgui's colours are r in the low byte
    out = {x, y, u, v, (abgr & 0xFF00FF00) | ((abgr & 0xFF) << 16) | ((abgr >> 16) & 0xFF)};
}

static uint32_t ClipVertexColor(const ClipVertex& vertex)
{
    uint32_t color = 0;
    for (int i = 0; i < 4; i++)
        color |= (uint32_t)(vertex.color[i] + 0.5f) << (i * 8);
    return color;
}

// draw data of any context of this version: the overlay host draws the other scripts' with it
MIMGUI_EXPORT void ImGui_ImplDX9_RenderDrawData(ImDrawData* data)
{
    const MimguiHost* host = Host();
    if (!host || !data || data->DisplaySize.x <= 0.0f || data->DisplaySize.y <= 0.0f)
        return;
    if (data->Textures)
        for (ImTextureData* tex : *data->Textures)
            if (tex->Status != ImTextureStatus_OK)
                UpdateTexture(tex);

    host->Begin();
    // there's no scissor in the game's 2d drawing: what pokes out of a clip rectangle is cut on the cpu
    static std::vector<MimguiHostVertex> vertices;
    static std::vector<uint16_t> indices;
    static std::vector<MimguiHostVertex> clipped;
    const ImVec2 origin = data->DisplayPos;

    for (const ImDrawList* list : data->CmdLists)
    {
        const ImDrawVert* listVertices = list->VtxBuffer.Data;
        const ImDrawIdx* listIndices = list->IdxBuffer.Data;
        vertices.resize(list->VtxBuffer.Size);
        for (int i = 0; i < list->VtxBuffer.Size; i++)
        {
            const ImDrawVert& v = listVertices[i];
            SetVertex(vertices[i], v.pos.x - origin.x, v.pos.y - origin.y, v.uv.x, v.uv.y, v.col);
        }

        for (const ImDrawCmd& cmd : list->CmdBuffer)
        {
            if (cmd.UserCallback)
            {
                cmd.UserCallback(list, &cmd);
                continue;
            }
            const float x0 = cmd.ClipRect.x - origin.x, y0 = cmd.ClipRect.y - origin.y;
            const float x1 = cmd.ClipRect.z - origin.x, y1 = cmd.ClipRect.w - origin.y;
            if (x1 <= x0 || y1 <= y0 || cmd.ElemCount == 0)
                continue;
            void* texture = (void*)(intptr_t)cmd.GetTexID();

            const ImDrawIdx* cmdIndices = listIndices + cmd.IdxOffset;
            const ImDrawVert* cmdVertices = listVertices + cmd.VtxOffset;
            uint32_t first = 0xFFFFFFFF, last = 0;
            for (unsigned int i = 0; i < cmd.ElemCount; i++)
            {
                first = cmdIndices[i] < first ? cmdIndices[i] : first;
                last = cmdIndices[i] > last ? cmdIndices[i] : last;
            }
            bool inside = true;
            for (uint32_t i = first; i <= last && inside; i++)
            {
                const float x = cmdVertices[i].pos.x - origin.x, y = cmdVertices[i].pos.y - origin.y;
                inside = x >= x0 && x <= x1 && y >= y0 && y <= y1;
            }
            if (inside)
            {
                indices.resize(cmd.ElemCount);
                for (unsigned int i = 0; i < cmd.ElemCount; i++)
                    indices[i] = (uint16_t)(cmdIndices[i] - first);
                host->DrawTriangles(texture, &vertices[cmd.VtxOffset + first], last - first + 1, indices.data(), cmd.ElemCount);
                continue;
            }

            clipped.clear();
            for (unsigned int i = 0; i + 2 < cmd.ElemCount; i += 3)
            {
                ClipVertex polygon[9], temp[9];
                for (int k = 0; k < 3; k++)
                    polygon[k] = MakeClipVertex(cmdVertices[cmdIndices[i + k]], origin);
                int n = 3;
                n = ClipPolygon(polygon, n, temp, 0, x0, 1.0f);
                n = ClipPolygon(temp, n, polygon, 0, x1, -1.0f);
                n = ClipPolygon(polygon, n, temp, 1, y0, 1.0f);
                n = ClipPolygon(temp, n, polygon, 1, y1, -1.0f);
                for (int k = 1; k + 1 < n; k++)
                    for (const ClipVertex* p : {&polygon[0], &polygon[k], &polygon[k + 1]})
                    {
                        clipped.emplace_back();
                        SetVertex(clipped.back(), p->x, p->y, p->u, p->v, ClipVertexColor(*p));
                    }
            }
            if (!clipped.empty())
                host->DrawTriangles(texture, clipped.data(), (uint32_t)clipped.size(), nullptr, 0);
        }
    }
    host->End();
}

MIMGUI_EXPORT void* ImGui_ImplDX9_CreateTextureFromFile(void* device, const char* path)
{
    return path && Host() ? Host()->LoadTextureFile(path) : nullptr;
}

MIMGUI_EXPORT void* ImGui_ImplDX9_CreateTextureFromFileInMemory(void* device, const void* data, uint32_t size)
{
    return data && Host() ? Host()->LoadTexture(data, size) : nullptr;
}

MIMGUI_EXPORT void ImGui_ImplDX9_ReleaseTexture(void* texture)
{
    if (texture && Host())
        Host()->ReleaseTexture(texture);
}

// ---------------------------------------------------------------- IM_ASSERT

// imassert.h's: each failing check once, to moonloader\logs\mimgui_<version>_asserts.log, instead of ending the game
extern "C" void Mimgui_AssertFailed(const char* expr, const char* file, int line)
{
    static const char* seen[256];
    static int seenLines[256];
    static int count;
    for (int i = 0; i < count; i++)
        if (seenLines[i] == line && seen[i] == file)
            return;
    if (count < 256)
    {
        seen[count] = file;
        seenLines[count++] = line;
    }
    char path[MAX_PATH + 64];
    HMODULE self = nullptr;
    GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, (LPCSTR)(void*)&Mimgui_AssertFailed, &self);
    if (!GetModuleFileNameA(self, path, MAX_PATH))
        return;
    char* cut = strstr(path, "\\lib64\\akacross\\");
    strcpy(cut ? cut : path, cut ? "\\logs\\mimgui_" IMGUI_VERSION "_asserts.log" : "mimgui_" IMGUI_VERSION "_asserts.log");
    const char* base = strrchr(file, '/');
    SYSTEMTIME t;
    GetLocalTime(&t);
    if (FILE* f = fopen(path, "a"))
    {
        fprintf(f, "%02d:%02d:%02d %s:%d IM_ASSERT(%s)\n", t.wHour, t.wMinute, t.wSecond, base ? base + 1 : file, line, expr);
        fclose(f);
    }
}
