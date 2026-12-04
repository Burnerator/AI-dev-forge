#!/usr/bin/env bash
# Pin the secrets scanner the pre-push hook trusts.
#
# Usage: scripts/trust-scanner.sh [--yes] <commit-or-ref>
#   Shows how the scanner (scripts/check_secrets.sh, .gitleaks.toml,
#   .gitleaksignore, and the files any of them link to) differs between the currently pinned commit and
#   <commit-or-ref>, asks for confirmation (unless --yes), and stores the full
#   commit ID in git config forge.trustedCommit. A pin never moves on fetch:
#   run this again, after reading the diff, to accept a new scanner version.
set -euo pipefail
export GIT_NO_REPLACE_OBJECTS=1
# Legacy grafts (.git/info/grafts) could rewrite the ancestry the scans walk
# while a push still sends the real history: ignore them.
export GIT_GRAFT_FILE=/nonexistent/forge-ignores-grafts # a path that never exists; /dev/null would count as a graft file
# Git Bash on Windows stores a versioned symlink's target with the platform's
# path semantics: '\' separators and, for an absolute link, a 'C:' drive letter.
# A git tree always uses '/', so we normalize the target to '/' before walking it
# and reject a drive-letter/UNC absolute the same as a leading '/'. Both are gated
# to Windows so a (legal) POSIX file name containing '\' or ':' keeps its meaning.
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) _win=1 ;; *) _win=0 ;; esac

