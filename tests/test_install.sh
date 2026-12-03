#!/usr/bin/env bash
# Tests for scripts/install.sh. Plain bash, no framework.
set -euo pipefail
forge="$(cd "$(dirname "$0")/.." && pwd)"
install="$forge/scripts/install.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fails=0

# check <description> <command...>: passes when the command succeeds.
check() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then echo "  ok   $desc"; else echo "  FAIL $desc" >&2; fails=$((fails + 1)); fi
}
# refuses <description> <command...>: passes when the command fails.
refuses() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then echo "  FAIL $desc" >&2; fails=$((fails + 1)); else echo "  ok   $desc"; fi
}
# Portable file hash: Linux/macOS have sha256sum or shasum; Git Bash on Windows
# may have neither, so fall back to git hash-object. Snapshots only compare a tree
# with itself, so the algorithm just has to be stable within a run.
if command -v sha256sum >/dev/null 2>&1; then _sha() { sha256sum "$@"; }
elif command -v shasum >/dev/null 2>&1; then _sha() { shasum "$@"; }
else _sha() { local f; for f in "$@"; do printf '%s  %s\n' "$(git hash-object "$f")" "$f"; done; }
fi
snapshot() { (cd "$1" && find . -type f | LC_ALL=C sort | while IFS= read -r f; do _sha "$f"; done; find . -type l -exec readlink {} \;); }

expected=(AGENTS.md CLAUDE.md .mcp.json .vscode/mcp.json .gitattributes .githooks/pre-push
  scripts/check.sh scripts/check_secrets.sh .github/workflows/forge-gates.yml
  .github/pull_request_template.md .agents/skills/code-review/SKILL.md
  .agents/skills/commit-message/SKILL.md .agents/skills/open-pull-request/SKILL.md)

echo "fresh install"
p="$tmp/fresh"; mkdir "$p"
"$install" "$p" >/dev/null
for f in "${expected[@]}"; do check "creates $f" test -f "$p/$f"; done
check ".claude/skills is a symlink" test -L "$p/.claude/skills"
check ".claude/skills points to ../.agents/skills" test "$(readlink "$p/.claude/skills")" = ../.agents/skills
check "skills visible through the symlink" test -f "$p/.claude/skills/code-review/SKILL.md"
check "hook is executable" test -x "$p/.githooks/pre-push"
check "check.sh is executable" test -x "$p/scripts/check.sh"
check "check_secrets.sh is executable" test -x "$p/scripts/check_secrets.sh"
refuses "check.sh placeholder fails until configured" "$p/scripts/check.sh"
check "the installed .gitattributes carries the forge LF rules" grep -q '\*\.sh .*eol=lf' "$p/.gitattributes"

echo ".gitattributes merge preserves existing attributes and is idempotent"
p="$tmp/ga-existing"; mkdir "$p"
printf '# project rules\n*.png binary\n' > "$p/.gitattributes"
"$install" "$p" >/dev/null
check "keeps the project's own .gitattributes lines" grep -q '^\*\.png binary$' "$p/.gitattributes"
check "adds the forge LF rule for shell scripts" grep -q '\*\.sh .*eol=lf' "$p/.gitattributes"
before="$(cat "$p/.gitattributes")"
"$install" "$p" >/dev/null
check "a second install does not change .gitattributes" test "$before" = "$(cat "$p/.gitattributes")"
check "the managed block appears exactly once" test "$(grep -c 'AI-dev-forge (managed block' "$p/.gitattributes")" = 1

mkdir -p "$tmp/steps"; steps="$("$install" "$tmp/steps" | sed -n '/Next steps/,$p')"
check "next steps: bootstrap push comes before pinning" test "$(grep -n 'FORGE_BOOTSTRAP=1' <<<"$steps" | head -1 | cut -d: -f1)" -lt "$(grep -n 'trust-scanner.sh' <<<"$steps" | head -1 | cut -d: -f1)"
# shellcheck disable=SC2016 # matching the literal command text printed for the user, no expansion intended
check "next steps: enable via the git-private forge-hooks dir (absolute path)" grep -q 'core.hooksPath "\$(git rev-parse --path-format=absolute --git-common-dir)/forge-hooks"' <<<"$steps"

