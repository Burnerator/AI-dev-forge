#!/usr/bin/env bash
# Install AI-dev-forge rules, skills and MCP configs into a project.
#
# Usage: install.sh [--force] [--dry-run] <project-dir>
#
#   --force    overwrite files that already exist in the project
#   --dry-run  show what would be done without changing anything

set -euo pipefail

FORGE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
FORCE=0
DRY_RUN=0
TARGET=""

usage() {
  sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force) FORCE=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    *)
      if [[ -n "$TARGET" ]]; then
        echo "Only one project directory can be given." >&2; exit 2
      fi
      TARGET="$1"
      ;;
  esac
  shift
done

if [[ -z "$TARGET" ]]; then
  usage >&2; exit 2
fi
if [[ ! -d "$TARGET" ]]; then
  echo "Not a directory: $TARGET" >&2; exit 1
fi
TARGET="$(cd "$TARGET" && pwd -P)"

# Refuse the forge itself or anything inside it (e.g. template/), before any change.
if [[ "$TARGET/" == "$FORGE_DIR/"* ]]; then
  echo "Refusing to install the forge into itself or into a directory inside it." >&2; exit 1
fi

run() {
  if [[ $DRY_RUN -eq 1 ]]; then
    echo "  [dry-run] $*"
  else
    "$@"
  fi
}