yes=0
if [[ "${1:-}" == "--yes" ]]; then yes=1; shift; fi
if [[ $# -ne 1 ]]; then
  sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
fi

new=$(git rev-parse --verify --quiet "${1}^{commit}") || {
  echo "ERROR: not a commit: $1" >&2
  exit 1
}
if ! git cat-file -e "$new:scripts/check_secrets.sh" 2>/dev/null; then
  echo "ERROR: ${new:0:12} has no scripts/check_secrets.sh; nothing to trust." >&2
  exit 1
fi

# resolve <commit> <path>: print <path> and every path it leads to through
# symlinks, so a change in a link target cannot hide behind an unchanged link.
resolve() {
  # Walk the path one component at a time inside the commit's tree, following
  # symlinks wherever they appear (a link to a directory included). Prints every
  # path visited. Fails if a component is missing, a link leaves the tree, or
  # the walk does not end at a tracked regular file. Prints nothing (success)
  # only if the starting path does not exist at all.
  local commit="$1" start="$2" hops=0 done_path="" rest="$2" comp entry mode cand target
  # A newline or CR in a path would break the newline-delimited output below
  # (callers read it line by line, and the scanner check takes the last line),
  # letting the real target hide behind a different validated file. Trailing ones
  # are the sharp edge: `$(...)` strips them, so reads below use a sentinel to
  # keep them. Git allows these bytes in names, so refuse any; fail closed.
  case "$start" in
    *$'\n'*|*$'\r'*) echo "ERROR: $start contains a newline or CR in its path; refusing to pin." >&2; return 1 ;;
  esac
  while [[ -n "$rest" ]]; do
    comp="${rest%%/*}"
    if [[ "$rest" == */* ]]; then rest="${rest#*/}"; else rest=""; fi
    [[ -z "$comp" || "$comp" == "." ]] && continue
    if [[ "$comp" == ".." ]]; then
      if [[ -z "$done_path" ]]; then
        echo "ERROR: $start links outside the repository." >&2
        return 1
      fi
      [[ "$done_path" == */* ]] && done_path="${done_path%/*}" || done_path=""
      continue
    fi
    cand="${done_path:+$done_path/}$comp"
    entry="$(git ls-tree "$commit" -- "$cand")"
    if [[ -z "$entry" ]]; then
      if [[ "$cand" == "$start" && $hops -eq 0 ]]; then
        return 0 # the file simply does not exist (optional policy files)
      fi
      echo "ERROR: $start resolves through $cand, which is not tracked at ${commit:0:12}." >&2
      return 1
    fi
    mode="${entry%% *}"
    if [[ "$mode" == "120000" ]]; then
      hops=$((hops + 1))
      if [[ $hops -gt 20 ]]; then
        echo "ERROR: too many symlink hops from $start." >&2
        return 1
      fi
      printf '%s\n' "$cand"
      # Sentinel keeps a trailing newline that `$(...)` would otherwise strip, so
      # a target like "realfile\n" cannot be reviewed as "realfile".
      target="$(git cat-file -p "$commit:$cand"; printf x)"; target="${target%x}"
      case "$target" in
        *$'\n'*|*$'\r'*) echo "ERROR: $start links through a target containing a newline or CR; refusing to pin." >&2; return 1 ;;
      esac
      # Windows: '\' is always a separator (never a file-name byte), so a legit
      # in-repo target like '..\real\x' walks correctly once mapped to '/'.
      [[ $_win -eq 1 ]] && target="${target//\\//}"
      if [[ "$target" == /* ]]; then
        echo "ERROR: $start links outside the repository ($target)." >&2
        return 1
      fi
      # A Windows absolute target (drive letter 'C:/...' or UNC '//host/...') also
      # leaves the repository; the '//' form is already caught by the '/*' above.
      if [[ $_win -eq 1 && "$target" == [A-Za-z]:* ]]; then
        echo "ERROR: $start links outside the repository ($target)." >&2
        return 1
      fi
      rest="$target${rest:+/$rest}" # relative to the link's directory, done_path
      continue
    fi
    done_path="$cand"
    if [[ -n "$rest" && "$mode" != "040000" ]]; then
      echo "ERROR: $start resolves through $cand, which is not a directory." >&2
      return 1
    fi
  done
  if [[ "$mode" != "100644" && "$mode" != "100755" ]]; then
    echo "ERROR: $start does not resolve to a tracked regular file." >&2
    return 1
  fi
  printf '%s\n' "$done_path"
}

base_files=(scripts/check_secrets.sh .gitleaks.toml .gitleaksignore)
old=$(git config --get forge.trustedCommit || true)
files=()
for c in "$new" ${old:+"$old"}; do
  git cat-file -e "${c}^{commit}" 2>/dev/null || continue
  for f in "${base_files[@]}"; do
    # Command substitution, not process substitution, so a failure stops here
    # before anything is pinned.
    resolved=$(resolve "$c" "$f") || { echo "Not changed: cannot review $f at ${c:0:12}." >&2; exit 1; }
    while IFS= read -r r; do [[ -n "$r" ]] && files+=("$r"); done <<<"$resolved"
  done
done
# policy_uses_extend_path <file>: parse the TOML for real (tomllib, Python
# 3.11+) and succeed if it sets extend.path in any spelling. Exit 2 when no
# parser is available: the caller fails closed.
policy_uses_extend_path() {
  local py
  for py in python3 python3.14 python3.13 python3.12 python3.11; do
    command -v "$py" >/dev/null 2>&1 || continue
    "$py" -I -c 'import tomllib' 2>/dev/null || continue
    "$py" -I -c '
import sys, tomllib
try:
    data = tomllib.load(open(sys.argv[1], "rb"))
except Exception as exc:
    print(f"invalid TOML: {exc}", file=sys.stderr)
    sys.exit(3)
# gitleaks loads config via Viper, which lowercases keys, so [Extend]/Path
# is extend.path too; match that, not the case-sensitive TOML keys.
def has_extend_path(d):
    if not isinstance(d, dict):
        return False
    for k, v in d.items():
        if k.lower() == "extend" and isinstance(v, dict):
            if any(kk.lower() == "path" for kk in v):
                return True
    return False
sys.exit(0 if has_extend_path(data) else 1)' "$1"
    return $?
  done
  return 2
}
# The policy must be self-contained: no extend.path to an unreviewed file.
if git cat-file -e "$new:.gitleaks.toml" 2>/dev/null; then
  policy_tmp="$(mktemp)"
  git cat-file -p "$new:.gitleaks.toml" >"$policy_tmp"
  ep_status=0
  policy_uses_extend_path "$policy_tmp" || ep_status=$?
  rm -f "$policy_tmp"
  case $ep_status in
    0) echo "Not changed: .gitleaks.toml at ${new:0:12} uses [extend] path, which this review cannot cover." >&2; exit 1 ;;
    1) ;;
    2) echo "Not changed: validating .gitleaks.toml needs Python 3.11+ (tomllib)." >&2; exit 1 ;;
    *) echo "Not changed: .gitleaks.toml at ${new:0:12} is not valid TOML." >&2; exit 1 ;;
  esac
fi
# The scanner itself must end at a tracked executable. Capture resolve's output
# and propagate its exit (a `| tail -1` would mask a failure), then take the last
# line: resolve refuses any newline in a path, so each line is one whole path.
scanner_resolved="$(resolve "$new" scripts/check_secrets.sh)" || {
  echo "Not changed: cannot review scripts/check_secrets.sh at ${new:0:12}." >&2; exit 1; }
scanner_final="${scanner_resolved##*$'\n'}"
scanner_mode="$(git ls-tree "$new" -- "$scanner_final" | awk '{print $1}')"
# Must be a tracked regular file (blob), never a symlink, gitlink or tree. Where
# git records the executable bit (core.fileMode=true, the Unix default) the
# scanner must be committed executable (100755); a 100644 there is a red flag.
# On Windows git cannot record the bit (core.fileMode=false), so the scanner is
# committed 100644 and we accept it (it runs under bash either way).
if [[ "$(git config --bool core.fileMode 2>/dev/null || true)" == "false" ]]; then
  scanner_ok=" 100644 100755 "
else
  scanner_ok=" 100755 "
fi
if [[ "$scanner_ok" != *" ${scanner_mode:-none} "* ]]; then
  echo "Not changed: scripts/check_secrets.sh at ${new:0:12} does not resolve to a tracked executable (mode ${scanner_mode:-none})." >&2
  exit 1
fi
# Unique, order kept. Compare whole array elements, never a search in their
# space-joined concatenation: a path containing spaces could otherwise make a
# distinct file (e.g. a policy file) look already present and drop it from the
# review shown before pinning.
uniq_files=()
for f in "${files[@]}"; do
  dup=0
  for u in ${uniq_files[@]+"${uniq_files[@]}"}; do
    [[ "$u" == "$f" ]] && { dup=1; break; }
  done
  [[ $dup -eq 0 ]] && uniq_files+=("$f")
done
files=("${uniq_files[@]}")
if [[ -n "$old" ]] && git cat-file -e "${old}^{commit}" 2>/dev/null; then
  if [[ "$old" == "$new" ]]; then
    echo "forge.trustedCommit is already ${new:0:12}."
    exit 0
  fi
  echo "Scanner changes from the pinned ${old:0:12} to ${new:0:12}:"
  # Literal text: no binary attribute, no external diff, no textconv can hide
  # or transform what the scanner really contains.
  git --no-pager -c diff.external= diff --no-ext-diff --no-textconv --text --stat "$old" "$new" -- "${files[@]}"
  git --no-pager -c diff.external= diff --no-ext-diff --no-textconv --text "$old" "$new" -- "${files[@]}"
else
  echo "Nothing pinned yet. Full scanner files at ${new:0:12} (links followed):"
  for f in "${files[@]}"; do
    git cat-file -e "$new:$f" 2>/dev/null || continue
    [[ "$(git ls-tree "$new" -- "$f" | awk '{print $1}')" == "120000" ]] && { echo "--- $f -> $(git cat-file -p "$new:$f")"; continue; }
    echo "--- $f"
    git cat-file -p "$new:$f" # raw blob, no filters
  done
fi

if [[ $yes -eq 0 ]]; then
  read -r -p "Trust the scanner at ${new:0:12}? [y/N] " answer
  [[ "$answer" == "y" || "$answer" == "Y" ]] || { echo "Not changed."; exit 1; }
fi
git config forge.trustedCommit "$new"
# Keep the pinned commit reachable so a later history rewrite + gc cannot prune
# it (which would block every push). Recover an older hash-only pin the same way:
#   git update-ref refs/forge/trusted-scanner <forge.trustedCommit>
git update-ref refs/forge/trusted-scanner "$new"
echo "forge.trustedCommit = $new (also kept at refs/forge/trusted-scanner)"
