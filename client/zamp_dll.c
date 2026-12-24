/*
 * zamp_dll.c — Native 32-bit x86 ZAMP client DLL (luaopen_zamp).
 * Embeds all client modules as encrypted stripped LuaJIT 2.1 bytecode,
 * decrypts them only in memory (wiping buffers with SecureZeroMemory),
 * registers package.preload['zamp.*'] + zamp.session + zamp.audio3d
 * (thread-safe BASS.dll 3D audio sync via MinHook.x86.dll), and runs
 * the main ZAMP entry chunk directly on MoonLoader's lua_State.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdint.h>
#include <math.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <stdarg.h>
#include <excpt.h>
#include <ctype.h>
#include "zamp_blobs.h"
#include "account.h"

/* ======================== PURE-C THREAD-SAFE VEH CRASH LOGGER ======================== */
static PVOID g_veh = NULL;
static uintptr_t g_seenFault[64];
static volatile LONG g_seenCount = 0;
static volatile DWORD g_guardTid = 0; /* thread currently inside a SEH-guarded engine call */

static void fmt_module(uintptr_t addr, char *out, size_t cap) {
    HMODULE hm = NULL;
    if (addr >= 0x10000 && GetModuleHandleExA(
            GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
            (LPCSTR)addr, &hm) && hm) {
        char mod[MAX_PATH];
        DWORD n = GetModuleFileNameA(hm, mod, sizeof(mod));
        const char *base = mod;
        if (n > 0) {
            for (const char *p = mod; *p; p++) if (*p == '\\' || *p == '/') base = p + 1;
            snprintf(out, cap, "%s+0x%X (0x%08X)", base, (unsigned)(addr - (uintptr_t)hm), (unsigned)addr);
            return;
        }
    }
    snprintf(out, cap, "0x%08X", (unsigned)addr);
}

static void zlog(const char *fmt, ...);
static volatile LONG g_cleoGuardLogged = 0;
static volatile LONG g_missingImpactSource = 0;

static LONG CALLBACK zamp_veh(PEXCEPTION_POINTERS ep) {
    if (!ep || !ep->ExceptionRecord) return EXCEPTION_CONTINUE_SEARCH;
    DWORD code = ep->ExceptionRecord->ExceptionCode;
    if (code != 0xC0000005 && code != 0xC0000094 && code != 0xC000001D &&
        code != 0xC00000FD && code != 0xC000008C && code != 0xC0000096) {
        return EXCEPTION_CONTINUE_SEARCH;
    }
    if (g_guardTid == GetCurrentThreadId()) return EXCEPTION_CONTINUE_SEARCH; /* handled by a guard, logged there */
    /* 81.9e Hold: an already queued damage event can lose its source.
     * Only skip the final direction/impulse calculation, via the engine's
     * own no-impulse branch. Require the original branch and epilogue. */
    if (code == EXCEPTION_ACCESS_VIOLATION && ep->ContextRecord &&
        ep->ContextRecord->Eip == 0x4B4780 && ep->ContextRecord->Esi == 0 &&
        ep->ExceptionRecord->NumberParameters >= 2 &&
        ep->ExceptionRecord->ExceptionInformation[0] == 0 &&
        ep->ExceptionRecord->ExceptionInformation[1] == 0x14 &&
        !memcmp((void *)0x4B4777, "\x0F\x85\xA2\x00\x00\x00\x8B\x76\x14\x8B\x46\x14", 12) &&
        !memcmp((void *)0x4B481F, "\x5F\x5E\x5D\x5B\x83\xC4\x34\xC2\x08\x00", 10)) {
        if (InterlockedIncrement(&g_missingImpactSource) <= 4)
            zlog("DAMAGE: missing event source, skipped directional impulse");
        ep->ContextRecord->Eip = 0x4B481F;
        return EXCEPTION_CONTINUE_EXECUTION;
    }
    /* Guard verified CLEO.asi+0x22D28 stale-heap write during hold wave transitions
     * (33 C9 66 89 08 EB 28: mov word ptr [eax], cx; jmp +0x28). */
    if (code == 0xC0000005 && ep->ContextRecord && ep->ExceptionRecord->ExceptionInformation[0] == 1) {
        uint8_t *eip = (uint8_t *)ep->ContextRecord->Eip;
        if ((uintptr_t)eip > 0x10000 && !IsBadReadPtr(eip - 2, 7) &&
            eip[-2] == 0x33 && eip[-1] == 0xC9 &&
            eip[0] == 0x66 && eip[1] == 0x89 && eip[2] == 0x08 &&
            eip[3] == 0xEB && eip[4] == 0x28) {
            if (g_cleoGuardLogged < 16) {
                InterlockedIncrement(&g_cleoGuardLogged);
            }
            ep->ContextRecord->Eip += 3;
            return EXCEPTION_CONTINUE_EXECUTION;
        }
    }
    {
        /* log every distinct fault address once (caught-by-FLA crashes must not hide later fatal ones) */
        uintptr_t fa = (uintptr_t)ep->ExceptionRecord->ExceptionAddress;
        LONG n = g_seenCount;
        for (LONG i = 0; i < n && i < 64; i++) if (g_seenFault[i] == fa) return EXCEPTION_CONTINUE_SEARCH;
        LONG slot = InterlockedIncrement(&g_seenCount) - 1;
        if (slot >= 64) return EXCEPTION_CONTINUE_SEARCH;
        g_seenFault[slot] = fa;
    }

    char logPath[MAX_PATH];
    DWORD gn = GetCurrentDirectoryA(sizeof(logPath) - 24, logPath);
    if (gn > 0 && gn < sizeof(logPath) - 24) {
        memcpy(logPath + gn, "\\zamp-debug.log", 16);
    } else {
        strcpy(logPath, "zamp-debug.log");
    }
    HANDLE hf = CreateFileA(logPath, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE,
                            NULL, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (hf == INVALID_HANDLE_VALUE) return EXCEPTION_CONTINUE_SEARCH;

    SYSTEMTIME st;
    GetLocalTime(&st);
    uintptr_t eip = (uintptr_t)ep->ExceptionRecord->ExceptionAddress;
    char modStr[128];
    fmt_module(eip, modStr, sizeof(modStr));
    char extra[64] = "";
    if (code == 0xC0000005 && ep->ExceptionRecord->NumberParameters >= 2) {
        ULONG_PTR op = ep->ExceptionRecord->ExceptionInformation[0];
        ULONG_PTR va = ep->ExceptionRecord->ExceptionInformation[1];
        snprintf(extra, sizeof(extra), " (%s 0x%08X)",
                 op == 0 ? "read" : (op == 1 ? "write" : "exec"), (unsigned)va);
    }

    char buf[2048];
    int pos = snprintf(buf, sizeof(buf),
        "%04d-%02d-%02d %02d:%02d:%02d === NATIVE CRASH 0x%08X at %s%s ===\r\n",
        st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond,
        (unsigned)code, modStr, extra);

    if (ep->ContextRecord && pos > 0 && pos < (int)sizeof(buf) - 256) {
        PCONTEXT c = ep->ContextRecord;
        pos += snprintf(buf + pos, sizeof(buf) - pos,
            "REGS: EAX=%08X EBX=%08X ECX=%08X EDX=%08X ESI=%08X EDI=%08X EBP=%08X ESP=%08X\r\nSTACK:",
            (unsigned)c->Eax, (unsigned)c->Ebx, (unsigned)c->Ecx, (unsigned)c->Edx,
            (unsigned)c->Esi, (unsigned)c->Edi, (unsigned)c->Ebp, (unsigned)c->Esp);
        /* Scan first 48 DWORDs of stack for code pointers inside loaded modules */
        uintptr_t esp = (uintptr_t)c->Esp;
        int found = 0;
        for (int i = 0; i < 48 && found < 10 && pos < (int)sizeof(buf) - 96; i++) {
            uintptr_t slot = esp + (uintptr_t)i * 4;
            if (IsBadReadPtr((const void *)slot, 4)) break;
            uintptr_t val = *(const uintptr_t *)slot;
            HMODULE hm = NULL;
            if (val >= 0x400000 && val < 0x7F000000 &&
                GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                                   (LPCSTR)val, &hm) && hm) {
                char fm[96];
                fmt_module(val, fm, sizeof(fm));
                pos += snprintf(buf + pos, sizeof(buf) - pos, " %s", fm);
                found++;
            }
        }
        pos += snprintf(buf + pos, sizeof(buf) - pos, "\r\n");
    }
    DWORD wr = 0;
    WriteFile(hf, buf, (DWORD)pos, &wr, NULL);
    FlushFileBuffers(hf);
    CloseHandle(hf);
    return EXCEPTION_CONTINUE_SEARCH;
}

typedef void lua_State;
typedef int (__cdecl *lua_CFunction)(lua_State *);

#define LUA_GLOBALSINDEX (-10002)

