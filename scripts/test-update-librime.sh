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

setup_dependency() {
  local submodule=$1 branch=$2 patch=$3 mode=$4
  local upstream="$CASE_ROOT/$submodule-upstream"
  mkdir -p "$upstream/src"
  git -C "$upstream" init -q -b "$branch"
  cat >"$upstream/src/api.cc" <<'EOF'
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
  printf 'stable context\n' >"$upstream/src/stable.cc"
  git -C "$upstream" add .
  git -C "$upstream" commit -qm "$submodule base"
  DEPENDENCY_BASE_SHA=$(git -C "$upstream" rev-parse HEAD)

  git -C "$CASE_ROOT/parent" -c protocol.file.allow=always submodule add -q \
    "$upstream" "$submodule"
  awk -v mode="$mode" '
    /set_option/ && mode == "rewrite" {
      print "  save_option(option, value);"; next
    }
    { print }
    /set_option/ { print "  save_option(option, value);" }
  ' "$CASE_ROOT/parent/$submodule/src/api.cc" >"$CASE_ROOT/patched"
  mv "$CASE_ROOT/patched" "$CASE_ROOT/parent/$submodule/src/api.cc"
  printf 'patched line\n' >>"$CASE_ROOT/parent/$submodule/src/stable.cc"
  git -C "$CASE_ROOT/parent/$submodule" diff >"$CASE_ROOT/parent/$patch"
  git -C "$CASE_ROOT/parent/$submodule" restore .
}

advance_upstream() {
  local submodule=$1 mode=$2 file=src/api.cc
  local upstream="$CASE_ROOT/$submodule-upstream"
  if [ "$mode" = unchanged ]; then
    DEPENDENCY_NEW_SHA=$(git -C "$upstream" rev-parse HEAD)
    return
  fi

  if [ "$mode" = delete ]; then
    git -C "$upstream" rm -q src/api.cc
  else
    if [ "$mode" != additive-no-rename ]; then
      git -C "$upstream" mv src/api.cc src/api.h
      file=src/api.h
    fi
    if [ "$mode" = additive ] || [ "$mode" = rewrite ] ||
        [ "$mode" = additive-no-rename ]; then
      sed 's/set_option(option, value);/set_option(option, value, true);/' \
        "$upstream/$file" >"$CASE_ROOT/changed"
      mv "$CASE_ROOT/changed" "$upstream/$file"
    fi
    if [ "$mode" = dropped ]; then
      printf 'patched line\n' >>"$upstream/src/stable.cc"
    fi
  fi
  git -C "$upstream" add .
  git -C "$upstream" commit -qm upstream
  DEPENDENCY_NEW_SHA=$(git -C "$upstream" rev-parse HEAD)
}

setup_case() {
  local name=$1 mode=$2 predict_mode=${3:-unchanged}
  CASE_ROOT="$TEST_ROOT/$name"
  mkdir -p "$CASE_ROOT/parent/patches"
  git -C "$CASE_ROOT/parent" init -q -b master
  setup_dependency librime master patches/librime.patch "$mode"
  BASE_SHA=$DEPENDENCY_BASE_SHA
  setup_dependency librime-predict-leveldb main patches/librime-predict.patch "$predict_mode"
  PREDICT_BASE_SHA=$DEPENDENCY_BASE_SHA
  cp "$SCRIPT_DIR/update-librime.sh" "$CASE_ROOT/parent/update-librime.sh"
  git -C "$CASE_ROOT/parent" add .
  git -C "$CASE_ROOT/parent" commit -qm fixture
  PARENT_SHA=$(git -C "$CASE_ROOT/parent" rev-parse HEAD)
  advance_upstream librime "$mode"
  NEW_SHA=$DEPENDENCY_NEW_SHA
  advance_upstream librime-predict-leveldb "$predict_mode"
  PREDICT_NEW_SHA=$DEPENDENCY_NEW_SHA
}

run_updater() {
  (cd "$CASE_ROOT/parent" && bash update-librime.sh "$@") \
    >"$CASE_ROOT/output" 2>&1
}

