# Inspiration

Projects whose ideas shaped Vesper, and what we took from each. We take ideas
(features, behavior, approaches), never code, artwork or text, unless a line below
says otherwise and names the license. A project listed here doesn't endorse Vesper.

## The desktop

| Project | What we took |
|---|---|
| LunariaOS | The overall structure: a Debian base, a launcher with search, category chips and an app grid, and a Settings app with an index page. |
| [Fedora](https://fedoraproject.org) | Sensible, conservative defaults. |
| macOS | The level of polish we aim for. The look is our own. |

## File search (`vesper-search`)

| Project | What we took |
|---|---|
| [Baloo](https://invent.kde.org/frameworks/baloo) and its KRunner runner (KDE, LGPL) | How results look and behave in the launcher: the same categories by file type, the "Open Containing Folder" action, and match ids that stay the same when a file is saved over. The list of which standard MIME types fall in which category follows Baloo's (`src/vesper-search/src/mime.rs`); that list of type names is the only thing carried over, no code. At runtime the daemon uses Baloo's runner's own translations (`plasma_runner_baloosearch`), which Debian installs. |
| [Everything](https://www.voidtools.com) (voidtools) | Planned: search filters such as `ext:`, `folder:` and `path:`. |
| [Arke](https://github.com/Koimsurai/Arke) | The same filter idea (Arke follows Everything's syntax), and publishing a plain table of timings against the tool being replaced. |
| [VeloFiles](https://github.com/shixiaozhong/VeloFiles) | Planned: acronym matching (`ir` finds `invoice-report.pdf`) and ranking files you open often higher. |
| [rexplorer](https://github.com/CodingDiego/rexplorer) | In the launcher: a loading placeholder only after about 120 ms, results shown and usable as they arrive, icons loaded only for visible rows. |
