// Force-included: a failed IM_ASSERT is logged (once per site) instead of
// aborting the game. Written by exports.cpp to moonloader\logs.
#pragma once
#ifdef __cplusplus
extern "C" void Mimgui_AssertFailed(const char *expr, const char *file, int line);
#else
void Mimgui_AssertFailed(const char *expr, const char *file, int line);
#endif
#define IM_ASSERT(_EXPR) ((_EXPR) ? (void)0 : Mimgui_AssertFailed(#_EXPR, __FILE__, __LINE__))
