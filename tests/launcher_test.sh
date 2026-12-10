#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
export TMPDIR="$work" PYTHONDONTWRITEBYTECODE=1
unset PYTHONOPTIMIZE

python3 - <<'PY'
import ast
import json
import re
from pathlib import Path

plasmoids = Path('config/includes.chroot/usr/share/plasma/plasmoids')
launcher = plasmoids / 'org.vesper.launcher'
button = plasmoids / 'org.vesper.searchbutton'
for applet in (launcher, button):
    metadata = json.loads((applet / 'metadata.json').read_text())
    assert metadata['KPlugin']['Id'] == applet.name, applet
    assert metadata['KPackageStructure'] == 'Plasma/Applet', applet
    assert metadata['X-Plasma-API-Minimum-Version'] == '6.0', applet
    if applet == launcher:
        assert metadata['X-Plasma-Provides'] == ['org.kde.plasma.launchermenu'], applet
    else:
        assert 'X-Plasma-Provides' not in metadata, applet

# Match code tokens so comments, string contents and line wrapping cannot stand in
# for executable statements. Extract balanced blocks before checking a handler.
lexer = re.compile(r'''//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\w+|===|!==|>=|<=|=>|&&|\|\||[^\s]''', re.S)


def tokens(code):
    return [t for t in lexer.findall(code) if not t.startswith(('//', '/*'))]


def locate(source, snippet):
    needle = tokens(snippet)
    for i, token in enumerate(source):
        if token == needle[0] and source[i:i + len(needle)] == needle:
            return i + len(needle)
    raise AssertionError(f'missing launcher code: {snippet}')


def split_block(source, header, opening='{', closing='}'):
    start = locate(source, header + opening)
    depth = 1
    for i in range(start, len(source)):
        depth += (source[i] == opening) - (source[i] == closing)
        if depth == 0:
            return source[start:i], source[i + 1:]
    raise AssertionError(f'unclosed {header}')


def body(source, header, opening='{', closing='}'):
    return split_block(source, header, opening, closing)[0]


def qml(applet, name):
    return (applet / 'contents/ui' / name).read_text(encoding='utf-8')


main = tokens(qml(launcher, 'main.qml'))
root = body(main, 'Kicker.RootModel')
for prop in ('showRecentApps', 'showRecentDocs', 'showAllAppsCategorized',
             'showPowerSession', 'showFavoritesPlaceholder'):
    locate(root, prop + ': false')
locate(root, 'showAllApps: true')
runner = body(main, 'Kicker.RunnerModel')
locate(runner, 'mergeResults: true')
expected = ['krunner_services', 'krunner_systemsettings', 'baloosearch', 'calculator',
            'krunner_sessions', 'krunner_powerdevil']
runners = body(runner, 'runners:', '[', ']')
assert ast.literal_eval('[' + ''.join(runners) + ']') == expected, runners
locate(main, 'Plasmoid.activationTogglesExpanded = false')
locate(body(main, 'Component { id: button MouseArea'), 'onClicked: launcher.toggle()')
locate(body(main, 'Connections { target: Plasmoid function onActivated()'), 'launcher.toggle()')
locate(main, 'function toggle() {')

source = qml(launcher, 'LauncherWindow.qml')
window = tokens(source)
assert ('close', '(') not in zip(window, window[1:]), 'LauncherWindow.qml must not declare or call close()'
allowed = set('QtCore QtQuick QtQuick.Controls QtQuick.Layouts org.kde.coreaddons org.kde.kirigami '
              'org.kde.kirigamiaddons.components '
              'org.kde.plasma.private.kicker org.kde.plasma.private.sessions'.split())
imports = re.findall(r'^\s*import\s+(\S+)', source, re.M)
assert set(imports) <= allowed, set(imports) - allowed
assert 'Kirigami . Avatar' not in ' '.join(window), 'Kirigami.Avatar is unavailable in KF6'
for code in (window, main, tokens(qml(launcher, 'Tokens.qml')), tokens(qml(button, 'main.qml'))):
    assert 'Qt . alpha' not in ' '.join(code), 'Qt.alpha is unavailable in Qt 6.8'

attach = body(window, 'function attachResults()')
locate(attach, 'model.runnerManager.historyEnabled = false')
locate(window, 'searching: search.text.trim().length > 0')
locate(window, 'resultsCurrent: results !== null && finishedFor === search.text')
locate(window, 'resultCount: results ? Math.min(results.count, tokens.maxResults) : 0')
locate(window, 'property bool enterPending: false')
field = body(window, 'QQC2.TextField')
changed = body(field, 'onTextChanged:')
cleared = locate(changed, 'win.enterPending = false')
locate(changed[cleared:], 'win.runnerModel.query = text')


