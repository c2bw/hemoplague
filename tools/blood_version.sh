#!/bin/sh
# Changes the newest supported version of Blood everywhere in this repository:
#
#     tools/blood_version.sh X.Y.Z
#
# Older versions stay supported. Remove or add those by hand in toolchain.ex, check.yml and the docs.
# Then add it to CHANGELOG.md, whose older entries stay as they are. Run `mix check`, and read what
# guides/architecture.md and guides/safety.md claim about Blood.
set -eu
cd "$(dirname "$0")/.."

new=${1:?usage: tools/blood_version.sh VERSION}
echo "$new" | grep -Eqx '[0-9]+\.[0-9]+\.[0-9]+' || { echo "not a version: $new" >&2; exit 1; }
old=$(sed -n 's/.*@supported_blood \[.*"\([0-9.]*\)"\].*/\1/p' lib/hemoplague/toolchain.ex)
[ -n "$old" ] || { echo "no supported version in toolchain.ex" >&2; exit 1; }

pattern=$(echo "$old" | sed 's/\./\\./g')
git grep -lF "$old" -- ':!mix.lock' ':!CHANGELOG.md' | while read -r file; do
    sed "s/$pattern/$new/g" "$file" > "$file.new"
    cat "$file.new" > "$file"
    rm "$file.new"
done
echo "$old -> $new"