echo "git-private gate hook (survives branch switches)"
p="$tmp/private-hook"; mkdir "$p"; git -C "$p" init -q
"$install" "$p" >/dev/null
check "installs the gate into the git-private forge-hooks dir" test -f "$p/.git/forge-hooks/pre-push"
check "the git-private gate is executable" test -x "$p/.git/forge-hooks/pre-push"
check "the git-private gate is the forge's own gate (bytes)" cmp -s "$forge/template/.githooks/pre-push" "$p/.git/forge-hooks/pre-push"
check "the worktree .githooks/pre-push is kept as reviewed source" test -f "$p/.githooks/pre-push"
# Even if the project kept its own .githooks/pre-push, the active git-private gate
# is still the forge's own (Option B: the worktree copy never decides what runs).
p="$tmp/private-hook-kept"; mkdir -p "$p/.githooks"; git -C "$p" init -q
printf '#!/bin/sh\n# mine\nexit 0\n' > "$p/.githooks/pre-push"; chmod +x "$p/.githooks/pre-push"
"$install" "$p" >/dev/null
check "a kept worktree hook does not change the git-private gate" cmp -s "$forge/template/.githooks/pre-push" "$p/.git/forge-hooks/pre-push"

# The git-private install must never write the gate through a symlink.
out_dir="$tmp/hook-outside"; mkdir -p "$out_dir"; echo "sentinel" > "$out_dir/evil"
p="$tmp/forge-hooks-dirlink"; mkdir "$p"; git -C "$p" init -q
ln -s "$out_dir" "$p/.git/forge-hooks" # the whole hooks dir is a symlink out of the repo
refuses "refuses to install the gate through a symlinked forge-hooks dir" "$install" "$p"
check "nothing written through the forge-hooks dir symlink" test "$(ls "$out_dir")" = evil
p="$tmp/forge-hooks-filelink"; mkdir "$p"; git -C "$p" init -q
mkdir -p "$p/.git/forge-hooks"; ln -s "$out_dir/evil" "$p/.git/forge-hooks/pre-push" # the hook file is a symlink
refuses "refuses to install the gate through a symlinked pre-push" "$install" "$p"
check "the symlinked pre-push target is untouched" test "$(cat "$out_dir/evil")" = sentinel
# A directory where the hook file belongs: a plain mv would drop the hook inside
# it and report success. Rejected in preflight, before any project file is copied.
p="$tmp/forge-hooks-prepush-dir"; mkdir "$p"; git -C "$p" init -q
mkdir -p "$p/.git/forge-hooks/pre-push"
refuses "refuses when forge-hooks/pre-push is a directory" "$install" "$p"
check "a private-hook refusal copies no project files (preflight runs first)" test ! -e "$p/AGENTS.md"
check "the git-private gate was not created inside the directory" test ! -e "$p/.git/forge-hooks/pre-push/pre-push"

# rev-parse --git-common-dir finds an enclosing repo, so installing from a plain
# subdirectory must not write into (or reconfigure) the enclosing repository.
p="$tmp/enclosing"; mkdir "$p"; git -C "$p" init -q
"$install" "$p" >/dev/null
enc_before="$(_sha "$p/.git/forge-hooks/pre-push" | cut -d' ' -f1)"
mkdir -p "$p/sub"
out="$("$install" "$p/sub")"
check "warns that a subdirectory is not a worktree root" grep -q "not the root of a git worktree" <<<"$out"
check "no git-private gate is created for the subdirectory" test ! -e "$p/sub/.git"
check "the enclosing repository's gate is untouched" test "$(_sha "$p/.git/forge-hooks/pre-push" | cut -d' ' -f1)" = "$enc_before"

