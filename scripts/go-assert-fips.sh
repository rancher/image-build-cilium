#!/bin/sh
set -eu

if [ "$#" -eq 0 ]; then
    echo "usage: $0 file1 [file2 ...]" >&2
    exit 1
fi

for exe in "$@"; do
    if ! buildinfo=$(go version -m "$exe"); then
        echo "$exe: unable to read Go build information" >&2
        exit 1
    fi
    if ! printf '%s\n' "$buildinfo" | grep -Eq '^[[:space:]]*build[[:space:]]+GOFIPS140=v1[.]26[.]0$'; then
        echo "$exe: built without GOFIPS140=v1.26.0" >&2
        exit 1
    fi
done
