#!/bin/sh
# Rejection tests. Never write into the product checkout or an existing study.
set -eu
[ "$#" -eq 2 ] || exit 2
exe="$1"
root="$2"
mkdir "$root"
src="$root/source"
mkdir "$src"
printf 'aa\n' > "$src/unit"
printf 'survey\n' > "$root/prompt"
reject() { if "$@" >/dev/null 2>&1; then echo "unexpected acceptance: $*" >&2; exit 1; fi; }
"$exe" freeze-corpus "$src" "$root/prompt" "$root/pin"
"$exe" check-corpus "$src" "$root/pin"
reject "$exe" freeze-corpus "$src" "$root/prompt" "$root/pin"
reject "$exe" freeze-corpus "$src" "$root/prompt" "$src/pin"
reject "$exe" freeze-corpus "$src" "$src/unit" "$root/unsafe-pin"
printf 'bb\n' > "$src/unit"
reject "$exe" check-corpus "$src" "$root/pin"
printf 'aa\n' > "$src/unit"
touch "$src/extra"
reject "$exe" check-corpus "$src" "$root/pin"
rm "$src/extra"
ln -s "$root/prompt" "$src/link"
reject "$exe" freeze-corpus "$src" "$root/prompt" "$root/link-pin"
rm "$src/link"
"$exe" check-corpus "$src" "$root/pin"
