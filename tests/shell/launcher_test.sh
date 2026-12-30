#!/bin/sh
# launcher_test.sh
#
# The launcher's files, checked without starting it: its QML, its package and the hook.
#
# Author: Kayyleb
# Created: 2026-12-10
# License: GPL-3.0-or-later

set -eu

cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM
export TMPDIR="$work" PYTHONDONTWRITEBYTECODE=1
unset PYTHONOPTIMIZE

python3 - <<'PY'
import ast
import json
import re
import shutil
import subprocess
import xml.etree.ElementTree as ET
from pathlib import Path

plasmoids = Path('src/vesper-launcher/usr/share/plasma/plasmoids')
launcher = plasmoids / 'org.vesper.launcher'
button = plasmoids / 'org.vesper.searchbutton'
for applet in (launcher, button):
    metadata = json.loads((applet / 'metadata.json').read_text())
    assert metadata['KPlugin']['Id'] == applet.name, applet
    assert metadata['KPackageStructure'] == 'Plasma/Applet', applet
    assert metadata['X-Plasma-API-Minimum-Version'] == '6.0', applet
    if applet == launcher:
        assert metadata['X-Plasma-Provides'] == ['org.kde.plasma.launchermenu'], applet
        assert metadata['KPlugin']['Icon'] == 'vesper', applet
    else:
        assert 'X-Plasma-Provides' not in metadata, applet

config = ET.parse(launcher / 'contents/config/main.xml')
kcfg = {'k': 'http://www.kde.org/standards/kcfg/1.0'}
icon_entries = config.findall("k:group[@name='General']/k:entry[@name='icon']", kcfg)
assert len(icon_entries) == 1 and icon_entries[0].findtext('k:default', namespaces=kcfg) == 'vesper', (
    'launcher icon configuration must default to vesper'
)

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


def direct(source):
    """Hide nested object and handler bodies when checking the owning QML item."""
    depth, top = 0, []
    for token in source:
        top.append(token if depth == 0 else None)
        depth += (token == '{') - (token == '}')
    return top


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
expected = ['krunner_services', 'krunner_systemsettings', 'baloosearch', 'vesper-search',
            'calculator', 'krunner_sessions', 'krunner_powerdevil']
runners = body(runner, 'runners:', '[', ']')
assert ast.literal_eval('[' + ''.join(runners) + ']') == expected, runners
# activationTogglesExpanded belongs to PlasmoidItem in Plasma 6, not to the Applet.
item = body(main, 'PlasmoidItem')
locate(direct(item), 'activationTogglesExpanded: false')
locate(direct(item), 'Plasmoid.icon: Plasmoid.configuration.icon')
assert 'Plasmoid . activationTogglesExpanded' not in ' '.join(main)
# The window is created lazily; a typed property would compile it with the applet.
locate(main, 'property var window: null')
assert 'property LauncherWindow' not in ' '.join(main)
# The dock button is square and as tall as a horizontal dock (not the 16 px minimum).
button_area = body(main, 'Component { id: button MouseArea')
locate(direct(button_area), 'Layout.minimumWidth: launcher.vertical ? -1 : height')
locate(direct(button_area), 'Layout.preferredWidth: launcher.vertical ? -1 : height')
icon = direct(body(button_area, 'Kirigami.Icon'))
limits = body(icon, 'width: Math.min', '(', ')')
assert set(''.join(limits).split(',')) == {
    'parent.width', 'parent.height', 'Kirigami.Units.iconSizes.huge'}, limits
locate(icon, 'height: width')
locate(icon, 'source: Plasmoid.icon')
locate(icon, 'anchors.centerIn: parent')
locate(direct(button_area), 'onClicked: launcher.toggle()')
locate(body(main, 'Connections { target: Plasmoid function onActivated()'), 'launcher.toggle()')
toggle = body(main, 'function toggle()')
create, after_create = split_block(toggle, 'if (!window)')
locate(create, 'Qt.createComponent(Qt.resolvedUrl("LauncherWindow.qml"))')
locate(create, 'window = component.createObject(')
locate(after_create, 'window.toggle()')

source = qml(launcher, 'LauncherWindow.qml')
window = tokens(source)
assert ('close', '(') not in zip(window, window[1:]), 'LauncherWindow.qml must not declare or call close()'
allowed = set('QtCore QtQuick QtQuick.Controls QtQuick.Layouts org.kde.coreaddons org.kde.kirigami '
              'org.kde.kirigamiaddons.components '
              'org.kde.plasma.private.kicker org.kde.plasma.private.sessions'.split())