static int         (__cdecl *f_loadbuffer)(lua_State *, const char *, size_t, const char *);
static void        (__cdecl *f_call)(lua_State *, int, int);
static int         (__cdecl *f_error)(lua_State *);
static void        (__cdecl *f_getfield)(lua_State *, int, const char *);
static void        (__cdecl *f_setfield)(lua_State *, int, const char *);
static void        (__cdecl *f_pushcclosure)(lua_State *, lua_CFunction, int);
static void        (__cdecl *f_pushlightuserdata)(lua_State *, void *);
static void        (__cdecl *f_pushboolean)(lua_State *, int);
static void        (__cdecl *f_pushstring)(lua_State *, const char *);
static void        (__cdecl *f_pushinteger)(lua_State *, ptrdiff_t);
static void        (__cdecl *f_pushnumber)(lua_State *, double);
static void        (__cdecl *f_pushnil)(lua_State *);
static void        (__cdecl *f_createtable)(lua_State *, int, int);
static void        (__cdecl *f_settop)(lua_State *, int);
static void*       (__cdecl *f_touserdata)(lua_State *, int);
static int         (__cdecl *f_type)(lua_State *, int);
static const char* (__cdecl *f_tolstring)(lua_State *, int, size_t *);
static double      (__cdecl *f_tonumber)(lua_State *, int);

static int bind_lua(void) {
    if (f_loadbuffer) return 1;
    HMODULE h = GetModuleHandleA("lua51.dll");
    if (!h) h = LoadLibraryA("lua51.dll");
    if (!h) return 0;
    f_loadbuffer        = (void*)GetProcAddress(h, "luaL_loadbuffer");
    f_call              = (void*)GetProcAddress(h, "lua_call");
    f_error             = (void*)GetProcAddress(h, "lua_error");
    f_getfield          = (void*)GetProcAddress(h, "lua_getfield");
    f_setfield          = (void*)GetProcAddress(h, "lua_setfield");
    f_pushcclosure      = (void*)GetProcAddress(h, "lua_pushcclosure");
    f_pushlightuserdata = (void*)GetProcAddress(h, "lua_pushlightuserdata");
    f_pushboolean       = (void*)GetProcAddress(h, "lua_pushboolean");
    f_pushstring        = (void*)GetProcAddress(h, "lua_pushstring");
    f_pushinteger       = (void*)GetProcAddress(h, "lua_pushinteger");
    f_pushnumber        = (void*)GetProcAddress(h, "lua_pushnumber");
    f_pushnil           = (void*)GetProcAddress(h, "lua_pushnil");
    f_createtable       = (void*)GetProcAddress(h, "lua_createtable");
    f_settop            = (void*)GetProcAddress(h, "lua_settop");
    f_touserdata        = (void*)GetProcAddress(h, "lua_touserdata");
    f_type              = (void*)GetProcAddress(h, "lua_type");
    f_tolstring         = (void*)GetProcAddress(h, "lua_tolstring");
    f_tonumber          = (void*)GetProcAddress(h, "lua_tonumber");
    return f_loadbuffer && f_call && f_error && f_getfield && f_setfield &&
           f_pushcclosure && f_pushlightuserdata && f_pushboolean &&
           f_pushstring && f_pushinteger && f_pushnumber && f_pushnil &&
           f_createtable && f_settop && f_touserdata && f_type &&
           f_tolstring && f_tonumber;
}

/* ======================== BASS 3D AUDIO SYNC (C / MinHook) ======================== */
typedef struct { float x, y, z; } BASS_3DVECTOR;

typedef DWORD (__stdcall *fn_BASS_StreamCreateFile)(BOOL mem, const void *file, uint64_t offset, uint64_t length, DWORD flags);
typedef BOOL  (__stdcall *fn_BASS_ChannelSet3DPosition)(DWORD handle, const BASS_3DVECTOR *pos, const BASS_3DVECTOR *ori, const BASS_3DVECTOR *vel);
typedef BOOL  (__stdcall *fn_BASS_ChannelSet3DAttributes)(DWORD handle, int mode, float min, float max, int iangle, int oangle, float outvol);
typedef BOOL  (__stdcall *fn_BASS_ChannelSetAttribute)(DWORD handle, DWORD attrib, float value);
typedef BOOL  (__stdcall *fn_BASS_ChannelPlay)(DWORD handle, BOOL restart);
typedef void  (__stdcall *fn_BASS_Apply3D)(void);

typedef int (__stdcall *fn_MH_Initialize)(void);
typedef int (__stdcall *fn_MH_CreateHook)(void *target, void *detour, void **orig);
typedef int (__stdcall *fn_MH_EnableHook)(void *target);
typedef int (__stdcall *fn_MH_DisableHook)(void *target);

#define BASS_SAMPLE_MONO       0x00000002
#define BASS_SAMPLE_3D         0x00000008
#define BASS_SAMPLE_LOOP       4
#define BASS_STREAM_AUTOFREE   0x00040000
#define BASS_UNICODE           0x80000000
#define BASS_ATTRIB_VOL        2
#define BASS_ATTRIB_PAN        3

typedef DWORD (__stdcall *fn_BASS_ChannelIsActive)(DWORD handle);
typedef BOOL  (__stdcall *fn_BASS_ChannelStop)(DWORD handle);

typedef struct {
    DWORD handle;
    char  rel[160];
    float x, y, z;
    int   hasPos;
    int   pendingPlay;
    DWORD lastEmit;
} Tracked3D;

typedef struct {
    char  rel[160];
    float x, y, z;
    DWORD at;
} Queued3D;

static CRITICAL_SECTION g_cs;
static int g_csInit = 0;
static int g_hooked = 0;
static volatile LONG g_selfPlay = 0;
static char g_gameDir[MAX_PATH];

static fn_BASS_StreamCreateFile      o_StreamCreateFile = NULL;
static fn_BASS_ChannelSet3DPosition  o_Set3DPos = NULL;
static fn_BASS_ChannelPlay           o_ChannelPlay = NULL;
static fn_BASS_ChannelSet3DAttributes f_Set3DAttr = NULL;
static fn_BASS_ChannelSetAttribute   f_SetAttr = NULL;
static fn_BASS_Apply3D               f_Apply3D = NULL;
static fn_BASS_ChannelIsActive       f_IsActive = NULL;
static DWORD (__stdcall *f_GetLevel)(DWORD handle) = NULL;
static fn_BASS_ChannelStop           f_ChanStop = NULL;
#define MAX_REMOTE_AUDIO 48
static DWORD g_remoteAudio[MAX_REMOTE_AUDIO];
static float g_remotePriority[MAX_REMOTE_AUDIO];
static unsigned g_remoteAudioNext = 0;
static fn_BASS_ChannelStop f_StreamFree = NULL;
static volatile LONG g_dbgQueued = 0;
static volatile LONG g_dbgPlayed = 0;
static volatile LONG g_dbgPlayedOk = 0;

static void *p_StreamCreateFile = NULL;
static void *p_Set3DPos = NULL;
static void *p_ChannelPlay = NULL;
static fn_MH_DisableHook f_MH_DisableHook = NULL;

#define MAX_TRACKED 1024
#define MAX_QUEUE   64
static Tracked3D g_tracked[MAX_TRACKED];
static int       g_trackNext = 0;
static Queued3D  g_queue[MAX_QUEUE];
static int       g_qHead = 0, g_qTail = 0;

static void extract_audio_rel(const char *path, char *out, size_t outCap) {
    out[0] = 0;
    if (!path || !path[0]) return;
    /* Find "audio\" or "audio/" (case-insensitive) */
    const char *found = NULL;
    for (const char *p = path; *p; p++) {
        if ((p[0]=='a'||p[0]=='A') && (p[1]=='u'||p[1]=='U') && (p[2]=='d'||p[2]=='D') &&
            (p[3]=='i'||p[3]=='I') && (p[4]=='o'||p[4]=='O') && (p[5]=='\\'||p[5]=='/')) {
            found = p;
            break;
        }
    }
    if (!found) return;
    size_t n = 0;
    for (const char *p = found; *p && n + 1 < outCap; p++) {
        char c = (*p == '/') ? '\\' : *p;
        if (c == '.' && p[1] == '.') return; /* block traversal */
        out[n++] = c;
    }
    out[n] = 0;
}

static int is_nonsfx_audio(const char *rel) {
    char low[160];
    size_t i = 0;
    for (; rel[i] && i < sizeof(low) - 1; i++) low[i] = (char)tolower((unsigned char)rel[i]);
    low[i] = 0;
    static const char *skip[] = {
        "music", "ambient", "ambience", "menu", "hud", "radio", "intro",
        "theme", "ost", "cutscene", "dialogue", "phrase", "voice", "\\ui\\", NULL
    };
    for (int k = 0; skip[k]; k++) {
        if (strstr(low, skip[k])) return 1;
    }
    return 0;
}

