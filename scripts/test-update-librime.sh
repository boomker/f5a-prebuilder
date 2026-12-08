#!/usr/bin/env bash
# Exercise the updater in disposable repositories without network access.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
export GIT_AUTHOR_NAME='Updater Test'
export GIT_AUTHOR_EMAIL='updater-test@example.invalid'
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL=/dev/null

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

contains() {
  awk -v expected="$1" 'index($0, expected) { found = 1 } END { exit !found }' "$2"
}

setup_case() {
  local name=$1 mode=$2 file=src/api.cc
  CASE_ROOT="$TEST_ROOT/$name"
  mkdir -p "$CASE_ROOT/upstream/src" "$CASE_ROOT/parent/patches"
  git -C "$CASE_ROOT/upstream" init -q -b master
  cat >"$CASE_ROOT/upstream/src/api.cc" <<'EOF'
#include <options.h>

namespace example {

void SetOption(const char* option, bool value) {
  auto session = get_session();
  if (!session)
    return;
  auto context = session->context();
  if (!context)
    return;
  set_option(option, value);
}

}  // namespace example
EOF
  printf 'stable context\n' >"$CASE_ROOT/upstream/src/stable.cc"
  git -C "$CASE_ROOT/upstream" add .
  git -C "$CASE_ROOT/upstream" commit -qm base
  BASE_SHA=$(git -C "$CASE_ROOT/upstream" rev-parse HEAD)

  git -C "$CASE_ROOT/parent" init -q -b master
  git -C "$CASE_ROOT/parent" -c protocol.file.allow=always submodule add -q \
    "$CASE_ROOT/upstream" librime
  cp "$SCRIPT_DIR/update-librime.sh" "$CASE_ROOT/parent/update-librime.sh"
  awk -v mode="$mode" '
    /set_option/ && mode == "rewrite" {
      print "  save_option(option, value);"; next
    }
    { print }
    /set_option/ { print "  save_option(option, value);" }
  ' "$CASE_ROOT/parent/librime/src/api.cc" >"$CASE_ROOT/patched"
  mv "$CASE_ROOT/patched" "$CASE_ROOT/parent/librime/src/api.cc"
  printf 'patched line\n' >>"$CASE_ROOT/parent/librime/src/stable.cc"
  git -C "$CASE_ROOT/parent/librime" diff >"$CASE_ROOT/parent/patches/librime.patch"
  git -C "$CASE_ROOT/parent/librime" restore .
  git -C "$CASE_ROOT/parent" add .
  git -C "$CASE_ROOT/parent" commit -qm fixture
  PARENT_SHA=$(git -C "$CASE_ROOT/parent" rev-parse HEAD)

  if [ "$mode" = delete ]; then
    git -C "$CASE_ROOT/upstream" rm -q src/api.cc
  else
    if [ "$mode" != additive-no-rename ]; then
      git -C "$CASE_ROOT/upstream" mv src/api.cc src/api.h
      file=src/api.h
    fi
    if [ "$mode" = additive ] || [ "$mode" = rewrite ] ||
        [ "$mode" = additive-no-rename ]; then
      sed 's/set_option(option, value);/set_option(option, value, true);/' \
        "$CASE_ROOT/upstream/$file" >"$CASE_ROOT/changed"
      mv "$CASE_ROOT/changed" "$CASE_ROOT/upstream/$file"
    fi
    if [ "$mode" = dropped ]; then
      printf 'patched line\n' >>"$CASE_ROOT/upstream/src/stable.cc"
    fi
  fi
  git -C "$CASE_ROOT/upstream" add .
  git -C "$CASE_ROOT/upstream" commit -qm upstream
  NEW_SHA=$(git -C "$CASE_ROOT/upstream" rev-parse HEAD)
}

run_updater() {
  (cd "$CASE_ROOT/parent" && bash update-librime.sh "$@") \
    >"$CASE_ROOT/output" 2>&1
}

assert_clean() {
  [ -z "$(git -C "$CASE_ROOT/parent" status --porcelain)" ] ||
    fail 'parent repository is dirty'
  [ -z "$(git -C "$CASE_ROOT/parent/librime" status --porcelain)" ] ||
    fail 'submodule is dirty'
}

assert_rollback() {
  [ "$(git -C "$CASE_ROOT/parent" rev-parse HEAD)" = "$PARENT_SHA" ] ||
    fail 'failure created a commit'
  [ "$(git -C "$CASE_ROOT/parent/librime" rev-parse HEAD)" = "$BASE_SHA" ] ||
    fail 'failure did not restore submodule revision'
  assert_clean
}

for mode in rename additive additive-no-rename; do
  setup_case "$mode" "$mode"
  file=src/api.h
  [ "$mode" != additive-no-rename ] || file=src/api.cc
  if ! run_updater --fix-patch; then
    cat "$CASE_ROOT/output"
    fail "$mode update failed"
  fi
  [ "$(git -C "$CASE_ROOT/parent/librime" rev-parse HEAD)" = "$NEW_SHA" ] ||
    fail 'update did not pin upstream revision'
  git -C "$CASE_ROOT/parent/librime" apply --check ../patches/librime.patch
  git -C "$CASE_ROOT/parent/librime" apply ../patches/librime.patch
  contains 'save_option(option, value);' "$CASE_ROOT/parent/librime/$file" ||
    fail 'renamed file lost patch content'
  contains 'patched line' "$CASE_ROOT/parent/librime/src/stable.cc" ||
    fail 'unchanged file lost patch content'
  if [ "$mode" != rename ]; then
    contains 'set_option(option, value, true);' "$CASE_ROOT/parent/librime/$file" ||
      fail 'conflict resolution lost upstream content'
    contains "resolved $file" "$CASE_ROOT/output" ||
      fail 'renamed conflict was not resolved'
  fi
  git -C "$CASE_ROOT/parent/librime" restore .
  assert_clean
  UPDATED_PARENT_SHA=$(git -C "$CASE_ROOT/parent" rev-parse HEAD)
  run_updater --fix-patch
  [ "$(git -C "$CASE_ROOT/parent" rev-parse HEAD)" = "$UPDATED_PARENT_SHA" ] ||
    fail 'repeated update created a commit'
  printf 'PASS: %s and repeated update\n' "$mode"
done

for mode in rewrite delete dropped; do
  setup_case "$mode" "$mode"
  if run_updater --fix-patch; then
    fail "$mode unexpectedly succeeded"
  fi
  assert_rollback
  if [ "$mode" = dropped ]; then
    contains 'different set of files' "$CASE_ROOT/output" ||
      fail 'file completeness check did not reject a dropped section'
  fi
  printf 'PASS: %s refuses unsafe adaptation and rolls back\n' "$mode"
done

setup_case no-fix rename
if run_updater; then
  fail 'rename unexpectedly succeeded without --fix-patch'
fi
assert_rollback
printf 'PASS: rename requires --fix-patch\n'

run_updater --fix-patch --dry-run
assert_rollback
printf 'PASS: dry run preserves files and revision\n'
