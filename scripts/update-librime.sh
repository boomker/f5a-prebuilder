#!/usr/bin/env bash
#
# Update librime from boomker/librime master and the prediction plugin from
# boomker/librime-predict main, keeping both patches and pins in one commit.
#
# Usage:
#   scripts/update-librime.sh [--fix-patch] [--push] [--dry-run]
#
#   --fix-patch  Follow upstream file renames, then adapt each dependency's patch
#                with `git apply --3way` and regenerate the patch file. Conflicting
#                hunks that only add lines are re-anchored on the new upstream
#                side, so upstream refactors of the surrounding code do not
#                force a manual patch edit.
#   --push       Push the resulting commit to origin.
#   --dry-run    Only report whether an update is available; change nothing.
#
# Each submodule and its patch must always be committed together. CI checks
# both patches against the pinned revisions before building.

set -euo pipefail

SUBMODULES=(librime librime-predict-leveldb)
PATCHES=(patches/librime.patch patches/librime-predict.patch)
UPSTREAM_BRANCHES=(master main)
OLD_SHAS=()
NEW_SHAS=()

FIX_PATCH=0
DO_PUSH=0
DRY_RUN=0

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

for arg in "$@"; do
  case "$arg" in
    --fix-patch) FIX_PATCH=1 ;;
    --push) DO_PUSH=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "error: unknown argument: $arg" >&2; usage >&2; exit 2 ;;
  esac
done

info() { printf '==> %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) ||
  die "not inside a git repository"
cd "$REPO_ROOT"

# --- preconditions -----------------------------------------------------------

git rev-parse --verify -q HEAD >/dev/null || die "repository has no commits"

for index in "${!SUBMODULES[@]}"; do
  SUBMODULE=${SUBMODULES[$index]}
  PATCH=${PATCHES[$index]}
  [ -f "$PATCH" ] || die "$PATCH not found"

  if [ ! -e "$SUBMODULE/.git" ]; then
    [ "$DRY_RUN" -eq 0 ] || die "initialize $SUBMODULE before running --dry-run"
    info "initializing $SUBMODULE submodule"
    git submodule update --init -- "$SUBMODULE"
  fi

  if [ -n "$(git -C "$SUBMODULE" status --porcelain)" ]; then
    die "$SUBMODULE has uncommitted changes; commit them or run 'git -C $SUBMODULE checkout .' first"
  fi

  if ! git diff --quiet -- "$PATCH" || ! git diff --cached --quiet -- "$PATCH"; then
    die "$PATCH has uncommitted changes; commit or discard them first"
  fi

  if ! git diff --cached --quiet -- "$SUBMODULE"; then
    die "$SUBMODULE pointer is already staged; commit or reset it first"
  fi

  OLD_SHAS[$index]=$(git -C "$SUBMODULE" rev-parse HEAD)
done

HAS_UPDATE=0
for index in "${!SUBMODULES[@]}"; do
  SUBMODULE=${SUBMODULES[$index]}
  UPSTREAM_BRANCH=${UPSTREAM_BRANCHES[$index]}
  OLD_SHA=${OLD_SHAS[$index]}
  git submodule sync -- "$SUBMODULE"
  info "fetching $SUBMODULE origin/$UPSTREAM_BRANCH"
  git -C "$SUBMODULE" fetch --quiet origin "$UPSTREAM_BRANCH"
  NEW_SHA=$(git -C "$SUBMODULE" rev-parse "origin/$UPSTREAM_BRANCH")
  NEW_SHAS[$index]=$NEW_SHA

  if [ "$OLD_SHA" = "$NEW_SHA" ]; then
    info "$SUBMODULE already at ${NEW_SHA:0:7}"
  else
    HAS_UPDATE=1
    info "$SUBMODULE: ${OLD_SHA:0:7} -> ${NEW_SHA:0:7}"
    git -C "$SUBMODULE" log --oneline --no-decorate "$OLD_SHA..$NEW_SHA" | sed 's/^/    /'
  fi
done

if [ "$HAS_UPDATE" -eq 0 ]; then
  for index in "${!SUBMODULES[@]}"; do
    SUBMODULE=${SUBMODULES[$index]}
    PATCH=${PATCHES[$index]}
    git -C "$SUBMODULE" apply --check "../$PATCH" ||
      die "$SUBMODULE is up to date but $PATCH does not apply; fix the patch first"
  done
  exit 0
fi

if [ "$DRY_RUN" -eq 1 ]; then
  info "dry run: no changes made"
  exit 0
fi

# --- update pointer ----------------------------------------------------------

MUTATED=1
COMMITTED=0

rollback() {
  set +e
  for index in "${!SUBMODULES[@]}"; do
    SUBMODULE=${SUBMODULES[$index]}
    git -C "$SUBMODULE" reset -q --hard
    git -C "$SUBMODULE" clean -qfd
    git -C "$SUBMODULE" checkout -q --detach --recurse-submodules "${OLD_SHAS[$index]}"
    git -C "$SUBMODULE" submodule update --init --recursive
  done
  git reset -q HEAD -- "${SUBMODULES[@]}" "${PATCHES[@]}"
  git checkout -q -- "${PATCHES[@]}"
}

on_exit() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ "$MUTATED" -eq 1 ] && [ "$COMMITTED" -eq 0 ]; then
    warn "rolling back librime and prediction plugin pointers and patches"
    rollback
  fi
}
trap on_exit EXIT

