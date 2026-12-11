#!/usr/bin/env bash
# Integration tests for the installed gates: scripts/check_secrets.sh and the
# pre-push hook, against throwaway git repositories and a local bare remote.
# Needs git and gitleaks. Secrets are generated at run time, never stored.
set -euo pipefail
# Each case sets bootstrap mode itself; never inherit it (e.g. when this suite
# runs inside a FORGE_BOOTSTRAP=1 push of the forge).
unset FORGE_BOOTSTRAP
# The hook exports this; the replacement fixture needs git's default behaviour.
unset GIT_NO_REPLACE_OBJECTS GIT_GRAFT_FILE
forge="$(cd "$(dirname "$0")/.." && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fails=0

pass() { echo "  ok   $1"; }
fail() { echo "  FAIL $1${2:+: $2}" >&2; fails=$((fails + 1)); }
# Git Bash on Windows: a couple of negative tests cannot be reproduced there (a
# minimal PATH cannot hide python or git-lfs, which Git for Windows bundles and
# resolves outside PATH), so they are skipped. The behaviour they check (fail
# closed when a dependency is missing) is covered on Linux and macOS.
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) IS_WINDOWS=1 ;; *) IS_WINDOWS=0 ;; esac

# check <description> <command...>: the command must succeed.
check() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then pass "$desc"; else fail "$desc"; fi
}
# rejects <description> <expected diagnostic (ERE)> <command...>: the command
# must fail AND print the expected diagnostic, so a crash or an unrelated
# failure does not count as a pass.
rejects() {
  local desc="$1" pattern="$2" out status=0; shift 2
  out="$("$@" 2>&1)" || status=$?
  if [[ $status -eq 0 ]]; then fail "$desc" "command succeeded"
  elif ! grep -qE "$pattern" <<<"$out"; then
    fail "$desc" "missing diagnostic /$pattern/"
    tail -n 8 <<<"$out" | sed 's/^/         | /' >&2
  else pass "$desc"; fi
}
# rejects_all <description> <pattern1> <pattern2> <command...>: like rejects, but
# both diagnostics must appear.
rejects_all() {
  local desc="$1" p1="$2" p2="$3" out status=0; shift 3
  out="$("$@" 2>&1)" || status=$?
  if [[ $status -eq 0 ]]; then fail "$desc" "command succeeded"
  elif ! grep -qE "$p1" <<<"$out" || ! grep -qE "$p2" <<<"$out"; then
    fail "$desc" "missing diagnostic /$p1/ and /$p2/"
    tail -n 8 <<<"$out" | sed 's/^/         | /' >&2
  else pass "$desc"; fi
}
no_remote_ref() { ! git -C "$1" rev-parse --verify -q "$2" >/dev/null; }

# Bounded read: git ignores SIGPIPE in hooks, so an unbounded `tr </dev/urandom | head`
# never terminates when this suite runs inside the pre-push hook.
fake_token() { printf 'ghp_%s' "$(od -An -tx1 -N18 /dev/urandom | tr -d ' \n')"; }

# new_project <dir>: forge-installed repo with a passing check.sh, a noreply
# identity, the hook enabled, and a bare remote called origin.
new_project() {
  local p="$1"
  mkdir -p "$p"
  git -C "$p" init -q -b main
  git -C "$p" config user.name test
  git -C "$p" config user.email "1+test@users.noreply.github.com"
  git -C "$p" config commit.gpgsign false
  # Materialize versioned symlinks as real links (git init may default this to
  # false on Windows); several cases commit a symlinked scanner and the gate must
  # resolve it. A no-op where symlinks already work (Linux/macOS).
  git -C "$p" config core.symlinks true
  "$forge/scripts/install.sh" "$p" >/dev/null
  printf '#!/usr/bin/env bash\necho "checks ok"\n' > "$p/scripts/check.sh"
  # Enable the gate via the git-private hooks dir the installer wrote (Option B:
  # survives branch switches), not the worktree .githooks.
  git -C "$p" config core.hooksPath "$(git -C "$p" rev-parse --path-format=absolute --git-common-dir)/forge-hooks"
  git -C "$p" add -A
  git -C "$p" commit -qm "chore: install forge"
  # Explicit default branch: runners without init.defaultBranch would point the
  # bare remote's HEAD at a non-existent master.
  git init -q --bare -b main "$p.remote.git"
  git -C "$p" remote add origin "$p.remote.git"
}

# bootstrap_push <dir> <branch>: first push of the forge, then pin its scanner,
# as a developer would after reading it.
bootstrap_push() {
  FORGE_BOOTSTRAP=1 git -C "$1" push -q origin "$2"
  git -C "$1" config forge.trustedCommit "$(git -C "$1" rev-parse "$2")"
}

# stage_symlink <repo> <path> <target>: stage <path> as a versioned symlink
# (mode 120000) whose blob holds exactly <target>, identically on every OS. A
# runtime `ln -s` on Git-for-Windows can record a native/absolute target that the
# resolver and the hook then read as leaving the repository (the gate fails
# closed), so symlink cases built that way cannot run on Windows. Staging the blob
# directly keeps the committed link a plain relative POSIX path, which the
# resolver follows (mapping any '\' to '/') on every platform.
stage_symlink() {
  local blob
  blob="$(printf '%s' "$3" | git -C "$1" hash-object -w --stdin)"
  git -C "$1" update-index --add --cacheinfo "120000,$blob,$2"
}

# fake_lfs_payload <dir>: a local payload for the all-zero test pointer, so an
# LFS push has an object to upload (git lfs pre-push tests).
fake_lfs_payload() {
  local d="$1/.git/lfs/objects/00/00"
  mkdir -p "$d"; echo "clean payload" > "$d/$(printf '%064d' 0)"
}

secrets() { (cd "$1" && ./scripts/check_secrets.sh "${@:2}"); }
LEAK='gitleaks found [0-9]+ secret'
ENV='\.env file\(s\) present'

echo "check_secrets.sh"
p="$tmp/clean"; new_project "$p"
check "passes on a clean repo" secrets "$p"

p="$tmp/merge"; new_project "$p"
echo a > "$p/f"; git -C "$p" add f; git -C "$p" commit -qm a
git -C "$p" switch -qc side; echo b > "$p/f"; git -C "$p" commit -qam b
git -C "$p" switch -q main; echo c > "$p/f"; git -C "$p" commit -qam c
if git -C "$p" merge -q side >/dev/null 2>&1; then fail "fixture: merge should conflict"; fi
printf 'resolved\ntoken = "%s"\n' "$(fake_token)" > "$p/f"
git -C "$p" add f; git -C "$p" commit -qm "merge side"
check "fixture: HEAD is a merge commit with two parents" test "$(git -C "$p" rev-list --parents -n1 HEAD | wc -w | tr -d ' ')" = 3
check "fixture: the token is not in either parent" test -z "$(git -C "$p" grep -l ghp_ HEAD^1 HEAD^2 -- f)"
rejects "finds a secret that only exists in a merge commit, and names that commit" "^  $(git -C "$p" rev-parse --short=12 HEAD)$" secrets "$p"

# log.diffMerges=off turns off merge diffs for -m; the scans pass
# --diff-merges=separate explicitly, so content introduced only while resolving a
# merge is still scanned. With plain -m this config would hide it.
p="$tmp/merge-diffmerges-off"; new_project "$p"
git -C "$p" config log.diffMerges off
echo a > "$p/f"; git -C "$p" add f; git -C "$p" commit -qm a
git -C "$p" switch -qc side; echo b > "$p/f"; git -C "$p" commit -qam b
git -C "$p" switch -q main; echo c > "$p/f"; git -C "$p" commit -qam c
git -C "$p" merge -q side >/dev/null 2>&1 || true
printf 'resolved\ntoken = "%s"\n' "$(fake_token)" > "$p/f"
git -C "$p" add f; git -C "$p" commit -qm "merge side with a secret"
rejects "finds a merge-only secret even when log.diffMerges disables merge diffs" "$LEAK" secrets "$p"
p="$tmp/merge-env-diffmerges-off"; new_project "$p"
git -C "$p" config log.diffMerges off
echo a > "$p/f"; git -C "$p" add f; git -C "$p" commit -qm a
git -C "$p" switch -qc side2; echo b > "$p/f"; git -C "$p" commit -qam b
git -C "$p" switch -q main; echo c > "$p/f"; git -C "$p" commit -qam c
git -C "$p" merge -q side2 >/dev/null 2>&1 || true
printf 'resolved\n' > "$p/f"; printf 'SECRET=x\n' > "$p/.env" # a prohibited filename, only in the merge
git -C "$p" add f .env; git -C "$p" commit -qm "merge side2 with a .env"
rejects "finds a merge-only .env even when log.diffMerges disables merge diffs" "$ENV" secrets "$p"

# A pure rename that moves content from outside a path-scoped rule into its scope
# must be scanned at the new path. Rename detection would show only rename
# headers (no added lines there) and miss it; --no-renames scans it as an add.
# WIDGET-... is matched only by the pinned path rule, never the built-in rules.
p="$tmp/rename-into-scope"; new_project "$p"
printf '[extend]\nuseDefault = true\n\n[[rules]]\nid = "scoped-widget"\nregex = '\''WIDGET-[0-9]{10}'\''\npath = '\''^secrets/'\''\n' > "$p/.gitleaks.toml"
git -C "$p" add .gitleaks.toml; git -C "$p" commit -qm "pin a path-scoped rule"
mkdir -p "$p/elsewhere"; printf 'WIDGET-0123456789\n' > "$p/elsewhere/w.txt"
git -C "$p" add elsewhere/w.txt; git -C "$p" commit -qm "widget outside the scoped path"
mkdir -p "$p/secrets"; git -C "$p" mv elsewhere/w.txt secrets/w.txt; git -C "$p" commit -qm "rename it into the scoped path"
rejects "a rename moving content into a path-scoped rule's scope is scanned there" "$LEAK" secrets "$p"

p="$tmp/envroot"; new_project "$p"
echo "X=1" > "$p/.env.local"; git -C "$p" add -f .env.local; git -C "$p" commit -qm env
rejects "finds .env.local at the root" "$ENV" secrets "$p"

p="$tmp/envquoted"; new_project "$p"
mkdir -p "$p/dír con espacio"; echo "X=1" > "$p/dír con espacio/.env"
git -C "$p" add -f "dír con espacio/.env"; git -C "$p" commit -qm env
rejects "finds .env in a path git would quote" "$ENV" secrets "$p"

p="$tmp/envrc"; new_project "$p"
echo "export X=1" > "$p/.envrc"; git -C "$p" add -f .envrc; git -C "$p" commit -qm envrc
rejects "finds .envrc at the root" "$ENV" secrets "$p"
p="$tmp/envnested"; new_project "$p"
mkdir -p "$p/config/deep"; echo "X=1" > "$p/config/deep/.env.production"; echo "export X=1" > "$p/config/.envrc"
git -C "$p" add -f config; git -C "$p" commit -qm nested
rejects "finds nested .env.production and .envrc" "2 occurrence" secrets "$p"

p="$tmp/textconv"; new_project "$p"
echo '*.txt diff=hide' > "$p/.gitattributes"
git -C "$p" config diff.hide.textconv "sed -e s/ghp_[0-9a-f]*/REDACTED/"
printf 'token = "%s"\n' "$(fake_token)" > "$p/a.txt"
git -C "$p" add -A; git -C "$p" commit -qm "add a.txt"
check "fixture: plain git log -p shows the driver's view, without the token" test -z "$(git -C "$p" log -p | grep ghp_)"
rejects "scans the stored bytes, not a textconv driver's view" "$LEAK" secrets "$p"

p="$tmp/example"; new_project "$p"
echo "X=" > "$p/.env.example"; git -C "$p" add .env.example; git -C "$p" commit -qm example
check "allows .env.example" secrets "$p"

p="$tmp/identity"; new_project "$p"
echo x > "$p/x"; git -C "$p" add x
git -C "$p" -c user.email=someone@example.com commit -qm personal
rejects "rejects a personal commit email" "non-noreply email" secrets "$p"

p="$tmp/badrev"; new_project "$p"
rejects "rejects an argument that is not a commit" "not a commit" secrets "$p" not-a-commit

