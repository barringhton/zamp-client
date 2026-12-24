# Building the ZAMP client

English | [Русский](BUILD-ru.md)

Use Windows, Visual Studio 2022 with the x86 C++ toolchain, .NET Framework 4.x and a local Zombie Andreas Complete Final 81.9e installation. Put the repository in a subdirectory of the game so that `..\lua51.dll` points to the game's LuaJIT library.

## Build and package

From the repository root, run

```powershell
powershell -ExecutionPolicy Bypass -File .\client\build.ps1 -OutputDir .\dist\client -Package
```

The build produces `dist/zamp-client.zip` with `zamp.exe`, `zamp.dll`, `data/peds.ide` and `data/script/main.scm`. Without `-OutputDir` it writes the executable and DLL to the game directory. Close the game first. Use `-SkipLauncher` without `-Package` to rebuild only the DLL.

The build generates `client/zamp_blobs.h` and `launcher/BootStub.cs` from the Lua sources. To redraw the embedded ZA icon, run `powershell -ExecutionPolicy Bypass -File .\tools\build_icon.ps1` before building.

## Native script changes

Ordinary builds use the included `launcher/NativeScript.cs`. If you change `scm/Session.txt`, place the compatible 81.9e source tree under `zombie-andreas-main/zombie-andreas-main`. Use Python 3.10+ and the ZA edition of Sanny Builder 3.

```powershell
python tools/build_scm.py build --compiler ".\sb3\ZA Sanny Builder 3\sanny.exe"
```

The tool applies the files in `scm/systems` to a staging copy, then exports the network code and checks the mission table against `data/script/main.scm`. Rebuild the client afterwards. Keep the release base intact. The launcher applies the network session changes when the game starts and restores the base on exit.