# --- keep the patch applicable ----------------------------------------------

# `git apply --3way` labels the checked-out revision ("ours") upstream and the
# patched result ("theirs") the patch.  Upstream routinely refactors the lines
# around the places we touch, which turns additive hunks into conflicts.  For
# those we keep the upstream side and re-attach only the added lines, anchored
# on the closest surviving context line.  Hunks that remove or rewrite upstream
# lines are never guessed at: they abort the script instead.

# Follow only renames Git detects between the pinned and updated revisions.
# Preserve blob IDs so the 3-way merge still uses the original patch base.
retarget_patch_renames() {
  local updated
  updated=$(mktemp)
  if ! git -C "$SUBMODULE" diff --find-renames --name-status --diff-filter=R \
      "$OLD_SHA" "$NEW_SHA" | awk -F '\t' '
      FILENAME == "-" { renamed[$2] = $3; next }
      /^diff --git / {
        split($0, paths, " ")
        file = substr(paths[3], 3)
        retarget = (paths[4] == "b/" file && file in renamed)
        if (retarget) {
          target = renamed[file]
          print "diff --git a/" target " b/" target
          print "==> retargeted patch: " file " -> " target > "/dev/stderr"
          next
        }
      }
      /^@@/ { retarget = 0 }
      retarget && /^--- / { print "--- a/" target; next }
      retarget && /^\+\+\+ / { print "+++ b/" target; next }
      { print }
    ' - "$PATCH" >"$updated"; then
    rm -f "$updated"
    return 1
  fi
  cat "$updated" >"$PATCH"
  rm -f "$updated"
}

# Print the body of the (possibly retargeted) patch section for a file.
patch_section() {
  awk -v f="$1" '
    /^diff --git / { inside = ($3 == "a/" f); next }
    inside && !/^(index |--- |\+\+\+ )/ { print }
  ' "$PATCH"
}

# Insert the added lines of a purely additive patch section into an existing
# file, anchoring each block after the last context line that precedes it.
resolve_additive_hunks() {
  local file=$1 section=$2
  local target="$SUBMODULE/$file" plan merged

  plan=$(mktemp)
  merged=$(mktemp)

  # one plan line per block: <anchor text><US><added line><US><added line>...
  if ! printf '%s\n' "$section" | awk -v plan="$plan" '
      function emit() {
        if (fail || inblock == 0) return
        if (anchor == "") { fail = 1; return }
        printf "%s", anchor >> plan
        n = split(block, parts, "\001")
        for (i = 1; i <= n; i++) printf "\001%s", parts[i] >> plan
        printf "\n" >> plan
        block = ""
        inblock = 0
      }
      BEGIN { fail = 0; inblock = 0; block = "" }
      /^@@/ { emit(); anchor = ""; inblock = 0; next }
      /^\+/ {
        block = block (inblock ? "\001" : "") substr($0, 2)
        inblock = 1
        next
      }
      /^ / { emit(); anchor = substr($0, 2); next }
      /^-/ { fail = 1; exit 1 }
      END { emit(); if (fail) exit 1 }
    '; then
    rm -f "$plan" "$merged"
    return 1
  fi

  if ! awk -v plan="$plan" '
      BEGIN {
        np = 0
        while ((getline line < plan) > 0) {
          np++
          m = split(line, parts, "\001")
          anchors[np] = parts[1]
          trimmed[np] = parts[1]
          sub(/^[ \t]+/, "", trimmed[np])
          cnt[np] = m - 1
          for (i = 2; i <= m; i++) body[np, i - 1] = parts[i]
        }
        close(plan)
        nlines = 0
      }
      { lines[++nlines] = $0 }
      END {
        for (i = 1; i <= np; i++) {
          if (anchors[i] == "") exit 1
          at[i] = 0
          hits = 0
          for (k = 1; k <= nlines; k++) {
            if (index(lines[k], anchors[i]) == 1 ||
                index(lines[k], trimmed[i]) == 1) {
              at[i] = k
              hits++
            }
          }
          if (hits == 0) {
            # Upstream may extend the anchor (extra arguments, flags, ...), so
            # fall back to the first word, which carries the target/identifier.
            tok = trimmed[i]
            sub(/[ \t].*/, "", tok)
            for (k = 1; k <= nlines; k++) {
              t = lines[k]
              sub(/^[ \t]+/, "", t)
              if (index(t, tok) == 1) {
                at[i] = k
                hits++
              }
            }
          }
          if (hits != 1) exit 1
        }
        for (k = 1; k <= nlines; k++) {
          print lines[k]
          for (i = 1; i <= np; i++)
            if (at[i] == k)
              for (j = 1; j <= cnt[i]; j++) print body[i, j]
        }
      }
    ' "$target" >"$merged"; then
    rm -f "$plan" "$merged"
    return 1
  fi

  mv "$merged" "$target"
  rm -f "$plan"
}