# safe_parents <dest>: refuse if any existing directory between the project root
# and <dest> is a symlink, so no write can be redirected outside the project.
safe_parents() {
  local rel="${1#"$TARGET"/}" path="$TARGET" part
  local IFS=/
  # shellcheck disable=SC2086 # word splitting on / is intended
  set -- $rel
  while [[ $# -gt 1 ]]; do
    part="$1"; shift
    path="$path/$part"
    if [[ -L "$path" ]]; then
      echo "ERROR: ${path#"$TARGET"/} is a symlink; refusing to write through it." >&2
      echo "       Replace it with a real directory and re-run." >&2
      exit 1
    fi
    if [[ -e "$path" && ! -d "$path" ]]; then
      echo "ERROR: ${path#"$TARGET"/} exists and is not a directory; nothing was installed." >&2
      exit 1
    fi
  done
}

# file_slot <dest>: the destination of a file must not be a real directory, and
# must not be a special file (FIFO, device, socket). A FIFO would otherwise reach
# the create/copy path and block the write (no reader), hanging the installer after
# it has already copied other files.
file_slot() {
  safe_parents "$1"
  if [[ -d "$1" && ! -L "$1" ]]; then
    echo "ERROR: ${1#"$TARGET"/} is a directory where a file is expected; nothing was installed." >&2
    exit 1
  fi
  if [[ -e "$1" && ! -L "$1" && ! -f "$1" && ! -d "$1" ]]; then
    echo "ERROR: ${1#"$TARGET"/} is a special file (FIFO/device/socket), not a regular file; nothing was installed." >&2
    exit 1
  fi
}

# copy_file <src> <dest>: copy unless dest exists (or --force). Never follows a
# symlink at dest: without --force it is skipped, with --force the link itself
# is replaced by a regular file.
copy_file() {
  local src="$1" dest="$2"
  safe_parents "$dest"
  if [[ -e "$dest" || -L "$dest" ]]; then
    if [[ $FORCE -eq 0 ]]; then
      echo "  skip    ${dest#"$TARGET"/} (exists; use --force to overwrite)"
      return
    fi
    run rm -f "$dest"
  fi
  run mkdir -p "$(dirname "$dest")"
  run cp "$src" "$dest"
  echo "  write   ${dest#"$TARGET"/}"
}

# The forge's LF rules live in a marked block so merging stays idempotent.
GA_START="# >>> AI-dev-forge (managed block; keep these lines, edit around them) >>>"
GA_END="# <<< AI-dev-forge <<<"
# The forge's own files whose line endings the managed block pins to LF, and
# whose EFFECTIVE attribute the installer verifies after merging.
GA_FILES=(scripts/check.sh scripts/check_secrets.sh scripts/trust-scanner.sh .githooks/pre-push)

# Marker matching tolerates a trailing CR: a .gitattributes saved with CRLF line
# endings (common on Windows) would otherwise keep a '\r' on every line, so the
# literal marker comparison would miss an existing block and append a second one,
# leaving a stale rule (e.g. an old broad `*.sh`) in force.

# ga_replace_block <file> <src>: print <file> with its single COMPLETE managed
# block replaced IN PLACE by the contents of <src> (markers matched CR-tolerantly).
# User lines both above AND below the block are printed verbatim and keep their
# position, so a project rule after the block does not lose precedence to the
# forge's rules. Only called for a file with exactly one well-formed block.
ga_replace_block() {
  awk -v s="$GA_START" -v e="$GA_END" -v srcfile="$2" '
    function norm(x) { sub(/\r$/, "", x); return x }
    BEGIN { n = 0; while ((getline l < srcfile) > 0) src[++n] = l }
    !inblock && norm($0) == s { inblock = 1; for (i = 1; i <= n; i++) print src[i]; next }
    inblock { if (norm($0) == e) inblock = 0; next }
    { print }
  ' "$1"
}
# ga_block_state <file> <src>: classify ALL managed markers in <file> against the
# canonical <src>, printing one of:
#   absent   — no GA_START and no GA_END marker
#   current  — EXACTLY ONE well-formed block (one start, one end, ordered),
#              byte-identical to <src> (CR ignored)
#   stale    — exactly one well-formed block whose contents differ from <src>
#   damaged  — anything else: an unclosed block, a stray end, or duplicate/nested
#              blocks. The forge's extent cannot be told from the user's own rules,
#              so the caller preserves the file instead of risking their deletion.
ga_block_state() {
  awk -v s="$GA_START" -v e="$GA_END" -v srcfile="$2" '
    function norm(x) { sub(/\r$/, "", x); return x }
    BEGIN { while ((getline l < srcfile) > 0) want = want norm(l) "\n" }
    {
      line = norm($0)
      if (line == s) { ns++; if (ns == 1 && ne == 0) { capturing = 1 } }
      if (capturing) { got = got line "\n" }
      if (line == e) { ne++; if (capturing) { capturing = 0; closed = 1 } }
    }
    END {
      if (ns == 0 && ne == 0) { print "absent" }
      else if (ns == 1 && ne == 1 && closed) { print (got == want ? "current" : "stale") }
      else { print "damaged" }
    }
  ' "$1"
}
# file_mode <path>: the file permission bits in octal, portably. GNU stat uses
# -c '%a' (Linux, Git Bash); BSD/macOS stat uses -f '%Lp'. GNU's -f means
# --file-system (not failure), so try -c FIRST, then -f, and accept only an octal
# result so a stray format string is never used as a mode. Empty if neither works.
file_mode() {
  local m
  m="$(stat -c '%a' "$1" 2>/dev/null)" || m="$(stat -f '%Lp' "$1" 2>/dev/null)" || return 0
  [[ "$m" =~ ^[0-7]+$ ]] && printf '%s' "$m"
}
# merge_gitattributes: ensure the forge's LF rules are present in the target's
# .gitattributes WITHOUT overwriting any existing attributes. The gate is shell,
# so these LF rules are what keep a Windows checkout (core.autocrlf=true) from
# rewriting the scripts and hooks to CRLF and silently breaking it. The rules sit
# in a marked block. Exactly ONE well-formed block that drifts from the canonical
# one (a stale or hand-edited rule) is repaired atomically: the block is replaced
# IN PLACE (it keeps its position, so a project rule after it keeps its precedence),
# written via a temp file and rename that keeps the file's existing permissions.
# A DAMAGED layout — an unclosed block, a stray
# end marker, or duplicate/nested blocks — is NOT auto-repaired: the forge's extent
# cannot be told from the user's own rules, so stripping could delete them; the
# file is left untouched and a warning asks to fix the markers.
merge_gitattributes() {
  local dest="$TARGET/.gitattributes" src="$FORGE_DIR/template/.gitattributes"
  file_slot "$dest"
  if [[ -L "$dest" ]]; then
    # A symlinked .gitattributes could redirect the append outside the project.
    if [[ $FORCE -eq 0 ]]; then
      echo "  skip    .gitattributes (a symlink; use --force to replace it)"
      return
    fi
    run rm -f "$dest"
  fi
  local state=absent
  [[ -f "$dest" ]] && state="$(ga_block_state "$dest" "$src")"
  case "$state" in
    current)
      echo "  ok      .gitattributes (forge LF rules already present)"
      return ;;
    damaged)
      # Do NOT rewrite. An unclosed block, a stray end marker, or duplicate/nested
      # blocks make the forge's extent ambiguous; stripping could delete the user's
      # own rules. Preserve the file and ask them to fix the markers by hand.
      echo "  warn    .gitattributes has malformed AI-dev-forge markers (an unclosed" >&2
      echo "          block, a stray '$GA_END', or duplicate/nested blocks). The LF" >&2
      echo "          policy is NOT guaranteed, but nothing was changed, so your own" >&2
      echo "          rules are untouched. Fix the markers so there is exactly one" >&2
      echo "          start...end block (or remove them) and re-run the installer." >&2
      return ;;
  esac
  if [[ $DRY_RUN -eq 1 ]]; then
    if [[ "$state" == stale ]]; then echo "  [dry-run] repair the forge LF managed block in .gitattributes"
    elif [[ -f "$dest" ]]; then echo "  [dry-run] append the forge LF rules to .gitattributes"
    else echo "  [dry-run] create .gitattributes with the forge LF rules"; fi
    return
  fi
  if [[ -f "$dest" ]]; then
    local tmp dest_mode
    # Preserve the existing file's permissions: mktemp creates the temp 0600, so a
    # previously group/other-readable .gitattributes would otherwise become private
    # to the owner in a shared checkout after the rename.
    dest_mode="$(file_mode "$dest")"
    tmp="$(mktemp "$TARGET/.gitattributes.XXXXXX")" || exit 1
    if [[ "$state" == stale ]]; then
      # Replace the block in place: the user's rules above AND below it keep their
      # position, so a project rule after the block does not lose precedence.
      ga_replace_block "$dest" "$src" >"$tmp"
    else
      # state=absent: no managed block exists. Keep every existing line, drop only
      # the trailing blank lines, then append one separator and the canonical block.
      awk '
        { lines[NR] = $0 }
        END {
          last = NR
          while (last > 0 && lines[last] ~ /^[[:space:]]*$/) last--
          for (i = 1; i <= last; i++) print lines[i]
        }' "$dest" >"$tmp"
      # Separator only when lines remain above the block (never read and write $tmp
      # in one pipeline).
      if [[ -s "$tmp" ]]; then printf '\n' >>"$tmp"; fi
      cat "$src" >>"$tmp"
    fi
    [[ -n "$dest_mode" ]] && chmod "$dest_mode" "$tmp"
    mv -f "$tmp" "$dest"
    if [[ "$state" == stale ]]; then echo "  update  .gitattributes (repaired the forge LF managed block in place)"
    else echo "  update  .gitattributes (appended the forge LF rules)"; fi
  else
    mkdir -p "$(dirname "$dest")"
    cat "$src" > "$dest"
    echo "  write   .gitattributes"
  fi
}

