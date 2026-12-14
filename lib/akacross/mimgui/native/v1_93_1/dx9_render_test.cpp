// The 1.93.1 DX9 backend (upstream imgui_impl_dx9.cpp, with or without
// mimgui_dx9.patch) on a fake device that keeps every state it is given and
// models state blocks: recorded (BeginStateBlock/EndStateBlock: only the
// states set while recording) and D3DSBT_ALL. test_v1_93_1.sh builds it twice,
// upstream and patched, and compares their DRAW lines: the same draws, on the
// same states, with the same vertex and index bytes. Both builds check that
// every game state and reference is back afterwards; -DPATCHED adds the
// state block checks.
#include <windows.h>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <map>
#include <set>
#include <string>
#include <vector>
#include "imgui.h"
#include "imgui_internal.h"
#include "imgui_impl_dx9.h"
#include "fake_d3d9.h"

static int passed = 0, failed = 0;
static void ok(bool v, const char* why) {
    if (v) passed++;
    else { failed++; std::printf("  FAIL: %s\n", why); }
}
static void section(const char* name) { std::printf("== %s\n", name); }

// every object gets a creation number: the DRAW lines name objects by it, so the
// two builds compare (their addresses differ)
static std::map<IUnknown*, int> ids;
static int nextId = 1;
static int IdOf(IUnknown* u) { if (!u) return 0; auto it = ids.find(u); return it == ids.end() ? -1 : it->second; }

struct Counted : IUnknown {
    LONG refs = 1;
    Counted() { ids[this] = nextId++; }
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID, void**) override { return E_NOINTERFACE; }
    ULONG STDMETHODCALLTYPE AddRef() override { return ++refs; }
    ULONG STDMETHODCALLTYPE Release() override { return --refs; }
};
static void Ref(IUnknown* u) { if (u) u->AddRef(); }
static void Unref(IUnknown* u) { if (u) u->Release(); }

template <typename Base> struct FakeBuffer : Base {
    LONG refs = 1;
    std::vector<uint8_t> bytes;
    int locks = 0;
    DWORD lastFlags = 0;
    explicit FakeBuffer(UINT size) : bytes(size) { ids[reinterpret_cast<IUnknown*>(this)] = nextId++; }
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID, void**) override { return E_NOINTERFACE; }
    ULONG STDMETHODCALLTYPE AddRef() override { return ++refs; }
    ULONG STDMETHODCALLTYPE Release() override { return --refs; }
    HRESULT STDMETHODCALLTYPE Lock(UINT off, UINT size, void** p, DWORD flags) override {
        if (off + size > bytes.size()) return D3DERR_INVALIDCALL;
        locks++; lastFlags = flags; *p = bytes.data() + off; return D3D_OK;
    }
    HRESULT STDMETHODCALLTYPE Unlock() override { return D3D_OK; }
};
using FakeVB = FakeBuffer<FakeDirect3DVertexBuffer9Base>;
using FakeIB = FakeBuffer<FakeDirect3DIndexBuffer9Base>;

enum Kind : uint64_t { RS = 1, TSS, SS, XF, VP, PS, VS, DECL, STREAM, INDICES, TEX, SCISSOR };
using Key = uint64_t;
static Key K(uint64_t kind, uint64_t a, uint64_t b = 0) { return (kind << 48) | (a << 16) | b; }
struct Slot { std::vector<uint8_t> b; IUnknown* o = nullptr; };
template <typename T> static Slot Val(const T& t, IUnknown* o = nullptr) {
    Slot s; s.b.resize(sizeof(T)); std::memcpy(s.b.data(), &t, sizeof(T)); s.o = o; return s;
}
using State = std::map<Key, Slot>;
static bool Same(const State& a, const State& b) {
    if (a.size() != b.size()) return false;
    for (auto& [k, s] : a) {
        auto it = b.find(k);
        if (it == b.end() || it->second.b != s.b || it->second.o != s.o) return false;
    }
    return true;
}
static uint32_t Fnv(uint32_t h, const void* p, size_t n) {
    const auto* c = static_cast<const uint8_t*>(p);
    for (size_t i = 0; i < n; i++) { h ^= c[i]; h *= 16777619u; }
    return h;
}
static uint32_t HashState(const State& s) {
    uint32_t h = 2166136261u;
    for (auto& [k, v] : s) {
        h = Fnv(h, &k, sizeof k);
        if (!v.b.empty()) h = Fnv(h, v.b.data(), v.b.size());
        int id = IdOf(v.o); h = Fnv(h, &id, sizeof id);
    }
    return h;
}