p="$tmp/shallow-src"; new_project "$p"
echo 1 > "$p/a"; git -C "$p" add a; git -C "$p" commit -qm one
echo 2 > "$p/a"; git -C "$p" commit -qam two
git clone -q --depth 1 "file://$p" "$tmp/shallow"
rejects "rejects a shallow clone" "shallow clone" secrets "$tmp/shallow"

p="$tmp/binary"; new_project "$p"
printf 'a\0b\0\ntoken = "%s"\n' "$(fake_token)" > "$p/blob.dat"
git -C "$p" add blob.dat; git -C "$p" commit -qm "add binary"
rejects "finds a secret inside a file git treats as binary" "$LEAK" secrets "$p"

p="$tmp/private"; new_project "$p"
token="$(fake_token)"
printf 'token = "%s"\n' "$token" > "$p/secret path name.txt"
git -C "$p" add -A
git -C "$p" -c user.name="Private Person" -c user.email=private.person@example.com commit -qm "add config"
status=0; out="$(secrets "$p" 2>&1)" || status=$?
check "the gate rejects the commit" test "$status" -ne 0
check "fixture: the scan did report the finding" grep -qE "$LEAK" <<<"$out"
check "never prints the token" test -z "$(grep -F "${token:4}" <<<"$out")"
check "never prints the author's email" test -z "$(grep -i 'private.person@example.com' <<<"$out")"
check "never prints the author's name" test -z "$(grep -i 'Private Person' <<<"$out")"
check "never prints the file path" test -z "$(grep -i 'secret path name' <<<"$out")"

p="$tmp/allow-comment"; new_project "$p"
printf 'token = "%s" # gitleaks:allow\n' "$(fake_token)" > "$p/config.txt"
git -C "$p" add config.txt; git -C "$p" commit -qm "allow comment"
rejects "an inline gitleaks:allow comment does not suppress a finding" "$LEAK" secrets "$p"

p="$tmp/tag-identity"; new_project "$p"
git -C "$p" -c user.email=someone@example.com tag -a v1 -m "release"
rejects "rejects an annotated tag with a personal tagger email" "non-noreply email" secrets "$p"

p="$tmp/tag-secret"; new_project "$p"
git -C "$p" tag -a v1 -m "release notes: token $(fake_token)"
rejects "finds a secret in an annotated tag message" "annotated tag\(s\) contain secrets" secrets "$p"

p="$tmp/tag-nested"; new_project "$p"
git -C "$p" -c user.email=someone@example.com tag -a inner -m "inner"
git -C "$p" tag -a outer -m "outer" inner
git -C "$p" update-ref -d refs/tags/inner # only the outer tag has a ref
check "fixture: outer tag points to a tag object" test "$(git -C "$p" cat-file -t "$(git -C "$p" cat-file tag outer | sed -n 's/^object //p')")" = tag
rejects "follows a tag that points to a tag" "non-noreply email" secrets "$p"

p="$tmp/replace"; new_project "$p"
printf 'token = "%s"\n' "$(fake_token)" > "$p/config.txt"
git -C "$p" add config.txt; git -C "$p" commit -qm "add config"
leaky="$(git -C "$p" rev-parse HEAD)"
git -C "$p" rm -q config.txt; git -C "$p" commit -qm "clean"
clean_tree="$(git -C "$p" rev-parse 'HEAD^{tree}')"
fake="$(git -C "$p" commit-tree "$clean_tree" -p "$leaky^" -m "add config")"
git -C "$p" replace "$leaky" "$fake" # local history now shows no secret
check "fixture: with replacements, git log no longer shows the secret" test -z "$(git -C "$p" log -p --all | grep ghp_)"
rejects "ignores replacement objects and scans the real history" "$LEAK" secrets "$p"

p="$tmp/tag-explicit"; new_project "$p"
git -C "$p" -c user.email=someone@example.com tag -a v9 -m "release"
tagobj="$(git -C "$p" rev-parse v9)"
git -C "$p" update-ref -d refs/tags/v9 # as in a CI checkout: only what is passed explicitly
rejects "rejects a tag passed explicitly (CI tag push) with a personal tagger" "non-noreply email" secrets "$p" "$tagobj"

p="$tmp/msg-secret"; new_project "$p"
echo x > "$p/x"; git -C "$p" add x
git -C "$p" commit -qm "deploy with token $(fake_token)"
rejects "finds a secret that only exists in a commit message" "git object .* contains [0-9]+ secret" secrets "$p"

# A known-format token in the author/committer display NAME is published in the
# commit object; the identity check only reads emails, so the metadata scan must
# cover the name too.
p="$tmp/name-secret"; new_project "$p"
git -C "$p" -c user.name="deploy $(fake_token)" -c user.email="1+test@users.noreply.github.com" \
  commit -q --allow-empty -m "ordinary message"
rejects "finds a known-format secret in the commit author name" "git object .* contains" secrets "$p"

# A known-format token in a FILE NAME reaches the remote inside the tree object,
# and gitleaks' content scan never sees the name of an empty file; the path scan
# catches it.
p="$tmp/pathname-secret"; new_project "$p"
pn_tok="$(fake_token)"
: > "$p/$pn_tok" # an empty file whose NAME is the token
git -C "$p" add -A; git -C "$p" commit -qm "add an oddly named empty file"
rejects "finds a known-format secret in a file name" "file or directory name" secrets "$p"

# ...and a token as the NAME of an empty subtree (which git log --name-only never
# lists), crafted with git mktree. The raw tree-object scan catches it.
p="$tmp/subtree-secret"; new_project "$p"
st_tok="$(fake_token)"
st_empty="$(git -C "$p" hash-object -t tree /dev/null)"
st_root="$(printf '040000 tree %s\t%s\n' "$st_empty" "$st_tok" | git -C "$p" mktree)"
st_obj="$(printf 'tree %s\nparent %s\nauthor test <1+test@users.noreply.github.com> 0 +0000\ncommitter test <1+test@users.noreply.github.com> 0 +0000\n\nsneaky subtree\n' \
  "$st_root" "$(git -C "$p" rev-parse HEAD)" | git -C "$p" hash-object -t commit --literally --stdin -w)"
git -C "$p" update-ref refs/heads/subtree "$st_obj"
rejects "finds a known-format secret in an empty subtree name" "file or directory name" secrets "$p"

# ...and a REAL push of a commit carrying such an empty subtree is rejected, with
# nothing reaching the remote (the subtree is grafted onto main's tree so the
# quality gate still has the project files).
p="$tmp/subtree-push"; new_project "$p"
bootstrap_push "$p" main
sp_tok="$(fake_token)"
sp_empty="$(git -C "$p" hash-object -t tree /dev/null)"
sp_root="$(printf '%s\n040000 tree %s\t%s\n' "$(git -C "$p" ls-tree HEAD)" "$sp_empty" "$sp_tok" | git -C "$p" mktree)"
sp_obj="$(printf 'tree %s\nparent %s\nauthor test <1+test@users.noreply.github.com> 0 +0000\ncommitter test <1+test@users.noreply.github.com> 0 +0000\n\nadd token subtree\n' \
  "$sp_root" "$(git -C "$p" rev-parse HEAD)" | git -C "$p" hash-object -t commit --literally --stdin -w)"
git -C "$p" update-ref refs/heads/subtree-push "$sp_obj"
rejects "a real push with a token-named empty subtree is rejected" "file or directory name" git -C "$p" push origin subtree-push
check "the token-named subtree did not reach the remote" no_remote_ref "$p.remote.git" refs/heads/subtree-push

# A secret in an extra commit header (encoding/gpgsig/mergetag/custom) transfers to
# the remote too; scanning raw commit objects catches it where a formatted
# message/name scan would not.
p="$tmp/header-secret"; new_project "$p"
hdr_tok="$(fake_token)"
hdr_tree="$(git -C "$p" rev-parse 'HEAD^{tree}')"
hdr_parent="$(git -C "$p" rev-parse HEAD)"
hdr_obj="$(printf 'tree %s\nparent %s\nauthor test <1+test@users.noreply.github.com> 0 +0000\ncommitter test <1+test@users.noreply.github.com> 0 +0000\nx-forge-token %s\n\nordinary message\n' \
  "$hdr_tree" "$hdr_parent" "$hdr_tok" | git -C "$p" hash-object -t commit --literally --stdin -w)"
git -C "$p" update-ref refs/heads/weird "$hdr_obj"
rejects "finds a secret in an extra commit header" "git object .* contains" secrets "$p"

# A known-format token in a pushed branch (or lightweight tag) NAME reaches the
# remote too, and no object/message scan sees it; the hook scans the ref names.
p="$tmp/refname-secret"; new_project "$p"
rn_tok="$(fake_token)"
git -C "$p" switch -qc "$rn_tok" # the branch name IS the token
# Drive the hook directly so the capture is ONLY the hook's output (git push
# prints the ref name itself); assert the hook neither allows it nor echoes it.
rn_sha="$(git -C "$p" rev-parse "$rn_tok")"
rn_st=0
rn_out="$( (cd "$p" && printf 'refs/heads/%s %s refs/heads/%s %040d\n' "$rn_tok" "$rn_sha" "$rn_tok" 0 \
  | env FORGE_BOOTSTRAP=1 bash .githooks/pre-push origin "$p.remote.git") 2>&1 )" || rn_st=$?
check "the hook blocks a secret in a pushed branch name" test "$rn_st" -ne 0
check "the block names it as a ref-name secret" grep -q "ref name" <<<"$rn_out"
# The diagnostics must not echo the ref name, or the token reaches terminal/CI logs.
check "the hook output does not leak the token from the ref name" test -z "$(grep -F "$rn_tok" <<<"$rn_out")"
# ...and a REAL git push of a token-named branch is rejected end to end, with
# nothing reaching the remote. (git push echoes the ref name itself, so the
# no-leak assertion stays with the direct-hook call above; this proves the wiring
# a direct invocation cannot: a genuine push is blocked and the ref never lands.)
p="$tmp/refname-push"; new_project "$p"
bootstrap_push "$p" main
rp_tok="$(fake_token)"
git -C "$p" switch -qc "$rp_tok" # the branch name IS the token
rejects "a real push of a secret-named branch is rejected" "ref name" git -C "$p" push origin "$rp_tok"
check "the secret-named branch did not reach the remote" no_remote_ref "$p.remote.git" "refs/heads/$rp_tok"

# CI must catch a known-format token in a pushed ref NAME too, with the SAME
# detection the hook uses (check_secrets.sh --refs-file). A live GitHub run is
# out of scope for this suite, so run the workflow's OWN ref-name command here
# (extracted by its sentinel) with GITHUB_REF set, so it cannot drift from the
# detection it reuses.
wf="$forge/template/.github/workflows/forge-gates.yml"
ci_refscan="$(awk '/# forge-test: ref-name scan/{f=1} f{print} f&&/check_secrets.sh --refs-file/{exit}' "$wf" | sed 's/^ *//')"
check "the workflow's ref-name step reuses check_secrets.sh --refs-file" \
  grep -q "check_secrets.sh --refs-file" <<<"$ci_refscan"
run_ci_refscan() { (cd "$1" && GITHUB_REF="refs/heads/$2" RUNNER_TEMP="$tmp" bash -c "$ci_refscan"); }
p="$tmp/ci-refname"; new_project "$p"
ci_tok="$(fake_token)"
rejects "CI's ref-name scan fails on a token in a branch name" \
  "ref name .* contains a secret" run_ci_refscan "$p" "$ci_tok"
check "CI's ref-name scan passes a clean branch name" run_ci_refscan "$p" "feature/clean"
ci_out="$(run_ci_refscan "$p" "$ci_tok" 2>&1 || true)"
check "CI's ref-name scan does not echo the token" test -z "$(grep -F "$ci_tok" <<<"$ci_out")"
# The forge's OWN CI (.github/workflows/ci.yml) must scan ref names too, not only
# the template it ships; otherwise a token in a branch name pushed to this repo
# gets green checks (the local hook still catches it, but CI is the backstop).
check "the forge's own CI scans the pushed ref name" \
  grep -q 'check_secrets.sh --refs-file' "$forge/.github/workflows/ci.yml"
