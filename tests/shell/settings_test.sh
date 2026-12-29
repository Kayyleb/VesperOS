#!/bin/sh
# settings_test.sh
#
# Vesper Settings' files: its tiles, its command and its launcher entry.
#
# Author: Kayyleb
# Created: 2026-12-10
# License: GPL-3.0-or-later

set -eu

cd "$(dirname "$0")/../.."
work=$(mktemp -d /tmp/vesper-settings.XXXXXXXX)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
export TMPDIR="$work"

python3 -I -B - "$work" <<'PY'
import configparser
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import unittest

work = Path(sys.argv.pop())
package = Path('src/vesper-settings').resolve()
hook = Path('config/hooks/live/0420-vesper-settings.hook.chroot').resolve()
qml = Path('usr/share/vesper/settings/Main.qml')
launcher = Path('usr/bin/vesper-settings')
appearance = launcher.with_name('vesper-appearance')
file_search = qml.with_name('FileSearch.qml')
about = qml.with_name('About.qml')
updates = qml.with_name('Updates.qml')
own_page = qml.with_name('OwnPage.qml')
look_pages = [qml.with_name(name) for name in ('Appearance.qml', 'Look.qml', 'Dock.qml', 'PlasmaShell.qml',
                                                    'Choice.qml', 'Segments.qml', 'Words.qml')]
looks = Path('usr/lib/vesper/settings-looks')
vesper_switch = qml.with_name('VesperSwitch.qml')
desktop = Path('usr/share/applications/org.vesper.settings.qml.desktop')
qt = Path('usr/lib/x86_64-linux-gnu/qt6')
kcms = qt / 'plugins/plasma/kcms'
engine = qt / 'plugins/plasma5support/dataengine/plasma_engine_executable.so'
programs = ('qml6', 'kcmshell6', 'systemsettings', 'plasma-discover', 'flock', 'vesper-file-search', 'vesper-about',
            'vesper-security-updates')
modules = ('QtCore', 'QtQuick/Controls', 'QtQuick/Dialogs', 'QtQuick/Layouts', 'org/kde/kirigami',
           'org/kde/plasma/plasma5support', 'org/kde/plasma/workspace/dbus')

source = (package / qml).read_text()
# Parse the whole literal array so a malformed tile cannot quietly drop out of the test.
array = re.search(r'\bproperty\s+var\s+tiles\s*:\s*(\[.*?\])', source, re.S)
if not array:
    raise ValueError('Main.qml: missing tiles array')
literal = re.sub(r'([{,]\s*)(\w+)\s*:', r'\1"\2":', array[1])
tiles = json.loads(re.sub(r',\s*]', ']', literal))
page_ids = [tile['id'] for tile in tiles if tile['id'].startswith('kcm_')]


def tree(root):
    return {path.relative_to(root): (path.lstat().st_mode,
                                     hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else None)
            for path in root.rglob('*')}