imports = re.findall(r'^\s*import\s+(\S+)', source, re.M)
assert set(imports) <= allowed, set(imports) - allowed
# An update can come between login and the first use: the main.qml of before, already running in
# plasmashell, then opens the new LauncherWindow.qml. What passes between them stays.
passed = body(create, 'component.createObject(launcher, ')
names = [passed[i - 1] for i, token in enumerate(passed) if token == ':']
assert names == ['visualParent', 'rootModel', 'runnerModel'], (
    f'{names}: a new name breaks the launcher in running sessions until the next login')
for name in names[1:]:  # visualParent is Kicker.DashboardWindow's
    locate(direct(body(window, 'Kicker.DashboardWindow')), 'property QtObject ' + name)
# Nor may the window ask for more: without a required property QML doesn't make it at all.
assert 'required' not in direct(body(window, 'Kicker.DashboardWindow')), (
    'LauncherWindow.qml: a required property is one that a main.qml from before the update does not pass')
assert 'Kirigami . Avatar' not in ' '.join(window), 'Kirigami.Avatar is unavailable in KF6'
for code in (window, main, tokens(qml(launcher, 'Tokens.qml')), tokens(qml(button, 'main.qml'))):
    assert 'Qt . alpha' not in ' '.join(code), 'Qt.alpha is unavailable in Qt 6.8'

attach = body(window, 'function attachResults()')
locate(attach, 'model.runnerManager.historyEnabled = false')
locate(window, 'searching: search.text.trim().length > 0')
# Rows belong to the text only when KRunner is not querying and its query is this text
# (compared without surrounding spaces, as KRunner does).
locate(window, """resultsCurrent: results !== null && !results.querying
                  && results.queryString.trim() === search.text.trim()""")
assert 'finishedFor' not in window, 'finishedFor (RunnerModel.queryFinished) can fire early'
locate(window, 'resultCount: results ? Math.min(results.count, visibleRows) : 0')
locate(window, 'rowHeight: tokens.rowIconSize + 18')
# The remaining 90 pixels allow for the label, margins and separators.
locate(window, """visibleRows: Math.max(1, Math.min(tokens.maxResults,
                  Math.floor((scrim.height - panel.y - tokens.dockReserve
                              - header.height - footer.height - 90) / rowHeight)
                              - (askShown ? 1 : 0)))""")
locate(window, 'property bool enterPending: false')
field = body(window, 'QQC2.TextField')
changed = body(field, 'onTextChanged:')
# A space before or after the text is the same query for KRunner: nothing starts over.
same, changed = split_block(changed, 'if (text.trim() === win.asked)')
assert same == tokens('win.runnerModel.query = text; return;')
locate(changed, 'win.asked = text.trim()')
queried = locate(changed, 'win.runnerModel.query = text')
for reset in ('rowsCurrent = false', 'selected = 0', 'enterPending = false', 'firstResultMs = -1', 'finishedMs = -1'):
    locate(changed[:queried], 'win.' + reset)
# The query may be over already, so the field checks at once.
locate(changed[queried:], 'win.checkFinished()')


def connections(target):
    binding = tokens('target: win.' + target)
    for i, token in enumerate(window):
        if token == 'Connections':
            block = body(window[i:], 'Connections')
            top = direct(block)
            if any(top[j:j + len(binding)] == binding for j in range(len(block))):
                return block
    raise AssertionError(f'missing Connections for win.{target}')


runner_events = connections('runnerModel')
locate(body(runner_events, 'function onCountChanged()'), 'win.attachResults()')
assert 'onQueryFinished' not in runner_events, 'RunnerModel.queryFinished can fire for the previous query'
finished = body(window, 'function checkFinished()')
guard, after_guard = split_block(finished, 'if (!searching || !resultsCurrent)')
assert guard == tokens('return;')
# With no match, an Enter that waits is given up.
settled = locate(after_guard, 'settleRows()')
locate(after_guard[settled:], 'enterPending = false')
assert 'runSelected' not in finished
result_events = connections('results')
# Deferred, so KRunner's queued clearing of old rows lands first when no runner runs.
for event in ('onQueryingChanged', 'onQueryStringChanged'):
    assert body(result_events, 'function ' + event + '()') == tokens('Qt.callLater(win.checkFinished);'), event