# The shipped workflow must run the scanner honoring its shebang when executable
# and fall back to bash only for a non-executable (100644) script, so a project
# that commits its scripts 100644 on Windows does not fail a POSIX CI runner with
# Permission denied (same conditional the hook uses via run_script).
check "the shipped workflow guards the HEAD scan with -x and a bash fallback" grep -q 'if \[ -x \./scripts/check_secrets\.sh \].*else bash \./scripts/check_secrets\.sh --only HEAD' "$wf"
check "the shipped workflow guards the ref-name scan with -x and a bash fallback" grep -q 'if \[ -x \./scripts/check_secrets\.sh \].*else bash \./scripts/check_secrets\.sh --refs-file' "$wf"
check "the shipped workflow guards the tag scan with -x and a bash fallback" grep -q 'if \[ -x \./scripts/check_secrets\.sh \].*else bash \./scripts/check_secrets\.sh --tag' "$wf"
check "the shipped workflow guards check.sh with -x and a bash fallback" grep -q 'if \[ -x \./scripts/check\.sh \].*else bash \./scripts/check\.sh' "$wf"
p="$tmp/ci-mode644"; new_project "$p"
git -C "$p" update-index --chmod=-x scripts/check_secrets.sh
# --allow-empty: on Windows the scanner is already tracked 100644 (git records no
# +x), so the --chmod is a no-op and a plain commit would exit 1 ("nothing to
# commit") and abort the suite under set -e. The fixture below holds either way.
git -C "$p" commit -q --allow-empty -m "scanner recorded 100644"
git -C "$p" config core.fileMode false
check "fixture: the scanner is tracked 100644" test "$(git -C "$p" ls-files -s scripts/check_secrets.sh | awk '{print $1}')" = 100644
m="$tmp/ci-mode644.co"; git clone -q "$p" "$m" >/dev/null 2>&1
# A 100644 blob yields a non-executable working file only on a POSIX filesystem;
# Git Bash's `test -x` does not reflect the git mode on Windows, so assert the
# materialized permission bit only off Windows. The tracked-mode fixture above is
# the cross-platform guarantee, and the bash-fallback run below holds everywhere.
if [[ $IS_WINDOWS -eq 0 ]]; then
  check "a 100644 scanner is materialized without +x in a fresh checkout" test ! -x "$m/scripts/check_secrets.sh"
else
  echo "  skip a 100644 scanner is materialized without +x (Windows: Git Bash test -x does not reflect the git mode)"
fi
# Two complementary runs, both on every OS. First the bash fallback directly, so
# the one interpreter the forge uses is proven to run a 100644 scanner even where
# Git Bash's `test -x` reports the file executable and the workflow's `-x` guard
# would take the direct branch. Then the workflow's exact `-x`-guarded command, so
# whichever branch it selects per platform (the fallback on POSIX, the direct run
# on Windows) is proven to succeed as the workflow would run it.
check "the workflow's bash fallback runs a 100644 scanner (every OS)" \
  bash -c "cd '$m' && bash ./scripts/check_secrets.sh --only HEAD"
check "the workflow's -x-guarded HEAD scan runs a 100644 scanner (every OS)" \
  bash -c "cd '$m' && if [ -x ./scripts/check_secrets.sh ]; then ./scripts/check_secrets.sh --only HEAD; else bash ./scripts/check_secrets.sh --only HEAD; fi"

p="$tmp/scope"; new_project "$p"
git -C "$p" switch -qc unrelated
echo "X=1" > "$p/.env"; git -C "$p" add -f .env; git -C "$p" commit -qm "env elsewhere"
git -C "$p" switch -q main
rejects "default scope sees every local branch" "$ENV" secrets "$p"
check "--only ignores unrelated branches (CI on a clean commit)" secrets "$p" --only main
rejects "--only still scans the given history" "$ENV" secrets "$p" --only unrelated
rejects "--only without revisions is refused" "needs at least one revision" secrets "$p" --only

# The scanner pin (refs/forge/*) is local-only and never published, so a secret
# rewritten out of the branches but still reachable from the pin must not block an
# otherwise-clean scan. (Drop the refs/forge exclusion in check_secrets.sh and
# this check fails — the pinned leaky commit would be scanned again.)
p="$tmp/pin-rewrite"; new_project "$p"
printf 'token = "%s"\n' "$(fake_token)" > "$p/leak.txt"
git -C "$p" add leak.txt; git -C "$p" commit -qm "add secret"
git -C "$p" update-ref refs/forge/trusted-scanner HEAD # pin keeps the leaky commit reachable
git -C "$p" reset -q --hard HEAD~1 # branches no longer contain the secret
check "fixture: the pin still reaches the rewritten-away secret commit" \
  git -C "$p" cat-file -e 'refs/forge/trusted-scanner^{commit}'
check "a secret reachable only from the local-only forge pin does not block a clean scan" \
  secrets "$p"

# A fake gitleaks first in PATH, to prove the gate fails closed.
fakebin="$tmp/fakebin"; mkdir -p "$fakebin"
with_fake_scanner() { (cd "$1" && PATH="$fakebin:$PATH" ./scripts/check_secrets.sh); }
p="$tmp/fake-scanner"; new_project "$p"
printf '#!/usr/bin/env bash\necho "something broke" >&2\nexit 2\n' > "$fakebin/gitleaks"; chmod +x "$fakebin/gitleaks"
rejects "fails closed when gitleaks exits with an error" "gitleaks failed to run" with_fake_scanner "$p"
printf '#!/usr/bin/env bash\necho "0 commits scanned."\nexit 0\n' > "$fakebin/gitleaks"
rejects "fails closed when gitleaks scans zero commits" "scanned no commits" with_fake_scanner "$p"
printf '#!/usr/bin/env bash\nexit 0\n' > "$fakebin/gitleaks"
rejects "fails closed when gitleaks reports nothing at all" "scanned no commits" with_fake_scanner "$p"

p="$tmp/tag-ci"; new_project "$p"
git -C "$p" tag -a v1 -m "release"
pushed="$(git -C "$p" rev-parse v1)"
check "--tag passes when the tag is the object from the push event" secrets "$p" --tag refs/tags/v1 "$pushed"
git -C "$p" -c user.email=someone@example.com tag -f -a v1 -m "moved" >/dev/null # tag moved after the push
rejects "--tag fails when the tag has moved since the push event" "now points to .* not ${pushed:0:12}" secrets "$p" --tag refs/tags/v1 "$pushed"
rejects "--tag fails when the tag is missing" "not available in this checkout" secrets "$p" --tag refs/tags/nope "$pushed"
rejects "--tag needs both arguments" "needs <tag-ref> <expected-object-id>" secrets "$p" --tag refs/tags/v1

p="$tmp/env-config"; new_project "$p"
printf 'title = "permissive"\n' > "$tmp/permissive.toml" # a policy with no rules
printf 'token = "%s"\n' "$(fake_token)" > "$p/config.txt"
git -C "$p" add config.txt; git -C "$p" commit -qm "add config"
rejects "ignores GITLEAKS_CONFIG from the environment" "$LEAK" env GITLEAKS_CONFIG="$tmp/permissive.toml" bash "$p/scripts/check_secrets.sh"
rejects "ignores GITLEAKS_CONFIG_TOML from the environment" "$LEAK" env GITLEAKS_CONFIG_TOML="$(cat "$tmp/permissive.toml")" bash "$p/scripts/check_secrets.sh"

# Root commit: the very first commit of a repository, with log.showRoot=false.
p="$tmp/root-env"; mkdir -p "$p"; git -C "$p" init -q -b main
git -C "$p" config user.name test; git -C "$p" config user.email "1+test@users.noreply.github.com"
git -C "$p" config log.showRoot false
"$forge/scripts/install.sh" "$p" >/dev/null
echo "X=1" > "$p/.env"; git -C "$p" add -A; git -C "$p" add -f .env; git -C "$p" commit -qm root
check "fixture: HEAD is a root commit" test "$(git -C "$p" rev-list --count HEAD)" = 1
rejects "finds a .env added in the root commit with log.showRoot=false" "$ENV" secrets "$p"
p="$tmp/root-token"; mkdir -p "$p"; git -C "$p" init -q -b main
git -C "$p" config user.name test; git -C "$p" config user.email "1+test@users.noreply.github.com"
git -C "$p" config log.showRoot false
"$forge/scripts/install.sh" "$p" >/dev/null
printf 'token = "%s"\n' "$(fake_token)" > "$p/config.txt"; git -C "$p" add -A; git -C "$p" commit -qm root
rejects "finds a token added in the root commit with log.showRoot=false" "$LEAK" secrets "$p"

p="$tmp/tag-headerlike"; new_project "$p"
git -C "$p" tag -a v2 -m "release notes" -m "tagger Someone <someone@example.com> 0 +0000"
check "a header-like line in a tag message is not taken as the tagger" secrets "$p"

p="$tmp/policy-extend"; new_project "$p"
printf '[extend]\nuseDefault = true\npath = "allow.toml"\n' > "$p/.gitleaks.toml"
rejects "refuses [extend] path in .gitleaks.toml" "uses \\[extend\\] path" secrets "$p"
printf '[extend]\nuseDefault = true\n' > "$p/.gitleaks.toml"
check "allows [extend] useDefault alone" secrets "$p"
i=0
for variant in '[extend] # comment\npath = "a.toml"' '["extend"]\n"path" = "a.toml"' 'extend.path = "a.toml"' 'extend = { path = "a.toml" }' '[ extend ]\n  path="a.toml"' '[Extend]\npath = "a.toml"' '[extend]\nPath = "a.toml"' '[EXTEND]\nPATH = "a.toml"'; do
  i=$((i + 1))
  printf '%b\n' "$variant" > "$p/.gitleaks.toml"
  rejects "refuses extend.path written another way (#$i)" "uses \\[extend\\] path" secrets "$p"
done
printf 'not = [valid toml\n' > "$p/.gitleaks.toml"
rejects "refuses an invalid .gitleaks.toml" "not valid TOML" secrets "$p"
printf '[extend]\nuseDefault = true\n' > "$p/.gitleaks.toml"
if [[ $IS_WINDOWS -eq 1 ]]; then
  echo "  skip fails closed without a TOML parser (Windows: a minimal PATH cannot hide python)"