static DWORD __stdcall hk_StreamCreateFile(BOOL memFlag, const void *file, uint64_t off, uint64_t len, DWORD flags) {
    DWORD h = o_StreamCreateFile(memFlag, file, off, len, flags);
    if (h != 0 && !memFlag && file && (flags & BASS_SAMPLE_3D) && !(flags & BASS_SAMPLE_LOOP) && !g_selfPlay) {
        char ascii[MAX_PATH];
        if (flags & BASS_UNICODE) {
            int r = WideCharToMultiByte(CP_ACP, 0, (const wchar_t *)file, -1, ascii, sizeof(ascii), NULL, NULL);
            if (r <= 0) ascii[0] = 0;
        } else {
            strncpy(ascii, (const char *)file, sizeof(ascii) - 1);
            ascii[sizeof(ascii) - 1] = 0;
        }
        char rel[160];
        extract_audio_rel(ascii, rel, sizeof(rel));
        if (rel[0] && !is_nonsfx_audio(rel)) {
            EnterCriticalSection(&g_cs);
            int slot = g_trackNext++ % MAX_TRACKED;
            g_tracked[slot].handle = h;
            strncpy(g_tracked[slot].rel, rel, sizeof(g_tracked[slot].rel) - 1);
            g_tracked[slot].rel[sizeof(g_tracked[slot].rel) - 1] = 0;
            g_tracked[slot].hasPos = 0;
            g_tracked[slot].pendingPlay = 0;
            g_tracked[slot].lastEmit = 0;
            LeaveCriticalSection(&g_cs);
        }
    }
    return h;
}

static void enqueue_tracked_locked(Tracked3D *t) {
    DWORD now = GetTickCount();
    if (t->lastEmit != 0 && (int)(now - t->lastEmit) < 220) return;
    int next = (g_qTail + 1) % MAX_QUEUE;
    if (next != g_qHead) {
        memcpy(g_queue[g_qTail].rel, t->rel, sizeof(g_queue[g_qTail].rel));
        g_queue[g_qTail].x = t->x;
        g_queue[g_qTail].y = t->y;
        g_queue[g_qTail].z = t->z;
        g_queue[g_qTail].at = now;
        g_qTail = next;
        t->lastEmit = now;
        InterlockedIncrement(&g_dbgQueued);
    }
}

static BOOL __stdcall hk_Set3DPos(DWORD h, const BASS_3DVECTOR *pos, const BASS_3DVECTOR *ori, const BASS_3DVECTOR *vel) {
    BOOL ok = o_Set3DPos(h, pos, ori, vel);
    if (ok && pos && h != 0 && !g_selfPlay) {
        EnterCriticalSection(&g_cs);
        for (int i = 0; i < MAX_TRACKED; i++) {
            if (g_tracked[i].handle == h) {
                /* Verified live: CLEO passes BASS DirectSound (X, Z, Y) to BASS_ChannelSet3DPosition,
                 * where pos->y is GTA SA height (Z) and pos->z is GTA SA Y. Swap back to GTA (X, Y, Z)! */
                g_tracked[i].x = pos->x;
                g_tracked[i].y = pos->z;
                g_tracked[i].z = pos->y;
                g_tracked[i].hasPos = 1;
                if (g_tracked[i].pendingPlay && g_tracked[i].rel[0]) {
                    g_tracked[i].pendingPlay = 0;
                    enqueue_tracked_locked(&g_tracked[i]);
                }
                break;
            }
        }
        LeaveCriticalSection(&g_cs);
    }
    return ok;
}

static BOOL __stdcall hk_ChannelPlay(DWORD h, BOOL restart) {
    BOOL ok = o_ChannelPlay(h, restart);
    if (ok && h != 0 && !g_selfPlay) {
        EnterCriticalSection(&g_cs);
        for (int i = 0; i < MAX_TRACKED; i++) {
            if (g_tracked[i].handle == h && g_tracked[i].rel[0]) {
                if (g_tracked[i].hasPos) {
                    enqueue_tracked_locked(&g_tracked[i]);
                } else {
                    /* LinkToActor / LinkToVehicle calls BASS_ChannelSet3DPosition on the next tick */
                    g_tracked[i].pendingPlay = 1;
                }
                break;
            }
        }
        LeaveCriticalSection(&g_cs);
    }
    return ok;
}

static void init_audio3d_hooks(void) {
    if (g_hooked) return;
    if (!g_csInit) { InitializeCriticalSection(&g_cs); g_csInit = 1; }
    GetCurrentDirectoryA(sizeof(g_gameDir), g_gameDir);
    HMODULE hBass = GetModuleHandleA("bass.dll");
    HMODULE hMH = GetModuleHandleA("MinHook.x86.dll");
    if (!hMH) hMH = LoadLibraryA("MinHook.x86.dll");
    if (!hBass || !hMH) return;

    p_StreamCreateFile = (void*)GetProcAddress(hBass, "BASS_StreamCreateFile");
    p_Set3DPos         = (void*)GetProcAddress(hBass, "BASS_ChannelSet3DPosition");
    p_ChannelPlay      = (void*)GetProcAddress(hBass, "BASS_ChannelPlay");
    f_Set3DAttr        = (fn_BASS_ChannelSet3DAttributes)GetProcAddress(hBass, "BASS_ChannelSet3DAttributes");
    f_SetAttr          = (fn_BASS_ChannelSetAttribute)GetProcAddress(hBass, "BASS_ChannelSetAttribute");
    f_Apply3D          = (fn_BASS_Apply3D)GetProcAddress(hBass, "BASS_Apply3D");
    f_IsActive         = (fn_BASS_ChannelIsActive)GetProcAddress(hBass, "BASS_ChannelIsActive");
    f_GetLevel         = (void*)GetProcAddress(hBass, "BASS_ChannelGetLevel");
    f_ChanStop         = (fn_BASS_ChannelStop)GetProcAddress(hBass, "BASS_ChannelStop");
    f_StreamFree       = (fn_BASS_ChannelStop)GetProcAddress(hBass, "BASS_StreamFree");

    fn_MH_Initialize initMH = (fn_MH_Initialize)GetProcAddress(hMH, "MH_Initialize");
    fn_MH_CreateHook createMH = (fn_MH_CreateHook)GetProcAddress(hMH, "MH_CreateHook");
    fn_MH_EnableHook enableMH = (fn_MH_EnableHook)GetProcAddress(hMH, "MH_EnableHook");
    f_MH_DisableHook = (fn_MH_DisableHook)GetProcAddress(hMH, "MH_DisableHook");
    if (!p_StreamCreateFile || !p_Set3DPos || !p_ChannelPlay || !initMH || !createMH || !enableMH) return;

    initMH(); /* MH_ERROR_ALREADY_INITIALIZED is fine */
    if (createMH(p_StreamCreateFile, (void*)hk_StreamCreateFile, (void**)&o_StreamCreateFile) == 0 &&
        createMH(p_Set3DPos, (void*)hk_Set3DPos, (void**)&o_Set3DPos) == 0 &&
        createMH(p_ChannelPlay, (void*)hk_ChannelPlay, (void**)&o_ChannelPlay) == 0) {
        enableMH(p_StreamCreateFile);
        enableMH(p_Set3DPos);
        enableMH(p_ChannelPlay);
        g_hooked = 1;
    }
}

static void unhook_audio3d(void) {
    if (!g_hooked || !f_MH_DisableHook) return;
    f_MH_DisableHook(p_StreamCreateFile);
    f_MH_DisableHook(p_Set3DPos);
    f_MH_DisableHook(p_ChannelPlay);
    g_hooked = 0;
}

static int __cdecl l_audio3d_poll(lua_State *L) {
    if (!g_hooked) { f_pushnil(L); return 1; }
    Queued3D item;
    int got = 0;
    EnterCriticalSection(&g_cs);
    while (g_qHead != g_qTail) {
        item = g_queue[g_qHead];
        g_qHead = (g_qHead + 1) % MAX_QUEUE;
        if (GetTickCount() - item.at > 300) continue;
        got = 1;
        break;
    }
    LeaveCriticalSection(&g_cs);
    if (!got) { f_pushnil(L); return 1; }
    f_pushstring(L, item.rel);
    f_pushnumber(L, item.x);
    f_pushnumber(L, item.y);
    f_pushnumber(L, item.z);
    return 4;
}

