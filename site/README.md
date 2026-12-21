# VesperOS website

The project website: one static page, plain HTML and CSS, no build step and no JavaScript.
Every file it loads is in this folder; it loads nothing from other sites.

Preview it from the repo root:

```sh
python3 -m http.server -d site
```

then open the address it prints (http://localhost:8000 by default).

`assets/` holds copies of `docs/screenshots/*.png` and `design/logo/*.svg`; copy them again
when those change. Colors come from `design/tokens.json` (see `docs/DESIGN.md`).

`tests/site_test.sh` checks that every link and image resolves to a local file, that nothing
is loaded from another host, that images have alt text and sizes, and that no domain is set.
The `Site` workflow runs it on changes to this folder.

It is published with GitHub Pages from this repository: on a push to `main` that changes it,
the `Site` workflow checks it and then deploys this folder (without this README) to
https://kayyleb.github.io/VesperOS/. There is no custom domain yet, so all URLs stay
relative and the page works under any path.

## Moving to Vercel and a domain

The owner plans to serve the page from Vercel under the project's own domain; the ISOs and
the update repository are too large for Vercel and will be served from storage under the
same domain (for example `download.<domain>`; see `docs/plans/updates.md`). Ready here:

- `vercel.json`: security headers (a content security policy that allows only this
  folder's images and stylesheet, no referrer, no third-party features), a day's caching
  for `assets/`, clean URLs, and no rebuild when a commit doesn't touch this folder.
- `.vercelignore`: keeps this README off the site.

To switch, in Vercel: import the GitHub repository, set **Root Directory** to `site`,
**Framework Preset** to Other, and leave the build command empty. Add the domain under the
project's Domains. Then turn off the GitHub Pages deployment (`.github/workflows/site.yml`'s
`deploy` job) so there is one copy of the site. Vercel's free Hobby plan is for
non-commercial use only.