struct FakeDevice;
struct FakeBlock : FakeDirect3DStateBlock9Base {
    FakeDevice* dev;
    bool all;
    std::set<Key> keys;   // recorded: these only
    State snap;
    LONG refs = 1;
    FakeBlock(FakeDevice* d, bool a) : dev(d), all(a) {}
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID, void**) override { return E_NOINTERFACE; }
    ULONG STDMETHODCALLTYPE AddRef() override { return ++refs; }
    ULONG STDMETHODCALLTYPE Release() override;
    HRESULT STDMETHODCALLTYPE Capture() override;
    HRESULT STDMETHODCALLTYPE Apply() override;
    void Drop() { for (auto& [k, s] : snap) Unref(s.o); snap.clear(); }
};

struct FakeDevice : FakeDirect3DDevice9Base {
    LONG refs = 1;
    State st;
    std::set<Key>* rec = nullptr;
    bool noRecord = false;
    int createAll = 0, begins = 0, ends = 0, liveBlocks = 0, draws = 0, gets = 0;
    std::set<void*> vbs;
    std::vector<std::string>* out = nullptr;

    void Put(Key k, const Slot& s) {
        if (rec) { rec->insert(k); return; }   // recording: noted, not done
        Ref(s.o);
        auto it = st.find(k);
        if (it != st.end()) Unref(it->second.o);
        st[k] = s;
    }
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID, void**) override { return E_NOINTERFACE; }
    ULONG STDMETHODCALLTYPE AddRef() override { return ++refs; }
    ULONG STDMETHODCALLTYPE Release() override { return --refs; }

    HRESULT STDMETHODCALLTYPE SetRenderState(D3DRENDERSTATETYPE s, DWORD v) override { Put(K(RS, s), Val(v)); return D3D_OK; }
    HRESULT STDMETHODCALLTYPE SetTextureStageState(DWORD st_, D3DTEXTURESTAGESTATETYPE t, DWORD v) override { Put(K(TSS, st_, t), Val(v)); return D3D_OK; }
    HRESULT STDMETHODCALLTYPE SetSamplerState(DWORD s, D3DSAMPLERSTATETYPE t, DWORD v) override { Put(K(SS, s, t), Val(v)); return D3D_OK; }
    HRESULT STDMETHODCALLTYPE SetTransform(D3DTRANSFORMSTATETYPE t, const D3DMATRIX* m) override { Put(K(XF, t), Val(*m)); return D3D_OK; }
    HRESULT STDMETHODCALLTYPE GetTransform(D3DTRANSFORMSTATETYPE t, D3DMATRIX* m) override {
        gets++;
        auto it = st.find(K(XF, t));
        if (it == st.end()) return D3DERR_INVALIDCALL;
        std::memcpy(m, it->second.b.data(), sizeof *m); return D3D_OK;
    }
    HRESULT STDMETHODCALLTYPE SetViewport(const D3DVIEWPORT9* v) override { Put(K(VP, 0), Val(*v)); return D3D_OK; }
    HRESULT STDMETHODCALLTYPE SetPixelShader(IDirect3DPixelShader9* p) override { Put(K(PS, 0), Val(0, reinterpret_cast<IUnknown*>(p))); return D3D_OK; }
    HRESULT STDMETHODCALLTYPE SetVertexShader(IDirect3DVertexShader9* p) override { Put(K(VS, 0), Val(0, reinterpret_cast<IUnknown*>(p))); return D3D_OK; }
    // FVF and declaration are one state, as in D3D9
    HRESULT STDMETHODCALLTYPE SetFVF(DWORD f) override { Put(K(DECL, 0), Val(f)); return D3D_OK; }
    HRESULT STDMETHODCALLTYPE SetVertexDeclaration(IDirect3DVertexDeclaration9* d) override { Put(K(DECL, 0), Val(DWORD(0xDEC1), reinterpret_cast<IUnknown*>(d))); return D3D_OK; }
    HRESULT STDMETHODCALLTYPE SetStreamSource(UINT n, IDirect3DVertexBuffer9* b, UINT off, UINT stride) override {
        UINT v[2] = {off, stride}; Put(K(STREAM, n), Val(v, reinterpret_cast<IUnknown*>(b))); return D3D_OK;
    }
    HRESULT STDMETHODCALLTYPE SetIndices(IDirect3DIndexBuffer9* b) override { Put(K(INDICES, 0), Val(0, reinterpret_cast<IUnknown*>(b))); return D3D_OK; }
    HRESULT STDMETHODCALLTYPE SetTexture(DWORD s, IDirect3DBaseTexture9* t) override { Put(K(TEX, s), Val(0, reinterpret_cast<IUnknown*>(t))); return D3D_OK; }
    HRESULT STDMETHODCALLTYPE SetScissorRect(const RECT* r) override { Put(K(SCISSOR, 0), Val(*r)); return D3D_OK; }

    HRESULT STDMETHODCALLTYPE CreateVertexBuffer(UINT len, DWORD, DWORD, D3DPOOL, IDirect3DVertexBuffer9** p, HANDLE*) override {
        auto* b = new FakeVB(len); vbs.insert(b); *p = b; return D3D_OK;
    }
    HRESULT STDMETHODCALLTYPE CreateIndexBuffer(UINT len, DWORD, D3DFORMAT, D3DPOOL, IDirect3DIndexBuffer9** p, HANDLE*) override {
        *p = new FakeIB(len); return D3D_OK;
    }
    HRESULT STDMETHODCALLTYPE CreateStateBlock(D3DSTATEBLOCKTYPE t, IDirect3DStateBlock9** p) override {
        if (t != D3DSBT_ALL) return D3DERR_INVALIDCALL;
        createAll++; liveBlocks++;
        auto* b = new FakeBlock(this, true);
        b->Capture();   // D3D9: a new block holds the current states
        *p = b; return D3D_OK;
    }
    HRESULT STDMETHODCALLTYPE BeginStateBlock() override {
        if (noRecord || rec) return D3DERR_INVALIDCALL;
        begins++; rec = new std::set<Key>(); return D3D_OK;
    }
    HRESULT STDMETHODCALLTYPE EndStateBlock(IDirect3DStateBlock9** p) override {
        if (!rec) return D3DERR_INVALIDCALL;
        ends++; liveBlocks++;
        auto* b = new FakeBlock(this, false);
        b->keys = *rec; delete rec; rec = nullptr;
        *p = b; return D3D_OK;
    }
    HRESULT STDMETHODCALLTYPE DrawIndexedPrimitive(D3DPRIMITIVETYPE type, INT base, UINT minIdx, UINT numV, UINT start, UINT prims) override {
        draws++;
        // the vertices and indices this draw reads, from the bound buffers
        uint32_t hv = 2166136261u, hi = 2166136261u;
        auto s = st.find(K(STREAM, 0));
        auto ib = st.find(K(INDICES, 0));
        if (s != st.end() && vbs.count(s->second.o)) {
            auto* vb = reinterpret_cast<FakeVB*>(s->second.o);
            size_t from = size_t(base + minIdx) * 28, n = size_t(numV) * 28;
            if (from + n <= vb->bytes.size()) hv = Fnv(hv, vb->bytes.data() + from, n);
        }
        if (ib != st.end() && ib->second.o) {
            auto* b = reinterpret_cast<FakeIB*>(ib->second.o);
            size_t from = size_t(start) * 2, n = size_t(prims) * 6;
            if (from + n <= b->bytes.size()) hi = Fnv(hi, b->bytes.data() + from, n);
        }
        char line[256];
        std::snprintf(line, sizeof line, "DRAW type=%d base=%d min=%u num=%u start=%u prims=%u vtx=%08x idx=%08x state=%08x",
                      int(type), base, minIdx, numV, start, prims, hv, hi, HashState(st));
        if (out) out->push_back(line);
        return D3D_OK;
    }
};

