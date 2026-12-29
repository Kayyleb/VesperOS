#!/bin/sh
# site_test.sh
#
# The project website (site/) stays private and self-contained: every resource it loads
# is a local file, nothing comes from another site, images have alt text and sizes, and
# no domain is baked in. The checker then runs on planted failures to prove it catches each.
#
# Author: Kayyleb
# Created: 2026-12-18
# License: GPL-3.0-or-later
# shellcheck shell=sh
set -eu

cd "$(dirname "$0")/../.."
repo=$PWD
work=$(mktemp -d)
trap 'rm -rf "$work"' 0
trap 'exit 1' HUP INT TERM

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

# One HTML tag per line, attributes and the text after the tag kept: newlines become
# spaces, then each "<" starts a line. Comments are dropped.
tags() {
    tr '\n\r\t' '   ' < "$1" | sed 's/<!--[^>]*-->//g' | tr '<' '\n'
}

# Every attribute in the tag lines of file $1, one per line as tag, preceding character,
# name and value separated by tabs (values may be double, single or unquoted). A name
# follows a space or "/" and may carry a prefix (xlink:href is its own name). Each match
# is consumed, value included, before the next is looked for.
attrs() {
    awk '
        {
            line = $0
            end = index(line, ">")
            if (end) line = substr(line, 1, end - 1)
            tag = tolower(line)
            sub(/[ \/].*/, "", tag)
            low = tolower(line)
            while (match(low, /[ \/:][a-z][a-z0-9_:-]*[ ]*=[ ]*/)) {
                m = substr(low, RSTART, RLENGTH)
                prev = substr(m, 1, 1)
                name = substr(m, 2)
                sub(/[ ]*=[ ]*$/, "", name)
                rest = substr(line, RSTART + RLENGTH)
                used = RSTART + RLENGTH - 1
                q = substr(rest, 1, 1)
                if (q == "\"" || q == "'\''") {
                    rest = substr(rest, 2)
                    stop = index(rest, q)
                    if (!stop) stop = length(rest) + 1
                    v = substr(rest, 1, stop - 1)
                    used += stop + 1
                } else {
                    v = rest
                    sub(/[ >].*/, "", v)
                    used += length(v)
                }
                printf "%s\t%s\t%s\t%s\n", tag, prev, name, v
                line = substr(line, used + 1)
                low = substr(low, used + 1)
            }
        }' "$1"
}

# The values of attribute $1 in the attribute list $2 (from attrs), including prefixed
# ones such as xlink:href.
attr_values() {
    awk -F '\t' -v name="$1" '$3 == name || $3 ~ (":" name "$") { print $4 }' "$2"
}

