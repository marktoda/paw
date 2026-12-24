#!/usr/bin/env bash
# Prints, one per line, the xcodebuild test identifier of each test name
# given (`Class` or `Class/test`), found where it is declared: a unit test in
# app/PawTests or a UI test in app/PawUITests. "PawTests" names every unit
# test. If neither declares a name, it is named on stderr and the exit status
# is 1: xcodebuild would run nothing for it and pass.
# With --ui, prints every UI test instead, as `Class/test`.
# Usage: test-id.sh NAME... | --ui
set -euo pipefail
app="$(cd "$(dirname "$0")/../app" && pwd)"

# Every `Class` and `Class/test` declared in app/$1 by classes of type $2.
declared() {
  awk -v base="$2" '
    /^(final )?class [A-Za-z0-9_]+: / {
      sub(/^final /, ""); class = $3 == base ? substr($2, 1, length($2) - 1) : ""
      if (class) print class
    }
    /^}/ { class = "" }
    class && /^    func test[A-Za-z0-9_]*\(\)/ { sub(/\(.*/, "", $2); print class "/" $2 }
  ' "$app/$1"/*.swift
}
ui="$(declared PawUITests PawUITestCase)"
if [ "${1:-}" = --ui ]; then
  grep / <<<"$ui"
  exit
fi
unit="$(declared PawTests XCTestCase)"

ids=()
unknown=0
for name in "$@"; do
  if [ "$name" = PawTests ]; then
    ids+=(PawTests)
  elif grep -qxF -- "$name" <<<"$unit"; then
    ids+=("PawTests/$name")
  elif grep -qxF -- "$name" <<<"$ui"; then
    ids+=("PawUITests/$name")
  else
    echo "test-id: no test named $name in app/PawTests or app/PawUITests" >&2
    unknown=1
  fi
done
[ "$unknown" = 0 ] || exit 1
[ ${#ids[@]} -eq 0 ] || printf '%s\n' "${ids[@]}"