assert_clean() {
  [ -z "$(git -C "$CASE_ROOT/parent" status --porcelain)" ] ||
    fail 'parent repository is dirty'
  for submodule in librime librime-predict-leveldb; do
    [ -z "$(git -C "$CASE_ROOT/parent/$submodule" status --porcelain)" ] ||
      fail "$submodule is dirty"
  done
}

assert_rollback() {
  [ "$(git -C "$CASE_ROOT/parent" rev-parse HEAD)" = "$PARENT_SHA" ] ||
    fail 'failure created a commit'
  [ "$(git -C "$CASE_ROOT/parent/librime" rev-parse HEAD)" = "$BASE_SHA" ] ||
    fail 'failure did not restore submodule revision'
  [ "$(git -C "$CASE_ROOT/parent/librime-predict-leveldb" rev-parse HEAD)" = "$PREDICT_BASE_SHA" ] ||
    fail 'failure did not restore prediction plugin revision'
  assert_clean
}

assert_updated() {
  [ "$(git -C "$CASE_ROOT/parent/librime" rev-parse HEAD)" = "$NEW_SHA" ] ||
    fail 'update did not pin librime revision'
  [ "$(git -C "$CASE_ROOT/parent/librime-predict-leveldb" rev-parse HEAD)" = "$PREDICT_NEW_SHA" ] ||
    fail 'update did not pin prediction plugin revision'
  [ "$(git -C "$CASE_ROOT/parent" rev-list --count "$PARENT_SHA..HEAD")" = 1 ] ||
    fail 'dependency updates were not committed together'
  git -C "$CASE_ROOT/parent/librime" apply --check ../patches/librime.patch
  git -C "$CASE_ROOT/parent/librime-predict-leveldb" apply --check ../patches/librime-predict.patch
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

for mode in predict-only both; do
  core_mode=unchanged
  [ "$mode" != both ] || core_mode=additive
  setup_case "$mode" "$core_mode" additive
  if ! run_updater --fix-patch; then
    cat "$CASE_ROOT/output"
    fail "$mode update failed"
  fi
  assert_updated
  git -C "$CASE_ROOT/parent/librime-predict-leveldb" apply ../patches/librime-predict.patch
  contains 'save_option(option, value);' "$CASE_ROOT/parent/librime-predict-leveldb/src/api.h" ||
    fail 'prediction patch lost added lines'
  contains 'set_option(option, value, true);' "$CASE_ROOT/parent/librime-predict-leveldb/src/api.h" ||
    fail 'prediction patch lost upstream lines'
  git -C "$CASE_ROOT/parent/librime-predict-leveldb" restore .
  UPDATED_PARENT_SHA=$(git -C "$CASE_ROOT/parent" rev-parse HEAD)
  run_updater --fix-patch
  [ "$(git -C "$CASE_ROOT/parent" rev-parse HEAD)" = "$UPDATED_PARENT_SHA" ] ||
    fail 'repeated prediction update created a commit'
  assert_clean
  printf 'PASS: %s updates and validates both dependencies in one commit\n' "$mode"
done

setup_case predict-failure additive rewrite
if run_updater --fix-patch; then
  fail 'unsafe prediction patch unexpectedly succeeded'
fi
assert_rollback
printf 'PASS: prediction patch failure rolls back both pins and patches\n'

setup_case both-dry-run additive additive
run_updater --fix-patch --dry-run
assert_rollback
printf 'PASS: dry run preserves both dependencies and patches\n'

for patch in librime librime-predict; do
  setup_case "invalid-$patch" unchanged unchanged
  printf 'invalid patch\n' >"$CASE_ROOT/parent/patches/$patch.patch"
  git -C "$CASE_ROOT/parent" add "patches/$patch.patch"
  git -C "$CASE_ROOT/parent" commit -qm 'invalid patch fixture'
  PARENT_SHA=$(git -C "$CASE_ROOT/parent" rev-parse HEAD)
  if run_updater --fix-patch; then
    fail "up-to-date $patch skipped its patch check"
  fi
  contains "patches/$patch.patch does not apply" "$CASE_ROOT/output" ||
    fail 'up-to-date patch check did not identify the failing patch'
  assert_rollback
  printf 'PASS: up-to-date %s still validates its patch\n' "$patch"
done

setup_case source-migration unchanged unchanged
git clone -q "$CASE_ROOT/librime-predict-leveldb-upstream" "$CASE_ROOT/new-predict-upstream"
printf 'new prediction implementation\n' >"$CASE_ROOT/new-predict-upstream/src/new.cc"
git -C "$CASE_ROOT/new-predict-upstream" add src/new.cc
git -C "$CASE_ROOT/new-predict-upstream" commit -qm 'new prediction source'
PREDICT_NEW_SHA=$(git -C "$CASE_ROOT/new-predict-upstream" rev-parse HEAD)
git -C "$CASE_ROOT/parent" config -f .gitmodules submodule.librime-predict-leveldb.url \
  "$CASE_ROOT/new-predict-upstream"
git -C "$CASE_ROOT/parent" add .gitmodules
git -C "$CASE_ROOT/parent" commit -qm 'switch prediction source'
PARENT_SHA=$(git -C "$CASE_ROOT/parent" rev-parse HEAD)
run_updater
assert_updated
[ "$(git -C "$CASE_ROOT/parent/librime-predict-leveldb" remote get-url origin)" = \
  "$CASE_ROOT/new-predict-upstream" ] || fail 'prediction source URL was not synchronized'
printf 'PASS: existing checkout follows the prediction source URL from .gitmodules\n'

setup_case unrelated-staged rename unchanged
printf 'unrelated staged change\n' >"$CASE_ROOT/parent/unrelated.txt"
git -C "$CASE_ROOT/parent" add unrelated.txt
run_updater --fix-patch
[ -z "$(git -C "$CASE_ROOT/parent" ls-tree --name-only HEAD unrelated.txt)" ] ||
  fail 'update committed an unrelated staged file'
[ "$(git -C "$CASE_ROOT/parent" diff --cached --name-only)" = unrelated.txt ] ||
  fail 'update changed unrelated staging'
git -C "$CASE_ROOT/parent" reset -q -- unrelated.txt
rm "$CASE_ROOT/parent/unrelated.txt"
assert_updated
printf 'PASS: successful update preserves unrelated staging\n'

setup_case unrelated-staged-rollback additive rewrite
printf 'unrelated staged change\n' >"$CASE_ROOT/parent/unrelated.txt"
git -C "$CASE_ROOT/parent" add unrelated.txt
if run_updater --fix-patch; then
  fail 'unsafe prediction patch unexpectedly succeeded with unrelated staging'
fi
[ "$(git -C "$CASE_ROOT/parent" diff --cached --name-only)" = unrelated.txt ] ||
  fail 'rollback changed unrelated staging'
git -C "$CASE_ROOT/parent" reset -q -- unrelated.txt
rm "$CASE_ROOT/parent/unrelated.txt"
assert_rollback
printf 'PASS: failed update preserves unrelated staging\n'

setup_case dirty-predict rename unchanged
printf 'local prediction change\n' >>"$CASE_ROOT/parent/librime-predict-leveldb/src/api.cc"
if run_updater --fix-patch; then
  fail 'dirty prediction submodule unexpectedly succeeded'
fi
contains 'local prediction change' "$CASE_ROOT/parent/librime-predict-leveldb/src/api.cc" ||
  fail 'dirty prediction content was changed'
git -C "$CASE_ROOT/parent/librime-predict-leveldb" restore .
assert_rollback
printf 'PASS: dirty prediction submodule is preserved and rejected\n'

setup_case staged-predict-patch rename unchanged
printf 'local patch change\n' >>"$CASE_ROOT/parent/patches/librime-predict.patch"
git -C "$CASE_ROOT/parent" add patches/librime-predict.patch
if run_updater --fix-patch; then
  fail 'staged prediction patch unexpectedly succeeded'
fi
contains 'local patch change' "$CASE_ROOT/parent/patches/librime-predict.patch" ||
  fail 'staged prediction patch was changed'
git -C "$CASE_ROOT/parent" restore --source=HEAD --staged --worktree patches/librime-predict.patch
assert_rollback
printf 'PASS: staged prediction patch is preserved and rejected\n'

setup_case staged-predict-pin unchanged rename
git -C "$CASE_ROOT/parent/librime-predict-leveldb" fetch -q origin main
git -C "$CASE_ROOT/parent/librime-predict-leveldb" checkout -q --detach "$PREDICT_NEW_SHA"
git -C "$CASE_ROOT/parent" add librime-predict-leveldb
if run_updater --fix-patch; then
  fail 'staged prediction pin unexpectedly succeeded'
fi
[ "$(git -C "$CASE_ROOT/parent" rev-parse :librime-predict-leveldb)" = "$PREDICT_NEW_SHA" ] ||
  fail 'staged prediction pin was changed'
git -C "$CASE_ROOT/parent" reset -q -- librime-predict-leveldb
git -C "$CASE_ROOT/parent/librime-predict-leveldb" checkout -q --detach "$PREDICT_BASE_SHA"
assert_rollback
printf 'PASS: staged prediction pin is preserved and rejected\n'

export GIT_ALLOW_PROTOCOL=file
for mode in new existing; do
  setup_case "nested-$mode" unchanged rewrite
  nested_upstream="$CASE_ROOT/nested-upstream"
  mkdir -p "$nested_upstream"
  git -C "$nested_upstream" init -q -b main
  printf 'original dependency\n' >"$nested_upstream/data"
  git -C "$nested_upstream" add data
  git -C "$nested_upstream" commit -qm 'nested dependency'
  NESTED_BASE_SHA=$(git -C "$nested_upstream" rev-parse HEAD)
  git -C "$CASE_ROOT/librime-upstream" submodule add -q "$nested_upstream" deps/nested
  git -C "$CASE_ROOT/librime-upstream" commit -qm 'add nested dependency'

  if [ "$mode" = existing ]; then
    BASE_SHA=$(git -C "$CASE_ROOT/librime-upstream" rev-parse HEAD)
    git -C "$CASE_ROOT/parent/librime" fetch -q origin master
    git -C "$CASE_ROOT/parent/librime" checkout -q --detach "$BASE_SHA"
    git -C "$CASE_ROOT/parent/librime" submodule update -q --init --recursive
    git -C "$CASE_ROOT/parent" add librime
    git -C "$CASE_ROOT/parent" commit -qm 'pin existing nested dependency'
    PARENT_SHA=$(git -C "$CASE_ROOT/parent" rev-parse HEAD)
    printf 'updated dependency\n' >"$nested_upstream/data"
    git -C "$nested_upstream" commit -qam 'update nested dependency'
    git -C "$CASE_ROOT/librime-upstream/deps/nested" fetch -q origin main
    git -C "$CASE_ROOT/librime-upstream/deps/nested" checkout -q --detach origin/main
  fi
  advance_upstream librime additive
  NEW_SHA=$DEPENDENCY_NEW_SHA

  printf 'plugins/\n' >"$CASE_ROOT/excludes"
  git -C "$CASE_ROOT/parent/librime" config core.excludesFile "$CASE_ROOT/excludes"
  ignored_plugin="$CASE_ROOT/parent/librime/plugins/local"
  mkdir -p "$ignored_plugin"
  git -C "$ignored_plugin" init -q -b main
  printf 'local plugin content\n' >"$ignored_plugin/data"
  git -C "$ignored_plugin" add data
  git -C "$ignored_plugin" commit -qm 'local plugin'
  IGNORED_PLUGIN_SHA=$(git -C "$ignored_plugin" rev-parse HEAD)

  if run_updater --fix-patch; then
    fail 'unsafe prediction patch unexpectedly succeeded with nested dependencies'
  fi
  assert_rollback
  if [ "$mode" = new ]; then
    [ ! -e "$CASE_ROOT/parent/librime/deps/nested/.git" ] ||
      fail 'rollback left a newly initialized nested checkout'
  else
    [ "$(git -C "$CASE_ROOT/parent/librime/deps/nested" rev-parse HEAD)" = "$NESTED_BASE_SHA" ] ||
      fail 'rollback did not restore the existing nested dependency'
  fi
  [ "$(git -C "$ignored_plugin" rev-parse HEAD)" = "$IGNORED_PLUGIN_SHA" ] ||
    fail 'rollback changed the ignored independent plugin'
  contains 'local plugin content' "$ignored_plugin/data" ||
    fail 'rollback removed ignored plugin content'
  printf 'PASS: rollback restores %s nested dependencies and preserves ignored plugins\n' "$mode"
done