echo "warns about hooks that core.hooksPath would switch off"
p="$tmp/other-hooks"; mkdir -p "$p"; git -C "$p" init -q
printf '#!/bin/sh\nexit 0\n' > "$p/.git/hooks/pre-commit"; chmod +x "$p/.git/hooks/pre-commit"
printf '#!/bin/sh\nexit 0\n' > "$p/.git/hooks/commit-msg"; chmod +x "$p/.git/hooks/commit-msg"
printf '#!/bin/sh\nexit 0\n' > "$p/.git/hooks/pre-push"; chmod +x "$p/.git/hooks/pre-push"
out="$("$install" "$p")"
check "names the hooks it would disable" grep -q "commit-msg pre-commit" <<<"$out"
check "does not list pre-push (chained) or samples" test -z "$(grep -E 'WARNING.*' -A1 <<<"$out" | grep -E 'pre-push|\.sample')"
p="$tmp/custom-hookspath"; mkdir -p "$p/.husky"; git -C "$p" init -q
git -C "$p" config core.hooksPath .husky
printf '#!/bin/sh\nexit 0\n' > "$p/.husky/pre-commit"; chmod +x "$p/.husky/pre-commit"
printf '#!/bin/sh\nexit 0\n' > "$p/.husky/pre-push"; chmod +x "$p/.husky/pre-push"
out="$("$install" "$p")"
check "inspects a custom core.hooksPath, not .git/hooks" grep -q "\.husky: pre-commit" <<<"$out"
check "suggests recording the custom pre-push as forge.previousHook" grep -q "forge.previousHook .husky/pre-push" <<<"$out"
p="$tmp/lone-custom-prepush"; mkdir -p "$p/.husky"; git -C "$p" init -q
git -C "$p" config core.hooksPath .husky
printf '#!/bin/sh\nexit 0\n' > "$p/.husky/pre-push"; chmod +x "$p/.husky/pre-push"
out="$("$install" "$p")"
check "warns about a lone custom pre-push and how to keep it" grep -q "forge.previousHook .husky/pre-push" <<<"$out"
p="$tmp/hooks-spaced"; mkdir -p "$p/my hooks"; git -C "$p" init -q
git -C "$p" config core.hooksPath "my hooks"
printf '#!/bin/sh\nexit 0\n' > "$p/my hooks/pre-push"; chmod +x "$p/my hooks/pre-push"
out="$("$install" "$p")"
check "warns about a custom pre-push at a path with spaces" grep -q "custom pre-push hook is active in my hooks" <<<"$out"
check "shell-quotes the suggested command for a spaced path" grep -qF 'forge.previousHook my\ hooks/pre-push' <<<"$out"
p="$tmp/reinstall"; mkdir -p "$p"; git -C "$p" init -q
"$install" "$p" >/dev/null
git -C "$p" config core.hooksPath "$(git -C "$p" rev-parse --path-format=absolute --git-common-dir)/forge-hooks"
out="$("$install" "$p")"
check "reinstalling with the forge gate enabled warns nothing (no migration)" test -z "$(grep -A3 WARNING <<<"$out")"
p="$tmp/no-other-hooks"; mkdir -p "$p"; git -C "$p" init -q
out="$("$install" "$p")"
check "no warning when only sample hooks exist" test -z "$(grep WARNING <<<"$out")"

# Option B installs the active gate into a git-private dir, always the forge's
# own, so a kept or non-executable worktree .githooks/pre-push no longer decides
# what runs (the round-4/5 kept-hook and exec-bit warnings are gone with it): a
# kept worktree hook is covered by "git-private gate hook" above.

echo "idempotent"
p="$tmp/no-other-hooks" # a git repo already installed into, above
before="$(snapshot "$p")"
out="$("$install" "$p")"
after="$(snapshot "$p")"
check "second run changes nothing" test "$before" = "$after"
check "second run reports skips" grep -q 'skip    AGENTS.md' <<<"$out"

echo "never overwrites"
p="$tmp/existing"; mkdir -p "$p/scripts"
echo "mine" > "$p/AGENTS.md"; echo "mine" > "$p/scripts/check.sh"
"$install" "$p" >/dev/null
check "keeps existing AGENTS.md" test "$(cat "$p/AGENTS.md")" = mine
check "keeps existing scripts/check.sh" test "$(cat "$p/scripts/check.sh")" = mine

echo "--force overwrites"
"$install" --force "$p" >/dev/null
check "AGENTS.md replaced" grep -q 'AI-dev-forge' "$p/AGENTS.md"

echo "--dry-run writes nothing"
p="$tmp/dry"; mkdir "$p"
"$install" --dry-run "$p" >/dev/null
check "directory still empty" test -z "$(ls -A "$p")"

echo "symlinks never redirect writes outside the project"
out_dir="$tmp/outside"; mkdir -p "$out_dir"
echo "sentinel" > "$out_dir/AGENTS.md"
p="$tmp/linked-parent"; mkdir "$p"; ln -s "$out_dir" "$p/scripts"
echo "mine" > "$p/AGENTS.md"
tree_before="$(snapshot "$p")"
refuses "rejects a symlinked parent directory" "$install" "$p"
refuses "rejects a symlinked parent directory with --force" "$install" --force "$p"
check "a refused install changes nothing in the project (preflight)" test "$(snapshot "$p")" = "$tree_before"
check "earlier files were not replaced before the refusal" test "$(cat "$p/AGENTS.md")" = mine
check "nothing written outside through the parent link" test "$(ls "$out_dir")" = AGENTS.md
p="$tmp/linked-file"; mkdir "$p"; ln -s "$out_dir/AGENTS.md" "$p/AGENTS.md"
"$install" "$p" >/dev/null
check "skips a symlinked destination" test -L "$p/AGENTS.md"
"$install" --force "$p" >/dev/null
check "--force replaces the link, not its target" test ! -L "$p/AGENTS.md"
check "link target untouched" test "$(cat "$out_dir/AGENTS.md")" = sentinel
p="$tmp/dangling"; mkdir "$p"; ln -s "$out_dir/new-file" "$p/CLAUDE.md"
"$install" "$p" >/dev/null
check "does not write through a dangling link" test ! -e "$out_dir/new-file"
p="$tmp/linked-agents"; mkdir "$p"; ln -s "$out_dir" "$p/.agents"
refuses "rejects a symlinked .agents directory" "$install" "$p"
check "no skills written outside" test ! -e "$out_dir/skills"