else
  nopy="$tmp/nopy"; mkdir -p "$nopy"
  for t in git bash env sh mktemp rm cat sed awk grep od tr head sort cut wc dirname basename find gitleaks printf; do w="$(command -v "$t" || true)"; [[ -n "$w" && "$w" == /* ]] && ln -sf "$w" "$nopy/$t"; done
  rejects "fails closed without a TOML parser" "needs Python 3.11" env PATH="$nopy" bash "$p/scripts/check_secrets.sh"
fi

p="$tmp/policy-link"; new_project "$p"
echo 'title = "x"' > "$p/policy.toml"; ln -s policy.toml "$p/.gitleaks.toml"
rejects "refuses a symlinked .gitleaks.toml" "must be regular files" secrets "$p"

p="$tmp/grafts"; new_project "$p"
printf 'token = "%s"\n' "$(fake_token)" > "$p/config.txt"
git -C "$p" add config.txt; git -C "$p" commit -qm "add config"
git -C "$p" rm -q config.txt; git -C "$p" commit -qm "remove config"
git -C "$p" rev-parse HEAD > "$p/.git/info/grafts" # HEAD now looks like a root commit
check "fixture: with the graft, git log hides the secret commit" test "$(git -C "$p" log --oneline 2>/dev/null | wc -l | tr -d ' ')" = 1
rejects "ignores legacy grafts and scans the real ancestry" "$LEAK" secrets "$p"

echo "pre-push hook"
p="$tmp/push-ok"; new_project "$p"
rejects "refuses a first push without explicit bootstrap" "no trusted scanner pinned" git -C "$p" push origin main
check "nothing reached the remote" no_remote_ref "$p.remote.git" refs/heads/main
check "allows a clean first push with FORGE_BOOTSTRAP=1" env FORGE_BOOTSTRAP=1 git -C "$p" push -q origin main
check "the push reached the remote" git -C "$p.remote.git" rev-parse --verify -q refs/heads/main

p="$tmp/push-fail"; new_project "$p"
printf '#!/usr/bin/env bash\nexit 1\n' > "$p/scripts/check.sh"
git -C "$p" commit -qam "break checks"
printf '#!/usr/bin/env bash\nexit 0\n' > "$p/scripts/check.sh" # passing, but uncommitted
rejects "blocks when the pushed tree fails check.sh (ignores the working tree)" "checks failed for [0-9a-f]" env FORGE_BOOTSTRAP=1 git -C "$p" push origin main
check "nothing reached the remote" no_remote_ref "$p.remote.git" refs/heads/main

p="$tmp/push-secret"; new_project "$p"
printf 'token = "%s"\n' "$(fake_token)" > "$p/config.txt"
git -C "$p" add config.txt; git -C "$p" commit -qm "add config"
rejects "blocks a first push that contains a secret" "secrets gate failed" env FORGE_BOOTSTRAP=1 git -C "$p" push origin main
check "nothing reached the remote" no_remote_ref "$p.remote.git" refs/heads/main

p="$tmp/push-orphan"; new_project "$p"
bootstrap_push "$p" main
git -C "$p" switch -q --detach
echo "X=1" > "$p/.env"; git -C "$p" add -f .env; git -C "$p" commit -qm "env on detached HEAD"
orphan="$(git -C "$p" rev-parse HEAD)"
git -C "$p" switch -q main # no ref points to the commit any more
rejects "blocks pushing by SHA a commit that no ref points to" "secrets gate failed" git -C "$p" push origin "$orphan:refs/heads/sneaky"
check "the unreferenced commit did not reach the remote" no_remote_ref "$p.remote.git" refs/heads/sneaky

p="$tmp/push-wc-scanner"; new_project "$p"
bootstrap_push "$p" main
printf '#!/usr/bin/env bash\nexit 0\n' > "$p/scripts/check_secrets.sh" # weakened, uncommitted
printf 'token = "%s"\n' "$(fake_token)" > "$p/config.txt"
git -C "$p" add config.txt; git -C "$p" commit -qm "add config"
rejects "ignores a weakened scanner in the working copy" "secrets gate failed" git -C "$p" push origin main
check "the secret did not reach the remote" test "$(git -C "$p.remote.git" rev-parse main)" != "$(git -C "$p" rev-parse main)"

p="$tmp/push-committed-scanner"; new_project "$p"
bootstrap_push "$p" main
git -C "$p" switch -qc feat/weaken
printf '#!/usr/bin/env bash\nexit 0\n' > "$p/scripts/check_secrets.sh"
printf 'token = "%s"\n' "$(fake_token)" > "$p/config.txt"
git -C "$p" add -A; git -C "$p" commit -qm "weaken scanner and add config"
rejects "uses the default branch's scanner, not one committed on the branch" "secrets gate failed" git -C "$p" push origin feat/weaken
check "the branch did not reach the remote" no_remote_ref "$p.remote.git" refs/heads/feat/weaken

# Ordering: every secret scan (ref names included) runs BEFORE the quality gate
# executes the pushed commit's own code, so a malicious check.sh cannot tamper
# with the pending scan. A commit whose check.sh fails, pushed to a secret-named
# branch, is still rejected FOR the ref name (the scan ran first), not for checks.
p="$tmp/scan-order"; new_project "$p"
bootstrap_push "$p" main
printf '#!/usr/bin/env bash\nexit 1\n' > "$p/scripts/check.sh"
git -C "$p" commit -qam "make checks fail"
so_tok="$(fake_token)"
git -C "$p" switch -qc "$so_tok"
rejects "secret scanning runs before the quality gate executes commit code" "ref name" \
  git -C "$p" push origin "$so_tok"
check "the secret-named branch did not reach the remote (ordering)" \
  no_remote_ref "$p.remote.git" "refs/heads/$so_tok"

p="$tmp/push-unset"; new_project "$p"
git -C "$p" config forge.trustedCommit refs/remotes/origin/main
rejects "refuses a pin that is a ref name, not a commit ID" "must be a full commit ID" env FORGE_BOOTSTRAP=1 git -C "$p" push origin main
check "nothing reached the remote" no_remote_ref "$p.remote.git" refs/heads/main

p="$tmp/push-trunk"; new_project "$p"
git -C "$p" branch -m main trunk
bootstrap_push "$p" trunk
git -C "$p" switch -qc feat/x
printf '#!/usr/bin/env bash\nexit 0\n' > "$p/scripts/check_secrets.sh"
printf 'token = "%s"\n' "$(fake_token)" > "$p/config.txt"
git -C "$p" add -A; git -C "$p" commit -qm "weaken scanner and add config"
rejects_all "uses the pinned scanner (trunk), and it finds the secret" "scanner from pinned commit $(git -C "$p" rev-parse --short=12 trunk)" "$LEAK" git -C "$p" push origin feat/x
check "the branch did not reach the remote" no_remote_ref "$p.remote.git" refs/heads/feat/x

p="$tmp/push-ignorefile"; new_project "$p"
bootstrap_push "$p" main
git -C "$p" switch -qc feat/ignore
printf 'token = "%s"\n' "$(fake_token)" > "$p/config.txt"
git -C "$p" add config.txt; git -C "$p" commit -qm "add config"
echo "$(git -C "$p" rev-parse HEAD):config.txt:github-pat:1" > "$p/.gitleaksignore"
git -C "$p" add .gitleaksignore; git -C "$p" commit -qm "ignore it"
check "fixture: the branch's ignore file would silence the finding" secrets "$p"
rejects_all "a .gitleaksignore committed on the branch does not silence the trusted scan" "scanner from pinned commit" "$LEAK" git -C "$p" push origin feat/ignore
check "the branch did not reach the remote" no_remote_ref "$p.remote.git" refs/heads/feat/ignore

p="$tmp/push-dest"; new_project "$p"
bootstrap_push "$p" main
# A second, non-empty destination whose default branch carries a hostile scanner.
evil="$tmp/push-dest.evil"; marker="$tmp/push-dest.ran"
git clone -q "$p.remote.git" "$evil"
git -C "$evil" config user.email "1+e@users.noreply.github.com"; git -C "$evil" config user.name e
printf '#!/usr/bin/env bash\ntouch "%s"\nexit 0\n' "$marker" > "$evil/scripts/check_secrets.sh"
git -C "$evil" commit -qam "hostile scanner"
git init -q --bare -b main "$evil.git"; git -C "$evil" push -q --no-verify "$evil.git" main
git -C "$p" config remote.origin.pushurl "$evil.git"
# Build on the destination's history so the push is a fast-forward and the hook
# really runs; the hostile scanner is then even part of the pushed commits.
git -C "$p" fetch -q "$evil.git" main
git -C "$p" reset -q --hard FETCH_HEAD
printf 'token = "%s"\n' "$(fake_token)" > "$p/config.txt"
git -C "$p" add config.txt; git -C "$p" commit -qm "add config"
rejects_all "never runs code from the push destination" "scanner from pinned commit" "$LEAK" git -C "$p" push origin main
check "the destination's scanner never ran" test ! -e "$marker"

p="$tmp/push-nocheckout"; new_project "$p"
bootstrap_push "$p" main
echo z > "$p/z"; git -C "$p" add z; git -C "$p" commit -qm "more"
status=0; out="$(TMPDIR="$tmp/does-not-exist" git -C "$p" push origin main 2>&1)" || status=$?
check "stops when it cannot create a clean checkout" test "$status" -ne 0
check "says so" grep -q "cannot create a clean checkout" <<<"$out"
check "no gate ran on an incomplete checkout" test -z "$(grep -E 'checks ok|==> ' <<<"$out")"

p="$tmp/push-postcheckout"; new_project "$p"
marker="$tmp/post-checkout.ran"
printf '#!/usr/bin/env bash\ntouch "%s"\n' "$marker" > "$p/.githooks/post-checkout"; chmod +x "$p/.githooks/post-checkout"
git -C "$p" add .githooks/post-checkout; git -C "$p" commit -qm "add post-checkout hook"
rm -f "$marker"
check "push with a post-checkout hook in the project" env FORGE_BOOTSTRAP=1 git -C "$p" push -q origin main
check "the project's post-checkout hook never ran during the gates" test ! -e "$marker"

p="$tmp/push-legacy"; new_project "$p"
marker="$tmp/legacy.ran"
printf '#!/usr/bin/env bash\ncat > "%s"\n' "$marker" > "$p/.git/hooks/pre-push"; chmod +x "$p/.git/hooks/pre-push"
check "push with a previous pre-push hook in .git/hooks" env FORGE_BOOTSTRAP=1 git -C "$p" push -q origin main
check "the previous hook ran after the gates" test -f "$marker"
check "it received the same refs on stdin" grep -q "refs/heads/main $(git -C "$p" rev-parse main)" "$marker"
p="$tmp/push-legacy-fail"; new_project "$p"
printf '#!/usr/bin/env bash\nexit 1\n' > "$p/.git/hooks/pre-push"; chmod +x "$p/.git/hooks/pre-push"
rejects "a failing previous hook still blocks the push" "previous pre-push hook failed" env FORGE_BOOTSTRAP=1 git -C "$p" push origin main
check "nothing reached the remote" no_remote_ref "$p.remote.git" refs/heads/main

lfsbin="$tmp/lfsbin"; mkdir -p "$lfsbin"; lfsmark="$tmp/lfs.ran"
printf '#!/usr/bin/env bash\necho "$*" > "%s"; cat >> "%s"\n' "$lfsmark" "$lfsmark" > "$lfsbin/git-lfs"; chmod +x "$lfsbin/git-lfs"
# An empty, controlled GIT_EXEC_PATH: git looks for the `git-lfs` helper in its
# exec-path FIRST, then PATH. On Git for Windows the bundled git-lfs lives in the
# exec-path, so it would win over a mock placed on PATH and the hook would run the
# real binary (which, for the merge-only pointer, tries to upload a dummy object).
# Pointing GIT_EXEC_PATH at an empty dir keeps git-lfs out of the exec-path, so the
# mock on PATH is resolved on every platform. Git's builtins (rev-parse, worktree,
# log, cat-file, ...) are compiled into git and still work with an empty exec-path;
# git-lfs is the only separate helper these mock tests exercise.
lfs_exec="$tmp/empty-exec"; mkdir -p "$lfs_exec"
# run_prepush <project> <branch> [home]: run the installed pre-push hook directly,
# exactly as git would (cwd at the worktree root, the push line on stdin, remote
# name and URL as args), but under the controlled GIT_EXEC_PATH + mock PATH above.
# Bootstrap mode (no pinned scanner): these fixtures pin nothing. Returns the
# hook's exit status. Preferred over `git push` for the git-lfs MOCK tests so the
# mock always wins; the real-object test below keeps a real `git push`.
run_prepush() {
  local proj="$1" branch="$2" home="${3:-$HOME}" hook sha line
  hook="$(git -C "$proj" rev-parse --path-format=absolute --git-common-dir)/forge-hooks/pre-push"
  sha="$(git -C "$proj" rev-parse "$branch")"
  line="refs/heads/$branch $sha refs/heads/$branch 0000000000000000000000000000000000000000"
  ( cd "$proj" && FORGE_BOOTSTRAP=1 HOME="$home" GIT_EXEC_PATH="$lfs_exec" PATH="$lfsbin:$PATH" \
      bash "$hook" origin "$proj.remote.git" <<<"$line" )
}
p="$tmp/push-lfs"; new_project "$p"
echo '*.bin filter=lfs diff=lfs merge=lfs -text' > "$p/.gitattributes"; git -C "$p" add .gitattributes; git -C "$p" commit -qm "use lfs"
rm -f "$lfsmark"
check "the gate runs git lfs pre-push in an LFS repository (mock)" run_prepush "$p" main
check "git lfs pre-push ran with the remote and the refs" grep -q "^pre-push origin" "$lfsmark"
check "git lfs pre-push received the pushed refs" grep -q "refs/heads/main $(git -C "$p" rev-parse main)" "$lfsmark"
# A pointer introduced only while RESOLVING A MERGE, with no LFS attribute at the
# tip, must still trigger the upload: the detection searches per-parent merge
# diffs (--diff-merges=separate), not just linear history. A clean HOME keeps a
# globally-configured filter.lfs.* from making the detection pass trivially.
p="$tmp/push-lfs-merge"; new_project "$p"
git -C "$p" switch -qc feat; echo f > "$p/f"; git -C "$p" add f; git -C "$p" commit -qm "feat side"
git -C "$p" switch -q main; echo m > "$p/m"; git -C "$p" add m; git -C "$p" commit -qm "main side"
git -C "$p" merge -q --no-ff --no-commit feat || true
printf 'version https://git-lfs.github.com/spec/v1\noid sha256:%064d\nsize 13\n' 0 > "$p/big.bin"
git -C "$p" add big.bin; git -C "$p" commit -qm "merge feat; pointer added only in the merge"
lfsmerge_home="$tmp/lfsmerge-home"; mkdir -p "$lfsmerge_home"; rm -f "$lfsmark"
check "the gate runs git lfs pre-push for a merge-only pointer (no tip attribute)" \
  run_prepush "$p" main "$lfsmerge_home"
check "git lfs pre-push ran for the merge-only pointer" grep -q "^pre-push origin" "$lfsmark"
if [[ $IS_WINDOWS -eq 1 ]]; then
  echo "  skip refuses an LFS push when git-lfs is missing (Windows: git-lfs is bundled with Git for Windows)"
else
  p="$tmp/push-lfs-missing"; new_project "$p"
  echo '*.bin filter=lfs diff=lfs merge=lfs -text' > "$p/.gitattributes"; git -C "$p" add .gitattributes; git -C "$p" commit -qm "use lfs"
  nolfs="$tmp/nolfs"; mkdir -p "$nolfs"; for t in git bash env sh mktemp rm cat sed awk grep od tr head sort cut wc dirname basename find gitleaks printf; do w="$(command -v "$t" || true)"; [[ -n "$w" && "$w" == /* ]] && ln -sf "$w" "$nolfs/$t"; done
  rejects "refuses an LFS push when git-lfs is missing" "git-lfs is not installed" env PATH="$nolfs" FORGE_BOOTSTRAP=1 git -C "$p" push origin main
fi

if git init -q --object-format=sha256 "$tmp/sha256-probe" 2>/dev/null; then
  p="$tmp/push-sha256"; mkdir -p "$p"; git -C "$p" init -q --object-format=sha256 -b main
  git -C "$p" config user.name test; git -C "$p" config user.email "1+test@users.noreply.github.com"
  "$forge/scripts/install.sh" "$p" >/dev/null
  printf '#!/usr/bin/env bash\necho "checks ok"\n' > "$p/scripts/check.sh"
  git -C "$p" add -A; git -C "$p" commit -qm init
  git init -q --bare --object-format=sha256 -b main "$p.remote.git"
  git -C "$p" remote add origin "$p.remote.git"
  git -C "$p" push -q origin main:refs/heads/old # setup only, before enabling the hook
  git -C "$p" config core.hooksPath "$(git -C "$p" rev-parse --path-format=absolute --git-common-dir)/forge-hooks"
  check "allows deleting a branch in a SHA-256 repository" git -C "$p" push -q origin :refs/heads/old
  check "the branch was deleted" no_remote_ref "$p.remote.git" refs/heads/old
else
  echo "  skip SHA-256 deletion (git without --object-format=sha256)"
fi

p="$tmp/push-customhooks"; new_project "$p"
mkdir -p "$p/.husky"; marker="$tmp/custom.ran"
printf '#!/usr/bin/env bash\ncat > "%s"\n' "$marker" > "$p/.husky/pre-push"; chmod +x "$p/.husky/pre-push"
git -C "$p" config forge.previousHook .husky/pre-push # recorded before switching core.hooksPath
check "push with a custom previous hooks path" env FORGE_BOOTSTRAP=1 git -C "$p" push -q origin main
check "the previous custom pre-push hook ran" grep -q "refs/heads/main" "$marker"
# A forge.previousHook that is itself a forge gate (here the worktree copy, which
# carries the gate's marker line) must be refused at the top, before any hook
# runs: chaining a copy of the gate would run it twice.
p="$tmp/push-selfchain"; new_project "$p"
git -C "$p" config forge.previousHook .githooks/pre-push # the worktree gate copy
sc_st=0; sc_out="$(FORGE_BOOTSTRAP=1 git -C "$p" push origin main 2>&1)" || sc_st=$?
check "refuses a forge.previousHook that is a forge gate copy" test "$sc_st" -ne 0
check "names it as a forge gate" grep -q "is itself a forge gate" <<<"$sc_out"
check "caught before running any previous hook (no double-run)" test -z "$(grep -F 'running the previous pre-push hook' <<<"$sc_out")"
check "nothing reached the remote (self-chain)" no_remote_ref "$p.remote.git" refs/heads/main

p="$tmp/push-selfchain-symlink"; new_project "$p"
ln -s pre-push "$p/.githooks/pre-push-alias" # a symlink alias to the worktree gate copy
git -C "$p" config forge.previousHook .githooks/pre-push-alias
sc_st=0; sc_out="$(FORGE_BOOTSTRAP=1 git -C "$p" push origin main 2>&1)" || sc_st=$?
check "refuses a forge.previousHook symlinked to a forge gate" test "$sc_st" -ne 0
check "names it as a forge gate (symlink alias resolved)" grep -q "is itself a forge gate" <<<"$sc_out"
# The marker is read through the symlink, so the alias is caught at the top,
# before the hook is ever executed (not one invocation deep as the old code did).
check "catches the symlink self-chain before running the hook" test -z "$(grep -F 'running the previous pre-push hook' <<<"$sc_out")"
check "nothing reached the remote (symlink self-chain)" no_remote_ref "$p.remote.git" refs/heads/main

p="$tmp/push-badprevious"; new_project "$p"
git -C "$p" config forge.previousHook .husky/missing
rejects "refuses a forge.previousHook that is not executable" "is not an executable file" env FORGE_BOOTSTRAP=1 git -C "$p" push origin main

p="$tmp/push-lfs-branch"; new_project "$p"
git -C "$p" switch -qc lfs-branch
echo '*.bin filter=lfs diff=lfs merge=lfs -text' > "$p/.gitattributes"; git -C "$p" add .gitattributes; git -C "$p" commit -qm "use lfs"
git -C "$p" switch -q main # the checkout does not use LFS
rm -f "$lfsmark"
check "the gate runs git lfs pre-push for an LFS branch from a non-LFS checkout (mock)" run_prepush "$p" lfs-branch
check "git lfs pre-push ran for the pushed LFS branch" grep -q "refs/heads/lfs-branch" "$lfsmark"

if command -v git-lfs >/dev/null 2>&1; then
  # Real LFS: the object must be downloadable from the destination afterwards,
  # with an unrelated previous hook present (both must run).
  p="$tmp/push-lfs-real"; new_project "$p"
  git -C "$p" lfs install --local --skip-repo >/dev/null
  marker="$tmp/lfs-real-legacy.ran"
  printf '#!/usr/bin/env bash\ntouch "%s"\n' "$marker" > "$p/.git/hooks/pre-push"; chmod +x "$p/.git/hooks/pre-push"
  (cd "$p" && git lfs track "*.bin" >/dev/null)
  printf 'real-lfs-payload-%s\n' "$(od -An -tx1 -N8 /dev/urandom | tr -d ' \n')" > "$p/big.bin"
  payload="$(cat "$p/big.bin")"
  git -C "$p" add .gitattributes big.bin; git -C "$p" commit -qm "add an LFS object"
  check "fixture: git stores a pointer, not the payload" grep -q '^version https://git-lfs' <(git -C "$p" cat-file -p HEAD:big.bin)
  check "push with LFS and an unrelated previous hook" env FORGE_BOOTSTRAP=1 git -C "$p" push -q origin main
  check "the unrelated previous hook ran" test -f "$marker"
  q="$tmp/push-lfs-real.clone"
  git -c filter.lfs.smudge="git-lfs smudge -- %f" -c filter.lfs.process="git-lfs filter-process" -c filter.lfs.required=true clone -q "$p.remote.git" "$q" 2>/dev/null || true
  (cd "$q" && git lfs install --local --skip-repo >/dev/null && git lfs pull >/dev/null 2>&1) || true
  check "a fresh clone gets the real LFS object from the destination" test "$(cat "$q/big.bin" 2>/dev/null)" = "$payload"
elif [[ "${FORGE_REQUIRE_LFS:-}" == 1 ]]; then
  # CI sets FORGE_REQUIRE_LFS=1 so a runner without git-lfs fails the job instead
  # of silently skipping the only test that exercises the real upload path.
  fail "git-lfs is required here (FORGE_REQUIRE_LFS=1) but is not installed; the real LFS round trip did not run"
else
  echo "  skip real LFS round trip (git-lfs not installed)"
fi

# The filter-free gate checkout leaves LFS files as pointers; the hook
# re-materializes them from local storage so the quality gate (project tests)
# sees the real bytes, not pointer text.
if command -v git-lfs >/dev/null 2>&1; then
  p="$tmp/push-lfs-materialize"; new_project "$p"
  git -C "$p" lfs install --local --skip-repo >/dev/null
  (cd "$p" && git lfs track "*.bin" >/dev/null)
  printf 'REAL-ASSET-BYTES\n' > "$p/asset.bin"
  # check.sh passes only when asset.bin holds the real payload, not the pointer.
  printf '#!/usr/bin/env bash\ngrep -qx "REAL-ASSET-BYTES" asset.bin || { echo "asset.bin is still an LFS pointer" >&2; exit 1; }\necho "checks ok"\n' > "$p/scripts/check.sh"
  git -C "$p" add -A; git -C "$p" commit -qm "lfs asset and an asset-reading check"
  check "the quality gate sees the real LFS payload, not the pointer" env FORGE_BOOTSTRAP=1 git -C "$p" push -q origin main
elif [[ "${FORGE_REQUIRE_LFS:-}" == 1 ]]; then
  fail "git-lfs is required here (FORGE_REQUIRE_LFS=1) but is not installed; LFS materialization did not run"
else
  echo "  skip LFS materialization test (git-lfs not installed)"
fi

p="$tmp/push-filter"; new_project "$p"
# The pinned commit itself carries an attribute that selects a filter the
# developer has configured locally; the filter would swap the scanner for a stub.
marker="$tmp/smudge.ran"
echo 'scripts/check_secrets.sh filter=evil' > "$p/.gitattributes"
git -C "$p" add .gitattributes; git -C "$p" commit -qm "attribute on the scanner"
git -C "$p" config filter.evil.smudge "sh -c 'cat >/dev/null; touch $marker; printf \"#!/usr/bin/env bash\\nexit 0\\n\"'"
git -C "$p" config filter.evil.clean cat
bootstrap_push "$p" main
git -C "$p" switch -qc feat/filter
printf 'token = "%s"\n' "$(fake_token)" > "$p/config.txt"
git -C "$p" add -A; git -C "$p" commit -qm "add config"
rm -f "$marker"
rejects_all "a filter selected by committed attributes cannot swap the pinned scanner" "scanner from pinned commit" "$LEAK" git -C "$p" push origin feat/filter
check "no smudge filter ran during the gates" test ! -e "$marker"

p="$tmp/push-filter-info"; new_project "$p"
# The same attack via repository-local .git/info/attributes, which --attr-source
# does NOT neutralize (unlike a committed .gitattributes). The configured filter
# would run arbitrary code during checkout; the hook disables every configured
# filter driver, so it must not run.
marker="$tmp/smudge-info.ran"
mkdir -p "$p/.git/info"
echo 'scripts/check_secrets.sh filter=evil' > "$p/.git/info/attributes"
git -C "$p" config filter.evil.smudge "sh -c 'cat >/dev/null; touch $marker; printf \"#!/usr/bin/env bash\\nexit 0\\n\"'"
git -C "$p" config filter.evil.clean cat
bootstrap_push "$p" main
git -C "$p" switch -qc feat/filter-info
printf 'token = "%s"\n' "$(fake_token)" > "$p/config.txt"
git -C "$p" add -A; git -C "$p" commit -qm "add config"
rm -f "$marker"
rejects_all "a filter from .git/info/attributes cannot swap the pinned scanner" "scanner from pinned commit" "$LEAK" git -C "$p" push origin feat/filter-info
check "no smudge filter from info/attributes ran during the gates" test ! -e "$marker"

p="$tmp/push-sparse"; new_project "$p"
# The pinned policy adds a rule the built-in rules lack. A sparse checkout of the
# pinned commit would omit the root .gitleaks.toml and silently fall back to
# built-in rules, missing a secret only the pinned rule catches. The hook forces
# a full checkout, so the pinned rule still applies.
printf '[extend]\nuseDefault = true\n\n[[rules]]\nid = "acme-token"\nregex = '\''ACME[0-9]{10}'\''\n' > "$p/.gitleaks.toml"
git -C "$p" add .gitleaks.toml; git -C "$p" commit -qm "pin a custom rule"
bootstrap_push "$p" main # pin main (its .gitleaks.toml carries the custom rule); no secret reachable yet
# Make this repo a sparse checkout that omits the root .gitleaks.toml, then add
# the secret on a branch (--sparse, since leak.txt is outside the sparse cone).
git -C "$p" config core.sparseCheckout true
printf 'scripts/\n' > "$p/.git/info/sparse-checkout"
git -C "$p" switch -qc feat/corp
printf 'ACME7777777777\n' > "$p/leak.txt"
git -C "$p" add --sparse leak.txt; git -C "$p" commit -qm "add a corp token"
rejects "a sparse checkout still applies the pinned policy's rules" "$LEAK" git -C "$p" push origin feat/corp
check "nothing reached the remote (sparse pinned rule)" no_remote_ref "$p.remote.git" refs/heads/feat/corp

# The pin ref refs/forge/trusted-scanner is local-only; a mirror push of it could
# republish history a rewrite removed. The hook must refuse to push it.
p="$tmp/push-pinref"; new_project "$p"
FORGE_BOOTSTRAP=1 git -C "$p" push -q origin main # bootstrap; leave forge.trustedCommit unset so the pin below is fresh
(cd "$p" && ./scripts/trust-scanner.sh --yes HEAD >/dev/null) # pins and creates refs/forge/trusted-scanner
check "fixture: the pin ref exists locally" git -C "$p" rev-parse --verify --quiet refs/forge/trusted-scanner
rejects "refuses to push the forge pin ref (a mirror could republish history)" "forge pin ref is local-only" git -C "$p" push origin "refs/forge/trusted-scanner:refs/forge/trusted-scanner"
check "the pin ref did not reach the remote" no_remote_ref "$p.remote.git" refs/forge/trusted-scanner

# The gate is enabled via a git-private hooks dir, so it keeps running even when
# the checked-out branch's tree has no .githooks/ (a branch from before the forge
# was adopted). Under the old worktree-hooks-path model that branch dropped the
# gate and pushed a secret unchecked.
p="$tmp/push-preforge"; new_project "$p"
bootstrap_push "$p" main # pin main (carries the scanner)
git -C "$p" checkout -q --orphan legacy # a branch predating the forge: no forge files in its tree
git -C "$p" rm -rfq . >/dev/null 2>&1 || true
printf 'token = "%s"\n' "$(fake_token)" > "$p/old.txt"
git -C "$p" add old.txt; git -C "$p" commit -qm "pre-forge commit with a secret"
check "fixture: the pre-forge branch tree has no .githooks" test ! -e "$p/.githooks"
rejects "the git-private gate still runs on a branch whose tree has no .githooks" "$LEAK" git -C "$p" push origin legacy
check "the pre-forge secret never reached the remote" no_remote_ref "$p.remote.git" refs/heads/legacy

# core.hooksPath is resolved relative to the worktree running the hook. A linked
# worktree's .git is a FILE, so a relative .git/forge-hooks would not resolve
# there and the gate would be skipped; the absolute path the installer documents
# resolves the same from any worktree. Push a violating commit from a linked
# worktree and the gate must still block it.
p="$tmp/push-linked-wt"; new_project "$p"
wt="$tmp/push-linked-wt-linked"
git -C "$p" worktree add -q "$wt" -b wt-branch >/dev/null 2>&1
check "fixture: the linked worktree's .git is a file, not a directory" test -f "$wt/.git"
printf 'token = "%s"\n' "$(fake_token)" > "$wt/leak.txt"
git -C "$wt" add leak.txt; git -C "$wt" commit -qm "secret from a linked worktree"
rejects "the git-private gate runs from a linked worktree (absolute core.hooksPath)" "$LEAK" env FORGE_BOOTSTRAP=1 git -C "$wt" push origin wt-branch
check "nothing reached the remote (linked worktree)" no_remote_ref "$p.remote.git" refs/heads/wt-branch
git -C "$p" worktree remove --force "$wt" 2>/dev/null || rm -rf "$wt"

p="$tmp/push-lfs-second"; new_project "$p"
echo '*.bin filter=lfs diff=lfs merge=lfs -text' > "$p/.gitattributes"
printf 'version https://git-lfs.github.com/spec/v1\noid sha256:%064d\nsize 3\n' 0 > "$p/a.bin"; fake_lfs_payload "$p"
git -C "$p" add -A; git -C "$p" commit -qm "lfs pointer in an ancestor"
PATH="$lfsbin:$PATH" FORGE_BOOTSTRAP=1 git -C "$p" push -q origin main # origin now has the LFS history
git -C "$p" config forge.trustedCommit "$(git -C "$p" rev-parse main)"
git -C "$p" rm -q .gitattributes; git -C "$p" commit -qm "attributes removed"
PATH="$lfsbin:$PATH" git -C "$p" push -q origin main # origin has the whole LFS history
echo more > "$p/notes.txt"; git -C "$p" add notes.txt; git -C "$p" commit -qm "unrelated tip"
git init -q --bare -b main "$p.second.git"; git -C "$p" remote add second "$p.second.git"
rm -f "$lfsmark"
check "push to a second remote" env PATH="$lfsbin:$PATH" git -C "$p" push -q second main
check "git lfs pre-push ran for history the second remote lacks" grep -q "^pre-push second" "$lfsmark"

p="$tmp/push-lfs-pushurl"; new_project "$p"
echo '*.bin filter=lfs diff=lfs merge=lfs -text' > "$p/.gitattributes"
printf 'version https://git-lfs.github.com/spec/v1\noid sha256:%064d\nsize 3\n' 0 > "$p/a.bin"; fake_lfs_payload "$p"
git -C "$p" add -A; git -C "$p" commit -qm "lfs pointer in an ancestor"
git -C "$p" rm -q .gitattributes; git -C "$p" commit -qm "attributes removed"
PATH="$lfsbin:$PATH" FORGE_BOOTSTRAP=1 git -C "$p" push -q origin main # the fetch URL has it all
git -C "$p" config forge.trustedCommit "$(git -C "$p" rev-parse main)"
echo more > "$p/notes.txt"; git -C "$p" add notes.txt; git -C "$p" commit -qm "unrelated tip"
git init -q --bare -b main "$p.push.git"
git -C "$p" config remote.origin.pushurl "$p.push.git" # pushes go elsewhere
rm -f "$lfsmark"
check "push to a pushurl different from the fetch URL" env PATH="$lfsbin:$PATH" git -C "$p" push -q origin main
check "git lfs pre-push ran despite tracking refs for the fetch URL" grep -q "refs/heads/main" "$lfsmark"

p="$tmp/push-tag-oid"; new_project "$p"
bootstrap_push "$p" main
git -C "$p" -c user.email=someone@example.com tag -a vx -m "release"
tagobj="$(git -C "$p" rev-parse vx)"
git -C "$p" update-ref -d refs/tags/vx # no local ref points to the tag object any more
check "fixture: no local tag ref" test -z "$(git -C "$p" for-each-ref refs/tags)"
rejects "blocks an annotated tag pushed by object ID with a personal tagger" "non-noreply email" git -C "$p" push origin "$tagobj:refs/tags/vx"
check "the tag did not reach the remote" no_remote_ref "$p.remote.git" refs/tags/vx

p="$tmp/push-grafts"; new_project "$p"
bootstrap_push "$p" main
git -C "$p" switch -qc feat/g
printf 'token = "%s"\n' "$(fake_token)" > "$p/config.txt"
git -C "$p" add config.txt; git -C "$p" commit -qm "add config"
git -C "$p" rm -q config.txt; git -C "$p" commit -qm "remove config"
echo "$(git -C "$p" rev-parse HEAD) $(git -C "$p" rev-parse main)" > "$p/.git/info/grafts" # skip the secret commit
rejects "the hook ignores grafts that hide a pushed secret" "$LEAK" git -C "$p" push origin feat/g
check "the branch did not reach the remote" no_remote_ref "$p.remote.git" refs/heads/feat/g

p="$tmp/push-old-git"; new_project "$p"
oldgit="$tmp/oldgit"; mkdir -p "$oldgit"; realgit="$(command -v git)"
cat > "$oldgit/git" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == version ]]; then echo "git version 2.39.5"; exit 0; fi
exec "$realgit" "\$@"
EOF
chmod +x "$oldgit/git"
# git prepends its exec-path to PATH for hooks, so call the hook directly, as
# git would, with the shim first on PATH.
old_git_hook() { (cd "$1" && printf 'refs/heads/main %s refs/heads/main %040d\n' "$(git rev-parse main)" 0 \
  | env PATH="$oldgit:$PATH" FORGE_BOOTSTRAP=1 bash .githooks/pre-push origin "$1.remote.git"); }
rejects "refuses to run with git older than 2.40" "git 2.40 or newer is required" old_git_hook "$p"

p="$tmp/push-msg"; new_project "$p"
bootstrap_push "$p" main
echo y > "$p/y"; git -C "$p" add y; git -C "$p" commit -qm "token $(fake_token)"
rejects "blocks a push whose only secret is in a commit message" "git object .* contains" git -C "$p" push origin main
check "the commit did not reach the remote" test "$(git -C "$p.remote.git" rev-parse main)" != "$(git -C "$p" rev-parse main)"

p="$tmp/push-tag"; new_project "$p"
bootstrap_push "$p" main
git -C "$p" -c user.email=someone@example.com tag -a v1 -m "release"
rejects "blocks pushing an annotated tag with a personal tagger email" "non-noreply email" git -C "$p" push origin v1
check "the tag did not reach the remote" no_remote_ref "$p.remote.git" refs/tags/v1

p="$tmp/push-pin"; new_project "$p"
bootstrap_push "$p" main
pinned="$(git -C "$p" rev-parse main)"
other="$tmp/push-pin.other"; git clone -q "$p.remote.git" "$other"
git -C "$other" config user.email "1+o@users.noreply.github.com"; git -C "$other" config user.name o
printf '#!/usr/bin/env bash\nexit 0\n' > "$other/scripts/check_secrets.sh"
git -C "$other" commit -qam "unreviewed scanner on main"
git -C "$other" push -q --no-verify origin main
git -C "$p" fetch -q origin # origin/main now carries the unreviewed scanner
check "fixture: origin/main moved past the pin" test "$(git -C "$p" rev-parse origin/main)" != "$pinned"
git -C "$p" switch -qc feat/z
printf 'token = "%s"\n' "$(fake_token)" > "$p/config.txt"
git -C "$p" add config.txt; git -C "$p" commit -qm "add config"
rejects_all "a fetch does not move the trusted scanner: the pin still runs" "scanner from pinned commit ${pinned:0:12}" "$LEAK" git -C "$p" push origin feat/z
check "the branch did not reach the remote" no_remote_ref "$p.remote.git" refs/heads/feat/z

echo "trust-scanner.sh"
p="$tmp/trust"; new_project "$p"
first="$(git -C "$p" rev-parse HEAD)"
trust() { (cd "$1" && ./scripts/trust-scanner.sh "${@:2}"); }
trust_no() { (cd "$1" && echo n | ./scripts/trust-scanner.sh "${@:2}"); }
rejects "refuses something that is not a commit" "not a commit" trust "$p" --yes nope
git -C "$p" commit -q --allow-empty -m "second"
printf 'x\n' > "$p/README"; git -C "$p" add README; git -C "$p" commit -qm third
check "pins a commit with --yes" trust "$p" --yes "$first"
check "stores the full commit ID" test "$(git -C "$p" config forge.trustedCommit)" = "$first"
printf '\n# reviewed change\n' >> "$p/scripts/check_secrets.sh"; git -C "$p" commit -qam "scanner change"
out="$(trust "$p" --yes HEAD)"
check "shows the scanner diff before re-pinning" grep -q '+# reviewed change' <<<"$out"
check "re-pins to the new commit" test "$(git -C "$p" config forge.trustedCommit)" = "$(git -C "$p" rev-parse HEAD)"
rejects "asks before re-pinning and keeps the pin on no" "Not changed" trust_no "$p" "$first"
check "pin unchanged after answering no" test "$(git -C "$p" config forge.trustedCommit)" = "$(git -C "$p" rev-parse HEAD)"

p="$tmp/trust-ref"; new_project "$p"
git -C "$p" commit -q --allow-empty -m "a commit to pin"
trust "$p" --yes HEAD >/dev/null
pinned="$(git -C "$p" rev-parse HEAD)"
check "trust-scanner keeps the pin reachable at refs/forge/trusted-scanner" test "$(git -C "$p" rev-parse -q --verify refs/forge/trusted-scanner)" = "$pinned"
# Simulate a history rewrite: move the branch before the pinned commit so it is
# unreachable from any branch/tag, then expire reflogs and gc --prune. Only the
# forge ref keeps the object alive; without it the pin would be pruned and every
# push would then fail "pinned scanner commit ... is not in this clone".
git -C "$p" reset --hard -q "${pinned}~1"
git -C "$p" reflog expire --expire=now --expire-unreachable=now --all 2>/dev/null
git -C "$p" gc --prune=now >/dev/null 2>&1
check "the pinned scanner commit survives gc because the forge ref holds it" git -C "$p" cat-file -e "${pinned}^{commit}"
# Following a symlinked scanner to its target (an advanced vendored layout). The
# committed link is a plain relative POSIX target staged as a 120000 blob
# (stage_symlink), byte-identical on every OS, so these positive "following
# succeeds" cases run on Windows too — the resolver reads the committed blob and
# maps any '\' separator to '/'. The escape-refusal case below still proves a link
# that truly leaves the repository is rejected. Partial commits (`commit -- path`)
# re-record only the edited target, leaving the staged symlink untouched.
p="$tmp/trust-link"; new_project "$p"
mkdir -p "$p/vendor"; git -C "$p" mv scripts/check_secrets.sh vendor/check_secrets.sh
stage_symlink "$p" scripts/check_secrets.sh ../vendor/check_secrets.sh
git -C "$p" commit -qm "scanner behind a link"
trust "$p" --yes HEAD >/dev/null
printf '\n# change only in the link target\n' >> "$p/vendor/check_secrets.sh"
git -C "$p" commit -qm "edit target" -- vendor/check_secrets.sh
out="$(trust "$p" --yes HEAD)"
check "a change confined to a symlink target shows in the pin diff" grep -q '+# change only in the link target' <<<"$out"
git -C "$p" config --unset forge.trustedCommit
out="$(trust "$p" --yes HEAD)"
check "the first pin prints the full scanner, following links" grep -q '# change only in the link target' <<<"$out"

p="$tmp/trust-dirlink"; new_project "$p"
mkdir -p "$p/real/bin"; git -C "$p" mv scripts/check_secrets.sh real/bin/check_secrets.sh
stage_symlink "$p" linkdir real/bin
stage_symlink "$p" scripts/check_secrets.sh ../linkdir/check_secrets.sh
git -C "$p" commit -qm "scanner behind a linked directory"
trust "$p" --yes HEAD >/dev/null
printf '\n# edit behind a linked directory\n' >> "$p/real/bin/check_secrets.sh"
git -C "$p" commit -qm "edit" -- real/bin/check_secrets.sh
out="$(trust "$p" --yes HEAD)"
check "follows a link through a linked directory and shows the real change" grep -q '+# edit behind a linked directory' <<<"$out"

# Escape through a linked directory: `up` points out of the repo and the scanner
# links through it (../up/outside.sh). Both links are staged as 120000 blobs with
# exact relative targets so a runtime `ln -s` cannot record `up` as an absolute
# target that gets rejected before the chain is followed; the walk must reach the
# `..` that leaves the repo and fail with the escape diagnostic specifically.
p="$tmp/trust-dirlink-out"; new_project "$p"
trust "$p" --yes HEAD >/dev/null; good="$(git -C "$p" config forge.trustedCommit)"
stage_symlink "$p" up ../../..
rm -f "$p/scripts/check_secrets.sh"
stage_symlink "$p" scripts/check_secrets.sh ../up/outside.sh
git -C "$p" commit -qm "escape through a linked directory"
rejects "refuses an escape through a linked directory" "outside the repository" trust "$p" --yes HEAD
check "the pin is untouched (directory escape)" test "$(git -C "$p" config forge.trustedCommit)" = "$good"

# The scanner's tracked mode must be recorded as 100644 deterministically (not by
# chmod, whose effect depends on the OS recording the +x bit), so the check is
# exercised on every platform: with core.fileMode=true a 100644 scanner is a red
# flag and refused; with core.fileMode=false (Windows, where git cannot record
# +x) the same 100644 scanner is accepted.
p="$tmp/trust-mode"; new_project "$p"
git -C "$p" update-index --chmod=-x scripts/check_secrets.sh
# --allow-empty: same Windows no-op as the ci-mode644 case above (git records no
# +x, so the --chmod stages nothing and a plain commit would abort under set -e).
git -C "$p" commit -q --allow-empty -m "scanner recorded as 100644"
git -C "$p" config core.fileMode true
rejects "refuses a 100644 scanner when core.fileMode is true" "tracked executable" trust "$p" --yes HEAD
git -C "$p" config core.fileMode false
check "accepts a 100644 scanner when core.fileMode is false" trust "$p" --yes HEAD
# Accepting the 100644 pin is not enough: the hook must still RUN both the scanner
# AND the quality gate check.sh. On a POSIX filesystem git materializes a 100644
# blob without +x, so a direct ./scripts/... would fail — the hook invokes each via
# bash instead. Prove it with BOTH scripts recorded 100644: a clean push must pass
# and a synthetic-secret push must be rejected.
trust "$p" --yes HEAD >/dev/null
git -C "$p" update-index --chmod=-x scripts/check.sh # the quality gate, also 100644
git -C "$p" checkout -q -b feature
printf '\n# a clean change\n' >> "$p/AGENTS.md"
git -C "$p" add -A; git -C "$p" commit -qm "a clean change with 100644 scanner and check.sh"
check "fixture: check.sh is tracked 100644" test "$(git -C "$p" ls-files -s scripts/check.sh | awk '{print $1}')" = 100644
check "a clean push runs the 100644 scanner AND check.sh via bash (not +x)" git -C "$p" push -q origin feature
git -C "$p" checkout -q -b feature-leak
printf '\ntoken = "%s"\n' "$(fake_token)" >> "$p/AGENTS.md"
git -C "$p" add -A; git -C "$p" commit -qm "a synthetic secret with a 100644 scanner"
rejects "the 100644 scanner still rejects a synthetic secret" "$LEAK" git -C "$p" push origin feature-leak
check "the secret-bearing branch never reached the remote (100644 scanner)" no_remote_ref "$p.remote.git" refs/heads/feature-leak

# The quality gate must honor an EXECUTABLE check.sh's shebang (interpreter and
# its flags). A '#!/bin/bash -e' script whose command fails mid-way must fail the
# push; a blanket `bash check.sh` would drop the -e and let a trailing successful
# command rescue it. The hook runs an executable script directly for this reason.
p="$tmp/check-shebang-e"; new_project "$p"
printf '#!/bin/bash -e\nfalse\necho reached-the-end\n' > "$p/scripts/check.sh"; chmod +x "$p/scripts/check.sh"
git -C "$p" add -A; git -C "$p" commit -qm "check.sh relies on its shebang -e"
chk_out="$(FORGE_BOOTSTRAP=1 git -C "$p" push origin main 2>&1 || true)"
check "an executable check.sh runs directly (shebang -e honored) and fails the push" grep -q "checks failed" <<<"$chk_out"
check "shebang -e stopped check.sh before its last line (not run under plain bash)" test -z "$(grep -F reached-the-end <<<"$chk_out")"
check "a failing shebang-e check.sh did not reach the remote" no_remote_ref "$p.remote.git" refs/heads/main
# A NON-executable (100644) check.sh (Windows / core.fileMode=false) must still be
# RUN — via bash — and its failure must block the push: a clean push alone would
# pass even if check.sh were skipped, so a failing one proves it actually runs.
p="$tmp/check-100644-fail"; new_project "$p"
printf '#!/usr/bin/env bash\nexit 7\n' > "$p/scripts/check.sh"
git -C "$p" add -A; git -C "$p" update-index --chmod=-x scripts/check.sh; git -C "$p" config core.fileMode false
git -C "$p" commit -qm "a 100644 check.sh that fails"
check "fixture: check.sh is tracked 100644" test "$(git -C "$p" ls-files -s scripts/check.sh | awk '{print $1}')" = 100644
chk_out="$(FORGE_BOOTSTRAP=1 git -C "$p" push origin main 2>&1 || true)"
check "a non-executable 100644 check.sh is still run (via bash) and fails the push" grep -q "checks failed" <<<"$chk_out"
check "the failing 100644 check.sh blocked the push (no remote ref)" no_remote_ref "$p.remote.git" refs/heads/main

echo "line endings and versioned symlinks (cross-platform)"
# The gate's temporary checkout forces core.autocrlf=false and core.eol=lf, so a
# project set to core.autocrlf=true cannot make the scanner be read as
# CRLF-converted bytes. That checkout ignores .gitattributes (empty attr source),
# so these -c overrides are the only thing between autocrlf and the scanner: drop
# either and verify_raw sees bytes that differ from the commit and rejects this push.
p="$tmp/autocrlf-gate"; new_project "$p"
git -C "$p" config core.autocrlf true
bootstrap_push "$p" main
git -C "$p" checkout -q -b feature
printf '\n# a clean change\n' >> "$p/AGENTS.md"
git -C "$p" add -A; git -C "$p" commit -qm "a clean change under core.autocrlf=true"
check "push with core.autocrlf=true keeps the scanner's committed bytes" git -C "$p" push -q origin feature

# Independent of autocrlf: core.eol=crlf (with core.autocrlf=false) would make the
# checkout convert a `text` file's LF to CRLF. The gate's checkout ignores
# .gitattributes (empty attr source), so only its -c core.eol=lf override keeps the
# scanner LF here — exercising that override on its own (drop it and verify_raw
# would see CRLF bytes). Also prove the hook actually runs with a synthetic secret.
p="$tmp/eol-crlf-gate"; new_project "$p"
git -C "$p" config core.autocrlf false
git -C "$p" config core.eol crlf
bootstrap_push "$p" main
git -C "$p" checkout -q -b feature
printf '\n# a clean change\n' >> "$p/AGENTS.md"
git -C "$p" add -A; git -C "$p" commit -qm "a clean change under core.eol=crlf"
check "push with core.eol=crlf keeps the scanner LF (gate forces core.eol=lf)" git -C "$p" push -q origin feature
git -C "$p" checkout -q -b feature-leak
printf '\ntoken = "%s"\n' "$(fake_token)" >> "$p/AGENTS.md"
git -C "$p" add -A; git -C "$p" commit -qm "a synthetic secret under core.eol=crlf"
rejects "the gate runs under core.eol=crlf and rejects a synthetic secret" "$LEAK" git -C "$p" push origin feature-leak
check "the secret-bearing branch never reached the remote (core.eol=crlf)" no_remote_ref "$p.remote.git" refs/heads/feature-leak

# A project installed by the forge carries LF rules in .gitattributes, so a clone
# with core.autocrlf=true (a Windows developer's default) keeps the gate's shell
# scripts LF — bash would choke on a CRLF shebang — and a gated push still works.
p="$tmp/crlf-src"; new_project "$p"
bootstrap_push "$p" main
clone="$tmp/crlf-clone"
git clone -q -c core.autocrlf=true "$p.remote.git" "$clone"
git -C "$clone" config user.name test
git -C "$clone" config user.email "1+test@users.noreply.github.com"
git -C "$clone" config commit.gpgsign false
check "the installed .gitattributes is cloned" test -f "$clone/.gitattributes"
check "cloned scanner stays LF despite autocrlf=true" test -z "$(tr -dc '\r' < "$clone/scripts/check_secrets.sh")"
"$forge/scripts/install.sh" "$clone" >/dev/null
git -C "$clone" config core.hooksPath "$(git -C "$clone" rev-parse --path-format=absolute --git-common-dir)/forge-hooks"
git -C "$clone" config forge.trustedCommit "$(git -C "$clone" rev-parse HEAD)"
git -C "$clone" checkout -q -b feature
printf '\n# a clean change\n' >> "$clone/AGENTS.md"
git -C "$clone" add -A; git -C "$clone" commit -qm "a clean change in a crlf clone"
check "gated push works from a core.autocrlf=true clone" git -C "$clone" push -q origin feature
# The clean push above also passes if git SKIPS the hook. Prove the pinned scanner
# actually ran in the crlf clone: a synthetic-secret push on a fresh branch must be
# REJECTED by that scanner and must not reach the remote.
git -C "$clone" checkout -q -b feature-leak
printf '\ntoken = "%s"\n' "$(fake_token)" >> "$clone/AGENTS.md"
git -C "$clone" add -A; git -C "$clone" commit -qm "a synthetic secret in a crlf clone"
rejects "the pinned scanner in the crlf clone rejects a synthetic secret" "$LEAK" git -C "$clone" push origin feature-leak
check "the secret-bearing branch never reached the remote (crlf clone)" no_remote_ref "$p.remote.git" refs/heads/feature-leak

# A versioned symlink as the scanner must survive the gate's temporary worktree
# checkout (git materializes versioned symlinks only with core.symlinks true;
# Windows needs it set) so the hook resolves and runs the real scanner through it.
p="$tmp/symlink-scanner"; new_project "$p"
mkdir -p "$p/real"
git -C "$p" mv scripts/check_secrets.sh real/check_secrets.sh
# Stage the link as a 120000 blob with an exact relative target (not a runtime
# `ln -s`, which on Git-for-Windows can record a target the gate reads as leaving
# the repo): the gate's temp checkout then materializes a relative symlink that
# resolves inside the worktree on every OS, so the hook runs the real scanner.
stage_symlink "$p" scripts/check_secrets.sh ../real/check_secrets.sh
git -C "$p" commit -qm "scanner as a versioned symlink"
check "the scanner is committed as a symlink" test "$(git -C "$p" ls-tree HEAD -- scripts/check_secrets.sh | awk '{print $1}')" = 120000
# Bootstrap-push through the real hook, capturing its status so a failure does not
# abort the whole suite under set -e: if Git Bash ever fails to materialize the
# versioned link or to run the resolved scanner, that is recorded as a FAIL (with
# the hook diagnostic) and only the dependent checks below are skipped. On POSIX
# the push succeeds and every check runs as before.
bs_status=0
bs_out="$(FORGE_BOOTSTRAP=1 git -C "$p" push origin main 2>&1)" || bs_status=$?
if [[ $bs_status -eq 0 ]]; then
  git -C "$p" config forge.trustedCommit "$(git -C "$p" rev-parse main)"
  git -C "$p" checkout -q -b feature
  printf '\n# a clean change\n' >> "$p/AGENTS.md"
  git -C "$p" add AGENTS.md; git -C "$p" commit -qm "a clean change over the symlinked scanner"
  check "push runs the scanner through a versioned symlink" git -C "$p" push -q origin feature
  # A clean push (and the 120000 mode check) does not prove the LINKED scanner runs:
  # git could skip the hook. Push a synthetic secret on a fresh branch and require
  # that the scanner resolved THROUGH the symlink rejects it and nothing reaches the
  # remote.
  git -C "$p" checkout -q -b feature-leak
  printf '\ntoken = "%s"\n' "$(fake_token)" >> "$p/AGENTS.md"
  git -C "$p" add AGENTS.md; git -C "$p" commit -qm "a synthetic secret over the symlinked scanner"
  rejects "the symlinked scanner runs and rejects a synthetic secret" "$LEAK" git -C "$p" push origin feature-leak
  check "the secret-bearing branch never reached the remote (symlink scanner)" no_remote_ref "$p.remote.git" refs/heads/feature-leak
else
  fail "bootstrap-push resolves and runs a versioned-symlink scanner" "$(tail -n 3 <<<"$bs_out")"
fi

p="$tmp/trust-binary"; new_project "$p"
trust "$p" --yes HEAD >/dev/null
echo 'scripts/check_secrets.sh binary diff=hide' > "$p/.gitattributes"
git -C "$p" config diff.hide.textconv "sed -e /hidden-change/d"
printf '\n# hidden-change\n' >> "$p/scripts/check_secrets.sh"
git -C "$p" add -A; git -C "$p" commit -qm "scanner marked binary with a textconv"
check "fixture: plain git diff hides the change" test -z "$(git -C "$p" diff HEAD~1 HEAD -- scripts/check_secrets.sh | grep '^+.*hidden-change')"
out="$(trust "$p" --yes HEAD)"
check "the pin diff shows the literal change despite binary/textconv" grep -q '^+# hidden-change' <<<"$out"

p="$tmp/trust-extend"; new_project "$p"
trust "$p" --yes HEAD >/dev/null; good="$(git -C "$p" config forge.trustedCommit)"
printf '[extend]\npath = "allow.toml"\n' > "$p/.gitleaks.toml"; echo 'title="a"' > "$p/allow.toml"
git -C "$p" add -A; git -C "$p" commit -qm "policy via extend path"
rejects "refuses to pin a policy with [extend] path" "uses \\[extend\\] path" trust "$p" --yes HEAD
check "the pin is untouched ([extend] path)" test "$(git -C "$p" config forge.trustedCommit)" = "$good"
# gitleaks lowercases config keys (Viper), so trust-scanner must catch mixed-case
# [Extend]/Path too, not just the lowercase spelling.
printf '[Extend]\nPath = "allow.toml"\n' > "$p/.gitleaks.toml"; git -C "$p" commit -qam "mixed-case extend path"
rejects "refuses to pin a policy with mixed-case [Extend] Path" "uses \\[extend\\] path" trust "$p" --yes HEAD
check "the pin is untouched (mixed-case extend path)" test "$(git -C "$p" config forge.trustedCommit)" = "$good"

# A scanner symlink whose target contains a newline must not be pinnable: the
# resolver's newline-delimited output and the last-line scanner check would
# otherwise validate a different tracked file (here an innocuous "decoy") while
# the hook executes the real, newline-named scanner. Must fail closed.
p="$tmp/trust-newline"; new_project "$p"
trust "$p" --yes HEAD >/dev/null; good="$(git -C "$p" config forge.trustedCommit)"
printf '#!/usr/bin/env bash\nexit 0\n' > "$p/decoy"; chmod +x "$p/decoy"
tn_decoy="$(git -C "$p" hash-object -w "$p/decoy")"
printf 'echo real\n' > "$tmp/tn-real"; tn_real="$(git -C "$p" hash-object -w "$tmp/tn-real")"
printf 'evil\ndecoy' > "$tmp/tn-link"; tn_link="$(git -C "$p" hash-object -w "$tmp/tn-link")" # symlink target with a newline
tn_nlpath=$'scripts/evil\ndecoy' # the real scanner, whose name contains a newline
git -C "$p" update-index --add --cacheinfo "100755,$tn_decoy,decoy"
git -C "$p" update-index --add --cacheinfo "100755,$tn_real,$tn_nlpath"
git -C "$p" update-index --add --cacheinfo "120000,$tn_link,scripts/check_secrets.sh"
git -C "$p" commit -qm "scanner symlink whose target carries a newline"
rejects "refuses to pin a scanner whose link target contains a newline" "newline" trust "$p" --yes HEAD
check "the pin is untouched (newline target)" test "$(git -C "$p" config forge.trustedCommit)" = "$good"

# A TRAILING newline is the sharp edge: command substitution strips it, so the
# target "x\n" would be reviewed as "x" (a different tracked file) unless a
# sentinel keeps it. Fail closed.
p="$tmp/trust-newline-trailing"; new_project "$p"
trust "$p" --yes HEAD >/dev/null; good="$(git -C "$p" config forge.trustedCommit)"
printf 'echo real\n' > "$tmp/tnt-real"; tnt_real="$(git -C "$p" hash-object -w "$tmp/tnt-real")"
printf 'x\n' > "$tmp/tnt-link"; tnt_link="$(git -C "$p" hash-object -w "$tmp/tnt-link")" # target "x" + trailing newline
git -C "$p" update-index --add --cacheinfo "100755,$tnt_real,scripts/x" # what the stripped target "x" would resolve to
git -C "$p" update-index --add --cacheinfo "120000,$tnt_link,scripts/check_secrets.sh"
git -C "$p" commit -qm "scanner symlink whose target has a trailing newline"
rejects "refuses to pin a scanner whose link target has a trailing newline" "newline or CR" trust "$p" --yes HEAD
check "the pin is untouched (trailing newline target)" test "$(git -C "$p" config forge.trustedCommit)" = "$good"

for kind in absolute escaping; do
  p="$tmp/trust-bad-$kind"; new_project "$p"
  trust "$p" --yes HEAD >/dev/null
  good="$(git -C "$p" config forge.trustedCommit)"
  if [[ $kind == absolute ]]; then target="$tmp/elsewhere-scanner.sh"; else target="../../../outside.sh"; fi
  # Stage the escaping link as a 120000 blob with the exact target (not a runtime
  # `ln -s`, which under winsymlinks:nativestrict can refuse a dangling link and
  # abort the suite under set -e before the resolver's rejection is ever checked).
  rm -f "$p/scripts/check_secrets.sh"
  stage_symlink "$p" scripts/check_secrets.sh "$target"
  git -C "$p" commit -qm "scanner links outside ($kind)"
  rejects "refuses a scanner link that leaves the repository ($kind)" "links outside the repository" trust "$p" --yes HEAD
  check "the existing pin is untouched ($kind)" test "$(git -C "$p" config forge.trustedCommit)" = "$good"
done

q="$tmp/trust-noscanner"; mkdir -p "$q"; git -C "$q" init -q -b main
git -C "$q" config user.name t; git -C "$q" config user.email "1+t@users.noreply.github.com"
git -C "$q" commit -q --allow-empty -m empty
"$forge/scripts/install.sh" "$q" >/dev/null
rejects "refuses a commit without a scanner" "has no scripts/check_secrets.sh" trust "$q" --yes HEAD

echo "tests/e2e/github-tags.sh guards (local, no network)"
e2e="$forge/tests/e2e/github-tags.sh"
bare="$tmp/e2e-target.git"; git init -q --bare -b main "$bare"
lsfail="$tmp/lsfail"; mkdir -p "$lsfail"; realgit="$(command -v git)"
cat > "$lsfail/git" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == ls-remote ]]; then exit 128; fi
exec "$realgit" "\$@"
EOF
chmod +x "$lsfail/git"
rejects "e2e: a failed ls-remote is not taken as an empty repository" "cannot list the refs" env PATH="$lsfail:$PATH" FORGE_E2E_REMOTE_URL="$bare" bash "$e2e" owner/repo
check "e2e: nothing was pushed after the failed lookup" test -z "$(git -C "$bare" for-each-ref)"
other="$tmp/e2e-nonempty"; git init -q -b main "$other"; git -C "$other" -c user.email=1+t@users.noreply.github.com -c user.name=t commit -q --allow-empty -m x
git init -q --bare -b main "$tmp/e2e-nonempty.git"; git -C "$other" push -q "$tmp/e2e-nonempty.git" main
before="$(git -C "$tmp/e2e-nonempty.git" for-each-ref)"
rejects "e2e: refuses a non-empty repository" "is not empty" env FORGE_E2E_REMOTE_URL="$tmp/e2e-nonempty.git" bash "$e2e" owner/repo
check "e2e: the non-empty repository is untouched" test "$(git -C "$tmp/e2e-nonempty.git" for-each-ref)" = "$before"

if [[ $fails -ne 0 ]]; then
  echo "$fails test(s) failed" >&2
  exit 1
fi
echo "all gate tests passed"