# Prints one line per problem in the site at $1; returns non-zero if there are any.
check_site() {
    site=$1
    out=$work/problems
    : > "$out"
    found=0
    for page in "$site"/*.html; do
        [ -e "$page" ] || continue
        found=1
        name=${page#"$site"/}
        dir=$(dirname "$page")
        tags "$page" > "$work/tags"
        attrs "$work/tags" > "$work/attrs"

        # Every local href, src and srcset points at a file; every #fragment at an id.
        { attr_values href "$work/attrs"; attr_values src "$work/attrs"
          attr_values srcset "$work/attrs" | tr ',' '\n' | awk '{ print $1 }'; } > "$work/urls"
        attr_values id "$work/attrs" > "$work/ids"
        while IFS= read -r url; do
            case $url in
                '') continue ;;
                http:* | https:* | //* | mailto:* | data:*) continue ;;
                '#') continue ;;
                '#'*)
                    grep -Fxq -- "${url#\#}" "$work/ids" ||
                        echo "$name: link to missing id $url" >> "$out"
                    continue ;;
            esac
            path=${url%%#*}
            path=${path%%\?*}
            case /$path/ in
                */../* | */./*) echo "$name: $url has a . or .. segment" >> "$out"; continue ;;
            esac
            case $path in
                /*) echo "$name: absolute path $url (use relative URLs)" >> "$out"; continue ;;
                */ | '') path=${path}index.html ;;
            esac
            if [ ! -f "$dir/$path" ]; then
                echo "$name: $url does not exist" >> "$out"
                continue
            fi
            # A place on another page of ours.
            case $url in *.html'#'?* | */'#'?*)
                tags "$dir/$path" > "$work/tags2"
                attrs "$work/tags2" > "$work/attrs2"
                attr_values id "$work/attrs2" | grep -Fxq -- "${url#*#}" ||
                    echo "$name: link to missing id $url" >> "$out" ;;
            esac
        done < "$work/urls"

        # Only the href of a plain <a> may point off-site; no other attribute value (srcset
        # candidates included) may hold a remote URL, and nothing may embed or ping.
        awk -F '\t' '
            $3 == "ping" { print "ping attribute on <" $1 ">" }
            $1 == "a" && $3 == "href" { next }
            $4 ~ /(^|[ ,("'\''])(https?:|\/\/)/ { print "remote URL in " $3 " of <" $1 ">" }
        ' "$work/attrs" | sed "s|^|$name: |" >> "$out"
        awk '
            { low = tolower($0); end = index(low, ">"); if (end) low = substr(low, 1, end - 1) }
            low ~ /^(iframe|embed|object|frame|portal)([ \/]|$)/ { print "embedded content <" $1 ">" }
        ' "$work/tags" | sed "s|^|$name: |" >> "$out"

        # Every <img> has alt, width and height.
        awk '
            { low = tolower($0); end = index(low, ">"); if (end) low = substr(low, 1, end - 1) }
            low ~ /^img([ \/]|$)/ {
                for (n = split("alt width height", a, " "); n > 0; n--)
                    if (low !~ ("[ /]" a[n] "[ ]*=")) print "<img> without " a[n] ": <" substr($0, 1, 60)
            }
        ' "$work/tags" | sed "s|^|$name: |" >> "$out"

        # lang, a title, a viewport and a description.
        grep -Eiq '^html[^>]*[ ]lang[ ]*=[ ]*["'\'']?[a-z]' "$work/tags" ||
            echo "$name: <html> has no lang" >> "$out"
        grep -Eiq '^title>[ ]*[^ ]' "$work/tags" || echo "$name: no <title>" >> "$out"
        grep -Ei '^meta[ /]' "$work/tags" > "$work/meta" || :
        grep -Eiq 'name[ ]*=[ ]*["'\'']?viewport' "$work/meta" ||
            echo "$name: no meta viewport" >> "$out"
        grep -Ei 'name[ ]*=[ ]*["'\'']?description' "$work/meta" | grep -Eiq 'content[ ]*=[ ]*["'\'']?[^"'\'' >]' ||
            echo "$name: no meta description" >> "$out"

        # No domain: no canonical link, <base> or og:url (a remote <meta content> fails above).
        grep -Eiq '^link[^>]*rel[ ]*=[ ]*["'\'']?[^>]*canonical' "$work/tags" &&
            echo "$name: canonical link" >> "$out"
        grep -Eiq '^base([ />]|$)' "$work/tags" && echo "$name: <base> tag" >> "$out"
        grep -Eiq '(og|twitter):url' "$work/tags" && echo "$name: og:url or twitter:url" >> "$out"
    done
    [ "$found" = 1 ] || echo "no HTML pages in $site" >> "$out"

    # CSS, in style sheets and in pages: no remote url() or @import; local url() resolves.
    for css in "$site"/*.css "$site"/*.html; do
        [ -e "$css" ] || continue
        name=${css#"$site"/}
        tr '\n\r\t' '   ' < "$css" > "$work/flat"
        grep -Eiq 'url\([ ]*["'\'']?[ ]*(https?:|//)' "$work/flat" && echo "$name: remote url()" >> "$out"
        grep -Eiq '@import[ ]+(url\()?[ ]*["'\'']?[ ]*(https?:|//)' "$work/flat" &&
            echo "$name: remote @import" >> "$out"
        grep -Eiq 'image-set\([^;{}]*["'\'' (,](https?:|//)' "$work/flat" && echo "$name: remote image-set()" >> "$out"
        case $css in *.css) ;; *) continue ;; esac
        awk '{ s = $0; low = tolower(s)
                while (match(low, /url\([^)]*\)/)) {
                    print substr(s, RSTART, RLENGTH)
                    s = substr(s, RSTART + RLENGTH); low = substr(low, RSTART + RLENGTH)
                } }' "$work/flat" | sed -e 's/^[uU][rR][lL](//' -e 's/)$//' -e 's/^[ "'\'']*//' -e 's/[ "'\'']*$//' |
            while IFS= read -r url; do
                case $url in http:* | https:* | //* | data:* | '#'* | '') continue ;; esac
                path=${url%%[?#]*}
                [ -f "$(dirname "$css")/$path" ] || echo "$name: url($url) does not exist" >> "$out"
            done
    done

    if [ -s "$out" ]; then
        cat "$out"
        return 1
    fi
}

[ -f site/index.html ] || fail 'site/index.html is missing'
if ! check_site "$repo/site" > "$work/report"; then
    cat "$work/report" >&2
    fail 'site/ has the problems above'
fi

# Planted failures: each mutation of a copy of the site must be caught.
plant() {
    label=$1 file=$2 expr=$3 want=$4
    rm -rf "$work/copy"
    cp -R "$repo/site" "$work/copy"
    sed "$expr" "$work/copy/$file" > "$work/mutated"
    cmp -s "$work/mutated" "$work/copy/$file" && fail "planted '$label' did not change $file"
    cat "$work/mutated" > "$work/copy/$file"
    check_site "$work/copy" > "$work/planted" && fail "checker missed: $label"
    grep -Fq -- "$want" "$work/planted" || fail "checker caught '$label' but did not report '$want': $(cat "$work/planted")"
    :
}
plant 'missing local file' index.html 's#</body>#<a href="missing.html">x</a></body>#' 'missing.html does not exist'
plant 'missing image' index.html 's#</body>#<img src="assets/missing.png" alt="" width="1" height="1"></body>#' 'assets/missing.png does not exist'
plant 'missing fragment on another page' index.html 's#</body>#<a href="install.html\#nowhere">x</a></body>#' 'missing id install.html'
plant 'missing fragment' index.html 's#</body>#<a href="\#nowhere">x</a></body>#' 'missing id'
plant 'missing srcset file' index.html 's#</body>#<picture><source srcset="assets/none.png 2x"><img src="assets/vesper-icon.svg" alt="" width="1" height="1"></picture></body>#' 'assets/none.png does not exist'
plant 'remote image' index.html 's#</body>#<img src="https://example.com/x.png" alt="" width="1" height="1"></body>#' 'remote URL in src of <img>'
plant 'remote style sheet' index.html 's#</head>#<link rel="stylesheet" href="//cdn.example.com/x.css"></head>#' 'remote URL in href of <link>'
plant 'remote font preload' index.html "s#</head>#<link rel='preload' href='https://fonts.example.com/f.woff2'></head>#" 'remote URL in href of <link>'
plant 'off-site script' index.html 's#</body>#<script src="https://example.com/t.js"></script></body>#' 'remote URL in src of <script>'
plant 'iframe embed' index.html 's#</body>#<iframe title="x" src="assets/vesper-icon.svg"></iframe></body>#' 'embedded content <iframe>'
plant 'remote url() in CSS' style.css '1s#^#body { background: url("https://example.com/a.png"); }#' 'remote url()'
plant 'remote @import in CSS' style.css '1s#^#@import "https://fonts.example.com/f.css";#' 'remote @import'
plant 'missing url() in CSS' style.css '1s#^#body { background: url(assets/none.png); }#' 'url(assets/none.png) does not exist'
plant 'remote url() in inline style' index.html 's#</head>#<style>a { background: url(//example.com/a.png) }</style></head>#' 'remote url()'
plant 'img without alt' index.html 's#</body>#<img src="assets/vesper-icon.svg" width="1" height="1"></body>#' '<img> without alt'
plant 'img without width' index.html 's#</body>#<img src="assets/vesper-icon.svg" alt="" height="1"></body>#' '<img> without width'
plant 'img without height' index.html 's#</body>#<img src="assets/vesper-icon.svg" alt="" width="1"></body>#' '<img> without height'
plant 'no lang' index.html 's#<html lang="en">#<html>#' 'no lang'
plant 'no title' index.html 's#<title>[^<]*</title>##' 'no <title>'
plant 'no viewport' index.html '/name="viewport"/d' 'no meta viewport'
plant 'no description' index.html '/name="description"/d' 'no meta description'
plant 'canonical link' index.html 's#</head>#<link rel="canonical" href="index.html"></head>#' 'canonical link'
plant 'base tag' index.html 's#</head>#<base href="./"></head>#' '<base> tag'
plant 'og:url' index.html 's#</head>#<meta property="og:url" content="index.html"></head>#' 'og:url or twitter:url'
plant 'domain in meta' index.html 's#</head>#<meta property="og:image" content="https://vesper.example/x.png"></head>#' 'remote URL in content of <meta>'
plant 'absolute path' index.html 's#</body>#<a href="/index.html">x</a></body>#' 'absolute path'
plant 'second remote srcset candidate' index.html 's#</body>#<picture><source srcset="assets/vesper-icon.svg 1x, https://example.com/b.png 2x"><img src="assets/vesper-icon.svg" alt="" width="1" height="1"></picture></body>#' 'remote URL in srcset of <source>'
plant 'remote data attribute' index.html 's#</body>#<div data-x="a b //example.com/x"></div></body>#' 'remote URL in data-x of <div>'
plant 'dot-dot path to a real file' index.html 's#</body>#<a href="../README.md">x</a></body>#' 'segment'
plant 'dot-dot path in the middle' index.html 's#</body>#<img src="assets/../assets/vesper-icon.svg" alt="" width="1" height="1"></body>#' 'segment'
plant 'remote xlink:href' index.html 's#</body>#<svg><use xlink:href="https://example.com/s.svg\#a"></use></svg></body>#' 'remote URL in xlink:href of <use>'
plant 'remote xlink:href on svg a' index.html 's#</body>#<svg><a xlink:href="https://example.com/"><text>x</text></a></svg></body>#' 'remote URL in xlink:href of <a>'
plant 'ping attribute' index.html 's#<a href="\#get">#<a href="\#get" ping="assets/vesper-icon.svg">#' 'ping attribute on <a>'
plant 'remote image-set() in CSS' style.css '1s#^#body { background: image-set("https://example.com/a.png" 1x); }#' 'remote image-set()'
plant 'remote image-set() in inline style' index.html 's#</head>#<style>a { background: image-set("a.png" 1x, "//example.com/b.png" 2x) }</style></head>#' 'remote image-set()'
plant 'remote image-set() in style attribute' index.html "s#</body>#<div style='background: image-set(\"https://example.com/a.png\" 1x)'></div></body>#" 'remote URL in style of <div>'

# Assets are copies of the repo's own images: each must match its source, and every
# asset must have one (no unused or stray files).
for asset in site/assets/*; do
    name=${asset##*/}
    case $name in
    *.png) source=docs/screenshots/$name ;;
    *.svg) source=design/logo/$name ;;
    *) fail "unexpected asset $asset" ;;
    esac
    [ -f "$source" ] || fail "$asset has no source at $source"
    cmp -s "$asset" "$source" || fail "$asset differs from $source; copy it again"
    cat site/*.html | grep -Fq "assets/$name" || fail "$asset is not used by any page"
done

# Vercel's settings: valid JSON with known keys only, and exactly this content security
# policy. The page must fit it too: what the policy blocks would work on GitHub Pages and
# break on Vercel, so scripts, inline styles and data: addresses are refused in the page.
vercel_check() {
    python3 -I - "$1" "$2" <<'PY'
import json, re, sys
path, page = sys.argv[1:]
try:
    config = json.load(open(path))
except ValueError as error:
    sys.exit(f"{path} is not valid JSON: {error}")
known = {"$schema", "cleanUrls", "trailingSlash", "ignoreCommand", "headers"}
if set(config) != known:
    sys.exit(f"{path}: keys are {sorted(config)}, expected {sorted(known)}")
headers = {h["key"].lower(): h["value"] for rule in config["headers"]
           if rule.get("source") == "/(.*)" for h in rule["headers"]}
csp = headers.get("content-security-policy", "")
directives = {d.split()[0]: d.split()[1:] for d in csp.split(";") if d.strip()}
none, own = ["'none'"], ["'self'"]
expected = {"default-src": none, "img-src": own, "style-src": own, "base-uri": none,
            "form-action": none, "frame-ancestors": none}
if directives != expected:
    sys.exit(f"{path}: the content security policy is {directives}, expected {expected}")
for name, value in {"referrer-policy": "no-referrer", "x-content-type-options": "nosniff",
                    "cross-origin-opener-policy": "same-origin"}.items():
    if headers.get(name) != value:
        sys.exit(f"{path}: {name} is {headers.get(name)}, expected {value}")
if not re.fullmatch(r"max-age=\d{7,}", headers.get("strict-transport-security", "")):
    sys.exit(f"{path}: Strict-Transport-Security must be a max-age only (no includeSubDomains or preload)")
html = re.sub(r"<!--.*?-->", "", open(page).read(), flags=re.S)
for what, pattern in {"a script": r"<script\b", "an inline style sheet": r"<style\b",
                      "a style attribute": r"<[^>]*\sstyle\s*=", "an event handler": r"<[^>]*\son[a-z]+\s*=",
                      "a data: address": r"""(?:src|href|srcset)\s*=\s*["']?\s*data:"""}.items():
    if re.search(pattern, html, re.I):
        sys.exit(f"{page}: {what}, which the policy in {path} blocks")
PY
}
for page in site/*.html; do
    vercel_check site/vercel.json "$page" || fail "site/vercel.json and $page: see above"
done
# vercel_rejects NAME SED [index.html]: the check must refuse the settings (or the page)
# changed by SED.
vercel_rejects() {
    cp site/vercel.json site/index.html "$work/"
    sed "$2" "site/${3:-vercel.json}" >"$work/${3:-vercel.json}"
    ! cmp -s "site/${3:-vercel.json}" "$work/${3:-vercel.json}" || fail "Vercel check, $1: the change did nothing"
    if vercel_check "$work/vercel.json" "$work/index.html" 2>/dev/null; then fail "Vercel check accepts: $1"; fi
}
vercel_rejects 'a looser image source' "s/img-src 'self'/img-src */"
vercel_rejects 'connections anywhere' "s/form-action 'none'/&; connect-src */"
vercel_rejects 'framing allowed' "s/; frame-ancestors 'none'//"
vercel_rejects 'no nosniff' '/nosniff/d'
vercel_rejects 'HSTS on every subdomain' 's/max-age=63072000/&; includeSubDomains; preload/'
vercel_rejects 'a misspelled key' 's/"cleanUrls"/"cleanUrl"/'
vercel_rejects 'an inline script' 's#</body>#<script>1</script>&#' index.html
vercel_rejects 'an inline style sheet' 's#</head>#<style>p{}</style>&#' index.html
vercel_rejects 'a style attribute' 's#<body>#<body style="color:red">#' index.html
vercel_rejects 'an event handler' 's#<body>#<body onload="x()">#' index.html
vercel_rejects 'a data: image' 's#src="assets/vesper-icon.svg"#src="data:image/png,x"#' index.html