class Settings(unittest.TestCase):
    def qml_block(self, declaration):
        # The shipped QML aligns each closing brace with its declaration.
        block = re.search(r'^(?P<indent>[ \t]*)' + declaration + r'\s*\{(.*?)^(?P=indent)\}',
                          re.sub(r'//[^\n]*', '', source), re.M | re.S)
        self.assertIsNotNone(block, f'missing QML block: {declaration}')
        return block[2]

    def test_tile_model_and_commands(self):
        self.assertTrue(page_ids, 'empty settings page list')
        lines = [line.strip() for line in array[1][1:-1].splitlines() if line.strip()]
        self.assertEqual(len(lines), len(tiles), 'keep each tile on one line')
        for line in lines:
            self.assertRegex(line, r'^\{[^{}]*\},?$', 'keep each tile on one line')
        for tile in tiles:
            for key in ('id', 'name', 'icon', 'keywords'):
                self.assertIsInstance(tile.get(key), str, tile)
                self.assertTrue(tile[key].strip(), tile)
            self.assertRegex(tile['id'], r'^(?:kcm_[a-z0-9_-]+|all|updates|appearance|dock|filesearch|about)$')
        for key in ('id', 'name'):
            values = [tile[key] for tile in tiles]
            self.assertCountEqual(values, set(values), f'duplicate tile {key}')
        ids = {tile['id'] for tile in tiles}
        self.assertFalse({'all', 'updates', 'appearance', 'dock', 'filesearch', 'about'} - ids, 'missing required tile')

        def function(name):
            match = re.search(r'\bfunction\s+' + name + r'\s*\(\s*id\s*\)\s*\{([^{}]*)\}', source)
            self.assertIsNotNone(match, f'missing {name}(id)')
            return re.sub(r'//[^\n]*', '', match[1]).strip()

        command = function('command')
        branch = r'if\s*\(\s*id\s*===\s*"([^"]+)"\s*\)\s*return\s+"([^"]+)"\s*;\s*'
        self.assertCountEqual(re.findall(branch, command),
                              [('all', 'systemsettings'), ('discover', 'plasma-discover --mode update')])
        self.assertRegex(command, '^' + '(?:' + branch + '){2}' + r'return\s+"kcmshell6 "\s*\+\s*id\s*;?$')
        self.assertRegex(function('open'),
                         r'^if\s*\(\s*id\s*===\s*"updates"\s*&&\s*!has\("securityupdates"\)\s*\)\s*id\s*=\s*"discover"\s*;\s*'
                         r'if\s*\(\s*id\s+in\s+ownPages\s*\)\s*return\s+showOwn\(\s*ownPages\[id\]\s*\)\s*;\s*'
                         r'opened\+\+;\s*'
                         r'launcher\.connectSource\(\s*command\(\s*id\s*\)\s*\+\s*" >/dev/null 2>&1 & '
                         r'sleep 3; kill -0 \$! 2>/dev/null \|\| wait \$! # " \+ opened \+ " " \+ id\);$')

    # Two words of letters reach the shell, nothing else; closing the window doesn't stop it halfway.
    def test_look_command(self):
        look = re.sub(r'//[^\n]*', '', (package / look_pages[1]).read_text())
        self.assertRegex(look, r'function choose\(kind, value\) \{\s*if \(!/\^\[a-z\]\+\$/\.test\(value\)\)\s*return;')
        self.assertRegex(look, r'changer\.connectSource\("timeout 30 vesper-appearance" \+ \(settingMode \? " --mode " \+ settingMode : ""\)\s*'
                               r'\+ \(settingAccent \? " --accent " \+ settingAccent : ""\) \+ " >/dev/null 2>&1 & wait \$! # " \+ asked\);')
        self.assertEqual(len(re.findall(r'\bconnectSource\(', look)), 1)
        # What is asked for comes from choose() alone, and what is being set from that.
        self.assertCountEqual(re.findall(r'\b(?:wantedMode|wantedAccent|settingMode|settingAccent) = ([^;]*);', look),
                              ['value', 'value', 'shownMode', 'wantedMode', 'wantedAccent', '""', '""', '""', '""', '""'])

    # The page's own commands: a fixed one. A picture's path goes over D-Bus.
    def test_appearance_commands(self):
        text = re.sub(r'(?<!:)//[^\n]*', '', (package / look_pages[0]).read_text())
        self.assertEqual(re.findall(r'\bconnectSource\((.*)\);', text), ['"timeout 10 " + command + " # " + asked'])
        self.assertIn('readonly property string program: "/' + str(looks) + '"', text)
        self.assertEqual(re.findall(r'\bcommand\b(?:: | = )(.*?) *$', text, re.M), ['program'])

    def test_keyboard(self):
        field = self.qml_block(r'Kirigami\.SearchField')
        self.assertRegex(field, r'(?m)^\s*autoAccept:\s*false\s*;?\s*$')
        self.assertNotRegex(field, r'\bonAccepted\s*:')
        delegate = self.qml_block(r'delegate:\s*QQC2\.ItemDelegate')
        functions = []
        for key in ('Return', 'Enter'):
            binding = rf'(?m)^\s*Keys\.on{key}Pressed:\s*'
            handler = re.search(binding + r'page\.(\w+)\(\s*\)\s*;?\s*$', field)
            self.assertIsNotNone(handler, f'SearchField lacks {key} activation')
            functions.append(handler[1])
            self.assertRegex(delegate, binding + r'root\.open\(\s*tileId\s*\)\s*;?\s*$')
        self.assertEqual(*functions)
        first = self.qml_block(r'function\s+' + functions[0] + r'\(\s*\)')
        self.assertRegex(first, r'root\.open\(\s*visibleTiles\.get\(\s*0\s*\)\.tileId\s*\)')

    def test_search(self):
        body = self.qml_block(r'function\s+squash\(\s*text\s*\)')
        rule = re.fullmatch(r'\s*return\s+text\.toLowerCase\(\)\.replace\(/([^/]+)/g,\s*""\);?\s*', body)
        self.assertIsNotNone(rule, 'expected lowercase and global substitution in squash()')
        self.assertEqual(rule[1], '[^a-z0-9]+')

        def squash(text):
            return re.sub(rule[1], '', text.lower())

        refill = self.qml_block(r'function\s+refill\(\s*\)')
        self.assertRegex(refill, r'\bq\s*=\s*squash\(search\.text\)')
        self.assertRegex(refill, r'squash\(t\.name\)\.includes\(q\)\s*\|\|\s*squash\(t\.keywords\)\.includes\(q\)')
        for query, expected in [('wifi', 'kcm_networkmanagement'), ('Wi-Fi', 'kcm_networkmanagement'),
                                ('volume', 'kcm_pulseaudio'), ('dark mode', 'appearance'), ('Wallpaper', 'appearance'), ('icon size', 'dock'), ('taskbar', 'dock'),
                                ('date time', 'kcm_clock'), ('battery', 'kcm_powerdevilprofilesconfig'),
                                ('browser', 'kcm_componentchooser'), ('file search', 'filesearch'),
                                ('indexing', 'filesearch'), ('version', 'about'), ('memory', 'about'),
                                ('security', 'updates'), ('zzzz', None)]:
            with self.subTest(query=query):
                q = squash(query)
                first = next((t['id'] for t in tiles if q in squash(t['name']) or q in squash(t['keywords'])), None)
                self.assertEqual(first, expected)

    def test_kcm_packages(self):
        names = subprocess.check_output(['sh', 'tools/build/image-packages.sh'], text=True).split()
        for package in ('bluedevil', 'kscreen', 'powerdevil', 'kinfocenter'):
            self.assertIn(package, names)

    def test_entry_points(self):
        entry = configparser.ConfigParser(interpolation=None)
        entry.optionxform = str
        entry.read(package / desktop)
        for key, value in [('Name', 'Settings'), ('Exec', 'vesper-settings'), ('Type', 'Application')]:
            self.assertEqual(entry['Desktop Entry'][key], value)

    def test_installed_pages(self):
        # The command tells the window what is there, in the folders where kcmshell6 looks.
        root = work / 'installed root'
        stub = work / 'args/qml6'
        stub.parent.mkdir()
        stub.write_text('#!/bin/sh\nprintf "%s\\n" "$@"\n')
        stub.chmod(0o755)
        env = dict(os.environ, VESPER_ROOT=str(root), PATH=str(stub.parent) + os.pathsep + os.environ['PATH'])
        env.pop('VESPER_QML', None)

        def run(*args):
            return subprocess.run(['sh', str(package / launcher), *args], cwd=work, env=env, text=True,
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=True).stdout.splitlines()

        def add(path, mode=0o644):
            (root / path).parent.mkdir(parents=True, exist_ok=True)
            (root / path).touch()
            (root / path).chmod(mode)

        window = '/' + str(qml)
        # No page anywhere: the window isn't told, and shows every tile.
        self.assertEqual(run('--option'), ['--apptype', 'widget', window, '--option'])
        add(kcms / 'kcm_about-distro.so')
        add(kcms / 'systemsettings/kcm_colors.so')
        add(kcms / 'systemsettings_qwidgets/kcm_clock.so')
        add(kcms / 'elsewhere/kcm_mouse.so')
        add(kcms / 'systemsettings/other.so')
        self.assertEqual(run('--option'), ['--apptype', 'widget', window, '--option', '--', '--installed',
                                           'kcm_about-distro', 'kcm_colors', 'kcm_clock', 'appearance', 'dock', 'about'])
        add('usr/bin/vesper-file-search')
        self.assertNotIn('filesearch', run())
        add('usr/bin/vesper-file-search', 0o755)
        add('usr/bin/vesper-security-updates', 0o755)
        self.assertEqual(run()[-3:], ['securityupdates', 'updates', 'filesearch'])
        (root / 'usr/bin/vesper-security-updates').unlink()
        add('usr/bin/plasma-discover', 0o755)
        add('usr/bin/systemsettings', 0o755)
        self.assertEqual(run()[-4:], ['discover', 'updates', 'filesearch', 'all'])
        add('usr/bin/vesper-security-updates', 0o755)
        self.assertEqual(run()[-5:], ['discover', 'securityupdates', 'updates', 'filesearch', 'all'])

    def test_only_installed_tiles(self):
        shown = re.search(r'shownTiles: tiles\.filter\((.*?)\)\n', source, re.S)
        self.assertIsNotNone(shown)
        self.assertIn('for (const t of root.shownTiles)', self.qml_block(r'function\s+refill\(\s*\)'))
        self.assertNotIn('of root.tiles', source)

    def test_app_id(self):
        # qml6 builds the Wayland app id from the organization domain, reversed, plus its own
        # name ("qml"); the desktop file must carry that name for KWin's icon and the dock.
        # Comments don't count: a commented-out line must not pass for the real one.
        text = re.sub(r'//[^\n]*', '', (package / qml).read_text())
        root = text[text.index('Kirigami.ApplicationWindow {'):]
        domains = re.findall(r'Qt\.application\.domain = "([a-z0-9.-]+)";', text)
        self.assertEqual(len(domains), 1, 'Main.qml must set Qt.application.domain once')
        app_id = '.'.join(reversed(domains[0].split('.'))) + '.qml'
        self.assertEqual(desktop.name, app_id + '.desktop')
        self.assertTrue((package / desktop).is_file())
        # The window stays hidden until the domain is set (Qt reads it on first show).
        self.assertRegex(root, r'\n    visible: false\n')
        completed = root[root.index('    Component.onCompleted: {'):]
        self.assertLess(completed.index('Qt.application.domain'), completed.index('root.visible = true'))
        entry = configparser.ConfigParser(interpolation=None)
        entry.optionxform = str
        entry.read(package / desktop)
        self.assertNotIn('StartupWMClass', entry['Desktop Entry'])
        # KWin's title bar and the dock take the icon from this entry.
        self.assertEqual(entry['Desktop Entry']['Icon'], 'preferences-system')
        for key in ('NoDisplay', 'Hidden', 'OnlyShowIn', 'NotShowIn'):
            self.assertNotIn(key, entry['Desktop Entry'])

    def test_build_hook(self):
        root = work / 'image root'
        for path in (qml, *look_pages, looks, file_search, updates, about, own_page, vesper_switch, launcher, appearance, desktop):
            (root / path.parent).mkdir(parents=True, exist_ok=True)
            shutil.copy2(package / path, root / path)

        def touch(path):
            (root / path.parent).mkdir(parents=True, exist_ok=True)
            (root / path).touch()

        plugins = []
        for i, ident in enumerate(page_ids):
            directory = ('systemsettings', 'systemsettings_qwidgets')[i % 2]
            path = kcms / directory / (ident + '.so')
            touch(path)
            plugins.append(path)
        baloo = kcms / 'systemsettings/kcm_baloofile.so'
        distro = kcms / 'kcm_about-distro.so'
        touch(baloo)
        touch(distro)
        behind_buttons = [kcms / 'systemsettings' / (name + '.so') for name in ('kcm_colors', 'kcm_wallpaper')]
        for path in behind_buttons:
            touch(path)
        binaries = [Path('usr/bin') / name for name in programs]
        for path in binaries:
            touch(path)
            (root / path).chmod(0o755)
        imports = [qt / 'qml' / name for name in modules]
        for path in imports:
            (root / path).mkdir(parents=True)
        touch(engine)

        stub = work / 'bin/qml6'
        stub.parent.mkdir()
        called = work / 'qml6-called'
        stub.write_text('#!/bin/sh\n: > "$QML_CALLED"\nexit 1\n')
        stub.chmod(0o755)
        env = dict(os.environ, VESPER_ROOT=str(root), QML_CALLED=str(called),
                   PATH=str(stub.parent) + os.pathsep + os.environ['PATH'])

        def run_hook(problem=None):
            before = tree(root)
            result = subprocess.run(['sh', str(hook)], cwd=work, env=env,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            self.assertFalse(called.exists(), 'hook ran qml6 with VESPER_ROOT set')
            self.assertEqual(before, tree(root), 'hook changed the image tree')
            if problem is None:
                self.assertEqual(result.returncode, 0, result.stdout)
                self.assertRegex(result.stdout, rf'\b{len(page_ids)} settings pages found\b')
            else:
                self.assertNotEqual(result.returncode, 0, f'hook accepted {problem!r}: {result.stdout}')
                self.assertIn(problem, result.stdout)

        run_hook()
        misplaced = root / kcms / 'elsewhere' / plugins[0].name
        misplaced.parent.mkdir()
        (root / plugins[0]).rename(misplaced)
        run_hook(plugins[0].name)
        misplaced.rename(root / plugins[0])

        # Put the id on its own line, leaving the tile valid QML.
        split, count = re.subn(r'\{ (id: "' + re.escape(page_ids[0]) + r'",) ', r'{\n            \1\n            ', source)
        self.assertEqual(count, 1)
        (root / qml).write_text(split)
        run_hook('keep each tile on one line')
        (root / qml).write_text(source)

        for path in [plugins[0], *binaries, *imports, engine, qml, file_search, updates, about, own_page,
                     vesper_switch, launcher, appearance, baloo, distro, desktop, *behind_buttons, *look_pages, looks]:
            with self.subTest(missing=str(path)):
                (root / path).rename(work / 'removed')
                try:
                    run_hook(str(path.relative_to(qt / 'qml')) if path in imports else path.name)
                finally:
                    (work / 'removed').rename(root / path)

        # Both halves of the space case are installed. Only validation of the entire ID can reject it.
        for bad_id in (page_ids[0] + ' ' + page_ids[1], 'kcm_MixedCase', 'wrong_prefix'):
            with self.subTest(invalid_id=bad_id):
                # An installed file with a malformed name must not mask a missing syntax check.
                touch(kcms / 'systemsettings' / (bad_id + '.so'))
                changed, count = re.subn(r'\bid:\s*"' + re.escape(page_ids[0]) + '"',
                                         f'id: "{bad_id}"', source)
                self.assertEqual(count, 1)
                (root / qml).write_text(changed)
                run_hook(bad_id)

        for special in ('updates', 'all', 'appearance', 'dock', 'filesearch', 'about'):
            with self.subTest(missing_tile=special):
                changed, count = re.subn(r'^\s*\{ id: "' + special + r'".*?\},?\s*$', '', source, flags=re.M)
                self.assertEqual(count, 1)
                (root / qml).write_text(changed)
                run_hook(special)

    def test_looks(self):
        # What the Appearance page can offer, from Vesper's real color schemes and made-up wallpapers.
        root = work / 'looks root'
        schemes = root / 'usr/share/color-schemes'
        shutil.copytree('src/vesper-theme/usr/share/color-schemes', schemes)
        home = work / 'looks home'
        fake = work / 'looks bin/kreadconfig6'
        fake.parent.mkdir()
        fake.write_text('#!/bin/sh\n[ "$*" = "--file kdeglobals --group General --key ColorScheme" ] && echo "$SCHEME"\n')
        fake.chmod(0o755)

        def ask(scheme='VesperLightNeutral'):
            env = dict(os.environ, VESPER_ROOT=str(root), HOME=str(home), SCHEME=scheme,
                       PATH=str(fake.parent) + os.pathsep + os.environ['PATH'])
            env.pop('XDG_DATA_HOME', None)
            done = subprocess.run([sys.executable, '-I', str(package / looks)], env=env, capture_output=True, text=True, check=True, timeout=20)
            self.assertEqual(done.stderr, '')
            return json.loads(done.stdout)

        def picture(path):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
            return str(path)

        # The colors are the design's, in its order. An accent with only one of its two schemes isn't offered.
        tokens = json.loads(Path('design/tokens.json').read_text())
        (schemes / 'VesperLightHalf.colors').write_text((schemes / 'VesperLightSage.colors').read_text())
        said = ask()
        self.assertEqual([a['id'] for a in said['accents']], ['neutral', 'sage', 'amber', 'rose', 'blue'])
        for one in said['accents']:
            for mode in ('light', 'dark'):
                self.assertEqual(one[mode], tokens['modes'][mode]['accent'][one['id']].lower())
        shutil.copy2(schemes / 'VesperLightSage.colors', schemes / 'VesperLightAcid.colors')
        shutil.copy2(schemes / 'VesperDarkSage.colors', schemes / 'VesperDarkAcid.colors')
        for mode in ('Light', 'Dark'):  # a name for a shell to trip over
            shutil.copy2(schemes / 'VesperLightSage.colors', schemes / f'Vesper{mode}$(date).colors')
        (schemes / 'VesperLightTorn.colors').write_text('no section\n')
        shutil.copy2(schemes / 'VesperDarkSage.colors', schemes / 'VesperDarkTorn.colors')
        self.assertEqual([a['id'] for a in ask()['accents']], ['neutral', 'sage', 'amber', 'rose', 'blue', 'acid'])
        for scheme, accent in [('VesperDarkSage', 'sage'), ('BreezeDark', ''), ('Vesper', ''), ('', '')]:
            self.assertEqual(ask(scheme)['accent'], accent, scheme)

        # Wallpapers: none, then folders with pictures in sizes, single files, and what isn't one.
        self.assertEqual(said['wallpapers'], [])
        shared, own = root / 'usr/share/wallpapers', home / '.local/share/wallpapers'
        for size in ('320x200', '3840x2160', '1440x900', 'preview'):
            picture(shared / f'Vesper/contents/images/{size}.png')
            picture(shared / f'Vesper/contents/images_dark/{size}.png')
        (shared / 'Vesper/metadata.json').write_text('{"KPlugin": {"Authors": [{"Name": "Somebody"}], "Name": "Vesper"}}')
        (shared / 'Vesper/contents/images/1000x625.txt').touch()
        picture(shared / 'lake/contents/images/400x300.jpg')
        (shared / 'lake/metadata.json').write_text('{"KPlugin": {"Name": "A \\"Lake\\" \u00e9"}}')
        picture(shared / 'broken/contents/images/1920x1080.webp')
        (shared / 'broken/metadata.json').write_text('{')
        picture(shared / 'deep/contents/images/1920x1080.webp')
        (shared / 'deep/metadata.json').write_text('[' * 200000)
        picture(shared / 'pipe/contents/images/1920x1080.webp')
        os.mkfifo(shared / 'pipe/metadata.json')
        (shared / 'empty/contents/images').mkdir(parents=True)
        (shared / 'readme.txt').touch()
        single = picture(own / 'My #1.JPG')
        found = {w['name']: w for w in ask()['wallpapers']}
        self.assertEqual(list(found), ['Vesper', 'A "Lake" \u00e9', 'broken', 'deep', 'My #1', 'pipe'])
        env_home = work / 'data home'
        self.assertEqual(json.loads(subprocess.run([sys.executable, '-I', str(package / looks)], capture_output=True, text=True, check=True, env=dict(
            os.environ, VESPER_ROOT=str(env_home), HOME=str(env_home), XDG_DATA_HOME=str(home / '.local/share'))).stdout)['wallpapers'][0]['name'], 'My #1')
        # Not named after its size: as good as wide enough, and the smallest that is.
        self.assertEqual(found['Vesper'], {'image': str(shared / 'Vesper'), 'name': 'Vesper',
                                           'light': str(shared / 'Vesper/contents/images/preview.png'),
                                           'dark': str(shared / 'Vesper/contents/images_dark/preview.png')})
        for folder in ('images', 'images_dark'):
            (shared / f'Vesper/contents/{folder}/preview.png').unlink()
        vesper = ask()['wallpapers'][0]
        self.assertEqual(vesper['light'], str(shared / 'Vesper/contents/images/1440x900.png'))
        self.assertEqual(vesper['dark'], str(shared / 'Vesper/contents/images_dark/1440x900.png'))
        lake = found['A "Lake" \u00e9']  # only a small one, and none for dark mode
        self.assertEqual((lake['light'], lake['dark']), (str(shared / 'lake/contents/images/400x300.jpg'),) * 2)
        self.assertEqual(found['My #1'], {'image': single, 'name': 'My #1', 'light': single, 'dark': single})

    def test_offscreen_load(self):
        runtime = shutil.which('qml6') or shutil.which('qml')
        if not runtime:
            # CI's settings-qml job has Qt and sets this; elsewhere the load is optional.
            self.assertNotEqual(os.environ.get('VESPER_REQUIRE_QML_TESTS'), '1', 'qml6 and qml absent')
            self.skipTest('SKIP: offscreen Main.qml load (qml6 and qml absent)')
        # Quit only after Qt has instantiated the shipped window and run its completion handlers.
        wrapper = work / 'Offscreen.qml'
        for sibling in (package / qml.parent).glob('*.qml'):
            shutil.copy2(sibling, work / sibling.name)
        wrapper.write_text('''import QtQuick
Main {
    Component.onCompleted: Qt.callLater(function() { console.log("VESPER_WINDOW_READY visible=" + visible + " domain=" + Qt.application.domain + "."); Qt.quit() })
}
''')
        runtime_dir = work / 'runtime'
        runtime_dir.mkdir(mode=0o700)
        env = dict(os.environ, HOME=str(work), XDG_RUNTIME_DIR=str(runtime_dir),
                   XDG_CONFIG_HOME=str(work / 'config'), XDG_CACHE_HOME=str(work / 'cache'),
                   XDG_DATA_HOME=str(work / 'data'), XDG_STATE_HOME=str(work / 'state'),
                   QT_QPA_PLATFORM='offscreen', QT_QUICK_BACKEND='software')
        result = subprocess.run([runtime, str(wrapper)], cwd=work, env=env, timeout=10,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.assertEqual(result.returncode, 0, result.stdout)
        # Shown, and under its own app id (its icon and dock entry depend on it).
        self.assertIn('VESPER_WINDOW_READY visible=true domain=settings.vesper.org.', result.stdout)


unittest.main(verbosity=2)
PY