def connections(target):
    binding = tokens('target: win.' + target)
    for i, token in enumerate(window):
        if token == 'Connections':
            block = body(window[i:], 'Connections')
            if block[:len(binding)] == binding:
                return block
    raise AssertionError(f'missing Connections for win.{target}')


runner_events = connections('runnerModel')
finished = body(runner_events, 'function onQueryFinished()')
current = body(finished, 'if (win.runnerModel.query === search.text && win.searching)')
marked = locate(current, 'win.finishedFor = search.text')
pending = body(current[marked:], 'if (win.enterPending)')
cleared = locate(pending, 'win.enterPending = false')
locate(pending[cleared:], 'win.runSelected()')
assert finished.count('runSelected') == 1
update = body(runner_events, 'function onRequestUpdateQuery(query)')
locate(update, 'search.text = query')

timing = body(window, 'function noteFirstResult()')
first = body(timing, 'if (firstResultMs < 0 && results && results.count > 0 && results.queryString === search.text.trim())')
locate(first, 'firstResultMs = Date.now() - queryStart')
result_events = connections('results')
for event in ('onDataChanged', 'onModelReset', 'onCountChanged'):
    locate(body(result_events, 'function ' + event + '()'), 'win.noteFirstResult()')
locate(current, 'win.noteFirstResult()')

run = body(window, 'function runSelected()')
search_run, after_search = split_block(run, 'if (searching)')
stale, after_stale = split_block(search_run, 'if (!resultsCurrent)')
assert stale == tokens('enterPending = true; return;')
bounds, valid = split_block(after_stale, 'if (resultCount === 0 || selected >= resultCount)')
assert bounds == tokens('return;')
history, after_history = split_block(valid, 'if (results.runnerManager)')
locate(history, 'results.runnerManager.historyEnabled = false')
locate(after_history, 'ran = results.trigger(selected, "", null)')
assert search_run.count('trigger') == 1, 'unexpected trigger before selection checks'
grid_run, after_grid = split_block(after_search, 'else')
locate(grid_run, 'ran = gridModel.trigger(selected, "", null)')
assert body(after_grid, 'if (ran)') == tokens('dismiss();')
assert run.count('dismiss') == 1, 'dismiss must depend on the trigger return value'
locate(window, 'visible: index < tokens.maxResults')

keys = body(field, 'Keys.onPressed: event =>')
assert keys[:len(tokens('if (inputMethodComposing) { return; }'))] == tokens('if (inputMethodComposing) { return; }')
switch = body(keys, 'switch (event.key)')
locate(switch, 'case Qt.Key_Return: case Qt.Key_Enter: win.runSelected(); event.accepted = true; break;')
locate(switch, 'case Qt.Key_Escape: win.dismiss(); event.accepted = true; break;')
locate(switch, 'default: event.accepted = win.moveSelection(event.key)')
assert not {'Key_Left', 'Key_Right', 'Key_Up', 'Key_Down'}.intersection(switch), 'arrows must reach moveSelection'
move = body(window, 'function moveSelection(key)')
listing = body(move, 'if (searching)')
locate(listing, 'const n = resultCount')
locate(listing, '''if (key === Qt.Key_Down) { selected = (selected + 1) % n; }
                   else if (key === Qt.Key_Up) { selected = (selected - 1 + n) % n; }
                   else { return false; } return true;''')
grid = move[locate(move, 'if (searching) {') + len(listing) + 1:]
locate(grid, 'const n = gridCount')
for key, step in [('Left', '-1'), ('Right', '1'), ('Up', '-tokens.columns'), ('Down', 'tokens.columns')]:
    locate(grid, '[Qt.Key_' + key + ']: ' + step)
locate(grid, '}[key]')
locate(grid, 'selected = Math.max(0, Math.min(n - 1, selected + step))')

locate(body(window, 'onActiveChanged:'), 'if (!active && visible) { dismiss(); }')
scrim = body(window, 'mainItem: MouseArea')
panel_start = locate(scrim, 'Kirigami.ShadowedRectangle {')
locate(scrim[:panel_start], 'onClicked: win.dismiss()')
panel = body(scrim, 'Kirigami.ShadowedRectangle')
shield = body(panel, 'MouseArea')
locate(shield, 'anchors.fill: parent')
locate(shield, 'acceptedButtons: Qt.AllButtons')
assert not set(shield).intersection(('false', 'propagateComposedEvents', 'dismiss')), 'panel must absorb clicks'

# Only literal labels, timing fields and result counts may flow into debug output.
for i in range(len(window)):
    if window[i:i + 3] == ['console', '.', 'debug']:
        args = body(window[i:], 'console.debug', '(', ')')
        for arg in ' '.join(args).split(' , '):
            assert (re.fullmatch(r'"[^"]*"', arg) or arg in (
                'win . firstResultMs', 'win . finishedMs', 'win . resultCount',
                'win . results ? win . results . count : 0')), f'unexpected debug argument: {arg}'
