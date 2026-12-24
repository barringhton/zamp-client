# Сборка клиента ZAMP

[English](BUILD.md) | Русский

Нужны Windows, Visual Studio 2022 с инструментами C++ для x86, .NET Framework 4.x и Zombie Andreas Complete Final 81.9e. Поместите репозиторий в отдельный каталог внутри игры. Файл `..\lua51.dll` должен указывать на библиотеку LuaJIT из этой установки.

## Сборка и упаковка

Из корня репозитория выполните

```powershell
powershell -ExecutionPolicy Bypass -File .\client\build.ps1 -OutputDir .\dist\client -Package
```

В архив `dist/zamp-client.zip` войдут `zamp.exe`, `zamp.dll`, `data/peds.ide` и `data/script/main.scm`. Без параметра `-OutputDir` сборка запишет EXE и DLL в родительский каталог игры. Предварительно закройте игру. Для сборки только DLL используйте `-SkipLauncher` без `-Package`.

Из исходников Lua автоматически создаются `client/zamp_blobs.h` и `launcher/BootStub.cs`. Для изменения иконки ZA перед сборкой выполните `powershell -ExecutionPolicy Bypass -File .\tools\build_icon.ps1`.

## Изменения в сценариях

Для обычной сборки достаточно готового `launcher/NativeScript.cs`. Если меняете `scm/Session.txt`, поместите исходники 81.9e в `zombie-andreas-main/zombie-andreas-main`. Понадобятся Python 3.10+ и версия Sanny Builder 3 для ZA.

```powershell
python tools/build_scm.py build --compiler ".\sb3\ZA Sanny Builder 3\sanny.exe"
```

Сборщик наложит файлы из `scm/systems` на рабочую копию, выделит код сетевого сеанса и сверит таблицу миссий с `data/script/main.scm`. Затем заново соберите клиент. Базовый сценарий в архиве должен оставаться исходным. Лаунчер применяет сетевые изменения при запуске игры и восстанавливает базовую версию после выхода.