# Resolve the conflicts `git apply --3way` left behind, or fail.
resolve_conflicts() {
  local conflicted file section
  conflicted=$(git -C "$SUBMODULE" diff --name-only --diff-filter=U)
  [ -n "$conflicted" ] || return 1

  while IFS= read -r file; do
    [ -n "$file" ] || continue
    section=$(patch_section "$file")
    [ -n "$section" ] || { warn "no patch section for $file"; return 1; }

    if ! printf '%s\n' "$section" | awk '/^-/ { exit 1 }'; then
      warn "$file conflicts on lines the patch rewrites; refusing to guess"
      return 1
    fi

    git -C "$SUBMODULE" checkout --ours -- "$file" ||
      { warn "cannot restore the upstream version of $file"; return 1; }
    if ! resolve_additive_hunks "$file" "$section"; then
      warn "cannot re-anchor the added lines of $file"
      return 1
    fi
    if awk '/^(<<<<<<<|=======|>>>>>>>)/ { found = 1 } END { exit !found }' \
      "$SUBMODULE/$file"; then
      warn "$file still contains conflict markers"
      return 1
    fi
    git -C "$SUBMODULE" add -- "$file"
    info "resolved $file: kept upstream and re-applied the added lines"
  done <<<"$conflicted"
}

for index in "${!SUBMODULES[@]}"; do
  SUBMODULE=${SUBMODULES[$index]}
  PATCH=${PATCHES[$index]}
  OLD_SHA=${OLD_SHAS[$index]}
  NEW_SHA=${NEW_SHAS[$index]}
  if [ "$OLD_SHA" != "$NEW_SHA" ]; then
    git -C "$SUBMODULE" checkout -q --detach "$NEW_SHA"
    git -C "$SUBMODULE" submodule update --init --recursive
  fi

  if git -C "$SUBMODULE" apply --check "../$PATCH" 2>/dev/null; then
    info "$PATCH applies cleanly"
  else
    if [ "$FIX_PATCH" -eq 0 ]; then
      git -C "$SUBMODULE" apply --check "../$PATCH" || true
      die "$PATCH no longer applies at ${NEW_SHA:0:7}; re-run with --fix-patch or update the patch manually"
    fi

    retarget_patch_renames || die "cannot retarget $PATCH to upstream file renames"
    old_files=$(sed -n 's|^diff --git a/\(.*\) b/.*|\1|p' "$PATCH" | sort)

    info "$PATCH no longer applies; attempting a 3-way merge"
    set +e
    git -C "$SUBMODULE" apply --3way "../$PATCH"
    merge_status=$?
    set -e
    if [ "$merge_status" -ne 0 ]; then
      resolve_conflicts ||
        die "3-way merge failed; resolve the conflicts manually and regenerate $PATCH"
    fi

    git -C "$SUBMODULE" diff HEAD >"$PATCH"
    git -C "$SUBMODULE" reset -q --hard
    git -C "$SUBMODULE" clean -qfd

    # Make sure no hunk/file was silently dropped by the 3-way merge.
    new_files=$(sed -n 's|^diff --git a/\(.*\) b/.*|\1|p' "$PATCH" | sort)
    [ -n "$new_files" ] || die "regenerated patch is empty"
    if [ "$old_files" != "$new_files" ]; then
      die "regenerated patch touches a different set of files than the original:
--- old ---
$old_files
--- new ---
$new_files"
    fi

    git -C "$SUBMODULE" apply --check "../$PATCH" ||
      die "regenerated patch does not apply cleanly; review $PATCH manually"

    info "regenerated $PATCH; review it with: git diff -- $PATCH"
  fi
done

# --- commit ------------------------------------------------------------------

BRANCH=$(git branch --show-current)
[ -n "$BRANCH" ] || die "not on a branch; refusing to commit"

git add -- "${SUBMODULES[@]}" "${PATCHES[@]}"

git commit -q --only -m "chore: update librime and prediction plugin" \
  -m "librime: ${NEW_SHAS[0]}
librime-predict: ${NEW_SHAS[1]}" \
  -- "${SUBMODULES[@]}" "${PATCHES[@]}"
COMMITTED=1

info "committed: $(git log -1 --format='%h %s')"

# --- push --------------------------------------------------------------------

if [ "$DO_PUSH" -eq 1 ]; then
  info "pushing to origin/$BRANCH"
  git push origin "HEAD:$BRANCH"
else
  info "not pushed; run 'git push origin $BRANCH' when ready"
fi
