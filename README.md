# ZAMP Client

English | [Русский](README-ru.md)

Cooperative multiplayer client for Zombie Andreas (tested on build 81.9e).
Server repository: https://github.com/barringhton/zamp-server

Built as a personal experiment and shared as-is: bugs and crashes exist.

## Structure
- `game/moonloader/` - LuaJIT / MoonLoader client logic (`zamp.lua` and `zamp/*.lua`)
- `client/` - Native C DLL (`zamp_dll.c`), stripped/encrypted LuaJIT bytecode compiler (`compile_bc.c`), build script (`build.ps1`, [BUILD.md](client/BUILD.md))
- `launcher/` - Windows launcher (`zamp.exe` in C#): server connect, map switcher, SCM patcher, GPU selector
- `data/peds.ide` - Modified `peds.ide` with extended ped models for multiplayer sync
- `data/script/main.scm` - Compiled `main.scm` with ZAMP hooks (build 81.9e)
- `scm/` - Modified Sanny Builder `.txt` source files used to build `data/script/main.scm`

## Build
See [client/BUILD.md](client/BUILD.md). Quick build from repo root:

```powershell
powershell -ExecutionPolicy Bypass -File .\client\build.ps1
```

Outputs `zamp.dll` and `zamp.exe` to the parent game directory.

## Credits
Original Zombie Andreas mod: https://github.com/BloodTiger/zombie-andreas