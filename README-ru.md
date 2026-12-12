# ZAMP Client

[English](README.md) | Русский

Кооперативный мультиплеер-клиент для Zombie Andreas (проверялось на билде 81.9e).
Репозиторий сервера: https://github.com/barringhton/zamp-server

Сделано ради интереса и выложено как есть: баги и краши присутствуют.

## Структура
- `game/moonloader/` - клиентская логика на LuaJIT / MoonLoader (`zamp.lua` и `zamp/*.lua`)
- `client/` - нативная C DLL (`zamp_dll.c`), компилятор байткода LuaJIT (`compile_bc.c`), скрипт сборки (`build.ps1`, [BUILD-ru.md](client/BUILD-ru.md))
- `launcher/` - лаунчер для Windows (`zamp.exe` на C#): подключение, переключение карт, патчинг SCM, выбор GPU
- `data/peds.ide` - изменённый `peds.ide` с расширенными моделями педов для синхронизации
- `data/script/main.scm` - собранный `main.scm` с хуками ZAMP (билд 81.9e)
- `scm/` - изменённые `.txt` исходники Sanny Builder для пересборки `data/script/main.scm`

## Сборка
Подробности в [client/BUILD-ru.md](client/BUILD-ru.md). Быстрая сборка из корня репозитория:

```powershell
powershell -ExecutionPolicy Bypass -File .\client\build.ps1
```

Результат (`zamp.dll` и `zamp.exe`) собирается в родительскую папку игры.

## Авторы оригинального мода
Zombie Andreas: https://github.com/BloodTiger/zombie-andreas