/*
 * compile_bc.c — Compiles all ZAMP client Lua sources into stripped LuaJIT 2.1
 * bytecode using the game's exact lua51.dll, encrypts each chunk, and writes:
 *   1. zamp_blobs.h  (embedded encrypted module table for zamp.dll)
 *   2. zamp_boot.h   (tiny stripped .luac bootstrapper bytes for ZampLauncher.cs)
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>

typedef void lua_State;
typedef int (*lua_CFunction)(lua_State *);

typedef lua_State* (__cdecl *p_luaL_newstate)(void);
typedef void       (__cdecl *p_lua_close)(lua_State *);
typedef void       (__cdecl *p_luaL_openlibs)(lua_State *);
typedef int        (__cdecl *p_luaL_loadbuffer)(lua_State *, const char *, size_t, const char *);
typedef int        (__cdecl *p_lua_pcall)(lua_State *, int, int, int);
typedef void       (__cdecl *p_lua_getfield)(lua_State *, int, const char *);
typedef void       (__cdecl *p_lua_pushboolean)(lua_State *, int);
typedef void       (__cdecl *p_lua_pushvalue)(lua_State *, int);
typedef void       (__cdecl *p_lua_settop)(lua_State *, int);
typedef const char*(__cdecl *p_lua_tolstring)(lua_State *, int, size_t *);

static p_luaL_newstate   f_newstate;
static p_lua_close       f_close;
static p_luaL_openlibs   f_openlibs;
static p_luaL_loadbuffer f_loadbuffer;
static p_lua_pcall       f_pcall;
static p_lua_getfield    f_getfield;
static p_lua_pushboolean f_pushboolean;
static p_lua_pushvalue   f_pushvalue;
static p_lua_settop      f_settop;
static p_lua_tolstring   f_tolstring;

static uint64_t splitmix64(uint64_t *st) {
    uint64_t z = (*st += 0x9E3779B97F4A7C15ULL);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
    return z ^ (z >> 31);
}

static void xor_crypt(unsigned char *buf, size_t len, uint64_t key) {
    uint64_t st = key ^ 0x5A414D5020444C4CULL;
    size_t i = 0;
    while (i < len) {
        uint64_t ks = splitmix64(&st);
        for (int b = 0; b < 8 && i < len; b++, i++) {
            buf[i] ^= (unsigned char)((ks >> (b * 8)) & 0xFF);
        }
    }
}

static unsigned char *read_file(const char *path, size_t *out_len) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    unsigned char *b = (unsigned char *)malloc((size_t)sz + 1);
    if (!b) { fclose(f); return NULL; }
    *out_len = fread(b, 1, (size_t)sz, f);
    b[*out_len] = 0;
    fclose(f);
    return b;
}

static unsigned char *compile_stripped(lua_State *L, const char *src, size_t src_len, size_t *out_len) {
    f_settop(L, 0);
    if (f_loadbuffer(L, src, src_len, "=z") != 0) {
        size_t el = 0;
        const char *err = f_tolstring(L, -1, &el);
        fprintf(stderr, "luaL_loadbuffer error: %s\n", err ? err : "?");
        return NULL;
    }
    /* string.dump(fn, true) -> stripped LuaJIT 2.1 bytecode */
    f_getfield(L, -10002 /* LUA_GLOBALSINDEX */, "string");
    f_getfield(L, -1, "dump");
    f_pushvalue(L, 1);
    f_pushboolean(L, 1);
    if (f_pcall(L, 2, 1, 0) != 0) {
        size_t el = 0;
        const char *err = f_tolstring(L, -1, &el);
        fprintf(stderr, "string.dump error: %s\n", err ? err : "?");
        return NULL;
    }
    size_t len = 0;
    const char *bc = f_tolstring(L, -1, &len);
    if (!bc || len == 0) return NULL;
    unsigned char *copy = (unsigned char *)malloc(len);
    memcpy(copy, bc, len);
    *out_len = len;
    f_settop(L, 0);
    return copy;
}