static int __cdecl l_audio3d_play(lua_State *L) {
    if (!o_StreamCreateFile || !o_Set3DPos || !o_ChannelPlay) { f_pushboolean(L, 0); return 1; }
    size_t rlen = 0;
    const char *rel = f_tolstring(L, 1, &rlen);
    if (!rel || rlen < 6 || rlen >= 150 || strstr(rel, "..")) { f_pushboolean(L, 0); return 1; }
    float x = (float)f_tonumber(L, 2);
    float y = (float)f_tonumber(L, 3);
    float z = (float)f_tonumber(L, 4);
    float vol = (float)f_tonumber(L, 5);
    if (vol <= 0.0f) vol = 0.85f;
    if (vol > 1.0f) vol = 1.0f;

    char full[MAX_PATH];
    size_t gLen = strlen(g_gameDir);
    if (gLen + 1 + rlen + 1 >= sizeof(full)) { f_pushboolean(L, 0); return 1; }
    memcpy(full, g_gameDir, gLen);
    full[gLen] = '\\';
    memcpy(full + gLen + 1, rel, rlen);
    full[gLen + 1 + rlen] = 0;

    InterlockedIncrement(&g_selfPlay);
    /* Never call BASS_Set3DPosition here: CLEO manages the global BASS 3D listener using
     * (X, Z, Y) axis order and touching it corrupts local CLEO 3D sounds. Instead play
     * remote 3D SFX with exact single-stage volume attenuation + stereo pan from TheCamera. */
    float pan = 0.0f;
    __try {
        char *cam = (char *)0xB6F028;
        uint8_t act = *(uint8_t *)(cam + 0x59);
        if (act < 3) {
            char *c = cam + 0x174 + act * 0x238;
            float dx = x - *(float *)(c + 0x19C);
            float dy = y - *(float *)(c + 0x1A0);
            float dz = z - *(float *)(c + 0x1A4);
            float fx = *(float *)(c + 0x190), fy = *(float *)(c + 0x194), fz = *(float *)(c + 0x198);
            float ux = *(float *)(c + 0x1B4), uy = *(float *)(c + 0x1B8), uz = *(float *)(c + 0x1BC);
            /* Camera right vector = cross(front, up) */
            float rx = fy * uz - fz * uy;
            float ry = fz * ux - fx * uz;
            float rz = fx * uy - fy * ux;
            float d2 = dx * dx + dy * dy + dz * dz;
            if (d2 > 1.0f) {
                float inv = 1.0f / sqrtf(d2);
                pan = (dx * rx + dy * ry + dz * rz) * inv * 0.85f;
                if (pan < -0.85f) pan = -0.85f;
                if (pan > 0.85f) pan = 0.85f;
            }
        }
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        pan = 0.0f;
    }
    InterlockedIncrement(&g_dbgPlayed);
    float priority = vol + (f_tonumber(L, 6) > 0 ? 1.0f : 0.0f);
    unsigned slot = g_remoteAudioNext;
    float lowest = 3.0f;
    for (unsigned i = 0; i < MAX_REMOTE_AUDIO; ++i) {
        unsigned candidate = (g_remoteAudioNext + i) % MAX_REMOTE_AUDIO;
        DWORD old = g_remoteAudio[candidate];
        if (!old || !f_IsActive || !f_IsActive(old)) {
            slot = candidate;
            lowest = 0;
            break;
        }
        if (g_remotePriority[candidate] < lowest) {
            lowest = g_remotePriority[candidate];
            slot = candidate;
        }
    }
    if (priority < lowest) {
        InterlockedDecrement(&g_selfPlay);
        f_pushboolean(L, 0);
        return 1;
    }
    DWORD ch = o_StreamCreateFile(FALSE, full, 0, 0, BASS_STREAM_AUTOFREE);
    if (ch != 0) {
        if (f_SetAttr) {
            f_SetAttr(ch, BASS_ATTRIB_VOL, vol);
            f_SetAttr(ch, BASS_ATTRIB_PAN, pan);
        }
        if (o_ChannelPlay(ch, TRUE)) {
            DWORD old = g_remoteAudio[slot];
            if (old && old != ch && f_ChanStop && f_IsActive && f_IsActive(old))
                f_ChanStop(old);
            g_remoteAudio[slot] = ch;
            g_remotePriority[slot] = priority;
            g_remoteAudioNext = (slot + 1) % MAX_REMOTE_AUDIO;
            InterlockedIncrement(&g_dbgPlayedOk);
        } else {
            if (f_StreamFree) f_StreamFree(ch);
            ch = 0;
        }
    }
    InterlockedDecrement(&g_selfPlay);
    f_pushboolean(L, ch != 0);
    return 1;
}

static int __cdecl l_audio3d_init(lua_State *L) {
    size_t dlen = 0;
    const char *dir = f_tolstring(L, 1, &dlen);
    if (dir && dlen > 0 && dlen < sizeof(g_gameDir) - 1) {
        memcpy(g_gameDir, dir, dlen);
        g_gameDir[dlen] = 0;
    }
    init_audio3d_hooks();
    f_pushboolean(L, g_hooked);
    return 1;
}

/* Camera-relative one-shots do not follow the listener across an arena
 * change. Stop only our remote streams; CLEO owns the local mix. */
static int __cdecl l_audio3d_reset(lua_State *L) {
    if (!g_hooked) return 0;
    EnterCriticalSection(&g_cs);
    g_qHead = g_qTail;
    for (int i = 0; i < MAX_TRACKED; ++i) {
        g_tracked[i].pendingPlay = 0;
        g_tracked[i].hasPos = 0;
    }
    LeaveCriticalSection(&g_cs);
    for (int i = 0; i < MAX_REMOTE_AUDIO; ++i) {
        DWORD ch = g_remoteAudio[i];
        g_remoteAudio[i] = 0;
        if (ch && f_IsActive && f_ChanStop && f_IsActive(ch)) f_ChanStop(ch);
    }
    return 0;
}

/* ======================== NATIVE FREEZE WATCHDOG + ERROR DIALOG HOOK ======================== */
static volatile DWORD g_mainTid = 0;
static volatile DWORD g_heartbeat = 0;
static volatile LONG g_stopWatchdog = 0;
static HANDLE g_watchdogThread = NULL;
static LPTOP_LEVEL_EXCEPTION_FILTER g_prevUef = NULL;

typedef int (WINAPI *fn_MessageBoxA)(HWND, LPCSTR, LPCSTR, UINT);
static fn_MessageBoxA o_MessageBoxA = NULL;
static void *g_msgBoxTarget = NULL;

static int has_err_word(const char *s) {
    if (!s) return 0;
    static const char *keys[] = {"error", "r6025", "invalid", "exception", "crash", "fatal", "pure virtual", "assert", "warning", "failed", NULL};
    char low[512];
    size_t i = 0;
    for (; s[i] && i < sizeof(low) - 1; i++) low[i] = (char)tolower((unsigned char)s[i]);
    low[i] = 0;
    for (int k = 0; keys[k]; k++) {
        if (strstr(low, keys[k])) return 1;
    }
    return 0;
}

static void log_context_stack(const char *header, PCONTEXT c) {
    char logPath[MAX_PATH];
    DWORD gn = GetCurrentDirectoryA(sizeof(logPath) - 24, logPath);
    if (gn == 0 || gn >= sizeof(logPath) - 24) return;
    memcpy(logPath + gn, "\\zamp-debug.log", 16);
    HANDLE hf = CreateFileA(logPath, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE,
                            NULL, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (hf == INVALID_HANDLE_VALUE) return;
    SYSTEMTIME st;
    GetLocalTime(&st);
    char buf[2048];
    int pos = snprintf(buf, sizeof(buf), "%04d-%02d-%02d %02d:%02d:%02d %s\r\n",
                       st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond, header);
    if (c && pos > 0 && pos < (int)sizeof(buf) - 256) {
        pos += snprintf(buf + pos, sizeof(buf) - pos,
            "REGS: EAX=%08X EBX=%08X ECX=%08X EDX=%08X ESI=%08X EDI=%08X EBP=%08X ESP=%08X\r\nSTACK:",
            (unsigned)c->Eax, (unsigned)c->Ebx, (unsigned)c->Ecx, (unsigned)c->Edx,
            (unsigned)c->Esi, (unsigned)c->Edi, (unsigned)c->Ebp, (unsigned)c->Esp);
        uintptr_t esp = (uintptr_t)c->Esp;
        int found = 0;
        for (int i = 0; i < 48 && found < 10 && pos < (int)sizeof(buf) - 96; i++) {
            uintptr_t slot = esp + (uintptr_t)i * 4;
            if (IsBadReadPtr((const void *)slot, 4)) break;
            uintptr_t val = *(const uintptr_t *)slot;
            HMODULE hm = NULL;
            if (val >= 0x400000 && val < 0x7F000000 &&
                GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                                   (LPCSTR)val, &hm) && hm) {
                char fm[96];
                fmt_module(val, fm, sizeof(fm));
                pos += snprintf(buf + pos, sizeof(buf) - pos, " %s", fm);
                found++;
            }
        }
        pos += snprintf(buf + pos, sizeof(buf) - pos, "\r\n");
    }
    DWORD wr = 0;
    WriteFile(hf, buf, (DWORD)pos, &wr, NULL);
    FlushFileBuffers(hf);
    CloseHandle(hf);
}

static int WINAPI hk_MessageBoxA(HWND hWnd, LPCSTR lpText, LPCSTR lpCaption, UINT uType) {
    UINT icon = uType & 0xF0;
    if (icon == MB_ICONHAND || icon == MB_ICONEXCLAMATION || has_err_word(lpText) || has_err_word(lpCaption)) {
        zlog("=== ERROR DIALOG [%s]: %s ===", lpCaption ? lpCaption : "", lpText ? lpText : "");
    }
    return o_MessageBoxA ? o_MessageBoxA(hWnd, lpText, lpCaption, uType) : IDOK;
}

static LONG WINAPI zamp_uef(PEXCEPTION_POINTERS ep) {
    if (ep && ep->ExceptionRecord) {
        char modStr[128], hdr[256];
        fmt_module((uintptr_t)ep->ExceptionRecord->ExceptionAddress, modStr, sizeof(modStr));
        snprintf(hdr, sizeof(hdr), "=== UNHANDLED CRASH 0x%08X at %s ===",
                 (unsigned)ep->ExceptionRecord->ExceptionCode, modStr);
        log_context_stack(hdr, ep->ContextRecord);
    }
    return g_prevUef ? g_prevUef(ep) : EXCEPTION_CONTINUE_SEARCH;
}

