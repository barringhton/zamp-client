# Сборка клиента ZAMP (`zamp.exe` + `zamp.dll`)

[English](BUILD.md) | Русский

## Требования
- **Visual Studio 2022** с компонентом *Разработка классических приложений на C++* (`vcvars32.bat`, x86 `cl.exe`).
- **.NET Framework 4.x** (`C:\Windows\Microsoft.NET\Framework\v4.0.30319\csc.exe` - есть в Windows по умолчанию).
- Родная **`lua51.dll`** в корне игры (`<game_root>\lua51.dll`) - нужна для компиляции stripped-байткода LuaJIT 2.1, совместимого с MoonLoader.

## Как собрать (одной командой)
Из корня репозитория:
```powershell
powershell -ExecutionPolicy Bypass -File .\client\build.ps1
```

### Что делает `build.ps1`
1. Компилирует `client\compile_bc.c` -> `client\compile_bc.exe` (x86).
2. Запускает `compile_bc.exe` с `<game_root>\lua51.dll`:
   - компилирует `game\moonloader\zamp.lua` и `game\moonloader\zamp\*.lua` в stripped-байткод LuaJIT 2.1;
   - шифрует каждый модуль и генерирует `client\zamp_blobs.h`;
   - компилирует загрузчик `zamp.luac` в `launcher\BootStub.cs`.
3. Компилирует `client\zamp_dll.c` (`/O2 /MT /LD`, x86) -> `<game_root>\zamp.dll`.
4. Компилирует `launcher\*.cs` через `csc.exe` -> `<game_root>\zamp.exe`.

Пересборка только `zamp.dll` без лаунчера:
```powershell
powershell -ExecutionPolicy Bypass -File .\client\build.ps1 -SkipLauncher
```