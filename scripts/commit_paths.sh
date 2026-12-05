#!/usr/bin/env bash
# Commit exactly the named paths through a PRIVATE index, so a peer's `git add`
# can never ride into your commit and your staging never touches theirs.
#
#   bash scripts/commit_paths.sh -m "message" -- path [path...]
#   bash scripts/commit_paths.sh -F msgfile  -- path [path...]
#
# Refuses: no paths, '.', directories, globs, '-A'-style spellings, paths with
# nothing to commit, and any result whose staged set differs from what you named.
# Afterwards re-syncs ONLY those paths in the shared index.
set -euo pipefail

msg_args=()
while [ $# -gt 0 ]; do
  case "$1" in
    -m|-F) [ $# -ge 2 ] || { echo "commit_paths: $1 needs a value" >&2; exit 2; }
           msg_args=("$1" "$2"); shift 2 ;;
    --) shift; break ;;
    *) echo "commit_paths: usage: -m MSG|-F FILE -- path..." >&2; exit 2 ;;
  esac
done
[ "${#msg_args[@]}" -eq 2 ] || { echo "commit_paths: need -m or -F" >&2; exit 2; }
[ $# -gt 0 ] || { echo "commit_paths: name at least one path after --" >&2; exit 2; }

root="$(git rev-parse --show-toplevel)"; cd "$root"
for p in "$@"; do
  case "$p" in
    .|./|/*|..|../*|*/..|*/../*|-*) echo "commit_paths: refusing broad/escaping path '$p'" >&2; exit 2 ;;
    *'*'*|*'?'*|*'['*) echo "commit_paths: refusing glob '$p'; name files explicitly" >&2; exit 2 ;;
  esac
  if [ -d "$p" ] && [ ! -L "$p" ]; then echo "commit_paths: '$p' is a directory; name its files" >&2; exit 2; fi
done

want="$(printf '%s\n' "$@" | LC_ALL=C sort -u)"
shared_idx="$(git rev-parse --git-path index)"
idx="$(mktemp "${TMPDIR:-/tmp}/commit_paths.XXXXXX")"
cleanup() { rm -f "$idx"; }
trap cleanup EXIT
cp "$shared_idx" "$idx" 2>/dev/null || true   # stat cache only; entries are reset to HEAD below
export GIT_INDEX_FILE="$idx"
# Reset every entry to HEAD: a peer's staged work is not carried over.
git read-tree --reset HEAD
git add -- "$@"   # confined to the named pathspecs; also stages deletions
got="$(git diff --cached --name-only -z --no-renames | tr '\0' '\n' | LC_ALL=C sort -u)"
[ -n "$got" ] || { echo "commit_paths: nothing to commit in the named paths" >&2; exit 1; }
extra="$(comm -13 <(printf '%s\n' "$want") <(printf '%s\n' "$got"))"
[ -z "$extra" ] || { echo "commit_paths: staged paths you did not name:" >&2; echo "$extra" >&2; exit 1; }
git commit "${msg_args[@]}"
unset GIT_INDEX_FILE
git reset -q -- "$@" 2>/dev/null || true   # re-sync your paths only in the shared index
