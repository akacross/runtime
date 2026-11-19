// akacross core: the per-frame and per-line work of the shared runtime's hosts,
// loaded by lib/akacross/core.lua and never unloaded (every script that loads
// it shares this one copy, and the hooks live here, not in Lua).
//
//   Frame layer  overlay_host's composite drawn at the end of GTA's frame
//                (Idle's call to RwCameraEndUpdate) instead of at Present.
//   Composite    the host's checks and merge of every mod's ImDrawData.
//   Chat gate    samp.dll's call to CChat::AddClientMessage, settling the
//                marks mods leave on a server line.
//
// ImGui 1.72 draw data, 32-bit layout (lib/akacross/mimgui/v1_72/cdefs.lua).
//
//   ./build.sh            -> ../core.dll
#include <windows.h>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

namespace {

    // ---- ImGui 1.72 ------------------------------------------------------------
    struct ImVec2 { float x, y; };
    struct ImVec4 { float x, y, z, w; };
    template <typename T> struct ImVector { int Size; int Capacity; T* Data; };
    struct ImDrawCmd {
        unsigned ElemCount;
        ImVec4 ClipRect;
        void* TextureId;
        unsigned VtxOffset;
        unsigned IdxOffset;
        void* UserCallback;
        void* UserCallbackData;
    };
    struct ImDrawVert { ImVec2 pos, uv; uint32_t col; };
    using ImDrawIdx = unsigned short;
    struct ImDrawList {   // the head the renderer reads; the rest stays zero
        ImVector<ImDrawCmd> CmdBuffer;
        ImVector<ImDrawIdx> IdxBuffer;
        ImVector<ImDrawVert> VtxBuffer;
        unsigned char rest[256 - 3 * sizeof(ImVector<int>)];
    };
    struct ImDrawData {
        bool Valid;
        ImDrawList** CmdLists;
        int CmdListsCount;
        int TotalIdxCount;
        int TotalVtxCount;
        ImVec2 DisplayPos, DisplaySize, FramebufferScale;
    };
    static_assert(sizeof(void*) == 4, "32-bit only");
    static_assert(sizeof(ImDrawCmd) == 40 && offsetof(ImDrawCmd, TextureId) == 20
        && offsetof(ImDrawCmd, UserCallback) == 32, "ImDrawCmd 1.72");
    static_assert(sizeof(ImDrawVert) == 20, "ImDrawVert 1.72");
    static_assert(offsetof(ImDrawList, IdxBuffer) == 12 && offsetof(ImDrawList, VtxBuffer) == 24, "ImDrawList 1.72");
    static_assert(offsetof(ImDrawData, CmdLists) == 4 && offsetof(ImDrawData, DisplayPos) == 20
        && sizeof(ImDrawData) == 44, "ImDrawData 1.72");

    using RenderFn = void(__cdecl*)(void* backend, ImDrawData* data);
    using GetCtxFn = void*(__cdecl*)();
    using SetCtxFn = void(__cdecl*)(void* ctx);
    using EndUpdateFn = void*(__cdecl*)(void* camera);

    // ---- code patching -----------------------------------------------------------
    uintptr_t CallTarget(uintptr_t site) {
        const auto* p = reinterpret_cast<const uint8_t*>(site);
        if (p[0] != 0xE8) return 0;
        int32_t rel;
        std::memcpy(&rel, p + 1, 4);
        return site + 5 + rel;
    }
    bool PatchCall(uintptr_t site, uintptr_t target) {
        DWORD old;
        if (!VirtualProtect(reinterpret_cast<void*>(site), 5, PAGE_EXECUTE_READWRITE, &old)) return false;
        const int32_t rel = static_cast<int32_t>(target - (site + 5));
        std::memcpy(reinterpret_cast<uint8_t*>(site) + 1, &rel, 4);
        VirtualProtect(reinterpret_cast<void*>(site), 5, old, &old);
        FlushInstructionCache(GetCurrentProcess(), reinterpret_cast<void*>(site), 5);
        return true;
    }

    // ---- checks ------------------------------------------------------------------
    constexpr int kMaxLists = 4096;
    constexpr int kMaxItems = 4 * 1024 * 1024;