static DWORD WINAPI watchdog_thread(LPVOID param) {
    (void)param;
    DWORD myPid = GetCurrentProcessId();
    int loggedFreeze = 0;
    DWORD lastPause = 0;
    while (!g_stopWatchdog) {
        Sleep(1000);
        if (g_stopWatchdog) break;
        DWORD hb = g_heartbeat;
        if (hb == 0 || g_mainTid == 0) continue;
        DWORD now = GetTickCount();
        DWORD age = now - hb;
        if (age < 6000) {
            loggedFreeze = 0;
            continue;
        }
        /* Ignore normal pause menu or unfocused Alt-Tab pause (AllowAltTabbingWithoutPausing=0). */
        if (!IsBadReadPtr((const void *)0xBA67A4, 1) && *(const uint8_t *)0xBA67A4 != 0) {
            lastPause = now;
            loggedFreeze = 0;
            continue;
        }
        HWND fg = GetForegroundWindow();
        DWORD fgPid = 0;
        if (fg) GetWindowThreadProcessId(fg, &fgPid);
        if (fgPid != myPid || IsIconic(fg)) {
            lastPause = now;
            loggedFreeze = 0;
            continue;
        }
        /* Allow the render thread to process the first focus message. */
        if (lastPause && now - lastPause < 6000) continue;
        lastPause = 0;
        if (loggedFreeze) continue;
        loggedFreeze = 1;
        HANDLE ht = OpenThread(THREAD_SUSPEND_RESUME | THREAD_GET_CONTEXT, FALSE, g_mainTid);
        if (!ht) continue;
        CONTEXT ctx;
        memset(&ctx, 0, sizeof(ctx));
        ctx.ContextFlags = CONTEXT_FULL;
        int got = 0;
        if (SuspendThread(ht) != (DWORD)-1) {
            got = GetThreadContext(ht, &ctx) ? 1 : 0;
            ResumeThread(ht);
        }
        CloseHandle(ht);
        if (got) {
            char modStr[128], hdr[256];
            fmt_module((uintptr_t)ctx.Eip, modStr, sizeof(modStr));
            snprintf(hdr, sizeof(hdr), "=== GAME FREEZE (>%us) at %s ===", (unsigned)(age / 1000), modStr);
            log_context_stack(hdr, &ctx);
        } else {
            zlog("=== GAME FREEZE (>%us, unable to read main thread context) ===", (unsigned)(age / 1000));
        }
    }
    return 0;
}

/* ======================== NATIVE VERTICAL AIM IK (CPed::PreRenderAfterTest) ======================== */
typedef void (__fastcall *fn_PedPreRender)(void *ped, void *edx);
typedef int  (__fastcall *fn_PointGunInDir)(void *pedIK, void *edx, float yaw, float pitch, int flag, float dist);
typedef void (__fastcall *fn_UpdateRpHAnim)(void *ent, void *edx);
typedef void (__fastcall *fn_ComputeDmg)(void *calc, void *edx, void *ped, void *resp, int speak);
typedef void (__fastcall *fn_CamProcess)(void *cam, void *edx);
static fn_PedPreRender o_PedPreRender = NULL;
static fn_ComputeDmg o_ComputeDmg = NULL;
static fn_CamProcess o_CamProcess = NULL;
static const fn_PointGunInDir f_PointGunInDir = (fn_PointGunInDir)0x5FDC00;
static const fn_UpdateRpHAnim f_UpdateRpHAnim = (fn_UpdateRpHAnim)0x532B20;
static DWORD g_npcDmgWinStart = 0;
static float g_npcDmgWinTotal = 0.0f;
static volatile int g_godMode = 0;
static volatile int g_chatCamLock = 0;
static volatile DWORD g_chatCamUnlockAt = 0;
static uint16_t g_camMode = 0;
static float g_camBC = 0.0f, g_camAC = 0.0f, g_camA0 = 0.0f, g_camA4 = 0.0f;
static volatile int g_camSaved = 0;

/* Native CCamera::Process (0x52B730) chat lock: zeroes PCTempMouse (0xB73404),
 * NewMouse (0xB73418), OldMouse (0xB7342C) and pins CCam angles BEFORE CCamera::Process
 * computes m_vecFront/m_vecSource — eliminating any 1-frame twitch when closing chat. */
static void __fastcall hk_CamProcess(void *cam, void *edx) {
    int locked = g_chatCamLock;
    if (!locked && g_chatCamUnlockAt != 0) {
        if ((int)(GetTickCount() - g_chatCamUnlockAt) < 120) {
            locked = 1;
        } else {
            g_chatCamUnlockAt = 0;
            g_camSaved = 0;
        }
    }
    char *c = NULL;
    if (locked && cam) {
        __try {
            memset((void *)0xB73404, 0, 0x3C);
            uint8_t act = *(uint8_t *)((char *)cam + 0x59);
            if (act < 3) {
                c = (char *)cam + 0x174 + act * 0x238;
                if (!g_camSaved) {
                    g_camMode = *(uint16_t *)(c + 0x0C);
                    g_camBC = *(float *)(c + 0xBC);
                    g_camAC = *(float *)(c + 0xAC);
                    g_camA0 = *(float *)(c + 0xA0);
                    g_camA4 = *(float *)(c + 0xA4);
                    g_camSaved = 1;
                }
                if (*(uint16_t *)(c + 0x0C) == g_camMode) {
                    *(float *)(c + 0xBC) = g_camBC;
                    *(float *)(c + 0xAC) = g_camAC;
                    *(float *)(c + 0xA0) = g_camA0;
                    *(float *)(c + 0xA4) = g_camA4;
                }
            }
        } __except (EXCEPTION_EXECUTE_HANDLER) {
            c = NULL;
        }
    }
    o_CamProcess(cam, edx);
    if (locked && c && g_camSaved) {
        __try {
            if (*(uint16_t *)(c + 0x0C) == g_camMode) {
                *(float *)(c + 0xBC) = g_camBC;
                *(float *)(c + 0xAC) = g_camAC;
                *(float *)(c + 0xA0) = g_camA0;
                *(float *)(c + 0xA4) = g_camA4;
            }
        } __except (EXCEPTION_EXECUTE_HANDLER) {
        }
    }
}

/* Unified real-player vs ALL-NPC/creature damage balance (bandits/отморозки, hostile
 * survivors, army, SWAT, zombies, special infected). Runs BEFORE HP subtraction so it
 * never races with ZA's HUD_SYS and can never heal the player. */
static void __fastcall hk_ComputeDmg(void *calc, void *edx, void *ped, void *resp, int speak) {
    if (calc && ped && ped == *(void **)0xB7CD98) {
        if (g_godMode) return;
        __try {
            void *damager = *(void **)calc;
            float dmg = *(float *)((char *)calc + 0x04);
            int piece = *(int *)((char *)calc + 0x08);
            int wep = *(int *)((char *)calc + 0x0C);
            if (damager && damager != ped && dmg > 0.0f && wep >= 0
                && wep != 37 && wep != 51 && wep != 53 && wep != 54) {
                /* Real players never get 1/2-shotted by lucky NPC headshots */
                if (piece == 9) *(int *)((char *)calc + 0x08) = 3;
                DWORD now = GetTickCount();
                if (now - g_npcDmgWinStart >= 220) {
                    g_npcDmgWinStart = now;
                    g_npcDmgWinTotal = 0.0f;
                }
                float scale = 0.35f, cap = 12.0f;
                if (wep <= 15) {
                    scale = 0.50f; cap = 14.0f;
                } else if (wep == 25 || wep == 26 || wep == 27 || wep == 33 || wep == 34 || wep == 35 || wep == 36 || wep == 38) {
                    scale = 0.30f; cap = 18.0f;
                }
                float want = dmg * scale;
                if (want > cap) want = cap;
                float budget = 18.0f - g_npcDmgWinTotal;
                if (budget <= 0.5f) return;
                if (want > budget) want = budget;
                g_npcDmgWinTotal += want;
                *(float *)((char *)calc + 0x04) = want;
            }
        } __except (EXCEPTION_EXECUTE_HANDLER) {
        }
    }
    o_ComputeDmg(calc, edx, ped, resp, speak);
}

typedef struct {
    uintptr_t ped;
    float yaw;
    float pitch;
    DWORD expire;
} AimSlot;

#define MAX_AIM_SLOTS 64
static AimSlot g_aimSlots[MAX_AIM_SLOTS];
static volatile int g_aimCount = 0;

static void aim_call_seh(void *ped, float yaw, float pitch) {
    __try {
        if (!IsBadReadPtr(ped, 0x560) && *(uintptr_t *)((char *)ped + 0x18) != 0) {
            /* CPedIK::PointGunInDirection uses negative pitch = aim UP, positive = aim DOWN.
             * Apply native IK, then commit to skin matrices via CEntity::UpdateRpHAnim (0x532B20). */
            float p = -pitch;
            *(float *)((char *)ped + 0x50C + 0x08) = p;
            f_PointGunInDir((char *)ped + 0x50C, NULL, yaw, p, 0, -1.0f);
            f_UpdateRpHAnim(ped, NULL);
        }
    } __except (EXCEPTION_EXECUTE_HANDLER) {
    }
}