# ignoreCommand, run as Vercel does (in site/; exit 0 skips the build): it must build when
# site/ changed anywhere since the last deployment, and whenever it can't tell.
ignore=$(python3 -I -c 'import json; print(json.load(open("site/vercel.json"))["ignoreCommand"])')
ignore_repo=$work/ignore-repo
mkdir -p "$ignore_repo/site"
(
    cd "$ignore_repo" || exit 1
    git init -q
    commit() { git add -A && git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm "$1"; }
    echo 1 >site/index.html; echo 1 >other; commit one
    first=$(git rev-parse HEAD)
    echo 2 >site/index.html; commit site
    echo 2 >other; commit other
    second=$(git rev-parse HEAD^)
    builds() { ! (cd site && VERCEL_GIT_PREVIOUS_SHA=$1 sh -c "$ignore"); }
    builds "$first" || { echo 'site/ changed two commits ago: not built' >&2; exit 1; }
    ! builds "$second" || { echo 'nothing in site/ changed: built' >&2; exit 1; }
    builds '' || { echo 'first deployment: not built' >&2; exit 1; }
    builds 0123456789012345678901234567890123456789 || { echo 'unknown last deployment: not built' >&2; exit 1; }
) || fail "site/vercel.json's ignoreCommand: see above"

grep -qx 'README.md' site/.vercelignore || fail 'site/.vercelignore must keep README.md off the site'
# As long as GitHub Pages serves this folder (see site/README.md for the switch).
if grep -Fq 'cp -R site/. _site/' .github/workflows/site.yml; then
    grep -Fq 'rm _site/README.md _site/vercel.json _site/.vercelignore' .github/workflows/site.yml ||
        fail "site.yml must keep the Vercel settings out of the GitHub Pages copy"
fi

echo "site: ok"