    // Lists holding more than the frame's totals say (a destroyed context's
    // data, overwritten memory) would write past the renderer's buffers.
    bool Counted(const ImDrawData* d) {
        if (!d || !d->Valid) return false;
        const int n = d->CmdListsCount;
        if (n < 0 || n > kMaxLists || (n > 0 && !d->CmdLists)) return false;
        long long vtx = 0, idx = 0;
        for (int i = 0; i < n; i++) {
            const ImDrawList* l = d->CmdLists[i];
            if (!l) return false;
            const int v = l->VtxBuffer.Size, x = l->IdxBuffer.Size, c = l->CmdBuffer.Size;
            if (v < 0 || x < 0 || c < 0 || v > kMaxItems || x > kMaxItems || c > kMaxItems) return false;
            if ((v && !l->VtxBuffer.Data) || (x && !l->IdxBuffer.Data) || (c && !l->CmdBuffer.Data)) return false;
            vtx += v;
            idx += x;
        }
        return vtx == d->TotalVtxCount && idx == d->TotalIdxCount;
    }
    bool SameDisplay(const ImDrawData* a, const ImDrawData* b) {
        return a->DisplayPos.x == b->DisplayPos.x && a->DisplayPos.y == b->DisplayPos.y
            && a->DisplaySize.x == b->DisplaySize.x && a->DisplaySize.y == b->DisplaySize.y;
    }

    // Merge in paint order: every accepted frame's lists into one ImDrawData.
    // refused[i]: 0 drawn, 1 its lists disagree with its totals, 2 another display.
    struct Merged {
        ImDrawData data{};
        std::vector<ImDrawList*> lists;
    };
    int Merge(Merged& m, void* const* frames, int n, int* refused) {
        m.lists.clear();
        const ImDrawData* first = nullptr;
        int idx = 0, vtx = 0;
        for (int i = 0; i < n; i++) {
            const auto* d = static_cast<const ImDrawData*>(frames[i]);
            int verdict = 0;
            if (!d || d->CmdListsCount == 0) verdict = 0;
            else if (!Counted(d)) verdict = 1;
            else if (first && !SameDisplay(first, d)) verdict = 2;
            else {
                if (!first) first = d;
                for (int j = 0; j < d->CmdListsCount; j++) m.lists.push_back(d->CmdLists[j]);
                idx += d->TotalIdxCount;
                vtx += d->TotalVtxCount;
            }
            if (refused) refused[i] = verdict;
        }
        if (m.lists.empty()) return 0;
        m.data.Valid = true;
        m.data.CmdLists = m.lists.data();
        m.data.CmdListsCount = static_cast<int>(m.lists.size());
        m.data.TotalIdxCount = idx;
        m.data.TotalVtxCount = vtx;
        m.data.DisplayPos = first->DisplayPos;
        m.data.DisplaySize = first->DisplaySize;
        m.data.FramebufferScale = first->FramebufferScale;
        return m.data.CmdListsCount;
    }

    // ---- frame layer ------------------------------------------------------------
    // A copy of the merged frame in buffers of our own: the draw at the end of
    // the next frame is over before the next submit writes them again.
    struct ListCopy {
        ImDrawList shell{};
        std::vector<ImDrawCmd> cmd;
        std::vector<ImDrawIdx> idx;
        std::vector<ImDrawVert> vtx;
    };
    struct Frame {
        uintptr_t site = 0;           // the call we re-pointed
        uintptr_t old = 0;            // where it went before
        bool installed = false;
        RenderFn render = nullptr;
        GetCtxFn getCtx = nullptr;
        SetCtxFn setCtx = nullptr;
        void* backend = nullptr;
        void* context = nullptr;
        bool armed = false;           // a copy waits to be drawn
        ImDrawData data{};
        std::vector<ListCopy> copies;
        std::vector<ImDrawList*> lists;
        std::vector<IUnknown*> held;  // one reference per texture of the copy
        Merged merged;
        unsigned drawn = 0;
    } g_frame;

    void ReleaseHeld(std::vector<IUnknown*>& held) {
        for (IUnknown* t : held) t->Release();
        held.clear();
    }

