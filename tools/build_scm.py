"""Build the native ZAMP additions using the source and Sanny supplied with ZA.

Run with Python 3 from the client source tree after setting up Sanny Builder.
No stock SCM, executable or game data is embedded in the launcher. New code
is placed after all existing MAIN labels. That keeps the globals and all
script offsets that ZA's plugins and the network layer depend on stable.
"""
from pathlib import Path
import argparse
import base64
import shutil
import struct
import subprocess
import textwrap

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / 'zombie-andreas-main' / 'zombie-andreas-main'
STAGE = ROOT / 'backup' / 'scm-build'
BASE = ROOT / 'data' / 'script' / 'main.scm'
if not BASE.is_file():
    BASE = ROOT / 'sb3' / 'main_819e_zamp.scm'
NATIVE = ROOT / 'scm' / 'Session.txt'
INSERT = 0x4A766D
RESERVE = 8192
SIZE = 7968232


def stage():
    shutil.copytree(SRC, STAGE, dirs_exist_ok=True,
                    ignore=shutil.ignore_patterns('*.scm', '*.7z'))
    # The standalone client repo carries ZAMP's edits to the ZA source tree.
    # The combined development workspace already has them under SRC.
    overrides = ROOT / 'scm' / 'systems'
    if overrides.is_dir():
        shutil.copytree(overrides, STAGE / 'systems', dirs_exist_ok=True)
    shutil.copyfile(NATIVE, STAGE / 'Session.txt')
    # The inserted labels take no space. Anchor all continuations in
    # source and let Sanny resolve their addresses, including the jumps
    # back from the new subroutines into the original script.
    def insert(file, number, expected, code, after=False):
        path = STAGE / file
        lines = path.read_bytes().decode('cp1251', 'surrogateescape').split('\n')
        line = number - 1
        if expected not in lines[line]:
            raise ValueError(f'Unrecognized {file}:{number} (expected {expected})')
        lines.insert(line + int(after), code + '\r')
        path.write_bytes('\n'.join(lines).encode('cp1251', 'surrogateescape'))

    insert('main.txt', 8377, 'storylineold/missions/1 ', '{$INCLUDE Session.txt}')
    menu = 'systems/Select Gamemode Menu.txt'
    # Saved War factions skip only the now-absent panel cleanup.
    insert(menu, 10861, '$RANDOM_MODE_MODEL = 285', ':ZMP_SWAT')
    insert(menu, 10833, '$RANDOM_MODE_MODEL = 128', ':ZMP_FARMERS')
    insert(menu, 10804, '$RANDOM_MODE_MODEL = 133', ':ZMP_BANDITS')
    insert(menu, 10784, '$RANDOM_MODE_MODEL = 287', ':ZMP_ARMY')
    # Reuse the stock Hold branches, including each map's object group
    # and its III/VC flag. Base zero is a valid location, not "random".
    bases = [4457, 4337, 4367, 4397, 4427, 4492, 4522, 4552, 4582, 4612, 4642, 4672,
             4818, 4851, 4884, 4917, 4950, 4983, 5016, 5049, 5082, 5115, 5148, 5181]
    for i, line in sorted(enumerate(bases), key=lambda item: -item[1]):
        insert(menu, line, '$MAP_SELECTED = 1', f':ZMP_BASE_{i}')
    branches = [f'if\nZMP_CONTINUE == {i}\nthen\njump @ZMP_BASE_{i}\nend\n'
                for i in range(len(bases))]
    (STAGE / 'HoldBases.txt').write_text(''.join(branches)+'jump @ZMP_BASE_0\n', encoding='ascii')
    insert(menu, 2864, '$FPS_COUNTER_ENABLED = 0', ':ZMP_SHOWROOM')
    insert(menu, 95, 'GAMEMODE_AUTOSELECT = 1', ':ZMP_MODE_NUMBER', True)
    editor = 'systems/Custom Character Select.txt'
    insert(editor, 3312, 'if and', ':ZMP_NAME_CHECK')
    insert(editor, 3161, 'if', ':ZMP_PAD_NAME')
    game = 'systems/gamemode_survival/'
    insert(game + 'Gamemode Survival.txt', 2650, 'if and', ':ZMP_SKIP_FLYOVER')
    insert(game + 'Gamemode Survival.txt', 2643, 'if and', ':ZMP_AFTER_PROLOGUE')
    insert(game + 'Gamemode Survival.txt', 779, '0EC8:', ':ZMP_RANDOM_SPAWN', True)
    insert('systems/gamemode_survival/Gamemode Survival Start Text.txt', 31, '$PHRASES_OFF_FLAG = 1', ':ZMP_DATED')
    insert('systems/survivors/Random Survivors.txt', 10483, 'if and', ':ZMP_COMPANION_OPEN')
    insert('systems/survivors/Random Survivors.txt', 320, '$TEMP_XP =', ':ZMP_RECRUIT_XP', True)
    insert('systems/survivors/Random Survivors Versus.txt', 1408, 'if', ':ZMP_VRS_LIFE_CHECK')
    insert('systems/gamemode_versus/Gamemode Versus.txt', 280, '0209: 10@', ':ZMP_VERSUS_SETUP')
    insert('systems/car/Car Saving Menu.txt', 121, 'if and', ':ZMP_CARS_OPEN')
    inv = 'systems/player/Player Inventory.txt'
    insert(inv, 3769, 'if and', ':ZMP_FM_NORMAL')
    insert(inv, 3742, 'INV234', ':ZMP_FM_CONTINUE')
    insert(inv, 635, 'if and', ':ZMP_AFTER_FOOD')
    insert(inv, 601, 'if and', ':ZMP_FOOD_IN_CAR')
    insert(inv, 586, 'if and', ':ZMP_FOOD_CHECK_CAR')
    insert(inv, 531, 'if', ':ZMP_FOOD_ON_FOOT')
    insert(inv, 483, 'if', ':ZMP_AFTER_PACK')
    radio = game + 'Salvation.txt'
    insert(radio, 1511, 'if', ':ZMP_CHECK_DEADLINE')
    insert(radio, 1260, '$PHRASES_OFF_FLAG = 0', ':ZMP_HORDE')
    insert(radio, 1092, 'Audiostream.Loop', ':ZMP_PLAY_DISPATCH')
    insert(radio, 950, 'if', ':ZMP_RESCUE_BEGIN')


