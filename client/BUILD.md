# Building ZAMP Client (`zamp.exe` + `zamp.dll`)

English | [Русский](BUILD-ru.md)

## Requirements
- **Visual Studio 2022** with C++ desktop development (`vcvars32.bat`, x86 `cl.exe`).
- **.NET Framework 4.x** (`C:\Windows\Microsoft.NET\Framework\v4.0.30319\csc.exe`, preinstalled on Windows).
- Game's **`lua51.dll`** in the parent game directory (`<game_root>\lua51.dll`) - used to emit LuaJIT 2.1 stripped bytecode compatible with MoonLoader.

## Build (single command)
From the repository root:
```powershell
powershell -ExecutionPolicy Bypass -File .\client\build.ps1
```

### What `build.ps1` does
1. Compiles `client\compile_bc.c` -> `client\compile_bc.exe` (x86).
2. Runs `compile_bc.exe` against `<game_root>\lua51.dll`:
   - compiles `game\moonloader\zamp.lua` and `game\moonloader\zamp\*.lua` into stripped LuaJIT 2.1 bytecode;
   - encrypts each module into `client\zamp_blobs.h`;
   - compiles the bootstrap loader into `launcher\BootStub.cs`.
3. Compiles `client\zamp_dll.c` (`/O2 /MT /LD`, x86) -> `<game_root>\zamp.dll`.
4. Compiles `launcher\*.cs` via `csc.exe` -> `<game_root>\zamp.exe`.

To rebuild only `zamp.dll` without rebuilding `zamp.exe`:
```powershell
powershell -ExecutionPolicy Bypass -File .\client\build.ps1 -SkipLauncher
```