static void write_c_array(FILE *out, const char *name, const unsigned char *data, size_t len) {
    fprintf(out, "static const unsigned char %s[%u] = {\n", name, (unsigned)len);
    for (size_t i = 0; i < len; i++) {
        if ((i % 16) == 0) fprintf(out, "  ");
        fprintf(out, "0x%02X%s", data[i], (i + 1 < len) ? "," : "");
        if ((i % 16) == 15 || i + 1 == len) fprintf(out, "\n");
    }
    fprintf(out, "};\n");
}

int main(int argc, char **argv) {
    if (argc < 5) {
        fprintf(stderr, "usage: compile_bc.exe <lua51.dll> <moonloader_dir> <out_blobs.h> <out_boot.cs>\n");
        return 1;
    }
    HMODULE hLua = LoadLibraryA(argv[1]);
    if (!hLua) {
        fprintf(stderr, "LoadLibrary(%s) failed: %lu\n", argv[1], GetLastError());
        return 1;
    }
    f_newstate    = (p_luaL_newstate)GetProcAddress(hLua, "luaL_newstate");
    f_close       = (p_lua_close)GetProcAddress(hLua, "lua_close");
    f_openlibs    = (p_luaL_openlibs)GetProcAddress(hLua, "luaL_openlibs");
    f_loadbuffer  = (p_luaL_loadbuffer)GetProcAddress(hLua, "luaL_loadbuffer");
    f_pcall       = (p_lua_pcall)GetProcAddress(hLua, "lua_pcall");
    f_getfield    = (p_lua_getfield)GetProcAddress(hLua, "lua_getfield");
    f_pushboolean = (p_lua_pushboolean)GetProcAddress(hLua, "lua_pushboolean");
    f_pushvalue   = (p_lua_pushvalue)GetProcAddress(hLua, "lua_pushvalue");
    f_settop      = (p_lua_settop)GetProcAddress(hLua, "lua_settop");
    f_tolstring   = (p_lua_tolstring)GetProcAddress(hLua, "lua_tolstring");
    if (!f_newstate || !f_loadbuffer || !f_pcall || !f_tolstring) {
        fprintf(stderr, "missing lua51.dll exports\n");
        return 1;
    }

    lua_State *L = f_newstate();
    f_openlibs(L);

    const char *src_dir = argv[2];
    FILE *hdr = fopen(argv[3], "wb");
    if (!hdr) { fprintf(stderr, "cannot open %s\n", argv[3]); return 1; }
    fprintf(hdr, "/* Auto-generated encrypted stripped LuaJIT 2.1 bytecode blobs */\n#pragma once\n#include <stdint.h>\n#include <stddef.h>\n\n");

    const char *mods[] = {
        "aggro", "boot", "camp", "fixes", "group", "garage", "gunmenu", "i18n", "inv", "journal", "keys", "match",
        "effects", "gates", "mem", "motion", "names", "net", "proto", "rides", "versus", "aircraft", "rules", "scripttext", "seat",
        "shot", "state", "ui", "weapons", "world", NULL
    };

    uint64_t seed = 0x7A616D7032303236ULL;
    struct { char mod[64]; char sym[64]; size_t len; uint64_t key; } entries[sizeof(mods)/sizeof(mods[0])];
    int nent = 0;

    /* 1. Compile all zamp.<mod> submodules */
    for (int i = 0; mods[i]; i++) {
        char path[MAX_PATH];
        snprintf(path, sizeof(path), "%s\\zamp\\%s.lua", src_dir, mods[i]);
        size_t slen = 0;
        unsigned char *src = read_file(path, &slen);
        if (!src) { fprintf(stderr, "missing %s\n", path); return 1; }
        size_t blen = 0;
        unsigned char *bc = compile_stripped(L, (const char *)src, slen, &blen);
        free(src);
        if (!bc) { fprintf(stderr, "failed compiling %s\n", path); return 1; }
        uint64_t key = splitmix64(&seed) ^ (uint64_t)blen;
        xor_crypt(bc, blen, key);
        snprintf(entries[nent].mod, sizeof(entries[nent].mod), "zamp.%s", mods[i]);
        snprintf(entries[nent].sym, sizeof(entries[nent].sym), "zblob_%s", mods[i]);
        entries[nent].len = blen;
        entries[nent].key = key;
        write_c_array(hdr, entries[nent].sym, bc, blen);
        free(bc);
        printf("  compiled %-16s -> %5u bytes (stripped + encrypted)\n", entries[nent].mod, (unsigned)blen);
        nent++;
    }

    /* 2. Compile main zamp.lua */
    {
        char path[MAX_PATH];
        snprintf(path, sizeof(path), "%s\\zamp.lua", src_dir);
        size_t slen = 0;
        unsigned char *src = read_file(path, &slen);
        if (!src) { fprintf(stderr, "missing %s\n", path); return 1; }
        size_t blen = 0;
        unsigned char *bc = compile_stripped(L, (const char *)src, slen, &blen);
        free(src);
        if (!bc) { fprintf(stderr, "failed compiling %s\n", path); return 1; }
        uint64_t key = splitmix64(&seed) ^ (uint64_t)blen;
        xor_crypt(bc, blen, key);
        write_c_array(hdr, "zblob_main", bc, blen);
        fprintf(hdr, "static const uint64_t zblob_main_key = 0x%016llXULL;\n", (unsigned long long)key);
        fprintf(hdr, "static const size_t zblob_main_len = %u;\n\n", (unsigned)blen);
        free(bc);
        printf("  compiled %-16s -> %5u bytes (stripped + encrypted)\n", "zamp (main)", (unsigned)blen);
    }

    fprintf(hdr, "typedef struct { const char *name; const unsigned char *data; size_t len; uint64_t key; } ZampBlob;\n");
    fprintf(hdr, "static const ZampBlob ZAMP_BLOBS[%d] = {\n", nent);
    for (int i = 0; i < nent; i++) {
        fprintf(hdr, "  { \"%s\", %s, %u, 0x%016llXULL },\n",
            entries[i].mod, entries[i].sym, (unsigned)entries[i].len, (unsigned long long)entries[i].key);
    }
    fprintf(hdr, "};\nstatic const int ZAMP_BLOB_COUNT = %d;\n", nent);
    fclose(hdr);

    /* 3. Compile tiny binary MoonLoader .luac bootstrapper (loads zamp.dll from game root) */
    const char *boot_src =
        "local fn = package.loadlib(getGameDirectory() .. '\\\\zamp.dll', 'luaopen_zamp')\n"
        "assert(fn, 'zamp.dll not found')()\n";
    size_t boot_len = 0;
    unsigned char *boot_bc = compile_stripped(L, boot_src, strlen(boot_src), &boot_len);
    if (!boot_bc) { fprintf(stderr, "failed compiling boot stub\n"); return 1; }
    FILE *cs = fopen(argv[4], "wb");
    if (!cs) { fprintf(stderr, "cannot open %s\n", argv[4]); return 1; }
    fprintf(cs, "namespace Zamp {\n\tpublic static class BootStub {\n\t\tpublic static readonly byte[] Luac = {\n");
    for (size_t i = 0; i < boot_len; i++) {
        if ((i % 16) == 0) fprintf(cs, "\t\t\t");
        fprintf(cs, "0x%02X%s", boot_bc[i], (i + 1 < boot_len) ? ", " : "");
        if ((i % 16) == 15 || i + 1 == boot_len) fprintf(cs, "\n");
    }
    fprintf(cs, "\t\t};\n\t}\n}\n");
    fclose(cs);
    free(boot_bc);
    printf("  compiled %-16s -> %5u bytes (binary .luac stub)\n", "zamp.luac", (unsigned)boot_len);

    f_close(L);
    FreeLibrary(hLua);
    return 0;
}