# Rows count for this text only: after a change of the rows, once its query has started. One
# answer changes them in steps, so that is looked at after the last.
settle = body(window, 'function settleRows()')
guard, after_guard = split_block(
    settle, 'if (!searching || !results || results.queryString.trim() !== search.text.trim())')
assert guard == tokens('return;')
pending = body(after_guard, 'if (enterPending && rowsCurrent)')
cleared = locate(pending, 'enterPending = false')
locate(pending[cleared:], 'runSelected()')
assert body(window, 'function rowsChanged()') == tokens('noteFirstResult(); Qt.callLater(settleRows);')
# RunnerModel never emits requestUpdateQuery; the results model's signal is the live one.
update = body(result_events, 'function onRequestUpdateQueryString(term)')
locate(update, 'search.text = term')
assert 'onRequestUpdateQuery (' not in ' '.join(window)

timing = body(window, 'function noteFirstResult()')
first = body(timing, """if (firstResultMs < 0 && results && results.count > 0
                         && results.queryString.trim() === search.text.trim())""")
locate(first, 'firstResultMs = Date.now() - queryStart')
for event in ('onRowsInserted', 'onRowsRemoved', 'onRowsMoved', 'onLayoutChanged', 'onDataChanged',
              'onModelReset'):
    assert body(result_events, 'function ' + event + '()') == tokens('win.rowsChanged();'), event
locate(finished, 'noteFirstResult()')

run = body(window, 'function runSelected()')
search_run, after_search = split_block(run, 'if (searching)')
stale, after_stale = split_block(search_run, 'if (!rowsCurrent)')
assert stale == tokens('enterPending = !(resultsCurrent && resultCount === 0); return;')
assert after_stale[:len(tokens('followSelected();'))] == tokens('followSelected();')
bounds, valid = split_block(after_stale, 'if (selected < 0 || selected >= resultCount)')
assert bounds == tokens('return;')
history, after_history = split_block(valid, 'if (results.runnerManager)')
locate(history, 'results.runnerManager.historyEnabled = false')
locate(after_history, 'ran = results.trigger(selected, "", null)')
assert search_run.count('trigger') == 1, 'unexpected trigger before selection checks'
grid_run, after_grid = split_block(after_search, 'else')
locate(grid_run, 'ran = gridModel.trigger(selected, "", null)')
assert body(after_grid, 'if (ran)') == tokens('dismiss();')
assert run.count('dismiss') == 1, 'dismiss must depend on the trigger return value'
row = body(window[locate(window, 'model: win.searching ? win.results : null'):], 'delegate: QQC2.AbstractButton')
locate(direct(row), 'visible: index < win.visibleRows')
assert body(row, 'onClicked:') == tokens('if (win.rowsCurrent) { win.selected = index; win.runSelected(); }')
# The grid stays above the dock and shows whole rows only.
grid_view = body(window, 'GridView')
locate(grid_view, 'scrim.height - panel.y - tokens.dockReserve')
locate(grid_view, 'Math.max(1, Math.floor(room / cellHeight)) * cellHeight')

keys = body(field, 'Keys.onPressed: event =>')
assert keys[:len(tokens('if (inputMethodComposing) { return; }'))] == tokens('if (inputMethodComposing) { return; }')
switch = body(keys, 'switch (event.key)')
locate(switch, 'case Qt.Key_Return: case Qt.Key_Enter: win.enter(event.isAutoRepeat); event.accepted = true; break;')
locate(switch, 'case Qt.Key_Escape: win.giveUp(); event.accepted = true; break;')
locate(switch, 'default: event.accepted = win.moveSelection(event.key, event.isAutoRepeat)')
assert not {'Key_Left', 'Key_Right', 'Key_Up', 'Key_Down'}.intersection(switch), 'arrows must reach moveSelection'
move = body(window, 'function moveSelection(key, repeated)')
listing = body(move, 'if (searching)')
locate(listing, 'const n = resultCount')
locate(listing, '''if (key === Qt.Key_Down) { selected = (selected + 1) % n; }
                   else if (key === Qt.Key_Up) { selected = (selected > 0 ? selected : n) - 1; }
                   else { return false; } chosen = true; return true;''')
