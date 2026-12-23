// the game's drawing and input for a mimgui of another dear imgui: a library of its own (64-bit scripts load it from
// lib64), as only one version's functions fit in the plugin's exports. Plain c, so it doesn't have to be built with the
// game's own resamp_plugin.h
#pragma once

#include <stdint.h>

// new functions go last, the version changes when an old one does
#define MIMGUI_HOST_VERSION 1

struct MimguiHostVertex
{
    float x, y, u, v;
    uint32_t argb;
};

struct MimguiHost
{
    uint32_t version;
    uint32_t size; // of this struct

    void (*GetScreenSize)(int32_t* width, int32_t* height);
    bool (*IsFocused)();
    float (*GetDisplayScale)();

    // 0xAARRGGBB pixels, a picture's data or its file, null if it failed
    void* (*CreateTexture)(int32_t width, int32_t height, const uint32_t* pixels);
    void* (*LoadTexture)(const void* data, uint32_t size);
    void* (*LoadTextureFile)(const char* path);
    void (*ReleaseTexture)(void* texture);

    // 2d drawing goes between the two
    void (*Begin)();
    void (*End)();
    void (*ResetState)();
    // three indices each, or three vertices if indices is null
    void (*DrawTriangles)(void* texture, const MimguiHostVertex* vertices, uint32_t numVertices, const uint16_t* indices, uint32_t numIndices);

    uint32_t (*GetModifiers)(); // 1 ctrl, 2 shift, 4 alt
    void (*GetCursorPos)(int32_t* x, int32_t* y);
    void (*SetCursorPos)(int32_t x, int32_t y);
    // the system's cursor for this frame, false if there's none. Shapes are dear imgui 1.72's
    bool (*ClaimCursor)();
    void (*SetCursorShape)(int32_t shape);
    uint64_t (*GetNanoseconds)();
};

// the plugin's export, null if it doesn't have that version
typedef const MimguiHost* (*MimguiGetHostProc)(uint32_t version);
