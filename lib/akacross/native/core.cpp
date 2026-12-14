// akacross core: the per-frame and per-line work of the shared runtime's hosts,
// loaded by lib/akacross/core.lua and never unloaded (every script that loads
// it shares this one copy, and the hooks live here, not in Lua).
//
//   Frame layer  overlay_host's composite drawn at the end of GTA's frame
//                (Idle's call to RwCameraEndUpdate) instead of at Present
//                (ImGui 1.72, and 1.92.8/1.93.1 with AkFrame_Install192).
//   Composite    the host's checks and merge of every mod's ImDrawData
//                (ImGui 1.72, and 1.92.8/1.93.1 with AkMerge192).
//   Renderer     that merge drawn like ImGui 1.72's DX9 backend, minus its
//                per-call whole-device state block.
//   Chat gate    samp.dll's call to CChat::AddClientMessage, settling the
//                marks mods leave on a server line.
//
// ImGui 1.72 draw data, 32-bit layout (lib/akacross/mimgui/v1_72/cdefs.lua).
//
//   ./build.sh            -> ../core.dll
#include <windows.h>
#include <d3d9.h>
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
    struct ImDrawData192;
    using Render192Fn = void(__cdecl*)(ImDrawData192* data);   // the context's own backend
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
    bool CountedLists(ImDrawList* const* lists, int n, int totalVtx, int totalIdx) {
        if (n < 0 || n > kMaxLists || (n > 0 && !lists)) return false;
        long long vtx = 0, idx = 0;
        for (int i = 0; i < n; i++) {
            const ImDrawList* l = lists[i];
            if (!l) return false;
            const int v = l->VtxBuffer.Size, x = l->IdxBuffer.Size, c = l->CmdBuffer.Size;
            if (v < 0 || x < 0 || c < 0 || v > kMaxItems || x > kMaxItems || c > kMaxItems) return false;
            if ((v && !l->VtxBuffer.Data) || (x && !l->IdxBuffer.Data) || (c && !l->CmdBuffer.Data)) return false;
            vtx += v;
            idx += x;
        }
        return vtx == totalVtx && idx == totalIdx;
    }
    bool Counted(const ImDrawData* d) {
        return d && d->Valid && CountedLists(d->CmdLists, d->CmdListsCount, d->TotalVtxCount, d->TotalIdxCount);
    }
    template <typename D> bool SameDisplay(const D* a, const D* b) {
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

    // ---- ImGui 1.92.8 / 1.93.1 ---------------------------------------------------
    // The same list head as 1.72. The draw data holds its lists in an ImVector
    // and points at its context's textures (atlas pages the backend creates
    // and updates before it draws). The int after Valid is CmdListsCount in
    // 1.92.8 and FrameCount in 1.93.1 (lib/akacross/mimgui/v1_9*/cdefs.lua).
    struct ImTextureData {   // the head; 1.92.8 has padding where QueueUserData is
        int UniqueID;
        int Status;          // ImTextureStatus_OK = 0
        void* BackendUserData;
        void* QueueUserData;
        uint64_t TexID;
    };
    static_assert(offsetof(ImTextureData, Status) == 4 && offsetof(ImTextureData, TexID) == 16, "ImTextureData 1.92.8/1.93.1");
    struct ImDrawCmd192 {
        ImVec4 ClipRect;
        ImTextureData* TexData;   // TexRef: an ImTextureData or a TexID, never both
        uint64_t TexID;
        unsigned VtxOffset;
        unsigned IdxOffset;
        unsigned ElemCount;
        void* UserCallback;
        void* UserCallbackData;
        int UserCallbackDataSize;
        int UserCallbackDataOffset;
    };
    static_assert(offsetof(ImDrawCmd192, TexData) == 16 && offsetof(ImDrawCmd192, TexID) == 24
        && offsetof(ImDrawCmd192, UserCallback) == 44 && sizeof(ImDrawCmd192) == 64, "ImDrawCmd 1.92.8/1.93.1");
    struct ImDrawData192 {
        bool Valid;
        int CountOrFrame;
        int TotalIdxCount;
        int TotalVtxCount;
        ImVector<ImDrawList*> CmdLists;
        ImVec2 DisplayPos, DisplaySize, FramebufferScale;
        void* OwnerViewport;
        ImVector<ImTextureData*>* Textures;
    };
    static_assert(offsetof(ImDrawData192, CmdLists) == 16 && offsetof(ImDrawData192, DisplayPos) == 28
        && offsetof(ImDrawData192, Textures) == 56 && sizeof(ImDrawData192) == 60, "ImDrawData 1.92.8/1.93.1");

    bool Counted192(const ImDrawData192* d) {
        const ImVector<ImTextureData*>* t = d->Textures;
        if (t && (t->Size < 0 || t->Size > kMaxLists || (t->Size > 0 && !t->Data))) return false;
        return CountedLists(d->CmdLists.Data, d->CmdLists.Size, d->TotalVtxCount, d->TotalIdxCount);
    }

    // Merge's rules, plus every accepted frame's textures, from a frame with
    // no lists too: the backend still owes it its texture updates.
    // refused[i]: 0 drawn, 1 its lists or textures disagree, 2 another display.
    struct Merged192 {
        ImDrawData192 data{};
        ImVector<ImTextureData*> textures{};
        std::vector<ImDrawList*> lists;
        std::vector<ImTextureData*> texList;
    } g_merged192;
    bool Merge192(Merged192& m, void* const* frames, int n, int* refused, bool countAt4) {
        m.lists.clear();
        m.texList.clear();
        const ImDrawData192* first = nullptr;     // the first with lists: the display
        const ImDrawData192* texOnly = nullptr;   // or, with none, the first with textures
        int idx = 0, vtx = 0;
        for (int i = 0; i < n; i++) {
            const auto* d = static_cast<const ImDrawData192*>(frames[i]);
            int verdict = 0;
            if (!d || !d->Valid) verdict = 0;
            else if (!Counted192(d)) verdict = 1;
            else if (d->CmdLists.Size > 0 && first && !SameDisplay(first, d)) verdict = 2;
            else {
                if (d->CmdLists.Size > 0) {
                    if (!first) first = d;
                    m.lists.insert(m.lists.end(), d->CmdLists.Data, d->CmdLists.Data + d->CmdLists.Size);
                    idx += d->TotalIdxCount;
                    vtx += d->TotalVtxCount;
                }
                if (d->Textures)
                    for (int k = 0; k < d->Textures->Size; k++)
                        if (ImTextureData* t = d->Textures->Data[k]) {
                            m.texList.push_back(t);
                            if (!texOnly) texOnly = d;
                        }
            }
            if (refused) refused[i] = verdict;
        }
        if (m.lists.empty() && m.texList.empty()) return false;
        const ImDrawData192* shape = first ? first : texOnly;
        m.textures = {static_cast<int>(m.texList.size()), static_cast<int>(m.texList.capacity()), m.texList.data()};
        m.data.Valid = true;
        m.data.CountOrFrame = countAt4 ? static_cast<int>(m.lists.size()) : shape->CountOrFrame;
        m.data.TotalIdxCount = idx;
        m.data.TotalVtxCount = vtx;
        m.data.CmdLists = {static_cast<int>(m.lists.size()), static_cast<int>(m.lists.capacity()), m.lists.data()};
        m.data.DisplayPos = shape->DisplayPos;
        m.data.DisplaySize = shape->DisplaySize;
        m.data.FramebufferScale = shape->FramebufferScale;
        m.data.OwnerViewport = nullptr;
        m.data.Textures = m.texList.empty() ? nullptr : &m.textures;
        return true;
    }

    // ---- renderer ----------------------------------------------------------------
    // ImGui 1.72's ImGui_ImplDX9_RenderDrawData (mimgui's cimguidx9_v1_72.dll,
    // checked against its disassembly): the same buffers, vertices, states,
    // transforms and draw calls, on the host backend's own context, so its
    // buffers stay the ones mimgui releases on a device reset. The one change:
    // that function makes a D3DSBT_ALL state block on every call and applies it
    // after, which copies and then re-sets every render, sampler, texture-stage
    // and shader-constant state of the device each present. Here only the states
    // the draw changes are read before and set back after.
    struct Dx9Backend {   // ImGui_ImplDX9_Context, lib/akacross/mimgui/v1_72/dx9.lua
        IDirect3DDevice9* device;
        IDirect3DVertexBuffer9* vb;
        IDirect3DIndexBuffer9* ib;
        IDirect3DTexture9* fontTexture;
        int vbSize;
        int ibSize;
    };
    struct CustomVertex { float pos[3]; D3DCOLOR col; float uv[2]; };
    constexpr DWORD kFvf = D3DFVF_XYZ | D3DFVF_DIFFUSE | D3DFVF_TEX1;
    static_assert(sizeof(CustomVertex) == 24 && kFvf == 0x142, "imgui_impl_dx9 1.72 vertex");
    const auto kResetRenderState = reinterpret_cast<void*>(static_cast<intptr_t>(-1));   // ImDrawCallback_ResetRenderState

    // In the order ImGui_ImplDX9_SetupRenderState sets them.
    constexpr D3DRENDERSTATETYPE kStates[] = {
        D3DRS_CULLMODE, D3DRS_LIGHTING, D3DRS_ZENABLE, D3DRS_ALPHABLENDENABLE, D3DRS_ALPHATESTENABLE,
        D3DRS_BLENDOP, D3DRS_SRCBLEND, D3DRS_DESTBLEND, D3DRS_SCISSORTESTENABLE, D3DRS_SHADEMODE, D3DRS_FOGENABLE,
    };
    constexpr DWORD kStateValues[] = {
        D3DCULL_NONE, FALSE, FALSE, TRUE, FALSE, D3DBLENDOP_ADD, D3DBLEND_SRCALPHA, D3DBLEND_INVSRCALPHA, TRUE,
        D3DSHADE_GOURAUD, FALSE,
    };
    constexpr D3DTEXTURESTAGESTATETYPE kStages[] = {
        D3DTSS_COLOROP, D3DTSS_COLORARG1, D3DTSS_COLORARG2, D3DTSS_ALPHAOP, D3DTSS_ALPHAARG1, D3DTSS_ALPHAARG2,
    };
    constexpr DWORD kStageValues[] = {
        D3DTOP_MODULATE, D3DTA_TEXTURE, D3DTA_DIFFUSE, D3DTOP_MODULATE, D3DTA_TEXTURE, D3DTA_DIFFUSE,
    };
    constexpr D3DSAMPLERSTATETYPE kSamplers[] = {D3DSAMP_MINFILTER, D3DSAMP_MAGFILTER};
    constexpr int kNStates = sizeof kStates / sizeof kStates[0];
    constexpr int kNStages = sizeof kStages / sizeof kStages[0];
    constexpr int kNSamplers = sizeof kSamplers / sizeof kSamplers[0];

    template <typename T> void Drop(T*& p) { if (p) { p->Release(); p = nullptr; } }

    // What the draw changes, as the device had it.
    struct Saved {
        DWORD states[kNStates];
        DWORD stages[kNStages];
        DWORD samplers[kNSamplers];
        D3DVIEWPORT9 viewport;
        D3DMATRIX world, view, projection;
        RECT scissor;
        DWORD fvf;
        IDirect3DVertexDeclaration9* decl;
        IDirect3DVertexShader9* vs;
        IDirect3DPixelShader9* ps;
        IDirect3DVertexBuffer9* stream;
        UINT streamOffset, streamStride;
        IDirect3DIndexBuffer9* indices;
        IDirect3DBaseTexture9* texture;
    };
    void Forget(Saved& s) {
        Drop(s.decl); Drop(s.vs); Drop(s.ps); Drop(s.stream); Drop(s.indices); Drop(s.texture);
    }
    // false: the device would not say (a pure device): nothing was changed.
    bool Save(IDirect3DDevice9* d, Saved& s) {
        std::memset(&s, 0, sizeof s);
        bool good = true;
        for (int i = 0; i < kNStates; i++) good = good && SUCCEEDED(d->GetRenderState(kStates[i], &s.states[i]));
        for (int i = 0; i < kNStages; i++) good = good && SUCCEEDED(d->GetTextureStageState(0, kStages[i], &s.stages[i]));
        for (int i = 0; i < kNSamplers; i++) good = good && SUCCEEDED(d->GetSamplerState(0, kSamplers[i], &s.samplers[i]));
        good = good && SUCCEEDED(d->GetViewport(&s.viewport))
            && SUCCEEDED(d->GetTransform(D3DTS_WORLD, &s.world))
            && SUCCEEDED(d->GetTransform(D3DTS_VIEW, &s.view))
            && SUCCEEDED(d->GetTransform(D3DTS_PROJECTION, &s.projection))
            && SUCCEEDED(d->GetScissorRect(&s.scissor))
            && SUCCEEDED(d->GetFVF(&s.fvf))
            && SUCCEEDED(d->GetVertexDeclaration(&s.decl))
            && SUCCEEDED(d->GetVertexShader(&s.vs))
            && SUCCEEDED(d->GetPixelShader(&s.ps))
            && SUCCEEDED(d->GetStreamSource(0, &s.stream, &s.streamOffset, &s.streamStride))
            && SUCCEEDED(d->GetIndices(&s.indices))
            && SUCCEEDED(d->GetTexture(0, &s.texture));
        if (!good) Forget(s);
        return good;
    }
    void Restore(IDirect3DDevice9* d, Saved& s) {
        for (int i = 0; i < kNStates; i++) d->SetRenderState(kStates[i], s.states[i]);
        for (int i = 0; i < kNStages; i++) d->SetTextureStageState(0, kStages[i], s.stages[i]);
        for (int i = 0; i < kNSamplers; i++) d->SetSamplerState(0, kSamplers[i], s.samplers[i]);
        d->SetViewport(&s.viewport);
        d->SetTransform(D3DTS_WORLD, &s.world);
        d->SetTransform(D3DTS_VIEW, &s.view);
        d->SetTransform(D3DTS_PROJECTION, &s.projection);
        d->SetScissorRect(&s.scissor);
        // an FVF the game set comes back as that FVF, anything else as its declaration
        if (s.fvf) d->SetFVF(s.fvf);
        else d->SetVertexDeclaration(s.decl);
        d->SetVertexShader(s.vs);
        d->SetPixelShader(s.ps);
        d->SetStreamSource(0, s.stream, s.streamOffset, s.streamStride);
        d->SetIndices(s.indices);
        d->SetTexture(0, s.texture);
        Forget(s);
    }

    void SetupRenderState(IDirect3DDevice9* d, const ImDrawData* dd) {
        D3DVIEWPORT9 vp;
        vp.X = vp.Y = 0;
        vp.Width = static_cast<DWORD>(dd->DisplaySize.x);
        vp.Height = static_cast<DWORD>(dd->DisplaySize.y);
        vp.MinZ = 0.0f;
        vp.MaxZ = 1.0f;
        d->SetViewport(&vp);
        d->SetPixelShader(nullptr);
        d->SetVertexShader(nullptr);
        for (int i = 0; i < kNStates; i++) d->SetRenderState(kStates[i], kStateValues[i]);
        for (int i = 0; i < kNStages; i++) d->SetTextureStageState(0, kStages[i], kStageValues[i]);
        d->SetSamplerState(0, D3DSAMP_MINFILTER, D3DTEXF_LINEAR);
        d->SetSamplerState(0, D3DSAMP_MAGFILTER, D3DTEXF_LINEAR);
        const float L = dd->DisplayPos.x + 0.5f;
        const float R = dd->DisplayPos.x + dd->DisplaySize.x + 0.5f;
        const float T = dd->DisplayPos.y + 0.5f;
        const float B = dd->DisplayPos.y + dd->DisplaySize.y + 0.5f;
        const D3DMATRIX identity = {{{1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1}}};
        const D3DMATRIX projection = {{{
            2.0f / (R - L), 0.0f, 0.0f, 0.0f,
            0.0f, 2.0f / (T - B), 0.0f, 0.0f,
            0.0f, 0.0f, 0.5f, 0.0f,
            (L + R) / (L - R), (T + B) / (B - T), 0.5f, 1.0f}}};
        d->SetTransform(D3DTS_WORLD, &identity);
        d->SetTransform(D3DTS_VIEW, &identity);
        d->SetTransform(D3DTS_PROJECTION, &projection);
    }

    // The usual way to save and restore those states: a state block recorded
    // from the same Set calls the draw makes, so Capture copies only them and
    // Apply sets only them back. It needs no Get call, which a pure device
    // (or a wrapper) refuses: Save() is the second way. Made once per device,
    // dropped on device loss (AkRender_Reset: a captured texture or buffer
    // would keep a DEFAULT-pool object alive through Reset).
    struct RenderState {
        IDirect3DDevice9* device = nullptr;
        IDirect3DStateBlock9* block = nullptr;
        bool noBlock = false;   // the device would not record one
        int mode = 0;           // the last draw: 1 state block, 2 Get/Set, negative: declined
        unsigned drawn = 0, declined = 0;
    } g_render;

    void RecordStates(IDirect3DDevice9* d, const ImDrawData* dd) {
        d->SetStreamSource(0, nullptr, 0, sizeof(CustomVertex));
        d->SetIndices(nullptr);
        d->SetFVF(kFvf);
        d->SetTexture(0, nullptr);
        const RECT r = {0, 0, 1, 1};
        d->SetScissorRect(&r);
        SetupRenderState(d, dd);
    }
    IDirect3DStateBlock9* Block(IDirect3DDevice9* d, const ImDrawData* dd) {
        RenderState& g = g_render;
        if (g.device != d) { Drop(g.block); g.device = d; g.noBlock = false; }
        if (g.block || g.noBlock) return g.block;
        if (FAILED(d->BeginStateBlock())) { g.noBlock = true; return nullptr; }
        RecordStates(d, dd);
        IDirect3DStateBlock9* sb = nullptr;
        if (FAILED(d->EndStateBlock(&sb)) || !sb) { Drop(sb); g.noBlock = true; return nullptr; }
        g.block = sb;
        return sb;
    }

    // 1 drawn (or nothing to draw). Not drawn - draw it with ImGui's: 0 a list
    // carries a callback of its own (it may change any state, which only a
    // whole-device block puts back), -1 no backend or data, -2 the device
    // neither records a state block nor reports its states.
    int Render(Dx9Backend* b, const ImDrawData* dd) {
        if (!b || !b->device || !dd) return -1;
        if (dd->DisplaySize.x <= 0.0f || dd->DisplaySize.y <= 0.0f) return 1;
        for (int n = 0; n < dd->CmdListsCount; n++) {
            const ImDrawList* l = dd->CmdLists[n];
            for (int c = 0; c < l->CmdBuffer.Size; c++) {
                void* cb = l->CmdBuffer.Data[c].UserCallback;
                if (cb && cb != kResetRenderState) { g_render.mode = 0; g_render.declined++; return 0; }
            }
        }
        IDirect3DDevice9* d = b->device;
        if (!b->vb || b->vbSize < dd->TotalVtxCount) {
            Drop(b->vb);
            b->vbSize = dd->TotalVtxCount + 5000;
            if (d->CreateVertexBuffer(b->vbSize * sizeof(CustomVertex), D3DUSAGE_DYNAMIC | D3DUSAGE_WRITEONLY, kFvf,
                                      D3DPOOL_DEFAULT, &b->vb, nullptr) < 0) return 1;
        }
        if (!b->ib || b->ibSize < dd->TotalIdxCount) {
            Drop(b->ib);
            b->ibSize = dd->TotalIdxCount + 10000;
            if (d->CreateIndexBuffer(b->ibSize * sizeof(ImDrawIdx), D3DUSAGE_DYNAMIC | D3DUSAGE_WRITEONLY, D3DFMT_INDEX16,
                                     D3DPOOL_DEFAULT, &b->ib, nullptr) < 0) return 1;
        }
        Saved saved;
        IDirect3DStateBlock9* sb = Block(d, dd);
        if (sb && FAILED(sb->Capture())) sb = nullptr;
        if (!sb && !Save(d, saved)) { g_render.mode = -2; g_render.declined++; return -2; }
        CustomVertex* vtx = nullptr;
        ImDrawIdx* idx = nullptr;
        if (b->vb->Lock(0, static_cast<UINT>(dd->TotalVtxCount * sizeof(CustomVertex)), reinterpret_cast<void**>(&vtx),
                        D3DLOCK_DISCARD) < 0) { if (!sb) Forget(saved); return 1; }
        if (b->ib->Lock(0, static_cast<UINT>(dd->TotalIdxCount * sizeof(ImDrawIdx)), reinterpret_cast<void**>(&idx),
                        D3DLOCK_DISCARD) < 0) { b->vb->Unlock(); if (!sb) Forget(saved); return 1; }
        for (int n = 0; n < dd->CmdListsCount; n++) {
            const ImDrawList* l = dd->CmdLists[n];
            const ImDrawVert* src = l->VtxBuffer.Data;
            for (int i = 0; i < l->VtxBuffer.Size; i++, src++, vtx++) {
                vtx->pos[0] = src->pos.x;
                vtx->pos[1] = src->pos.y;
                vtx->pos[2] = 0.0f;
                // RGBA to ARGB for DirectX9
                vtx->col = (src->col & 0xFF00FF00) | ((src->col & 0xFF0000) >> 16) | ((src->col & 0xFF) << 16);
                vtx->uv[0] = src->uv.x;
                vtx->uv[1] = src->uv.y;
            }
            std::memcpy(idx, l->IdxBuffer.Data, l->IdxBuffer.Size * sizeof(ImDrawIdx));
            idx += l->IdxBuffer.Size;
        }
        b->vb->Unlock();
        b->ib->Unlock();
        d->SetStreamSource(0, b->vb, 0, sizeof(CustomVertex));
        d->SetIndices(b->ib);
        d->SetFVF(kFvf);
        SetupRenderState(d, dd);
        int globalVtx = 0, globalIdx = 0;
        const ImVec2 clip = dd->DisplayPos;
        for (int n = 0; n < dd->CmdListsCount; n++) {
            const ImDrawList* l = dd->CmdLists[n];
            for (int c = 0; c < l->CmdBuffer.Size; c++) {
                const ImDrawCmd* cmd = &l->CmdBuffer.Data[c];
                if (cmd->UserCallback) { SetupRenderState(d, dd); continue; }   // only ResetRenderState gets here
                const RECT r = {static_cast<LONG>(cmd->ClipRect.x - clip.x), static_cast<LONG>(cmd->ClipRect.y - clip.y),
                                static_cast<LONG>(cmd->ClipRect.z - clip.x), static_cast<LONG>(cmd->ClipRect.w - clip.y)};
                d->SetTexture(0, static_cast<IDirect3DBaseTexture9*>(cmd->TextureId));
                d->SetScissorRect(&r);
                d->DrawIndexedPrimitive(D3DPT_TRIANGLELIST, static_cast<INT>(cmd->VtxOffset + globalVtx), 0,
                                        static_cast<UINT>(l->VtxBuffer.Size), cmd->IdxOffset + globalIdx, cmd->ElemCount / 3);
            }
            globalIdx += l->IdxBuffer.Size;
            globalVtx += l->VtxBuffer.Size;
        }
        if (sb) sb->Apply();
        else Restore(d, saved);
        g_render.mode = sb ? 1 : 2;
        g_render.drawn++;
        return 1;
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
    struct ListCopy192 {
        ImDrawList shell{};
        std::vector<ImDrawCmd192> cmd;
        std::vector<ImDrawIdx> idx;
        std::vector<ImDrawVert> vtx;
    };
    struct Frame {
        uintptr_t site = 0;           // the call we re-pointed
        uintptr_t old = 0;            // where it went before
        bool installed = false;
        bool v192 = false;            // 1.92.8 / 1.93.1 frames (AkFrame_Install192)
        Render192Fn render192 = nullptr;
        ImDrawData192 data192{};
        std::vector<ListCopy192> copies192;
        Merged192 merged192;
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
        if (f.armed && (f.v192 ? f.render192 != nullptr : f.render != nullptr)) {
            void* previous = f.getCtx();
            f.setCtx(f.context);
            if (f.v192) f.render192(&f.data192);
            else f.render(f.backend, &f.data);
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

    bool HasCallback(const Merged192& m) {
        for (const ImDrawList* l : m.lists) {
            const auto* cmd = reinterpret_cast<const ImDrawCmd192*>(l->CmdBuffer.Data);
            for (int c = 0; c < l->CmdBuffer.Size; c++)
                if (cmd[c].UserCallback) return true;
        }
        return false;
    }

    // The backend creates and updates atlas pages as it draws. Done now, at
    // Present, by drawing the textures alone, so every TexID is known when the
    // lists are copied.
    void UpdateTextures(const Merged192& m) {
        Frame& f = g_frame;
        bool due = false;
        for (const ImTextureData* t : m.texList) if (t->Status != 0) { due = true; break; }
        if (!due) return;
        ImDrawData192 only = m.data;
        only.CmdLists = {0, 0, nullptr};
        only.TotalIdxCount = only.TotalVtxCount = 0;
        void* previous = f.getCtx();
        f.setCtx(f.context);
        f.render192(&only);
        f.setCtx(previous);
    }

    // The copy names textures by TexID and holds a reference to each, so it
    // points into no producer's context: a script that stops before the draw
    // leaves nothing dangling.
    int Copy192(const ImDrawData192& src, std::vector<IUnknown*>& refs) {
        Frame& f = g_frame;
        const int n = src.CmdLists.Size;
        if (static_cast<int>(f.copies192.size()) < n) f.copies192.resize(n);
        f.lists.resize(n);
        for (int i = 0; i < n; i++) {
            const ImDrawList* s = src.CmdLists.Data[i];
            ListCopy192& c = f.copies192[i];
            const auto* cmd = reinterpret_cast<const ImDrawCmd192*>(s->CmdBuffer.Data);
            c.cmd.assign(cmd, cmd + s->CmdBuffer.Size);
            c.idx.assign(s->IdxBuffer.Data, s->IdxBuffer.Data + s->IdxBuffer.Size);
            c.vtx.assign(s->VtxBuffer.Data, s->VtxBuffer.Data + s->VtxBuffer.Size);
            const int nc = static_cast<int>(c.cmd.size());
            c.shell.CmdBuffer = {nc, nc, reinterpret_cast<ImDrawCmd*>(c.cmd.data())};
            c.shell.IdxBuffer = {static_cast<int>(c.idx.size()), static_cast<int>(c.idx.size()), c.idx.data()};
            c.shell.VtxBuffer = {static_cast<int>(c.vtx.size()), static_cast<int>(c.vtx.size()), c.vtx.data()};
            for (ImDrawCmd192& k : c.cmd) {
                if (k.TexData) { k.TexID = k.TexData->TexID; k.TexData = nullptr; }
                if (!k.TexID) continue;
                auto* t = reinterpret_cast<IUnknown*>(static_cast<uintptr_t>(k.TexID));
                bool seen = false;
                for (IUnknown* h : refs) if (h == t) { seen = true; break; }
                if (!seen) { t->AddRef(); refs.push_back(t); }
            }
            f.lists[i] = &c.shell;
        }
        f.data192 = src;
        f.data192.CmdLists = {n, n, f.lists.data()};
        f.data192.OwnerViewport = nullptr;
        f.data192.Textures = nullptr;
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

// AkMerge for ImGui 1.92.8 and 1.93.1 draw data (CmdLists an ImVector), with
// every accepted frame's textures in one list. countAt4: 1 for 1.92.8 (the int
// after Valid is CmdListsCount), 0 for 1.93.1 (FrameCount, the first frame's).
// The merged ImDrawData's address, valid until the next call; 0 nothing to draw.
// An address, not a pointer, so LuaJIT reads a plain number on x86.
__declspec(dllexport) uintptr_t __cdecl AkMerge192(void* const* frames, int n, int* refused, int countAt4) {
    return Merge192(g_merged192, frames, n, refused, countAt4 != 0) ? reinterpret_cast<uintptr_t>(&g_merged192.data) : 0;
}

// ---- renderer -------------------------------------------------------------------
// Draws 1.72 draw data like ImGui_ImplDX9_RenderDrawData(backend, drawData), on
// the host's ImGui_ImplDX9_Context, without the whole-device state block.
// 1 drawn; 0, -1 or -2 not drawn (a user callback, no backend, or the device
// neither records state blocks nor reports its states): draw it with ImGui's.
__declspec(dllexport) int __cdecl AkRender(void* backend, const void* drawData) {
    return Render(static_cast<Dx9Backend*>(backend), static_cast<const ImDrawData*>(drawData));
}

// Before a device reset or release: the state block (and what it captured) let go.
__declspec(dllexport) void __cdecl AkRender_Reset(void) {
    Drop(g_render.block);
    g_render.device = nullptr;
    g_render.noBlock = false;
}

// How the last draw went: 1 state block, 2 Get/Set, 0 / -1 / -2 declined (as
// AkRender's answer); and the draws and declines so far.
__declspec(dllexport) int __cdecl AkRender_Stats(unsigned* drawn, unsigned* declined) {
    if (drawn) *drawn = g_render.drawn;
    if (declined) *declined = g_render.declined;
    return g_render.mode;
}

// ---- frame layer --------------------------------------------------------------
static int HookEndUpdate(uintptr_t site);

// Re-points the call at `site` (0: Idle's RwCameraEndUpdate call, 0x53EBF5) to
// the end-of-frame draw, with this backend and ImGui context. Again with new
// ones after a host reload. 0 ok, 1 no call there, 2 could not write it.
__declspec(dllexport) int __cdecl AkFrame_Install(uintptr_t site, void* render, void* getCtx, void* setCtx,
                                                   void* backend, void* context) {
    Frame& f = g_frame;
    f.armed = false;
    f.v192 = false;
    f.render192 = nullptr;
    f.render = reinterpret_cast<RenderFn>(render);
    f.getCtx = reinterpret_cast<GetCtxFn>(getCtx);
    f.setCtx = reinterpret_cast<SetCtxFn>(setCtx);
    f.backend = backend;
    f.context = context;
    return HookEndUpdate(site);
}

// AkFrame_Install for ImGui 1.92.8 / 1.93.1: render is that build's
// ImGui_ImplDX9_RenderDrawData, which draws with the current context's backend.
__declspec(dllexport) int __cdecl AkFrame_Install192(uintptr_t site, void* render, void* getCtx, void* setCtx,
                                                      void* context) {
    Frame& f = g_frame;
    f.armed = false;
    f.v192 = true;
    f.render = nullptr;
    f.render192 = reinterpret_cast<Render192Fn>(render);
    f.getCtx = reinterpret_cast<GetCtxFn>(getCtx);
    f.setCtx = reinterpret_cast<SetCtxFn>(setCtx);
    f.backend = nullptr;
    f.context = context;
    return HookEndUpdate(site);
}

static int HookEndUpdate(uintptr_t site) {
    Frame& f = g_frame;
    if (!site) site = 0x53EBF5;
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
    f.render192 = nullptr;
}

// Merge `frames`, copy the result and hold its textures: drawn at the end of
// the next game frame. Returns the lists queued (0: nothing), -1 if not installed.
__declspec(dllexport) int __cdecl AkFrame_Submit(void* const* frames, int n, int* refused) {
    Frame& f = g_frame;
    if (!f.installed || f.v192) return -1;
    std::vector<IUnknown*> refs;
    int lists = 0;
    if (Merge(f.merged, frames, n, refused)) lists = Copy(f.merged.data, refs);
    ReleaseHeld(f.held);
    f.held.swap(refs);
    f.armed = lists > 0;
    return lists;
}

// AkFrame_Submit for 1.92.8 / 1.93.1 frames (countAt4 as AkMerge192), after
// AkFrame_Install192. The textures are updated now and the copy names each by
// its TexID. -2: a list carries a draw callback, which a copy cannot take:
// nothing queued, draw this one at Present.
__declspec(dllexport) int __cdecl AkFrame_Submit192(void* const* frames, int n, int* refused, int countAt4) {
    Frame& f = g_frame;
    if (!f.installed || !f.v192 || !f.render192) return -1;
    std::vector<IUnknown*> refs;
    int lists = 0;
    if (Merge192(f.merged192, frames, n, refused, countAt4 != 0)) {
        if (HasCallback(f.merged192)) {
            f.armed = false;
            ReleaseHeld(f.held);
            return -2;
        }
        UpdateTextures(f.merged192);
        lists = Copy192(f.merged192.data, refs);
    }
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