grid = move[locate(move, 'if (searching) {') + len(listing) + 1:]
locate(grid, 'const n = gridCount')
for key, step in [('Left', '-1'), ('Right', '1'), ('Up', '-tokens.columns'), ('Down', 'tokens.columns')]:
    locate(grid, '[Qt.Key_' + key + ']: ' + step)
locate(grid, '}[key]')
locate(grid, 'selected = Math.max(0, Math.min(n - 1, selected + step))')

# Kicker registers DashboardWindow without QWindow's revisioned "active" property.
# Any item can ask the window through the attached object: "Window.onActiveChanged".
own = [i for i, t in enumerate(window) if t == 'onActiveChanged' and window[max(0, i - 2):i] != ['Window', '.']]
assert not own, 'DashboardWindow has no onActiveChanged in QML'
# The answer that came while the launcher was closed is read out on every opening, not on the first alone.
locate(field, 'Window.onActiveChanged: win.tellIfActive()')
scrim = body(window, 'mainItem: MouseArea')
locate(direct(scrim), 'onClicked: win.dismiss()')
panel = body(scrim, 'Kirigami.ShadowedRectangle')
locate(direct(scrim), 'readonly property bool windowActive: Window.active')
locate(body(scrim, 'onWindowActiveChanged:'), 'if (!windowActive && win.visible) { win.dismiss(); }')
# The window's default property is mainItem (one item), so every helper object must
# live inside the scrim, not directly in the window.
mainitem_at = locate(window, 'mainItem: MouseArea') - len(tokens('mainItem: MouseArea'))
_, after_scrim = split_block(window, 'mainItem: MouseArea')
outside = window[:mainitem_at] + after_scrim
for helper in ('Tokens', 'ListModel', 'Timer', 'Connections', 'KUser', 'SessionManagement'):
    assert helper not in outside, f'{helper} assigned to the window (its default property is mainItem)'
    locate(direct(scrim), helper + ' {')
# The window's own functions name its constants, so only the object itself counts here.
assert 'ItemSelectionModel {' not in ' '.join(outside), 'ItemSelectionModel assigned to the window'
locate(direct(scrim), 'ItemSelectionModel {')
# Rows follow the pointer only when it moves, not when rows appear under it. One
# tracker on the scrim sees every move, so the baseline is current over the scrim too.
assert 'onHoveredChanged' not in window
assert window.count('HoverHandler') == 1, 'one pointer tracker, on the scrim'
tracker = body(scrim, 'HoverHandler')
locate(direct(scrim), 'HoverHandler {')
locate(tracker, 'onPointChanged: win.pointerAt(point.scenePosition)')
pointer = body(window, 'function pointerAt(position)')
# Exercise the actual handler body without a Plasma session when Node is available.
# A row may appear under an idle pointer, including after a move over the scrim.
if shutil.which('node'):
    js = """
        let selected = 4, chosen = false, hit = 1, lastPointer = {x: -1, y: -1};
        const search = {forceActiveFocus() {}};
        // Without AI: that row has tests of its own (tests/qml/launcher/tst_Ask.qml).
        const askShown = false, answering = false;
        let askSelected = false;
        function itemIndexAt() { return hit; }
        function pointerAt(position) { POINTER_BODY }
        let searching = true, resultsCurrent = false, rowsCurrent = false, enterPending = false, resultCount = 5;
        function followSelected() {}
        let calls = 0, closes = 0;
        const results = {trigger(i) { if (i !== selected) throw Error("wrong row"); calls++; return true; }};
        function dismiss() { closes++; }
        function runSelected() { RUN_BODY }
        runSelected();
        if (!enterPending || calls || closes) throw Error("stale Enter should wait");
        enterPending = false;
        rowsCurrent = true;
        runSelected();
        if (enterPending || calls !== 1 || closes !== 1) throw Error("current result activation");
        function point(x, y, row, expected) {
            hit = row;
            pointerAt({x, y});
            if (selected !== expected) throw Error(JSON.stringify({x, y, row, expected, selected}));
        }
        point(10, 10, 1, 4);   // First observation establishes the baseline.
        if (chosen) throw Error("a pointer that hasn't moved chose a row");
        point(11, 10, 2, 2);   // Horizontal movement onto a row.
        if (!chosen) throw Error("a row under a moving pointer is chosen");
        point(11, 10, 3, 2);   // New row under a stationary pointer.
        point(11, 12, 3, 3);   // Vertical movement onto that row.
        point(20, 20, -1, 3);  // Move onto bare scrim.
        point(20, 20, 0, 3);   // A row appears there.
    """
    # Preserve line breaks for JavaScript's automatic semicolon insertion.
    matches = [m for m in lexer.finditer(source) if not m[0].startswith(('//', '/*'))]
    for placeholder, header, block in [('POINTER_BODY', 'function pointerAt(position)', pointer),
                                       ('RUN_BODY', 'function runSelected()', run)]:
        start = locate(window, header + ' {')
        js = js.replace(placeholder, source[matches[start - 1].end():matches[start + len(block)].start()])
    subprocess.run(['node', '-'], input=js, text=True, check=True)