static void __fastcall hk_PedPreRender(void *ped, void *edx) {
    o_PedPreRender(ped, edx);
    if (g_aimCount <= 0 || !ped) return;
    uintptr_t p = (uintptr_t)ped;
    DWORD now = GetTickCount();
    for (int i = 0; i < MAX_AIM_SLOTS; i++) {
        if (g_aimSlots[i].ped == p) {
            if ((int)(g_aimSlots[i].expire - now) > 0) {
                aim_call_seh(ped, g_aimSlots[i].yaw, g_aimSlots[i].pitch);
            } else {
                g_aimSlots[i].ped = 0;
                if (g_aimCount > 0) g_aimCount--;
            }
            break;
        }
    }
}

static int __cdecl l_set_aim_pitch(lua_State *L) {
    uintptr_t ped = (uintptr_t)f_tonumber(L, 1);
    float yaw = (float)f_tonumber(L, 2);
    float pitch = (float)f_tonumber(L, 3);
    if (!ped) return 0;
    int freeIdx = -1;
    DWORD now = GetTickCount();
    for (int i = 0; i < MAX_AIM_SLOTS; i++) {
        if (g_aimSlots[i].ped == ped) {
            if (pitch == 0.0f) {
                g_aimSlots[i].ped = 0;
                if (g_aimCount > 0) g_aimCount--;
            } else {
                g_aimSlots[i].yaw = yaw;
                g_aimSlots[i].pitch = pitch;
                g_aimSlots[i].expire = now + 300;
            }
            return 0;
        }
        if (freeIdx < 0 && (g_aimSlots[i].ped == 0 || (int)(g_aimSlots[i].expire - now) <= 0)) {
            if (g_aimSlots[i].ped != 0 && g_aimCount > 0) g_aimCount--;
            g_aimSlots[i].ped = 0;
            freeIdx = i;
        }
    }
    if (pitch != 0.0f && freeIdx >= 0) {
        g_aimSlots[freeIdx].ped = ped;
        g_aimSlots[freeIdx].yaw = yaw;
        g_aimSlots[freeIdx].pitch = pitch;
        g_aimSlots[freeIdx].expire = now + 300;
        g_aimCount++;
    }
    return 0;
}

static int __cdecl l_set_god_mode(lua_State *L) {
    g_godMode = (f_tonumber(L, 1) != 0.0) ? 1 : 0;
    return 0;
}

static int __cdecl l_set_chat_cam_lock(lua_State *L) {
    int on = (f_tonumber(L, 1) != 0.0) ? 1 : 0;
    if (on) {
        if (!g_chatCamLock) {
            __try {
                char *cam = (char *)0xB6F028;
                uint8_t act = *(uint8_t *)(cam + 0x59);
                if (act < 3) {
                    char *c = cam + 0x174 + act * 0x238;
                    g_camMode = *(uint16_t *)(c + 0x0C);
                    g_camBC = *(float *)(c + 0xBC);
                    g_camAC = *(float *)(c + 0xAC);
                    g_camA0 = *(float *)(c + 0xA0);
                    g_camA4 = *(float *)(c + 0xA4);
                    g_camSaved = 1;
                }
            } __except (EXCEPTION_EXECUTE_HANDLER) {
                g_camSaved = 0;
            }
        }
        g_chatCamLock = 1;
        g_chatCamUnlockAt = 0;
    } else {
        g_chatCamLock = 0;
        g_chatCamUnlockAt = GetTickCount();
    }
    return 0;
}

static int __cdecl l_heartbeat(lua_State *L) {
    (void)L;
    g_heartbeat = GetTickCount();
    return 0;
}

static int __cdecl l_audio3d_stats(lua_State *L) {
    /* Only sample the remote mixer channels on a diagnostic request. */
    DWORD peak = 0;
    if (f_GetLevel && f_IsActive) {
        for (int i = 0; i < MAX_REMOTE_AUDIO; ++i) {
            DWORD ch = g_remoteAudio[i];
            if (!ch || f_IsActive(ch) != 1) continue;
            DWORD levels = f_GetLevel(ch);
            if (levels == (DWORD)-1) continue;
            if (LOWORD(levels) > peak) peak = LOWORD(levels);
            if (HIWORD(levels) > peak) peak = HIWORD(levels);
        }
    }
    f_pushnumber(L, (double)g_dbgQueued);
    f_pushnumber(L, (double)g_dbgPlayed);
    f_pushnumber(L, (double)g_dbgPlayedOk);
    f_pushnumber(L, (double)peak);
    return 4;
}

static int __cdecl audio3d_loader(lua_State *L) {
    f_createtable(L, 0, 9);
    f_pushcclosure(L, l_audio3d_reset, 0);     f_setfield(L, -2, "reset");
    f_pushcclosure(L, l_audio3d_init, 0);      f_setfield(L, -2, "init");
    f_pushcclosure(L, l_audio3d_poll, 0);      f_setfield(L, -2, "poll");
    f_pushcclosure(L, l_audio3d_play, 0);      f_setfield(L, -2, "play");
    f_pushcclosure(L, l_audio3d_stats, 0);     f_setfield(L, -2, "stats");
    f_pushcclosure(L, l_heartbeat, 0);         f_setfield(L, -2, "heartbeat");
    f_pushcclosure(L, l_set_aim_pitch, 0);     f_setfield(L, -2, "setAimPitch");
    f_pushcclosure(L, l_set_god_mode, 0);      f_setfield(L, -2, "setGodMode");
    f_pushcclosure(L, l_set_chat_cam_lock, 0); f_setfield(L, -2, "setChatCamLock");
    return 1;
}

/* ======================== ENGINE ANIMATION GUARD (SEH + MinHook) ======================== */
/* Zombie Andreas' own tasks call CAnimManager::AddAnimationAndSync (0x4D3B30) for copy
 * peds whose animation block / hierarchy is not (or no longer) valid. That crashes inside
 * CAnimBlendAssocGroup::CopyAnimation (NULL hierarchy -> 0x4D41C5) or
 * CAnimBlendAssociation::Start (stale sequence -> 0x4D0654). Validate and wrap the call in
 * SEH; on failure play the always-resident "man" group instead of taking the game down. */
typedef void *(__cdecl *fn_AddAnimSync)(void *clump, void *sync, int group, int id);
static fn_AddAnimSync o_AddAnimSync = NULL;
static volatile LONG g_animLogged = 0;
static int g_animHooked = 0;

static void zlog(const char *fmt, ...) {
    char path[MAX_PATH];
    DWORD gn = GetCurrentDirectoryA(sizeof(path) - 24, path);
    if (gn == 0 || gn >= sizeof(path) - 24) return;
    memcpy(path + gn, "\\zamp-debug.log", 16);
    HANDLE hf = CreateFileA(path, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE,
                            NULL, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (hf == INVALID_HANDLE_VALUE) return;
    SYSTEMTIME st;
    GetLocalTime(&st);
    char buf[512];
    int pos = snprintf(buf, sizeof(buf), "%04d-%02d-%02d %02d:%02d:%02d ",
                       st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond);
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf + pos, sizeof(buf) - pos - 3, fmt, ap);
    va_end(ap);
    if (n < 0) n = 0;
    pos += n;
    buf[pos++] = '\r';
    buf[pos++] = '\n';
    DWORD wr = 0;
    WriteFile(hf, buf, (DWORD)pos, &wr, NULL);
    CloseHandle(hf);
}

static int anim_ok(int group, int id) {
    uint8_t *groups = *(uint8_t **)0xB4EA34;
    if (!groups || group < 0 || group >= 400) return 0;
    uint8_t *e = groups + (size_t)group * 0x14;
    if (IsBadReadPtr(e, 0x14)) return 0;
    uint8_t *blk = *(uint8_t **)e;
    uint8_t *assoc = *(uint8_t **)(e + 4);
    int count = *(int *)(e + 8), first = *(int *)(e + 0xC);
    if (!blk || !assoc || count <= 0 || count > 2000) return 0;
    int idx = id - first;
    if (idx < 0 || idx >= count) return 0;
    if (IsBadReadPtr(blk, 0x20) || *(uint8_t *)(blk + 0x10) == 0) return 0;
    uint8_t *sa = assoc + (size_t)idx * 0x14;
    if (IsBadReadPtr(sa, 0x14)) return 0;
    uint8_t *hier = *(uint8_t **)(sa + 0x10);
    if ((uintptr_t)hier < 0x10000 || IsBadReadPtr(hier, 0x18)) return 0;
    return 1;
}

static int anim_man_id(int *outId) {
    uint8_t *groups = *(uint8_t **)0xB4EA34;
    if (!groups || IsBadReadPtr(groups, 0x14) || !anim_ok(0, *(int *)(groups + 0xC))) return 0;
    *outId = *(int *)(groups + 0xC);
    return 1;
}

static int anim_filter(PEXCEPTION_POINTERS ep) {
    if (g_animLogged < 24 && ep && ep->ExceptionRecord) {
        InterlockedIncrement(&g_animLogged);
        char m[128];
        fmt_module((uintptr_t)ep->ExceptionRecord->ExceptionAddress, m, sizeof(m));
        zlog("ANIM-GUARD: fault 0x%08X at %s (read/write 0x%08X)", (unsigned)ep->ExceptionRecord->ExceptionCode, m,
             ep->ExceptionRecord->NumberParameters >= 2 ? (unsigned)ep->ExceptionRecord->ExceptionInformation[1] : 0u);
    }
    return EXCEPTION_EXECUTE_HANDLER;
}