ULONG FakeBlock::Release() {
    if (--refs == 0) { Drop(); dev->liveBlocks--; }
    return refs;
}
HRESULT FakeBlock::Capture() {
    Drop();
    for (auto& [k, s] : dev->st)
        if (all || keys.count(k)) { snap[k] = s; Ref(s.o); }
    return D3D_OK;
}
HRESULT FakeBlock::Apply() {
    State copy = snap;
    for (auto& [k, s] : copy) dev->Put(k, s);
    return D3D_OK;
}

// ---- the game's states before every draw ------------------------------------
static Counted gamePS, gameVS, gameDecl, gameTex, texA, texB;
static FakeVB gameVB(64);
static FakeIB gameIB(64);
static void GameStates(FakeDevice& d) {
    const D3DRENDERSTATETYPE rs[] = {D3DRS_FILLMODE, D3DRS_SHADEMODE, D3DRS_ZWRITEENABLE, D3DRS_ALPHATESTENABLE,
        D3DRS_CULLMODE, D3DRS_ZENABLE, D3DRS_ALPHABLENDENABLE, D3DRS_BLENDOP, D3DRS_SRCBLEND, D3DRS_DESTBLEND,
        D3DRS_SEPARATEALPHABLENDENABLE, D3DRS_SRCBLENDALPHA, D3DRS_DESTBLENDALPHA, D3DRS_SCISSORTESTENABLE,
        D3DRS_FOGENABLE, D3DRS_RANGEFOGENABLE, D3DRS_SPECULARENABLE, D3DRS_STENCILENABLE, D3DRS_CLIPPING,
        D3DRS_LIGHTING, D3DRS_COLORWRITEENABLE, D3DRS_ALPHAREF};
    DWORD v = 0x51;
    for (auto r : rs) d.SetRenderState(r, v++);
    for (DWORD t = 1; t <= 6; t++) { d.SetTextureStageState(0, D3DTEXTURESTAGESTATETYPE(t), 0x70 + t); d.SetTextureStageState(1, D3DTEXTURESTAGESTATETYPE(t), 0x80 + t); }
    for (DWORD t = 1; t <= 7; t++) d.SetSamplerState(0, D3DSAMPLERSTATETYPE(t), 0x90 + t);
    D3DMATRIX m{};
    for (int i = 0; i < 16; i++) m.m[i / 4][i % 4] = 1.5f + i;
    d.SetTransform(D3DTS_WORLD, &m); m.m[0][0] = 7; d.SetTransform(D3DTS_VIEW, &m); m.m[0][0] = 9; d.SetTransform(D3DTS_PROJECTION, &m);
    D3DVIEWPORT9 vp{3, 4, 640, 480, 0.25f, 0.75f};
    d.SetViewport(&vp);
    d.SetPixelShader(reinterpret_cast<IDirect3DPixelShader9*>(static_cast<IUnknown*>(&gamePS)));
    d.SetVertexShader(reinterpret_cast<IDirect3DVertexShader9*>(static_cast<IUnknown*>(&gameVS)));
    d.SetVertexDeclaration(reinterpret_cast<IDirect3DVertexDeclaration9*>(static_cast<IUnknown*>(&gameDecl)));
    d.SetStreamSource(0, &gameVB, 8, 32);
    d.SetIndices(&gameIB);
    d.SetTexture(0, reinterpret_cast<IDirect3DBaseTexture9*>(static_cast<IUnknown*>(&gameTex)));
    RECT sc{1, 2, 300, 200};
    d.SetScissorRect(&sc);
}