else:
    locate(pointer, 'const moved = lastPointer.x >= 0 && (position.x !== lastPointer.x || position.y !== lastPointer.y)')
    baseline = locate(pointer, 'lastPointer = position')
    assert 'return' not in pointer[:baseline], 'baseline must update on every event'
    locate(pointer[baseline:], 'if (!moved) { return; }')
    locate(body(pointer, 'if (index >= 0)'), 'selected = index')
under = body(window, 'function itemIndexAt(position)')
locate(body(under, 'if (searching)'), 'resultRows.childAt(')
locate(under, 'grid.indexAt(p.x + grid.contentX, p.y + grid.contentY)')
locate(window, 'ColumnLayout { id: resultRows')
locate(body(window, 'onVisibleChanged:'), 'lastPointer = Qt.point(-1, -1)')
# Typed text is shown as text, never as rich text.
label_at = locate(window, 'text: i18n("No matches for “%1”", search.text.trim())')
label_start = max(i for i in range(label_at) if window[i:i + 3] == ['QQC2', '.', 'Label'])
label = body(window[label_start:], 'QQC2.Label')
locate(label, 'textFormat: Text.PlainText')
shield = body(panel, 'MouseArea')
locate(shield, 'anchors.fill: parent')
locate(shield, 'acceptedButtons: Qt.AllButtons')
assert not set(shield).intersection(('false', 'propagateComposedEvents', 'dismiss')), 'panel must absorb clicks'

# Only literal labels, timing fields and result counts may flow into debug output.
locate(finished, 'console.debug(')
for i in range(len(window)):
    if window[i:i + 3] == ['console', '.', 'debug']:
        args = body(window[i:], 'console.debug', '(', ')')
        for arg in ' '.join(args).split(' , '):
            assert (re.fullmatch(r'"[^"]*"', arg) or arg in (
                'firstResultMs', 'finishedMs', 'results . count')), f'unexpected debug argument: {arg}'
footer_header = 'RowLayout { id: footer'
footer_start = locate(window, footer_header) - len(tokens(footer_header))
footer = body(window[footer_start:], 'RowLayout')
footer_code = ' '.join(footer)
for private in ('search . text', 'queryString', 'finishedFor', 'runnerModel . query'):
    assert private not in footer_code, f'query reference in footer: {private}'

search = tokens(qml(button, 'main.qml'))
area = direct(body(search, 'fullRepresentation: MouseArea'))
locate(area, 'onClicked: root.openLauncher()')
# Exercise the width binding at different icon sizes and spacings. Multiplication
# order, parentheses and adding the spacing twice all produce the same layout.
start = locate(area, 'Layout.minimumWidth:')
width_binding = ' '.join(t or ';' for t in area[start:])
expr = re.split(r';|\b\w+(?: \. \w+)* :|\b\w+(?: \. \w+)* \{', width_binding, maxsplit=1)[0]
expr = expr.replace(' ', '')
for small, padding in ((16, 0), (16, 3), (24, 2)):
    arithmetic = expr.replace('Kirigami.Units.iconSizes.small', str(small))
    arithmetic = arithmetic.replace('Kirigami.Units.smallSpacing', str(padding))
    assert re.fullmatch(r'[0-9()+*/.-]+', arithmetic), expr
    assert eval(arithmetic, {'__builtins__': {}}) == small + 2 * padding, expr