    void* __cdecl EndUpdateHook(void* camera) {
        Frame& f = g_frame;
        if (f.armed && f.render) {
            void* previous = f.getCtx();
            f.setCtx(f.context);
            f.render(f.backend, &f.data);
            f.setCtx(previous);
            f.drawn++;
        }
        return reinterpret_cast<EndUpdateFn>(f.old)(camera);
    }

    int Copy(const ImDrawData& src, std::vector<IUnknown*>& refs) {
        Frame& f = g_frame;
        const int n = src.CmdListsCount;
        if (static_cast<int>(f.copies.size()) < n) f.copies.resize(n);
        f.lists.resize(n);
        for (int i = 0; i < n; i++) {
            const ImDrawList* s = src.CmdLists[i];
            ListCopy& c = f.copies[i];
            c.cmd.assign(s->CmdBuffer.Data, s->CmdBuffer.Data + s->CmdBuffer.Size);
            c.idx.assign(s->IdxBuffer.Data, s->IdxBuffer.Data + s->IdxBuffer.Size);
            c.vtx.assign(s->VtxBuffer.Data, s->VtxBuffer.Data + s->VtxBuffer.Size);
            c.shell.CmdBuffer = {static_cast<int>(c.cmd.size()), static_cast<int>(c.cmd.size()), c.cmd.data()};
            c.shell.IdxBuffer = {static_cast<int>(c.idx.size()), static_cast<int>(c.idx.size()), c.idx.data()};
            c.shell.VtxBuffer = {static_cast<int>(c.vtx.size()), static_cast<int>(c.vtx.size()), c.vtx.data()};
            for (const ImDrawCmd& cmd : c.cmd) {
                if (cmd.UserCallback || !cmd.TextureId) continue;
                auto* t = static_cast<IUnknown*>(cmd.TextureId);
                bool seen = false;
                for (IUnknown* h : refs) if (h == t) { seen = true; break; }
                if (!seen) { t->AddRef(); refs.push_back(t); }
            }
            f.lists[i] = &c.shell;
        }
        f.data = src;
        f.data.CmdLists = f.lists.data();
        return n;
    }

    // ---- chat gate --------------------------------------------------------------
    struct Build {
        const char* name;
        uint32_t entry, handler, site, target;
    };
    // Per samp.dll build, RVAs (lib/akacross/chat_hook.lua has how each was found).
    constexpr Build kBuilds[] = {
        {"0.3.7-R5", 0xCBC90, 0xEF90, 0xF04C, 0x68170},
        {"0.3.7-R1", 0x31DF13, 0xC050, 0xC10C, 0x645A0},
        {"0.3.7-R3-1", 0xCC4D0, 0xEC50, 0xED0C, 0x679F0},
        {"0.3.DL-R1", 0xFDB60, 0xEE60, 0xEF1C, 0x67BE0},
    };
    constexpr uint8_t kHandlerPrologue[] = {0x55, 0x8B, 0xEC, 0x83, 0xE4, 0xF8, 0x6A, 0xFF};
    constexpr size_t kMaxMarks = 64;

    struct Mark {
        uint32_t color;
        std::string text;
        bool replace;
        uint32_t newColor;
        std::string newText;
    };
    struct Chat {
        uintptr_t site = 0, original = 0;
        const char* build = nullptr;
        std::vector<Mark> marks;
        uint32_t lines = 0, markCount = 0, hidden = 0, replaced = 0, stale = 0;
        bool miss = false;
        uint32_t missMarkColor = 0, missLineColor = 0;
        std::string missMarkText, missLineText;
        char out[256]{};
    } g_chat;

    using AddMessageFn = void(__attribute__((thiscall))*)(void* chat, uint32_t color, const char* text);

