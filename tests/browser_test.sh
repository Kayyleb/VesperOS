#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
hook=config/hooks/live/0250-brave.hook.chroot

# The chroot hook checks absolute paths under /usr and /etc, outside PATH stubs.
awk '
    { sub(/[[:blank:]]*#.*/, "") }
    $1 == "apt-get" && $2 == "purge" {
        firefox = konqueror = 0
        for (i = 3; i <= NF; i++) {
            if ($i == "firefox-esr") firefox = 1
            if ($i == "konqueror") konqueror = 1
        }
        if (firefox && konqueror) purge = 1
    }
    END { exit !purge }
' "$hook" || {
    echo 'FAIL: Brave hook must purge firefox-esr and konqueror together' >&2
    exit 1
}

awk '
    { sub(/[[:blank:]]*#.*/, "") }
    $1 == "for" && $3 == "in" {
        firefox = konqueror = 0
        for (i = 4; i <= NF; i++) {
            package = $i
            sub(/;$/, "", package)
            if (package == "firefox-esr") firefox = 1
            if (package == "konqueror") konqueror = 1
        }
        browser_loop = firefox && konqueror
        query = failure = 0
        variable = "$" $2
    }
    browser_loop && $1 == "!" && $2 == "dpkg-query" &&
        index($0, "\"" variable "\"") && index($0, "^install ok installed$") { query = 1 }
    browser_loop && index($0, "brave: " variable " is installed; Brave Origin should be the only browser") &&
        index($0, "exit 1") { failure = 1 }
    $1 == "done" {
        if (browser_loop && query && failure) guard = 1
        browser_loop = 0
    }
    END { exit !guard }
' "$hook" || {
    echo 'FAIL: Brave hook must check both firefox-esr and konqueror and fail if either is installed' >&2
    exit 1
}

echo 'PASS: Brave hook purges both competing browsers and checks that neither remains installed'