# Qt rejects fractional pixel sizes even in delegates the shell has not instantiated.
# Inspect both packages, including bindings to generated integer size tokens.
token_defs = tokens(qml(launcher, 'Tokens.qml'))
for applet in (launcher, button):
    for path in (applet / 'contents').rglob('*.qml'):
        code = tokens(path.read_text(encoding='utf-8'))
        for i in range(len(code)):
            if code[i:i + 4] != ['font', '.', 'pixelSize', ':']:
                continue
            value = i + 4
            if code[value:value + 2] == ['tokens', '.']:
                size = locate(token_defs, 'property int ' + code[value + 2] + ':')
                assert token_defs[size].isdecimal() and token_defs[size + 1] != '.', 'fractional font size token'
                end = value + 3
            else:
                assert code[value].isdecimal(), f'{path}: expected integer font.pixelSize'
                end = value + 1
            assert code[end] not in ('.', '/', '*', '+', '-', '?'), f'{path}: fractional or computed font.pixelSize'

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
import re
import shutil
import subprocess
import sys
from pathlib import Path

work = Path(sys.argv[1]).resolve()
# Behind the bar's text is the veil and, through it, any picture: at worst one as far from the veil as
# can be. The text needs 4.5:1 on that (WCAG AA), in both modes.
def light(color):
    parts = [c / 12.92 if c <= 0.03928 else ((c + 0.055) / 1.055) ** 2.4 for c in color]
    return 0.2126 * parts[0] + 0.7152 * parts[1] + 0.0722 * parts[2]


veil = Path('src/vesper-launcher/usr/share/plasma/plasmoids/org.vesper.searchbutton/contents/ui/Veil.qml').read_text()
strength = float(re.search(r'readonly property real strength: ([0-9.]+)', veil)[1])
assert 'veilColor: Kirigami.Theme.backgroundColor' in veil
for mode, tokens in json.loads(Path('design/tokens.json').read_text())['modes'].items():
    text, over = ([int(color[i:i + 2], 16) / 255 for i in (1, 3, 5)] for color in (tokens['text'], tokens['surface']['window']))
    for name, picture in (('black', 0), ('gray', 0.5), ('white', 1)):
        pair = sorted((light(text), light([strength * c + (1 - strength) * picture for c in over])))
        contrast = (pair[1] + 0.05) / (pair[0] + 0.05)
        assert contrast >= 4.5, f'{mode}: the top bar has {contrast:.2f}:1 on a {name} picture'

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
    ('org.vesper.searchbutton', ['metadata.json', 'contents/ui/main.qml', 'contents/ui/Veil.qml', 'contents/ui/Wallpaper.qml']),
]:
    for path in paths:
        relative = applets / name / path
        files[relative] = str(Path(name) / path)
        (image / relative).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(Path('src/vesper-launcher') / relative, image / relative)

plugins = {}
for module in ('QtCore', 'QtQuick/Controls', 'QtQuick/Layouts', 'org/kde/kirigami',
               'org/kde/kirigamiaddons/components', 'org/kde/coreaddons',
               'org/kde/plasma/private/kicker', 'org/kde/plasma/private/sessions', 'org/kde/plasma/workspace/dbus'):
    plugins[qt / 'qml' / module / 'qmldir'] = module
for runner in ('krunner_services', 'krunner_systemsettings', 'calculator', 'krunner_sessions', 'krunner_powerdevil'):
    plugins[qt / 'plugins/kf6/krunner' / (runner + '.so')] = runner
baloo = Path('usr/share/krunner/dbusplugins/plasma-runner-baloosearch.desktop')
plugins[baloo] = baloo.name
indexer = Path('etc/xdg/autostart/baloo_file.desktop')
plugins[indexer] = indexer.name
vesper_runner = Path('usr/share/krunner/dbusplugins/vesper-search.desktop')
plugins[vesper_runner] = vesper_runner.name
for relative in plugins:
    (image / relative).parent.mkdir(parents=True, exist_ok=True)
    (image / relative).touch()
# Copy both privacy defaults from the image sources.
baloo_rc = Path('etc/xdg/baloofilerc')
logging = Path('etc/xdg/QtProject/qtlogging.ini')
for relative in (baloo_rc, logging):
    (image / relative).parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(Path('config/includes.chroot') / relative, image / relative)

# With VESPER_ROOT the offscreen compile is skipped, so check its failure guard here.
code = ' '.join(line.strip() for line in hook.read_text().splitlines() if not line.lstrip().startswith('#'))
assert 'qml6 "$tmp/Check.qml" 2>&1) && status=0 || status=$?' in code
guard = r'''if [ "$status" -ne 0 ] || ! printf '%s\n' "$out" | grep -q VESPER_LAUNCHER_COMPILED; then'''
assert guard in code and ' fail ' in code.split(guard, 1)[1].split(' fi ', 1)[0]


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

