# VesperOS website

The project website: the front page (`index.html`) and help pages (`install.html`, `problems.html`), plain HTML and CSS, no build step and no JavaScript.
Every file it loads is in this folder; it loads nothing from other sites.

Preview it from the repo root:

```sh
python3 -m http.server -d site
```

then open the address it prints (http://localhost:8000 by default).

`assets/` holds copies of `docs/screenshots/*.png` and `design/logo/*.svg`; copy them again
when those change. Colors come from `design/tokens.json` (see `docs/DESIGN.md`).

`tests/shell/site_test.sh` checks that every link and image resolves to a local file, that nothing
is loaded from another host, that images have alt text and sizes, and that no domain is set.
The `Site` workflow runs it on changes to this folder.

It is published with GitHub Pages from this repository: on a push to `main` that changes it,
the `Site` workflow checks it and then deploys this folder (without this README) to
https://kayyleb.github.io/VesperOS/. There is no custom domain yet, so all URLs stay
relative and the page works under any path.

## Moving to Vercel and a domain

The owner plans to serve the page from Vercel under the project's own domain. The ISOs are
too large for Vercel and will come from storage under the same domain (for example
`download.<domain>`); where the update repository goes is still open
(`docs/plans/updates.md`). Ready here:

- `vercel.json`: security headers (a content security policy that allows only this
  folder's images and stylesheet, no referrer, no camera, microphone or location), a day's
  caching for `assets/`, clean URLs, and no rebuild when nothing in this folder changed
  since the last deployment. HSTS covers only the exact domain: no `includeSubDomains` or
  `preload`, which would bind every other use of the domain.
- `.vercelignore`: keeps this README off the site.

To switch, in this order, so the page is never offline:

1. **Import the repository in Vercel.** Give its GitHub app access to this repository only.
   Set **Root Directory** to `site`, **Framework Preset** to Other, and leave the build
   command empty. Leave Web Analytics and Speed Insights off (the page promises no
   trackers) and Deployment Protection on Standard. Its comments on pull requests can be
   turned off under Settings, Git. If the first build is skipped, use Redeploy with "Use
   project's Ignore Build Step" unticked. Check the page at its `vercel.app` address.
2. **Add the domain** under the project's Domains, choose the bare domain or `www` (Vercel
   redirects the other), and set the DNS records it shows. Then check the certificate,
   the page and its headers there.
3. **One pull request** that:
   - changes the footer's "It is hosted on GitHub Pages" (`index.html`), the address in the
     root `README.md`, and this file;
   - adds the canonical and Open Graph addresses, and allows the domain in
     `tests/shell/site_test.sh`, which refuses every absolute address until then;
   - makes the `Site` workflow publish, instead of the page, a single page on GitHub Pages
     that links and forwards to the new domain, so old links keep working.
4. **Later**, once old links no longer matter: remove the workflow's `deploy` job and choose
   Unpublish in the repository's Pages settings. (Removing the job alone leaves the last
   copy online.)

Vercel's free Hobby plan is for personal, non-commercial use only, and Vercel may remove
projects that break that. Once Vesper is sold, or the page takes payments, it needs the paid
plan or another host; ask Vercel first about donation buttons.