echo "--force keeps project-only files in a skill"
p="$tmp/skill-extra"; mkdir -p "$p/.agents/skills/code-review"
echo "ours" > "$p/.agents/skills/code-review/helper.sh"; echo "old" > "$p/.agents/skills/code-review/SKILL.md"
"$install" --force "$p" >/dev/null
check "project-only file kept" test "$(cat "$p/.agents/skills/code-review/helper.sh")" = ours
check "forge file updated" grep -q '^name: code-review' "$p/.agents/skills/code-review/SKILL.md"

echo "a symlink in place of a skill directory"
p="$tmp/skill-link"; mkdir -p "$p/.agents/skills" "$tmp/elsewhere"
echo "theirs" > "$tmp/elsewhere/SKILL.md"
ln -s "$tmp/elsewhere" "$p/.agents/skills/code-review"
"$install" "$p" >/dev/null
check "without --force the link is left alone" test -L "$p/.agents/skills/code-review"
"$install" --force "$p" >/dev/null
check "--force replaces the link with the real skill" test ! -L "$p/.agents/skills/code-review"
check "the replaced skill is the forge's" grep -q '^name: code-review' "$p/.agents/skills/code-review/SKILL.md"
check "the link target is untouched" test "$(cat "$tmp/elsewhere/SKILL.md")" = theirs

echo ".claude/skills link is verified"
p="$tmp/stale-link"; mkdir -p "$p/.claude"; ln -s /nonexistent/skills "$p/.claude/skills"
out="$("$install" "$p")"
check "warns about a link to somewhere else" grep -q "warn    .claude/skills links to '/nonexistent/skills'" <<<"$out"
check "leaves it alone without --force" test "$(readlink "$p/.claude/skills")" = /nonexistent/skills
"$install" --force "$p" >/dev/null
check "--force repoints the link" test "$(readlink "$p/.claude/skills")" = ../.agents/skills
check "skills visible after the repair" test -f "$p/.claude/skills/code-review/SKILL.md"

echo "preflight rejects wrong file types before writing"
p="$tmp/file-parent"; mkdir "$p"; echo "mine" > "$p/AGENTS.md"; echo "not a dir" > "$p/scripts"
tree_before="$(snapshot "$p")"
refuses "rejects a regular file where a directory is needed" "$install" --force "$p"
check "nothing changed (file parent)" test "$(snapshot "$p")" = "$tree_before"
p="$tmp/dir-slot"; mkdir -p "$p/CLAUDE.md"; echo "mine" > "$p/AGENTS.md"
tree_before="$(snapshot "$p")"
refuses "rejects a directory where a file is expected" "$install" --force "$p"
check "nothing changed (directory slot)" test "$(snapshot "$p")" = "$tree_before"

p="$tmp/skill-file"; mkdir -p "$p/.agents/skills"; echo "not a dir" > "$p/.agents/skills/code-review"; echo "mine" > "$p/AGENTS.md"
tree_before="$(snapshot "$p")"
refuses "rejects a file in place of a skill directory" "$install" --force "$p"
check "nothing changed (skill file)" test "$(snapshot "$p")" = "$tree_before"

p="$tmp/skill-conflict"; mkdir -p "$p/.agents/skills/code-review/SKILL.md"
check "without --force an existing skill is skipped, even with an internal conflict" "$install" "$p"
refuses "with --force the internal conflict is refused" "$install" --force "$p"

echo "refusals"
refuses "rejects missing directory" "$install" "$tmp/nope"
refuses "rejects installing into the forge" "$install" "$forge"
src_before="$(snapshot "$forge/template")"
refuses "rejects installing into a directory inside the forge" "$install" --force "$forge/template"
check "forge template left intact" test "$(snapshot "$forge/template")" = "$src_before"
refuses "rejects unknown option" "$install" --bogus "$tmp"

if [[ $fails -ne 0 ]]; then
  echo "$fails test(s) failed" >&2
  exit 1
fi
echo "all installer tests passed"