// ---- draw data: two lists, a skipped command, the backend's reset callback ---
static FakeDevice* gDev = nullptr;
static int foreignCalls = 0;
static void ForeignCallback(const ImDrawList*, const ImDrawCmd*) {
    foreignCalls++;
    gDev->SetRenderState(D3DRS_COLORWRITEENABLE, 0);   // a state the renderer never sets
    gDev->SetRenderState(D3DRS_ALPHAREF, 0x33);
}
static void AddQuad(ImDrawList& l, float x, ImU32 col) {
    unsigned short b = (unsigned short)l.VtxBuffer.Size;
    for (int i = 0; i < 4; i++) l.VtxBuffer.push_back(ImDrawVert{ImVec2(x + (i & 1) * 10.0f, 5.0f + (i >> 1) * 7.0f), ImVec2(0.25f * i, 0.5f), col});
    const unsigned short q[6] = {0, 1, 2, 1, 3, 2};
    for (unsigned short i : q) l.IdxBuffer.push_back((unsigned short)(b + i));
}
static ImDrawCmd Cmd(void* tex, ImVec4 clip, unsigned vtxOff, unsigned idxOff, unsigned elems) {
    ImDrawCmd c;
    c.ClipRect = clip;
    c.TexRef = ImTextureRef((ImTextureID)(intptr_t)tex);
    c.VtxOffset = vtxOff; c.IdxOffset = idxOff; c.ElemCount = elems;
    return c;
}
struct Frame {
    ImDrawList a, b;
    ImDrawData d;
    Frame(bool foreign) : a(ImGui::GetDrawListSharedData()), b(ImGui::GetDrawListSharedData()) {
        a.CmdBuffer.clear(); b.CmdBuffer.clear();
        AddQuad(a, 10, 0xFF0000FF); AddQuad(a, 30, 0x8000FF00);
        a.CmdBuffer.push_back(Cmd(&texA, ImVec4(0, 0, 100, 100), 0, 0, 6));
        a.CmdBuffer.push_back(Cmd(&texB, ImVec4(5, 6, 70, 80), 0, 6, 6));
        a.CmdBuffer.push_back(Cmd(&texB, ImVec4(50, 50, 40, 40), 0, 0, 6));   // empty clip: skipped
        AddQuad(b, 100, 0xFFFFFFFF);
        ImDrawCmd reset{};
        reset.UserCallback = ImGui::GetPlatformIO().DrawCallback_ResetRenderState;
        b.CmdBuffer.push_back(reset);
        if (foreign) { ImDrawCmd f{}; f.UserCallback = ForeignCallback; b.CmdBuffer.push_back(f); }
        b.CmdBuffer.push_back(Cmd(&texA, ImVec4(-5, -5, 1920, 1080), 0, 0, 6));
        d.Valid = true;
        d.CmdLists.push_back(&a); d.CmdLists.push_back(&b);
        d.TotalVtxCount = a.VtxBuffer.Size + b.VtxBuffer.Size;
        d.TotalIdxCount = a.IdxBuffer.Size + b.IdxBuffer.Size;
        d.DisplayPos = ImVec2(0, 0); d.DisplaySize = ImVec2(1920, 1080); d.FramebufferScale = ImVec2(1, 1);
        d.Textures = nullptr;
    }
};