    void __attribute__((thiscall)) AddMessageHook(void* chat, uint32_t color, const char* text) {
        Chat& c = g_chat;
        c.lines++;
        bool drop = false, replace = false;
        uint32_t newColor = 0;
        const std::string* newText = nullptr;
        for (const Mark& m : c.marks) {
            if (m.color == color && text && m.text == text) {
                if (m.replace) { replace = true; newColor = m.newColor; newText = &m.newText; }
                else drop = true;
            } else {
                c.stale++;
                c.miss = true;
                c.missMarkColor = m.color;
                c.missMarkText = m.text;
                c.missLineColor = color;
                c.missLineText = text ? text : "";
            }
        }
        const auto original = reinterpret_cast<AddMessageFn>(c.original);
        if (drop) {
            c.hidden++;
            c.marks.clear();
            return;
        }
        if (replace) {
            c.replaced++;
            const size_t len = newText->size() < 255 ? newText->size() : 255;
            std::memcpy(c.out, newText->data(), len);
            c.out[len] = 0;
            c.marks.clear();
            original(chat, newColor, c.out);
            return;
        }
        c.marks.clear();
        original(chat, color, text);
    }

    // The build by entry point, its handler bytes, and a call at the site that
    // still goes to the original (another hook first: stand down).
    int FindChat(uintptr_t base, const Build** out) {
        if (!base) return 1;
        const auto* dos = reinterpret_cast<const IMAGE_DOS_HEADER*>(base);
        const auto* nt = reinterpret_cast<const IMAGE_NT_HEADERS32*>(base + dos->e_lfanew);
        const uint32_t entry = nt->OptionalHeader.AddressOfEntryPoint;
        for (const Build& b : kBuilds) {
            if (b.entry != entry) continue;
            if (std::memcmp(reinterpret_cast<const void*>(base + b.handler), kHandlerPrologue, sizeof kHandlerPrologue)) return 3;
            const uintptr_t target = CallTarget(base + b.site);
            if (!target) return 4;
            if (target != base + b.target) return 5;
            *out = &b;
            return 0;
        }
        return 2;
    }

}  // namespace