# check_gitattributes_effective: after merging, the managed block pins the forge's
# own files to eol=lf, but a nested .gitattributes (e.g. scripts/.gitattributes)
# or a project rule can still override the EFFECTIVE attribute back to CRLF/unset.
# The installer does not resolve such conflicts; it reports them so they are not
# silent. git check-attr reads .gitattributes without needing the files tracked.
check_gitattributes_effective() {
  command -v git >/dev/null 2>&1 || return 0
  git -C "$TARGET" rev-parse --git-dir >/dev/null 2>&1 || return 0
  local conflicts=() f eol
  for f in "${GA_FILES[@]}"; do
    [[ -e "$TARGET/$f" ]] || continue
    eol="$(git -C "$TARGET" check-attr eol -- "$f" 2>/dev/null | sed 's/.*: eol: //')"
    [[ "$eol" == "lf" ]] || conflicts+=("$f (eol: ${eol:-unspecified})")
  done
  if [[ ${#conflicts[@]} -gt 0 ]]; then
    echo
    echo "WARNING: the forge's LF line-ending policy is overridden for these files by a"
    echo "  project rule (for example a nested scripts/.gitattributes), so a Windows"
    echo "  checkout could still rewrite them to CRLF and break the gate:"
    printf '    %s\n' "${conflicts[@]}"
    echo "  Resolve the conflict (remove or align the overriding rule), then re-run."
  fi
}

# Preflight: check every destination before writing anything, so a refusal
# (for example a symlinked directory) never leaves a half-installed project.
rules=(AGENTS.md CLAUDE.md .mcp.json .vscode/mcp.json
  .githooks/pre-push scripts/check.sh scripts/check_secrets.sh scripts/trust-scanner.sh
  .github/workflows/forge-gates.yml .github/pull_request_template.md)
for rel in "${rules[@]}"; do file_slot "$TARGET/$rel"; done
file_slot "$TARGET/.gitattributes" # merged, not copied (see merge_gitattributes)
for skill_dir in "$FORGE_DIR"/skills/*/; do
  [[ -f "$skill_dir/SKILL.md" ]] || continue
  name="$(basename "$skill_dir")"
  safe_parents "$TARGET/.agents/skills/$name"
  root="$TARGET/.agents/skills/$name"
  if [[ -e "$root" && ! -d "$root" && ! -L "$root" ]]; then
    echo "ERROR: .agents/skills/$name exists and is not a directory; nothing was installed." >&2
    exit 1
  fi
  # Without --force an existing skill is skipped as a whole, so preflight skips it too.
  if [[ ( -e "$root" || -L "$root" ) && $FORCE -eq 0 ]]; then
    continue
  fi
  if [[ ! -L "$root" ]]; then
    while IFS= read -r -d '' src; do
      file_slot "$TARGET/.agents/skills/$name/${src#"$skill_dir"}"
    done < <(find "$skill_dir" -type f -print0)
  fi
done
safe_parents "$TARGET/.claude/skills"
# The git-private gate destination, checked here before any copy so a refusal
# leaves the project untouched. Only when TARGET is its own worktree root (else
# the private hook is skipped later anyway): forge-hooks must not be a symlink (a
# redirect), and forge-hooks/pre-push must be neither a symlink nor a directory
# (a directory would make the later `mv` drop the hook inside it, silently).
if pf_common="$(git -C "$TARGET" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; then
  # --path-format=absolute returns an already-absolute path, so no manual
  # prefixing: on a Git-for-Windows linked worktree --git-common-dir can return a
  # drive path (C:/...) that does not start with '/', and prepending $TARGET to it
  # would build an invalid path (see install.sh hook-install block below).
  pf_top="$(git -C "$TARGET" rev-parse --show-toplevel 2>/dev/null || true)"
  pf_top="$( [[ -n "$pf_top" ]] && cd "$pf_top" 2>/dev/null && pwd -P || printf '%s' "$pf_top" )"
  if [[ "$pf_top" == "$TARGET" ]]; then
    pf_fh="$pf_common/forge-hooks"
    if [[ -L "$pf_fh" ]]; then
      echo "ERROR: $pf_fh is a symlink; refusing to install the gate through it; nothing was installed." >&2; exit 1
    fi
    if [[ -e "$pf_fh" && ! -d "$pf_fh" ]]; then
      echo "ERROR: $pf_fh exists and is not a directory; nothing was installed." >&2; exit 1
    fi
    if [[ -L "$pf_fh/pre-push" || -d "$pf_fh/pre-push" ]]; then
      echo "ERROR: $pf_fh/pre-push is a symlink or a directory; refusing to install the gate there; nothing was installed." >&2; exit 1
    fi
  fi
fi

echo "Installing AI-dev-forge into $TARGET"

echo "Rules, MCP configs and gates:"
for rel in "${rules[@]}"; do
  copy_file "$FORGE_DIR/template/$rel" "$TARGET/$rel"
done
# Line-ending policy for the project: keep the gate's shell scripts and hooks LF.
merge_gitattributes
if [[ $DRY_RUN -eq 0 ]]; then
  check_gitattributes_effective
fi

# Install the gate as a git-private hook that survives branch switches. The
# worktree copy (.githooks/pre-push) is the reviewed source for people to read;
# the hook git actually runs is this private copy, which is always the forge's
# own gate, so a branch whose tree has no .githooks/ still runs it. Re-run the
# installer to update it after accepting a new forge version.
if hook_common="$(git -C "$TARGET" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; then
  # Ask git for the absolute path directly (--path-format=absolute). Treating only
  # a leading '/' as absolute breaks on a Git-for-Windows linked worktree, whose
  # --git-common-dir is a drive path (C:/...): prepending $TARGET then builds an
  # invalid path and the private hook install fails.
  # Only install the private hook when TARGET is the root of its own worktree.
  # rev-parse discovers an enclosing repository, so installing from a plain
  # subdirectory would otherwise write into the enclosing repo's git dir and
  # print setup commands that reconfigure it.
  top="$(git -C "$TARGET" rev-parse --show-toplevel 2>/dev/null || true)"
  top="$( [[ -n "$top" ]] && cd "$top" 2>/dev/null && pwd -P || printf '%s' "$top" )"
  if [[ "$top" != "$TARGET" ]]; then
    echo
    echo "WARNING: $TARGET is not the root of a git worktree (it sits inside"
    echo "  ${top:-another repository}). The git-private gate hook was NOT installed, so the"
    echo "  enclosing repository is left untouched. Re-run the installer from the worktree root."
  else
    fh="$hook_common/forge-hooks"
    # Guard again at write time (the preflight above already refused these before
    # any copy): never write the gate through a symlink, and never let pre-push be
    # a directory, which would make the mv below drop the hook inside it.
    if [[ -L "$fh" ]]; then
      echo "ERROR: $fh is a symlink; refusing to install the gate through it." >&2; exit 1
    fi
    if [[ -e "$fh" && ! -d "$fh" ]]; then
      echo "ERROR: $fh exists and is not a directory; nothing was installed." >&2; exit 1
    fi
    if [[ -L "$fh/pre-push" || -d "$fh/pre-push" ]]; then
      echo "ERROR: $fh/pre-push is a symlink or a directory; refusing to install the gate there." >&2; exit 1
    fi
    echo "Gate hook (git-private, survives branch switches):"
    if [[ $DRY_RUN -eq 1 ]]; then
      echo "  [dry-run] install the gate at $fh/pre-push"
    else
      mkdir -p "$fh"
      # Write to a temp file in the same directory, then rename: the active hook
      # is replaced atomically and is never a half-written file.
      pp_tmp="$(mktemp "$fh/pre-push.XXXXXX")" || exit 1
      cp "$FORGE_DIR/template/.githooks/pre-push" "$pp_tmp"
      chmod 0755 "$pp_tmp"
      mv -f "$pp_tmp" "$fh/pre-push"
      echo "  write   ${fh#"$TARGET"/}/pre-push"
      echo "          (forge-owned; the git-private gate hook is reinstalled on every run — that is how you update it)"
    fi
  fi
fi

echo "Skills (.agents/skills):"
for skill_dir in "$FORGE_DIR"/skills/*/; do
  [[ -f "$skill_dir/SKILL.md" ]] || continue
  name="$(basename "$skill_dir")"
  dest="$TARGET/.agents/skills/$name"
  safe_parents "$dest" # ancestors only; a link at $dest itself is handled below
  if [[ ( -e "$dest" || -L "$dest" ) && $FORCE -eq 0 ]]; then
    echo "  skip    .agents/skills/$name (exists; use --force to overwrite)"
    continue
  fi
  # Overwrite the forge's files, keep any project-only files in the skill.
  if [[ -L "$dest" ]]; then
    run rm -f "$dest" # a link in place of the skill: replace the link itself
  fi
  while IFS= read -r -d '' src; do
    rel="${src#"$skill_dir"}"
    copy_file "$src" "$dest/$rel" >/dev/null
  done < <(find "$skill_dir" -type f -print0)
  echo "  write   .agents/skills/$name"
done

echo "Claude Code skills link (.claude/skills -> ../.agents/skills):"
link="$TARGET/.claude/skills"
safe_parents "$link"
if [[ -L "$link" && "$(readlink "$link")" == "../.agents/skills" ]]; then
  echo "  ok      .claude/skills already links to ../.agents/skills"
elif [[ -L "$link" ]]; then
  if [[ $FORCE -eq 1 ]]; then
    old_target="$(readlink "$link")"
    run rm -f "$link"
    run ln -s ../.agents/skills "$link"
    echo "  link    .claude/skills (replaced a link to '$old_target')"
  else
    echo "  warn    .claude/skills links to '$(readlink "$link")', not ../.agents/skills."
    echo "          Claude Code will not see the forge skills. Re-run with --force to fix the link."
  fi
elif [[ -e "$link" ]]; then
  echo "  skip    .claude/skills exists and is not a symlink."
  echo "          Move its skills into .agents/skills, remove it, and re-run."
else
  run mkdir -p "$TARGET/.claude"
  if run ln -s ../.agents/skills "$link" 2>/dev/null; then
    echo "  link    .claude/skills"
  else
    echo "  warn    could not create symlink; copying skills instead"
    run cp -R "$TARGET/.agents/skills" "$link"
  fi
fi

# core.hooksPath replaces the whole hooks directory: the forge chains only
# pre-push, so warn about every other active hook it would switch off.
# The effective hooks directory: a custom core.hooksPath if one is set
# (husky, lefthook...), otherwise $GIT_COMMON_DIR/hooks.
if common_dir="$(git -C "$TARGET" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; then
  hooks_dir="$(git -C "$TARGET" config --path --get core.hooksPath || true)"
  if [[ -z "$hooks_dir" ]]; then
    hooks_dir="$common_dir/hooks"
  elif [[ "$hooks_dir" != /* ]]; then
    hooks_dir="$TARGET/$hooks_dir"
  fi
  # If the forge gate is already enabled (core.hooksPath already points at the
  # git-private forge-hooks dir, a reinstall), there is nothing to migrate.
  # resolve() compares real paths so a symlinked or relative path still matches.
  resolve() { (cd "$1" 2>/dev/null && pwd -P) || printf '%s' "$1"; }
  if [[ "$(resolve "$hooks_dir")" == "$(resolve "$common_dir/forge-hooks")" ]]; then
    hooks_dir=""
  fi
  others=()
  for h in "$hooks_dir"/*; do
    [[ -n "$hooks_dir" && -f "$h" && -x "$h" ]] || continue
    name="$(basename "$h")"
    [[ "$name" == *.sample || "$name" == pre-push ]] && continue
    others+=("$name")
  done
  if [[ ${#others[@]} -gt 0 ]]; then
    echo
    echo "WARNING: enabling the forge gate (step 3) points core.hooksPath at the forge's"
    echo "  git-private hooks dir and switches off these active hooks in"
    echo "  ${hooks_dir#"$TARGET"/}: ${others[*]}"
    echo "  The forge gate chains only pre-push. Copy (or symlink) the others into the"
    echo "  forge-hooks directory before enabling it, or they will silently stop running."
  fi
  # A custom pre-push, even on its own: it must be recorded before switching.
  if [[ -n "$hooks_dir" && -x "$hooks_dir/pre-push" && "$hooks_dir" != "$common_dir/hooks" ]]; then
    echo
    echo "WARNING: a custom pre-push hook is active in ${hooks_dir#"$TARGET"/}. Record it before"
    echo "  enabling the forge gate, or it will stop running:"
    printf '  git config forge.previousHook %q\n' "${hooks_dir#"$TARGET"/}/pre-push"
  fi
fi

cat <<'EOF'

Done. Next steps (details in the AI-dev-forge README):
  1. Set a GitHub noreply commit email, and run ./scripts/check_secrets.sh
     on the existing history (needs gitleaks and a full clone).
  2. Edit AGENTS.md (PROJECT sections) and put your real lint + test
     commands in scripts/check.sh (it fails until you do).
  3. Enable the gate (points core.hooksPath at the git-private forge-hooks dir,
     so it survives branch switches):
       git config core.hooksPath "$(git rev-parse --path-format=absolute --git-common-dir)/forge-hooks"
     (had a custom hooks path before? git config forge.previousHook <old>/pre-push)
  4. Commit on a branch and push it once with bootstrap, since nothing
     reviewed exists yet: FORGE_BOOTSTRAP=1 git push -u origin <branch>
  5. Open the pull request; merge it after review.
  6. After the merge, pin the reviewed scanner in each clone:
     git fetch origin && scripts/trust-scanner.sh refs/remotes/origin/main
  7. Protect main and require the forge-gates checks (docs/enforcement.md).
  8. Set GITHUB_PAT in your environment for the GitHub MCP server.
EOF