static bool RefsBack(LONG ps, LONG vs, LONG decl, LONG tex, LONG vb, LONG ib) {
    return gamePS.refs == ps && gameVS.refs == vs && gameDecl.refs == decl && gameTex.refs == tex
        && gameVB.refs == vb && gameIB.refs == ib;
}

int main() {
    FakeDevice dev;
    gDev = &dev;
    std::vector<std::string> lines;
    dev.out = &lines;
    GameStates(dev);
    const State before = dev.st;
    const LONG ps = gamePS.refs, vs = gameVS.refs, decl = gameDecl.refs, tex = gameTex.refs, vb = gameVB.refs, ib = gameIB.refs;

    ImGui::CreateContext();
    ok(ImGui_ImplDX9_Init(&dev), "init on the fake device");

    section("three frames");
    for (int i = 0; i < 3; i++) {
        Frame f(false);
        ImGui_ImplDX9_RenderDrawData(&f.d);
        ok(Same(dev.st, before), "every game state is back after a frame");
    }
    ok(dev.draws == 9, "three draws per frame (one clipped away)");
    ok(dev.gets == 9, "the three transforms read per frame, as upstream");
#ifdef PATCHED
    ok(dev.createAll == 0, "no D3DSBT_ALL block");
    ok(dev.begins == 1 && dev.ends == 1, "one block recorded for the three frames");
    ok(dev.liveBlocks == 1, "and kept");
    ok(RefsBack(ps + 1, vs + 1, decl + 1, tex + 1, vb + 1, ib + 1), "the kept block holds what it captured, once");
#else
    ok(dev.createAll == 3, "upstream: one D3DSBT_ALL block per frame");
    ok(dev.liveBlocks == 0 && RefsBack(ps, vs, decl, tex, vb, ib), "upstream: released each frame");
#endif

    section("a foreign draw callback");
    {
        const int all = dev.createAll;
        Frame f(true);
        ImGui_ImplDX9_RenderDrawData(&f.d);
        ok(foreignCalls == 1, "the callback ran");
        ok(Same(dev.st, before), "states it changed that the renderer never sets are back too");
        ok(dev.createAll == all + 1, "that frame is saved whole");
    }

    section("device lost: InvalidateDeviceObjects");
    ImGui_ImplDX9_InvalidateDeviceObjects();
    ok(dev.liveBlocks == 0, "no block left");
    ok(RefsBack(ps, vs, decl, tex, vb, ib), "every game reference released before Reset");
    {
        Frame f(false);
        ImGui_ImplDX9_RenderDrawData(&f.d);
        ok(Same(dev.st, before), "after the reset: states back");
    }
#ifdef PATCHED
    ok(dev.begins == 2, "a new block recorded after the reset");
#endif

    section("a device that will not record a block");
    ImGui_ImplDX9_InvalidateDeviceObjects();
    dev.noRecord = true;
    {
        const int all = dev.createAll;
        for (int i = 0; i < 2; i++) {
            Frame f(false);
            ImGui_ImplDX9_RenderDrawData(&f.d);
            ok(Same(dev.st, before), "states back through D3DSBT_ALL");
        }
        ok(dev.createAll == all + 2, "D3DSBT_ALL each frame");
    }
#ifdef PATCHED
    ok(dev.begins == 2, "asked once, not every frame");
#endif
    dev.noRecord = false;

    ImGui_ImplDX9_Shutdown();
    ImGui::DestroyContext();
    ok(dev.liveBlocks == 0 && RefsBack(ps, vs, decl, tex, vb, ib), "shutdown: nothing held");
    ok(dev.refs == 1, "the device reference released");

    for (auto& l : lines) std::printf("%s\n", l.c_str());
    std::printf("\n%s: %d passed, %d failed\n",
#ifdef PATCHED
                "patched",
#else
                "upstream",
#endif
                passed, failed);
    return failed ? 1 : 0;
}
