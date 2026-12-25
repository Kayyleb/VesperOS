# Contributing

Thanks for your interest in VesperOS. It is in early development.

- **Issues are welcome:** bugs, hardware reports and ideas. Pick the matching form when you
  open one; issues are public, so leave out anything personal.
- **Pull requests:** please open an issue first, so we can agree on the change before you
  write it. [What a pull request needs](#pull-requests) is below. Contributions are donations to the project; read the
  [contribution terms](#contribution-terms) first.
- Every change to `main` goes through a pull request that the maintainer checks before
  merging.
- Security problems: see [SECURITY.md](SECURITY.md).

Vesper's own code is licensed under the GPL, version 3 or later (see [LICENSE](LICENSE)).
Debian, KDE and the other software Vesper is built from keep their own licenses. Only add
code or artwork from elsewhere if its license is compatible, and say in the pull request
where it comes from.

## Pull requests

A pull request starts as a draft and is ready to merge when every box in its template is ticked.
A step that doesn't apply gets its tick and the reason.

1. **Issue first.** Its number goes into the branch and the title. Merging closes the issue, so split one that
   needs several pull requests.
2. **Branch:** `type/issue-short-name`, from an up-to-date `main`, with one change in it: `fix/12-dock-full-screen`.
3. **Title:** `type #issue: What changes`, in plain words: `fix #12: The dock hides behind full-screen windows`.
4. **Tests:** code comes with tests that fail without it. `make lint` and `make test` pass.
5. **A virtual machine, for every pull request.** For anything in the image: build it and try the change there
   (`make iso`, then `make run`). For anything else, `make test` on Debian 13 in a virtual machine is enough.
6. **Review:** when everything else is ticked, press "Ready for review". Somebody who didn't write the change reads it. Each finding is fixed or answered in the pull request.
   A push after the review needs another look.
7. **Merge:** the maintainer approves and merges it.

| Type | For |
|---|---|
| `feat` | Something new for the people who use Vesper |
| `fix` | Something that was wrong |
| `perf` | The same, but faster or smaller |
| `refactor` | Code that does the same as before |
| `test`, `docs` | Only tests, only text |
| `build`, `ci` | How the image and packages are made, the checks on GitHub |
| `chore` | Anything else |

## Contribution terms

Version 1, December 2026.

Contributing to Vesper means donating your work to the project. These terms cover code,
artwork, text and translations you send for inclusion, in a pull request or any other way
(a patch pasted into an issue counts; a bug report or an idea doesn't). By sending a
contribution, you agree that:

1. **It is a donation.** You contribute voluntarily and are not owed payment, now or later,
   including if Vesper is sold or makes money.
2. **It gives you no ownership of Vesper.** You get no share in the project, its name, logo
   or income, and no right to decide its direction. [Kayyleb](https://github.com/Kayyleb)
   runs the project and owns its name and logo. (Your own contribution stays yours, see
   point 4, and the other software in Vesper belongs to its authors.)
3. **The project can use it for good, including in paid or closed-source versions.** You
   license your contribution to everyone under `GPL-3.0-or-later`. You also give Kayyleb,
   and anyone Kayyleb transfers the project to, a permanent, worldwide, non-exclusive,
   royalty-free, irrevocable right to use, change, distribute, sell and sublicense it, also
   under other licenses. This includes any patents you hold that your contribution needs.
4. **You can still use your own work.** You keep the copyright to what you wrote and can use
   it anywhere else.
5. **It is yours to give.** You wrote it, or have the right to contribute it on these terms
   (check with your employer if you made it for work). Name anything that comes from
   someone else, with its license; that part stays under its own license.

A pull request is merged only after its author has confirmed these terms in it. Versions of
Vesper already released under the GPL stay under the GPL.