static uint8_t g_dummyAssoc[0x80];

static void *__cdecl hk_AddAnimSync(void *clump, void *sync, int group, int id) {
    if (!clump) {
        if (g_animLogged < 24) {
            InterlockedIncrement(&g_animLogged);
            zlog("ANIM-GUARD: AddAnimationAndSync(clump=NULL, group %d, anim %d) -> dummy", group, id);
        }
        return g_dummyAssoc;
    }
    void *r = NULL;
    DWORD tid = GetCurrentThreadId();
    if (anim_ok(group, id)) {
        g_guardTid = tid;
        __try {
            r = o_AddAnimSync(clump, sync, group, id);
            g_guardTid = 0;
            return r;
        } __except (anim_filter(GetExceptionInformation())) {
            g_guardTid = 0;
        }
    } else if (g_animLogged < 24) {
        InterlockedIncrement(&g_animLogged);
        zlog("ANIM-GUARD: group %d anim %d not loaded, using fallback", group, id);
    }
    int fid = 0;
    if (anim_man_id(&fid)) {
        g_guardTid = tid;
        __try {
            r = o_AddAnimSync(clump, NULL, 0, fid);
        } __except (EXCEPTION_EXECUTE_HANDLER) {
            r = NULL;
        }
        g_guardTid = 0;
    }
    return r ? r : g_dummyAssoc;
}

/* CAnimManager::BlendAnimation (0x4D4610): task code dereferences the returned association
 * ([eax+0x24]) without a NULL check, so a ped with no clump (model streamed out / being
 * deleted -> 0x4D463C read 0x3C) must get a valid dummy association instead of a crash. */
typedef void *(__cdecl *fn_Blend)(void *clump, int group, int id, float delta);
static fn_Blend o_Blend = NULL;

static void *__cdecl hk_Blend(void *clump, int group, int id, float delta) {
    if (!clump) {
        if (g_animLogged < 24) {
            InterlockedIncrement(&g_animLogged);
            zlog("ANIM-GUARD: BlendAnimation(clump=NULL, group %d, anim %d) -> dummy", group, id);
        }
        return g_dummyAssoc;
    }
    DWORD tid = GetCurrentThreadId();
    void *r;
    g_guardTid = tid;
    __try {
        r = o_Blend(clump, group, id, delta);
    } __except (anim_filter(GetExceptionInformation())) {
        r = g_dummyAssoc;
    }
    g_guardTid = 0;
    return r;
}

/* RenderWare RpClumpAddAtomic (0x7F0B00): copy peds with a CLEO+ render object (backpack)
 * reach it with a NULL clump while the ped's model is not ready (0x7F0BF7 read 0x98); the
 * fault is swallowed by a top-level handler but aborts the caller halfway. Skip the add. */
typedef void *(__cdecl *fn_ClumpAddAtomic)(void *clump, void *atomic);
static fn_ClumpAddAtomic o_ClumpAddAtomic = NULL;

static void *__cdecl hk_ClumpAddAtomic(void *clump, void *atomic) {
    if (!clump || !atomic) {
        if (g_animLogged < 24) {
            InterlockedIncrement(&g_animLogged);
            static LONG reported;
            if (InterlockedExchange(&reported, 1) == 0)
                zlog("RW-GUARD: RpClumpAddAtomic(clump=%p, atomic=%p) skipped; further repeats muted", clump, atomic);
        }
        return clump;
    }
    return o_ClumpAddAtomic(clump, atomic);
}

/* RenderWare RpMatFXMaterialGetEffects (0x812140): SetEnvMapCB (0x4C8840) can pass a
 * freed/corrupt low material pointer (e.g. 0x00000002 -> read 0x0000001E crash at 0x81214A
 * during crazy mode vehicle/weapon streaming). Guard invalid material pointers cleanly. */
typedef int (__cdecl *fn_MatFXGetEffects)(void *material);
static fn_MatFXGetEffects o_MatFXGetEffects = NULL;

static int __cdecl hk_MatFXGetEffects(void *material) {
    if ((uintptr_t)material < 0x10000 || IsBadReadPtr(material, 0x24)) {
        if (g_animLogged < 24) {
            InterlockedIncrement(&g_animLogged);
            zlog("RW-GUARD: RpMatFXMaterialGetEffects(mat=%p) skipped", material);
        }
        return 0;
    }
    return o_MatFXGetEffects(material);
}

/* CTxdStore::RemoveRef (0x731A30): guard NULL m_byteMap / out-of-bounds index during
 * mode-switch relaunch or deleteChar cleanup (prevents 0x00731A3C read 0x0000003B crashes). */
typedef void (__cdecl *fn_TxdRemoveRef)(int index);
static fn_TxdRemoveRef o_TxdRemoveRef = NULL;

static void __cdecl hk_TxdRemoveRef(int index) {
    __try {
        uintptr_t *pool = *(uintptr_t **)0xC8800C;
        if (!pool || (uintptr_t)pool < 0x10000) return;
        uintptr_t objs = pool[0];
        uintptr_t bmap = pool[1];
        int size = (int)pool[2];
        if (!objs || !bmap || index < 0 || index >= size) return;
    } __except (EXCEPTION_EXECUTE_HANDLER) {
        return;
    }
    o_TxdRemoveRef(index);
}

static void init_anim_guard(void) {
    if (g_animHooked) return;
    uint8_t *fn = (uint8_t *)0x4D3B30;
    static const uint8_t sig[10] = {0x8B, 0x44, 0x24, 0x10, 0x8B, 0x15, 0x34, 0xEA, 0xB4, 0x00};
    uint8_t *fn2 = (uint8_t *)0x4D4610;
    static const uint8_t sig2[13] = {0x83, 0xEC, 0x14, 0x8B, 0x4C, 0x24, 0x18, 0x8B, 0x15, 0x34, 0xEA, 0xB4, 0x00};
    if (IsBadReadPtr(fn, sizeof(sig)) || memcmp(fn, sig, sizeof(sig)) != 0 ||
        IsBadReadPtr(fn2, sizeof(sig2)) || memcmp(fn2, sig2, sizeof(sig2)) != 0) {
        zlog("ANIM-GUARD: AddAnimationAndSync/BlendAnimation signature mismatch, guard not installed");
        return;
    }
    HMODULE hMH = GetModuleHandleA("MinHook.x86.dll");
    if (!hMH) hMH = LoadLibraryA("MinHook.x86.dll");
    if (!hMH) return;
    fn_MH_Initialize initMH = (fn_MH_Initialize)GetProcAddress(hMH, "MH_Initialize");
    fn_MH_CreateHook createMH = (fn_MH_CreateHook)GetProcAddress(hMH, "MH_CreateHook");
    fn_MH_EnableHook enableMH = (fn_MH_EnableHook)GetProcAddress(hMH, "MH_EnableHook");
    if (!f_MH_DisableHook) f_MH_DisableHook = (fn_MH_DisableHook)GetProcAddress(hMH, "MH_DisableHook");
    if (!initMH || !createMH || !enableMH) return;
    initMH();
    int a = createMH(fn, (void *)hk_AddAnimSync, (void **)&o_AddAnimSync) == 0 && enableMH(fn) == 0;
    int b = createMH(fn2, (void *)hk_Blend, (void **)&o_Blend) == 0 && enableMH(fn2) == 0;
    int c = 0;
    uint8_t *fn3 = (uint8_t *)0x7F0B00;
    static const uint8_t sig3[11] = {0x8B, 0x4C, 0x24, 0x08, 0x56, 0x57, 0x8B, 0x41, 0x04, 0x85, 0xC0};
    if (!IsBadReadPtr(fn3, sizeof(sig3)) && memcmp(fn3, sig3, sizeof(sig3)) == 0)
        c = createMH(fn3, (void *)hk_ClumpAddAtomic, (void **)&o_ClumpAddAtomic) == 0 && enableMH(fn3) == 0;
    int d = 0;
    uint8_t *fn4 = (uint8_t *)0x812140;
    static const uint8_t sig4[10] = {0x8B, 0x44, 0x24, 0x04, 0x8B, 0x0D, 0x74, 0xAB, 0xC9, 0x00};
    if (!IsBadReadPtr(fn4, sizeof(sig4)) && memcmp(fn4, sig4, sizeof(sig4)) == 0)
        d = createMH(fn4, (void *)hk_MatFXGetEffects, (void **)&o_MatFXGetEffects) == 0 && enableMH(fn4) == 0;
    int e = 0;
    uint8_t *fn5 = (uint8_t *)0x5E65A0;
    static const uint8_t sig5[12] = {0x83, 0xEC, 0x70, 0x53, 0x55, 0x56, 0x8B, 0xE9, 0x8B, 0x8D, 0x7C, 0x04};
    if (!IsBadReadPtr(fn5, sizeof(sig5)) && memcmp(fn5, sig5, sizeof(sig5)) == 0)
        e = createMH(fn5, (void *)hk_PedPreRender, (void **)&o_PedPreRender) == 0 && enableMH(fn5) == 0;
    int f = 0;
    uint8_t *fn6 = (uint8_t *)0x4B5AC0;
    static const uint8_t sig6[8] = {0x64, 0xA1, 0x00, 0x00, 0x00, 0x00, 0x6A, 0xFF};
    if (!IsBadReadPtr(fn6, sizeof(sig6)) && memcmp(fn6, sig6, sizeof(sig6)) == 0)
        f = createMH(fn6, (void *)hk_ComputeDmg, (void **)&o_ComputeDmg) == 0 && enableMH(fn6) == 0;
    int g = 0;
    uint8_t *fn7 = (uint8_t *)0x52B730;
    static const uint8_t sig7[6] = {0x81, 0xEC, 0xA0, 0x00, 0x00, 0x00};
    if (!IsBadReadPtr(fn7, sizeof(sig7)) && memcmp(fn7, sig7, sizeof(sig7)) == 0)
        g = createMH(fn7, (void *)hk_CamProcess, (void **)&o_CamProcess) == 0 && enableMH(fn7) == 0;
    int h = 0;
    uint8_t *fn8 = (uint8_t *)0x731A30;
    static const uint8_t sig8[12] = {0xA1, 0x0C, 0x80, 0xC8, 0x00, 0x8B, 0x50, 0x04, 0x8B, 0x4C, 0x24, 0x04};
    if (!IsBadReadPtr(fn8, sizeof(sig8)) && memcmp(fn8, sig8, sizeof(sig8)) == 0)
        h = createMH(fn8, (void *)hk_TxdRemoveRef, (void **)&o_TxdRemoveRef) == 0 && enableMH(fn8) == 0;
    g_animHooked = 1;
    if (!a || !b || !c || !d || !e || !f || !g || !h) {
        zlog("ANIM-GUARD WARNING: AddAnim=%d Blend=%d Clump=%d MatFX=%d PedIK=%d DmgGuard=%d CamLock=%d TxdGuard=%d", a, b, c, d, e, f, g, h);
    }
    /* Hook user32!MessageBoxA to capture R6025 / CLEO / FLA error popups with stack trace. */
    HMODULE hUser = GetModuleHandleA("user32.dll");
    if (hUser) {
        g_msgBoxTarget = (void *)GetProcAddress(hUser, "MessageBoxA");
        if (g_msgBoxTarget && createMH(g_msgBoxTarget, (void *)hk_MessageBoxA, (void **)&o_MessageBoxA) == 0) {
            enableMH(g_msgBoxTarget);
        }
    }
    /* Start native C freeze watchdog for main game thread. */
    g_mainTid = GetCurrentThreadId();
    g_heartbeat = GetTickCount();
    g_stopWatchdog = 0;
    if (!g_watchdogThread) {
        g_watchdogThread = CreateThread(NULL, 0, watchdog_thread, NULL, 0, NULL);
    }
}