footer_header = 'RowLayout { id: footer'
footer_start = locate(window, footer_header) - len(tokens(footer_header))
footer = body(window[footer_start:], 'RowLayout')
# The footer may compare the query to decide whether timings are ready.
footer_code = ' '.join(footer).replace('win . finishedFor === search . text', '')
for private in ('search . text', 'queryString', 'finishedFor', 'runnerModel . query'):
    assert private not in footer_code, f'query reference in footer: {private}'

search = tokens(qml(button, 'main.qml'))
locate(search, 'onClicked: root.openLauncher()')
call = body(body(search, 'function openLauncher()'), 'DBus.SessionBus.asyncCall(')
for field, value in dict(service='org.kde.plasmashell', path='/PlasmaShell',
                         iface='org.kde.PlasmaShell', member='activateLauncherMenu').items():
    locate(call, field + ': ' + json.dumps(value))
assert not any(t.strip('"\'') == 'executable' for t in search), 'executable data engine'

packages = {line.partition('#')[0].strip() for line in
            Path('config/package-lists/desktop.list.chroot').read_text().splitlines()}
required = {'qml-qt6', 'qml6-module-qtcore', 'qml6-module-org-kde-coreaddons',
            'qml6-module-org-kde-kirigamiaddons-components'}
assert required <= packages, f'missing desktop packages: {required - packages}'
print('PASS: launcher applets, models, activation, window controls, privacy and packages')
PY

python3 - "$work" <<'PY'
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

work = Path(sys.argv[1]).resolve()
image = work / 'image'
hook = Path('config/hooks/live/0430-vesper-launcher.hook.chroot').resolve()
env = dict(os.environ, VESPER_ROOT=str(image), PATH=str(work) + os.pathsep + os.environ['PATH'])
stub = work / 'qml6'
stub.write_text('#!/bin/sh\necho called >> "$TMPDIR/qml6.calls"\nexit 1\n')
stub.chmod(0o755)

applets = Path('usr/share/plasma/plasmoids')
qt = Path('usr/lib/x86_64-linux-gnu/qt6')
files = {}
for name, paths in [
    ('org.vesper.launcher', ['metadata.json', 'contents/config/main.xml', 'contents/ui/main.qml',
                             'contents/ui/LauncherWindow.qml', 'contents/ui/Tokens.qml']),
    ('org.vesper.searchbutton', ['metadata.json', 'contents/ui/main.qml']),
]:
    for path in paths:
        relative = applets / name / path
        files[relative] = str(Path(name) / path)
        (image / relative).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(Path('config/includes.chroot') / relative, image / relative)

plugins = {}
for module in ('QtCore', 'QtQuick/Controls', 'QtQuick/Layouts', 'org/kde/kirigami',
               'org/kde/kirigamiaddons/components', 'org/kde/coreaddons',
               'org/kde/plasma/private/kicker', 'org/kde/plasma/private/sessions', 'org/kde/plasma/workspace/dbus'):
    plugins[qt / 'qml' / module / 'qmldir'] = module
for runner in ('krunner_services', 'krunner_systemsettings', 'calculator', 'krunner_sessions', 'krunner_powerdevil'):
    plugins[qt / 'plugins/kf6/krunner' / (runner + '.so')] = runner
baloo = Path('usr/share/krunner/dbusplugins/plasma-runner-baloosearch.desktop')
plugins[baloo] = baloo.name
for relative in plugins:
    (image / relative).parent.mkdir(parents=True, exist_ok=True)
    (image / relative).touch()


def snapshot():
    return {p.relative_to(image): (p.lstat().st_mode, p.stat().st_mtime_ns,
                                   p.read_bytes() if p.is_file() else None)
            for p in [image, *image.rglob('*')]}


def check_hook(missing=None):
    before = snapshot()
    result = subprocess.run(['sh', str(hook)], env=env, cwd=work, capture_output=True, text=True)
    assert before == snapshot(), f'hook modified image (missing {missing})'
    assert not (work / 'qml6.calls').exists(), 'hook called qml6 with VESPER_ROOT set'
    diagnostic = result.stdout + result.stderr
    if missing is None:
        assert result.returncode == 0, diagnostic
    else:
        assert result.returncode != 0, f'hook accepted missing {missing}'
        assert missing in diagnostic, f'expected {missing!r} in {diagnostic!r}'


check_hook()
for relative, diagnostic in {**files, **plugins}.items():
    path = image / relative
    saved = work / 'removed'
    path.rename(saved)
    check_hook(diagnostic)
    saved.rename(path)

metadata = image / applets / 'org.vesper.launcher/metadata.json'
data = json.loads(metadata.read_text())
del data['X-Plasma-Provides']
metadata.write_text(json.dumps(data))
check_hook('org.kde.plasma.launchermenu')
print('PASS: image hook accepts complete image, diagnoses each omission, skips qml6 and preserves tree')
PY
