#!/bin/sh
set -eu
[ "$#" -eq 2 ] || { echo "usage: $0 PATH_TO_LLVM_STUDY NEW_DIR" >&2; exit 2; }
here=$(CDPATH='' cd "$(dirname "$0")" && pwd -P)
mkdir "$2"
while read -r project repo revision path digest; do
  target="$2/$project/$path"
  mkdir -p "$(dirname "$target")"
  curl --fail --silent --show-error --location --max-time 60 \
    "https://raw.githubusercontent.com/$repo/$revision/$path" -o "$target"
  actual=$(openssl dgst -sha256 -r "$target" | cut -d' ' -f1)
  [ "$actual" = "$digest" ] || { echo "invalid source: $path" >&2; exit 1; }
done < "$here/sources.tsv"
for project in go python zlib; do
  "$1" check-corpus "$2/$project" "$here/$project/corpus.json"
done