static void unhook_anim_guard(void) {
    g_stopWatchdog = 1;
    if (g_watchdogThread) {
        WaitForSingleObject(g_watchdogThread, 1500);
        CloseHandle(g_watchdogThread);
        g_watchdogThread = NULL;
    }
    if (!g_animHooked || !f_MH_DisableHook) return;
    if (o_AddAnimSync) f_MH_DisableHook((void *)0x4D3B30);
    if (o_Blend) f_MH_DisableHook((void *)0x4D4610);
    if (o_ClumpAddAtomic) f_MH_DisableHook((void *)0x7F0B00);
    if (o_MatFXGetEffects) f_MH_DisableHook((void *)0x812140);
    if (o_PedPreRender) f_MH_DisableHook((void *)0x5E65A0);
    if (o_ComputeDmg) f_MH_DisableHook((void *)0x4B5AC0);
    if (o_CamProcess) f_MH_DisableHook((void *)0x52B730);
    if (o_TxdRemoveRef) f_MH_DisableHook((void *)0x731A30);
    if (o_MessageBoxA && g_msgBoxTarget) f_MH_DisableHook(g_msgBoxTarget);
    g_animHooked = 0;
}

/* ======================== ENCRYPTED BYTECODE LOADER ======================== */
static uint64_t splitmix64(uint64_t *st) {
    uint64_t z = (*st += 0x9E3779B97F4A7C15ULL);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
    return z ^ (z >> 31);
}

static void xor_decrypt(unsigned char *buf, size_t len, uint64_t key) {
    uint64_t st = key ^ 0x5A414D5020444C4CULL;
    size_t i = 0;
    while (i < len) {
        uint64_t ks = splitmix64(&st);
        for (int b = 0; b < 8 && i < len; b++, i++) {
            buf[i] ^= (unsigned char)((ks >> (b * 8)) & 0xFF);
        }
    }
}

static int load_blob(lua_State *L, const unsigned char *enc, size_t len, uint64_t key, const char *chunkName) {
    unsigned char *buf = (unsigned char *)malloc(len);
    if (!buf) {
        f_pushstring(L, "zamp: out of memory");
        return f_error(L);
    }
    memcpy(buf, enc, len);
    xor_decrypt(buf, len, key);
    int rc = f_loadbuffer(L, (const char *)buf, len, chunkName);
    SecureZeroMemory(buf, len);
    free(buf);
    if (rc != 0) return f_error(L);
    return 0;
}

static int __cdecl preload_loader(lua_State *L) {
    const ZampBlob *b = (const ZampBlob *)f_touserdata(L, -10003);
    if (!b) {
        f_pushstring(L, "zamp: invalid module");
        return f_error(L);
    }
    load_blob(L, b->data, b->len, b->key, "=z");
    f_call(L, 0, 1);
    return 1;
}

static int __cdecl session_loader(lua_State *L) {
    char env[512];
    DWORD n = GetEnvironmentVariableA("ZAMP_SESSION", env, sizeof(env));
    if (n > 0 && n < sizeof(env)) {
        char *parts[7] = {0};
        int np = 0;
        char *p = env;
        parts[np++] = p;
        while (*p && np < 7) {
            if (*p == '|') { *p = '\0'; parts[np++] = p + 1; }
            p++;
        }
        if (np >= 7) {
            f_createtable(L, 0, 7);
            f_pushstring(L, parts[0]);            f_setfield(L, -2, "host");
            f_pushinteger(L, atoi(parts[1]));     f_setfield(L, -2, "port");
            f_pushstring(L, parts[2]);            f_setfield(L, -2, "nick");
            f_pushstring(L, parts[3]);            f_setfield(L, -2, "mode");
            f_pushstring(L, parts[4]);            f_setfield(L, -2, "map");
            f_pushinteger(L, atoi(parts[5]));     f_setfield(L, -2, "auto");
            f_pushinteger(L, atoi(parts[6]));     f_setfield(L, -2, "param");
            return 1;
        }
    }
    f_getfield(L, LUA_GLOBALSINDEX, "loadfile");
    f_getfield(L, LUA_GLOBALSINDEX, "getWorkingDirectory");
    if (f_type(L, -1) == 6) {
        f_call(L, 0, 1);
        size_t dlen = 0;
        const char *dir = f_tolstring(L, -1, &dlen);
        if (dir && dlen > 0 && dlen < 400) {
            char path[512];
            memcpy(path, dir, dlen);
            memcpy(path + dlen, "\\zamp\\session.lua", 18);
            f_settop(L, -2);
            f_pushstring(L, path);
            f_call(L, 1, 1);
            if (f_type(L, -1) == 6) {
                f_call(L, 0, 1);
                return 1;
            }
        }
    }
    f_pushstring(L, "zamp: session not configured");
    return f_error(L);
}

__declspec(dllexport) int __cdecl luaopen_zamp(lua_State *L) {
    if (!bind_lua()) return 0;
    init_anim_guard();

    f_getfield(L, LUA_GLOBALSINDEX, "package");
    f_getfield(L, -1, "preload");
    for (int i = 0; i < ZAMP_BLOB_COUNT; i++) {
        f_pushlightuserdata(L, (void *)&ZAMP_BLOBS[i]);
        f_pushcclosure(L, preload_loader, 1);
        f_setfield(L, -2, ZAMP_BLOBS[i].name);
    }
    f_pushcclosure(L, session_loader, 0);
    f_setfield(L, -2, "zamp.session");
    f_pushcclosure(L, audio3d_loader, 0);
    f_setfield(L, -2, "zamp.audio3d");
    f_settop(L, -3);

    load_blob(L, zblob_main, zblob_main_len, zblob_main_key, "=zamp");
    f_call(L, 0, 0);

    f_pushboolean(L, 1);
    return 1;
}

BOOL WINAPI DllMain(HINSTANCE hinst, DWORD reason, LPVOID reserved) {
    (void)hinst; (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) {
        if (!g_veh) g_veh = AddVectoredExceptionHandler(1, zamp_veh);
        g_prevUef = SetUnhandledExceptionFilter(zamp_uef);
    } else if (reason == DLL_PROCESS_DETACH) {
        if (g_prevUef) { SetUnhandledExceptionFilter(g_prevUef); g_prevUef = NULL; }
        if (g_veh) { RemoveVectoredExceptionHandler(g_veh); g_veh = NULL; }
        unhook_anim_guard();
        unhook_audio3d();
    }
    return TRUE;
}