extern "C" {

// ---- composite ----------------------------------------------------------------
// The merged frame of `frames` (ImDrawData*, in paint order), pointing into
// their lists: drawn now, at Present. NULL when nothing is left to draw.
__declspec(dllexport) void* __cdecl AkMerge(void* const* frames, int n, int* refused) {
    return Merge(g_frame.merged, frames, n, refused) ? &g_frame.merged.data : nullptr;
}

// 1 when a frame's lists add up to its totals.
__declspec(dllexport) int __cdecl AkCounted(const void* drawData) {
    return Counted(static_cast<const ImDrawData*>(drawData)) ? 1 : 0;
}

// ---- frame layer --------------------------------------------------------------
// Re-points the call at `site` (0: Idle's RwCameraEndUpdate call, 0x53EBF5) to
// the end-of-frame draw, with this backend and ImGui context. Again with new
// ones after a host reload. 0 ok, 1 no call there, 2 could not write it.
__declspec(dllexport) int __cdecl AkFrame_Install(uintptr_t site, void* render, void* getCtx, void* setCtx,
                                                   void* backend, void* context) {
    Frame& f = g_frame;
    if (!site) site = 0x53EBF5;
    f.armed = false;
    f.render = reinterpret_cast<RenderFn>(render);
    f.getCtx = reinterpret_cast<GetCtxFn>(getCtx);
    f.setCtx = reinterpret_cast<SetCtxFn>(setCtx);
    f.backend = backend;
    f.context = context;
    const uintptr_t hook = reinterpret_cast<uintptr_t>(&EndUpdateHook);
    if (f.installed && f.site == site && CallTarget(site) == hook) return 0;
    const uintptr_t target = CallTarget(site);
    if (!target) return 1;
    if (target == hook) { f.site = site; f.installed = true; return 0; }
    f.site = site;
    f.old = target;
    if (!PatchCall(site, hook)) return 2;
    f.installed = true;
    return 0;
}

// Nothing drawn, no texture held. Before a device reset (a held DEFAULT-pool
// texture makes Reset fail), with every frame it was made from forgotten: a
// frame submitted again after it may name a texture only these kept.
__declspec(dllexport) void __cdecl AkFrame_Clear(void) {
    g_frame.armed = false;
    ReleaseHeld(g_frame.held);
}

// The call goes back where it went, if it still comes to us.
__declspec(dllexport) void __cdecl AkFrame_Uninstall(void) {
    Frame& f = g_frame;
    AkFrame_Clear();
    if (f.installed && CallTarget(f.site) == reinterpret_cast<uintptr_t>(&EndUpdateHook)) PatchCall(f.site, f.old);
    f.installed = false;
    f.render = nullptr;
}

// Merge `frames`, copy the result and hold its textures: drawn at the end of
// the next game frame. Returns the lists queued (0: nothing), -1 if not installed.
__declspec(dllexport) int __cdecl AkFrame_Submit(void* const* frames, int n, int* refused) {
    Frame& f = g_frame;
    if (!f.installed) return -1;
    std::vector<IUnknown*> refs;
    int lists = 0;
    if (Merge(f.merged, frames, n, refused)) lists = Copy(f.merged.data, refs);
    ReleaseHeld(f.held);
    f.held.swap(refs);
    f.armed = lists > 0;
    return lists;
}

// drawn: end-of-frame draws so far; held: textures referenced now.
__declspec(dllexport) void __cdecl AkFrame_Stats(unsigned* drawn, unsigned* held, int* installed) {
    if (drawn) *drawn = g_frame.drawn;
    if (held) *held = static_cast<unsigned>(g_frame.held.size());
    if (installed) *installed = g_frame.installed ? 1 : 0;
}

// ---- chat gate -----------------------------------------------------------------
// Hooks samp.dll at `base` (0: the loaded one). 0 ok; 1 not loaded, 2 build
// not supported, 3 the handler is not the one checked, 4 the call is already
// patched, 5 the call is hooked by something else, 6 could not write it.
__declspec(dllexport) int __cdecl AkChat_Install(uintptr_t base) {
    Chat& c = g_chat;
    if (c.site) return 0;
    if (!base) base = reinterpret_cast<uintptr_t>(GetModuleHandleA("samp.dll"));
    const Build* b = nullptr;
    const int why = FindChat(base, &b);
    if (why) return why;
    const uintptr_t site = base + b->site;
    const uintptr_t original = CallTarget(site);
    if (!PatchCall(site, reinterpret_cast<uintptr_t>(&AddMessageHook))) return 6;
    c.site = site;
    c.original = original;
    c.build = b->name;
    c.marks.clear();
    return 0;
}

__declspec(dllexport) const char* __cdecl AkChat_Build(void) { return g_chat.build; }

__declspec(dllexport) void __cdecl AkChat_Uninstall(void) {
    Chat& c = g_chat;
    c.marks.clear();
    if (!c.site) return;
    if (CallTarget(c.site) == reinterpret_cast<uintptr_t>(&AddMessageHook)) PatchCall(c.site, c.original);
    c.site = 0;
    c.build = nullptr;
}

// Mark the next line: hidden for the client (replace 0) or shown as
// newColor/newText (replace 1). A hide beats a replace; between replaces the
// last mark wins. Every line settles every mark. 1 queued, 0 not hooked or full.
__declspec(dllexport) int __cdecl AkChat_Mark(uint32_t color, const char* text, int replace,
                                             uint32_t newColor, const char* newText) {
    Chat& c = g_chat;
    if (!c.site || !text || c.marks.size() >= kMaxMarks || (replace && !newText)) return 0;
    c.marks.push_back({color, text, replace != 0, newColor, replace ? newText : ""});
    c.markCount++;
    return 1;
}

// lines, marks, hidden, replaced, stale.
__declspec(dllexport) void __cdecl AkChat_Stats(uint32_t* out) {
    const Chat& c = g_chat;
    out[0] = c.lines; out[1] = c.markCount; out[2] = c.hidden; out[3] = c.replaced; out[4] = c.stale;
}

// The last mark that met another line: 1 and its colours/texts, or 0.
__declspec(dllexport) int __cdecl AkChat_LastMiss(uint32_t* markColor, char* markText, uint32_t* lineColor,
                                                  char* lineText, int cap) {
    const Chat& c = g_chat;
    if (!c.miss || cap <= 0) return 0;
    *markColor = c.missMarkColor;
    *lineColor = c.missLineColor;
    lstrcpynA(markText, c.missMarkText.c_str(), cap);
    lstrcpynA(lineText, c.missLineText.c_str(), cap);
    return 1;
}

}  // extern "C"