def compile_source(exe):
    target = STAGE / 'main.scm'
    if target.is_file():
        target.unlink()
    subprocess.run([exe, r'\sa', r'\nosplash', r'\compile',
                    STAGE / 'main.txt', target], cwd=exe.parent, check=True,
                   creationflags=subprocess.CREATE_NO_WINDOW, timeout=180)
    if not target.is_file():
        raise FileNotFoundError('Sanny did not produce main.scm')


def export():
    old, new = BASE.read_bytes(), (STAGE / 'main.scm').read_bytes()
    if len(old) != SIZE or struct.unpack_from('<I', old, 0x10A50)[0] != INSERT:
        raise ValueError('Expected the ZA 81.9e multiplayer base')
    length = len(new) - len(old)
    if not 0 < length <= RESERVE:
        raise ValueError(f'Unexpected code length {length}')
    for offset in [0x10A50, *range(0x10A60, 0x10C2C, 4)]:
        a, b = [struct.unpack_from('<I', data, offset)[0] for data in (old, new)]
        if b - a != length:
            raise ValueError(f'Unexpected mission boundary at {offset:x}')
    # Sanny's fixed-width GXT keys have unspecified bytes after their NUL.
    # Check layout using the script symbol table and meaningful opcodes.
    tables = [struct.unpack_from('<I', b, len(b)-12)[0] for b in (old,new)]
    if tables[1]-tables[0] != length or new[tables[1]:-12] != old[tables[0]:-12]:
        raise ValueError('The SCM global variable table has changed')
    code = new[INSERT:INSERT + length]
    names = [l[6:] for l in NATIVE.read_text(encoding='utf-8').split('// Suppress')[0].splitlines()
             if l.startswith('jump @')]
    for i, name in enumerate(names):
        start = i * 7
        dest, = struct.unpack_from('<I', code, start + 3)
        if code[start:start+3] != b'\x02\x00\x01' or not INSERT <= dest < INSERT + length:
            raise ValueError('Invalid native entry ' + name)
    cs = ['// Generated from scm/Session.txt by tools/build_scm.py.',
          'namespace Zamp {', '    static class NativeScript {',
          f'        public const int Start=0x{INSERT:x}, Reserve={RESERVE};']
    cs += [f'        public const int {n}=Start+{i*7};' for i, n in enumerate(names)]
    cs += ['        public static readonly byte[] Code=System.Convert.FromBase64String(',
           '            ' + ' +\n            '.join('"' + s + '"' for s in
           textwrap.wrap(base64.b64encode(code).decode(), 96)) + ');', '    }', '}']
    (ROOT / 'launcher' / 'NativeScript.cs').write_text('\n'.join(cs) + '\n', encoding='utf8')
    print(f'Compiled {len(names)} ZAMP entries ({length}/{RESERVE} B)')


if __name__ == '__main__':
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('action', nargs='?', choices=['build', 'stage', 'export'], default='build')
    cli.add_argument('--compiler', type=Path, default=ROOT / 'sb3' / 'ZA Sanny Builder 3' / 'sanny.exe')
    args = cli.parse_args()
    if args.action != 'export':
        stage()
    if args.action == 'build':
        compile_source(args.compiler.resolve())
    if args.action != 'stage':
        export()