# The Baloo default: missing, indexing not enabled, or not limited to file names.
rc_path = image / baloo_rc
rc_text = rc_path.read_text()
rc_path.unlink()
check_hook('does not enable file indexing')
for line, diagnostic in [('Indexing-Enabled=true', 'does not enable file indexing'),
                         ('only basic indexing=true', 'does not limit indexing to file names')]:
    assert rc_text.count(line + '\n') == 1, line
    for replacement in (line.replace('true', 'false'), '# ' + line, ''):
        rc_path.write_text(rc_text.replace(line + '\n', replacement + '\n'))
        check_hook(diagnostic)
rc_path.write_text(rc_text)
check_hook()

path = image / logging
original = path.read_text()
rule = 'default.debug=false'
assert original.splitlines().count(rule) == 1
path.unlink()
check_hook(logging.name)
for replacement in ('default.debug=true', '# ' + rule):
    path.write_text(original.replace(rule, replacement))
    check_hook(logging.name)
path.write_text(original)

metadata = image / applets / 'org.vesper.launcher/metadata.json'
data = json.loads(metadata.read_text())
del data['X-Plasma-Provides']
metadata.write_text(json.dumps(data))
check_hook('org.kde.plasma.launchermenu')
print('PASS: image hook accepts complete image, diagnoses each omission, skips qml6 and preserves tree')
PY

# Readable text on the accent: the launcher takes the theme's color for it, and every shipped
# color scheme has one that stands out.
python3 - <<'PY'
import re
from pathlib import Path

qml = Path('src/vesper-launcher/usr/share/plasma/plasmoids/org.vesper.launcher/contents/ui/LauncherWindow.qml').read_text()
assert 'property color accentText: scrim.Kirigami.Theme.highlightedTextColor\n' in qml
assert 'color: chipButton.active ? win.accentText : tokens.text' in qml

# "onAccent: value" beside a property named accent is a signal handler to QML: the value is
# never assigned, and nothing warns. No property may be named like a handler.
sources = sorted(p for folder in ('config/includes.chroot', 'src') for p in Path(folder).rglob('usr/**/*.qml'))
assert len(sources) >= 10, sources
for source in sources:
    found = re.findall(r'^\s*(?:(?:readonly|required|default)\s+)*property\s+\S+\s+(on[A-Z]\w*)', source.read_text(), re.M)
    assert not found, f'{source}: QML takes {found} for signal handlers'


def luminance(rgb):
    parts = [c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4 for c in rgb]
    return 0.2126 * parts[0] + 0.7152 * parts[1] + 0.0722 * parts[2]


schemes = sorted(Path('src/vesper-theme/usr/share/color-schemes').glob('Vesper*.colors'))
assert len(schemes) >= 10, schemes
for scheme in schemes:
    section = scheme.read_text().split('[Colors:Selection]')[1].split('\n[')[0]
    accent, text = ([int(v) / 255 for v in re.search(rf'^{key}=(.*)$', section, re.M)[1].split(',')]
                    for key in ('BackgroundNormal', 'ForegroundNormal'))
    low, high = sorted((luminance(accent), luminance(text)))
    contrast = (high + 0.05) / (low + 0.05)
    assert contrast >= 4.5, f'{scheme.stem}: text on the accent has contrast {contrast:.1f}'

# "Files" closes the launcher before it opens the folder. The other way round nothing opens on
# Wayland, which only a real session shows.
files = qml.split('id: filesButton\n')[1].split('id: powerButton\n')[0]
code = re.sub(r'//.*', '', files)
assert 0 < code.index('win.dismiss()') < code.index('Qt.openUrlExternally(')

# A held Enter presses a button once.
assert 'if (!event.isAutoRepeat) {\n                                (onFiles ? filesButton : powerButton).click();' in qml

# The names in the last column stay clear of the scroll bar.
assert 'QQC2.ScrollBar.vertical: QQC2.ScrollBar { id: gridBar }' in qml
assert 'cellWidth: Math.floor((width - (gridBar.visible ? gridBar.width : 0)) / tokens.columns)' in qml
print('PASS: launcher text on the accent is readable, and the grid leaves room for its scroll bar')
PY
