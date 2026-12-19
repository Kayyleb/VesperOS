# shellcheck shell=sh
# The project website (site/) stays private and self-contained: every resource it loads
# is a local file, nothing comes from another site, images have alt text and sizes, and
# no domain is baked in. The checker then runs on planted failures to prove it catches each.
set -eu

cd "$(dirname "$0")/.."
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

# The values of attribute $1 in the tag lines of file $2 (double, single or no quotes).
attr_values() {
    awk -v name="$1" '
        {
            line = $0
            end = index(line, ">")
            if (end) line = substr(line, 1, end - 1)
            low = tolower(line)
            pat = "[ /]" name "[ ]*=[ ]*"
            while (match(low, pat)) {
                rest = substr(line, RSTART + RLENGTH)
                low = substr(low, RSTART + RLENGTH)
                q = substr(rest, 1, 1)
                if (q == "\"" || q == "'\''") {
                    rest = substr(rest, 2)
                    stop = index(rest, q)
                    if (!stop) stop = length(rest) + 1
                    v = substr(rest, 1, stop - 1)
                } else {
                    v = rest
                    sub(/[ >].*/, "", v)
                }
                print v
            }
        }' "$2"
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

        # Every local href, src and srcset points at a file; every #fragment at an id.
        { attr_values href "$work/tags"; attr_values src "$work/tags"
          attr_values srcset "$work/tags" | tr ',' '\n' | awk '{ print $1 }'; } > "$work/urls"
        attr_values id "$work/tags" > "$work/ids"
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
            case $path in
                /*) echo "$name: absolute path $url (use relative URLs)" >> "$out"; continue ;;
                */ | '') path=${path}index.html ;;
            esac
            [ -f "$dir/$path" ] || echo "$name: $url does not exist" >> "$out"
        done < "$work/urls"

        # Only plain <a> links may point off-site; nothing else may load from another host.
        awk '
            { low = tolower($0); end = index(low, ">"); if (end) low = substr(low, 1, end - 1) }
            low ~ /^(iframe|embed|object|frame|portal)([ \/]|$)/ { print "embedded content <" $1 ">"; next }
            low ~ /^a([ \/]|$)/ { next }
            low ~ /[ \/](src|href|srcset|poster|data|action|formaction|background|content)[ ]*=[ ]*["'\'']?[^"'\'' >]*(https?:|\/\/)/ {
                print "remote resource in <" $1 ">"
            }
            low ~ /^script([ \/]|$)/ && low ~ /[ \/]src[ ]*=/ && low ~ /src[ ]*=[ ]*["'\'']?(https?:|\/\/)/ {
                print "off-site script"
            }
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
        case $css in *.css) ;; *) continue ;; esac
        grep -Eio 'url\([^)]*\)' "$work/flat" | sed -e 's/^[uU][rR][lL](//' -e 's/)$//' -e 's/^[ "'\'']*//' -e 's/[ "'\'']*$//' |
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
    label=$1 file=$2 expr=$3
    rm -rf "$work/copy"
    cp -R "$repo/site" "$work/copy"
    sed "$expr" "$work/copy/$file" > "$work/mutated"
    cmp -s "$work/mutated" "$work/copy/$file" && fail "planted '$label' did not change $file"
    cat "$work/mutated" > "$work/copy/$file"
    check_site "$work/copy" > /dev/null && fail "checker missed: $label"
    :
}
plant 'missing local file' index.html 's#</body>#<a href="missing.html">x</a></body>#'
plant 'missing image' index.html 's#</body>#<img src="assets/missing.png" alt="" width="1" height="1"></body>#'
plant 'missing fragment' index.html 's#</body>#<a href="\#nowhere">x</a></body>#'
plant 'missing srcset file' index.html 's#</body>#<picture><source srcset="assets/none.png 2x"><img src="assets/vesper-icon.svg" alt="" width="1" height="1"></picture></body>#'
plant 'remote image' index.html 's#</body>#<img src="https://example.com/x.png" alt="" width="1" height="1"></body>#'
plant 'remote style sheet' index.html 's#</head>#<link rel="stylesheet" href="//cdn.example.com/x.css"></head>#'
plant 'remote font preload' index.html "s#</head>#<link rel='preload' href='https://fonts.example.com/f.woff2'></head>#"
plant 'off-site script' index.html 's#</body>#<script src="https://example.com/t.js"></script></body>#'
plant 'iframe embed' index.html 's#</body>#<iframe title="x" src="assets/vesper-icon.svg"></iframe></body>#'
plant 'remote url() in CSS' style.css '1s#^#body { background: url("https://example.com/a.png"); }#'
plant 'remote @import in CSS' style.css '1s#^#@import "https://fonts.example.com/f.css";#'
plant 'missing url() in CSS' style.css '1s#^#body { background: url(assets/none.png); }#'
plant 'remote url() in inline style' index.html 's#</head>#<style>a { background: url(//example.com/a.png) }</style></head>#'
plant 'img without alt' index.html 's#</body>#<img src="assets/vesper-icon.svg" width="1" height="1"></body>#'
plant 'img without width' index.html 's#</body>#<img src="assets/vesper-icon.svg" alt="" height="1"></body>#'
plant 'img without height' index.html 's#</body>#<img src="assets/vesper-icon.svg" alt="" width="1"></body>#'
plant 'no lang' index.html 's#<html lang="en">#<html>#'
plant 'no title' index.html 's#<title>[^<]*</title>##'
plant 'no viewport' index.html '/name="viewport"/d'
plant 'no description' index.html '/name="description"/d'
plant 'canonical link' index.html 's#</head>#<link rel="canonical" href="index.html"></head>#'
plant 'base tag' index.html 's#</head>#<base href="./"></head>#'
plant 'og:url' index.html 's#</head>#<meta property="og:url" content="index.html"></head>#'
plant 'domain in meta' index.html 's#</head>#<meta property="og:image" content="https://vesper.example/x.png"></head>#'
plant 'absolute path' index.html 's#</body>#<a href="/index.html">x</a></body>#'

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
    grep -Fq "assets/$name" site/index.html || fail "$asset is not used by site/index.html"
done

echo "site: ok"
