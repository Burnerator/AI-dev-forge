# Changelog

All notable changes to this project are documented here. Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versioning: [SemVer](https://semver.org).

## [Unreleased]

### Added

- Base rules (`template/AGENTS.md`) and a `CLAUDE.md` that imports them.
- Shared skills: `code-review`, `commit-message`, `open-pull-request`.
- GitHub MCP server config for Claude Code and VS Code/Copilot; Codex instructions.
- Gates for adopting projects: `pre-push` hook, `scripts/check.sh`, `scripts/check_secrets.sh`, `forge-gates` CI workflow and a PR template with AI disclosure.
- Team AI usage policy, per-client guides, and an enforcement guide with its limits.
- Installer (`scripts/install.sh`) with `--dry-run` and `--force`, and its tests.
- Contribution docs: `CONTRIBUTING.md` (setup, checks, adding skills, guides and MCP servers, review rules), `SECURITY.md`, `CODE_OF_CONDUCT.md`, `CODEOWNERS` and issue templates.
- Gate integration tests (`tests/test_gates.sh`) against throwaway repositories and a local bare remote.

### Security

- Clean checkouts for the gates now disable every configured filter driver (so a smudge/process filter selected through a repository-local `.git/info/attributes`, which `--attr-source` does not neutralize, cannot run code during checkout) and force sparse-checkout off, and `verify_raw` fails closed when a policy file present in the pinned commit is missing from the checkout — a sparse clone can no longer silently drop the reviewed `.gitleaks.toml` and fall back to built-in rules. The installer also warns when a kept `.githooks/pre-push` is byte-identical to the forge gate but not executable (git would skip it), and CI installs and requires `git-lfs` so the real LFS round-trip test always runs.
- The LFS payload scan always passes an explicit gitleaks config from outside the payload directory (the reviewed policy, else the built-in rules), so a payload staged at `.gitleaks.toml` can never be auto-loaded as scanner policy; the `extend.path` guard in both `check_secrets.sh` and `trust-scanner.sh` now matches gitleaks' case-insensitive (Viper) key loading, so `[Extend]`/`Path` cannot slip a policy past review; the hook's cleanup trap also fires on `INT`/`TERM` and tracks every payload staging directory, so an interrupted push never leaves a copy of a sensitive payload on disk; and the installer no longer suggests recording `.githooks/pre-push` as `forge.previousHook` (which would chain the hook to itself), directing users to move their hook to a distinct path first.
- The LFS payload scan now covers pointers introduced only by a merge commit (`diff-tree -m`) and fails closed if the enumeration itself fails, and it scans each payload at its real repository-relative path (gitleaks runs from the stage root), so root-anchored path rules in a pinned policy apply, not just suffix ones. The installer warns when a project's own `.githooks/pre-push` is kept, so the forge gate is never silently inactive; the README states up front that CI does not open LFS payloads and that gitleaks matches known patterns rather than proving no secret is present.
- Secrets gate scans merge diffs (`git log -m`), reads paths NUL-delimited, scans commits passed by the hook even when no ref points to them, fails closed if gitleaks errors or scans nothing, and rejects shallow clones.
- `pre-push` runs the secrets gate only from an explicitly trusted scanner, never from the working copy, the pushed commits or the push destination; it fails closed when none is set. Bootstrap needs an explicit `FORGE_BOOTSTRAP=1`.
- Secrets gate scans the contents of binary files (`--text`), distinguishes findings from operational errors, and prints only a count and commit IDs, never raw findings.
- Installer refuses targets inside the forge checkout, and verifies (or with `--force` repairs) the `.claude/skills` link.
- The secrets gate checks annotated tags, nested ones included (messages and tagger emails), and ignores inline `gitleaks:allow` comments.
- `install.sh --force` overwrites the forge's skill files and keeps project-only files, and replaces a symlink in place of a skill directory.
- Secrets gate scans commit messages; `--only` limits a scan to given revisions, used by CI so required checks depend only on the commit under test; CI checkouts no longer persist the job token.
- The LFS scan enumerates every distinct (pointer, path) with `diff-tree` (NUL-safe, so paths with spaces/tabs are kept) and stages each under its own dir, so no payload overwrites another and path-scoped rules see the real path; the installer reads `core.hooksPath` with `--path` and shell-quotes the suggested migration command.
- LFS payloads are staged under their real repository paths so path-scoped gitleaks rules apply; the hook refuses a `forge.previousHook` that resolves (through symlinks) to the hook itself; `trust-scanner.sh` keeps the pinned commit reachable at `refs/forge/trusted-scanner`; the tag e2e helper captures the log before matching.
- LFS payload scan accepts git-media pointers and explains `git lfs fetch --all` when payloads are missing; the hook refuses a `forge.previousHook` that points to itself and the installer no longer suggests it; `check.sh` discovers shell scripts from git.
- Docs state that CI does not guard every published ref (`[skip ci]`, workflow removal on unprotected branches) and how to enforce it on GitHub; the MCP guide lists minimum token permissions; the installer warns about a lone custom `pre-push`; the e2e script checks `ls-remote`'s exit status and moves the tag to a different commit.
- LFS payload scan accepts CRLF pointers and takes its ignore file from the pinned scanner (or an empty one), never the working tree; the hook requires git 2.40+ and says so; README and CONTRIBUTING list the requirements and when the GitHub smoke test runs.
- LFS payload scan recognises extension and legacy pointers and ignores inline `gitleaks:allow`; docs state GitHub's no-event limit for pushes of more than three tags.
- The hook scans the Git LFS payloads of the pushed history before anything can upload them, failing closed when a payload is not available locally; CI downloads gitleaks into a runner-owned temporary directory; the installer inspects the effective hooks directory (custom `core.hooksPath` included); the e2e moved tag starts from a violating object.
- Hook, gate and pin helper ignore legacy grafts; push runs (branches and tags) are never cancelled, only pull-request runs are; the installer warns about active hooks that `core.hooksPath` would switch off; the e2e moved-tag check no longer depends on runner timing; an end-to-end hook test covers an annotated tag pushed by object ID.
- `extend.path` is detected with a real TOML parser (Python 3.11+ `tomllib`; fails closed without one); LFS detection inspects the whole pushed history (a `pushurl` can differ from the fetch URL); `tests/e2e/github-tags.sh` only runs against an empty repository, uses per-run tag names and a bounded wait.
- Hook checkouts are filter-free (`--attr-source` empty tree, no attributes file) and the scanner is byte-verified against the pinned blobs; `[extend] path` is refused; LFS detection is scoped to the push destination; tag runs are never cancelled; `tests/e2e/github-tags.sh` reproduces the GitHub tag checks.
- `trust-scanner.sh` shows a literal diff (no binary attribute, textconv or external diff); the secrets gate scans stored bytes (`--no-textconv --no-ext-diff`); the hook runs `git lfs pre-push` whenever the outgoing history uses LFS, alongside any previous hook; the installer's next steps follow the README order.
- `trust-scanner.sh` resolves every path component inside the pinned tree (links through linked directories included) and requires the scanner to end at a tracked executable; the hook chains `forge.previousHook` for projects with a custom `core.hooksPath`, and detects LFS in the pushed commits.
- `trust-scanner.sh` refuses links that leave the repository and never pins after a failed review; CI fetches the tag object before any repository code runs; scanner policy files must not be symlinks; the hook recognises SHA-256 deletions; installer preflight follows the copy phase's skip rule.
- The hook runs the project's previous `pre-push` hook, or `git lfs pre-push` in LFS repositories, after its gates; `trust-scanner.sh` follows symlinks and shows full files on the first pin; `.envrc` is blocked too.
- CI fetches the annotated tag object in a git-only, token-scoped step (`actions/checkout` rewrites a checked-out tag to its commit); verified end to end with lightweight, annotated, secret-bearing and personal-email tags.
- The hook trusts a pinned scanner commit (`forge.trustedCommit`, set with `scripts/trust-scanner.sh`, which shows the diff) instead of a ref that moves on fetch; installer preflight rejects a file in place of a skill directory.
- Secrets gate scans root commits regardless of `log.showRoot` and reads the tagger only from the tag header; temporary checkouts run with hooks disabled; Codex and Copilot guides state their verification status.
- Secrets gate ignores `GITLEAKS_CONFIG`/`GITLEAKS_CONFIG_TOML` overrides; the hook stops if it cannot create a clean checkout; installer preflight also rejects files where directories are needed and vice versa.
- CI on a tag push verifies the exact tag object from the push event (`check_secrets.sh --tag`), with no token exposed; the installer preflights every destination before writing; the `open-pull-request` skill opens drafts by default.
- Hook and gate ignore replacement objects (`GIT_NO_REPLACE_OBJECTS=1`); CI scans a pushed annotated tag explicitly.
- Installer refuses to write through symlinked directories and never follows a symlinked destination.
- CI actions pinned to a full commit SHA.
