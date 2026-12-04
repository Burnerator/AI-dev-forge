# AI-dev-forge

A shared, client-agnostic setup for AI-assisted software development.

Every developer keeps their own forge (their machine, their AI client, their workflow), but the whole team shares one set of **rules**, **skills** and **tools**. AI-dev-forge packages those shared pieces using open standards hosted by the [Agentic AI Foundation](https://aaif.io), so they work the same way whichever client each person uses.

| Layer | Standard | What it holds | Where it lives |
|---|---|---|---|
| Rules | [AGENTS.md](https://agents.md) | Project conventions: build, test, style, boundaries | `AGENTS.md` |
| Skills | [Agent Skills](https://agentskills.io) | Repeatable workflows: review, commit, open a PR | `.agents/skills/<name>/SKILL.md` |
| Tools | [MCP](https://modelcontextprotocol.io) | Shared connections: GitHub, issue tracker, docs | `.mcp.json`, `.vscode/mcp.json`, Codex `config.toml` |
| Policy | — (team-defined) | What agents may do on their own, attribution, review | `policy/ai-usage-policy.md` |
| Gates | git hooks + CI + branch protection | What must always hold: no known-pattern secrets, lint and tests pass, reviewed merges | `.githooks/`, `scripts/`, `.github/` |

Anything that **must** hold is checked by deterministic tooling instead of the model: the `pre-push` hook runs the secrets gate and your lint and tests on each clone before anything is published; CI runs the same lint and test gates after pushes and on pull requests; **this version does not scan Git LFS payload contents for secrets** (neither the hook nor CI — see the LFS limitation below), and in both places gitleaks matches known secret patterns rather than proving no secret is present, so "no secrets" means "no known-pattern secret was found" (a push to an unprotected branch can also skip CI with a `[skip ci]` directive or by removing the workflow, so CI is a backstop for merges, not for every published ref; see the limits in [docs/enforcement.md](docs/enforcement.md)); branch protection on GitHub makes merging to `main` depend on them and on review. The AI rules help developers meet those requirements; the tooling enforces them, each at its own point in time. The forge ships those gates too. They hold only as far as the repository settings back them (branch protection, required checks and required Code Owner review of the gate files): [docs/enforcement.md](docs/enforcement.md) maps each rule to its gate and says plainly what the gates do not cover.

> **Limitation — Git LFS payloads are not scanned for secrets.** This version scans commit history, file contents, paths, commit/tag metadata and pushed ref names, but **not the contents of Git LFS payloads**. Use this gate only on repositories that do not keep secrets in LFS-tracked files. Scanning LFS payloads for secrets is a planned follow-up (it was removed after repeated edge cases; it will return once it can be done safely).

## Supported clients

| Client | Reads rules from | Reads skills from | Guide |
|---|---|---|---|
| Claude Code | `CLAUDE.md` (which imports `AGENTS.md`) | `.claude/skills/` (symlinked to `.agents/skills/`) | [docs/clients/claude-code.md](docs/clients/claude-code.md) (verified with 2.1.330) |
| Codex CLI | `AGENTS.md` | `.agents/skills/` | [docs/clients/codex-cli.md](docs/clients/codex-cli.md) (documented, not yet verified end to end) |
| GitHub Copilot (VS Code agent mode) | `AGENTS.md` | `.agents/skills/` | [docs/clients/github-copilot.md](docs/clients/github-copilot.md) (documented, not yet verified end to end; other Copilot surfaces vary) |

`AGENTS.md` and `.agents/skills/` are the single source of truth. Client-specific files only point at them.

## Platforms

The gate is shell + git. **Linux** and **macOS** are the supported platforms and are green in CI (Linux on every push/PR, macOS on the default branch). **Windows (Git Bash) is experimental:** the scripts and a `windows-latest` CI leg run there, but known Git-for-Windows gaps remain — symlink and linked-worktree path handling, bundled LFS tooling precedence, and line-ending edge cases — tracked in [#10](https://github.com/Burnerator/AI-dev-forge/issues/10). The Windows CI leg is informational, not a merge gate; do not rely on the gate on Windows until those land.

## Quick start

Apply the forge to one of your projects:

```bash
git clone https://github.com/Burnerator/AI-dev-forge.git
./AI-dev-forge/scripts/install.sh /path/to/your/project
```

The installer:

1. copies `template/AGENTS.md`, `template/CLAUDE.md`, the MCP configs and the gates (`pre-push` hook, `scripts/check.sh`, `scripts/check_secrets.sh`, CI workflow, PR template) into the project, **without overwriting** files that already exist (use `--force` to overwrite, `--dry-run` to preview). Two things are not left untouched by that rule: (a) the git-private gate hook (`<git-common-dir>/forge-hooks`), which is forge-owned and reinstalled on every run — that is how you update it; and (b) `.gitattributes`, which the installer edits in place even without `--force` to add or repair a marked block pinning the forge's own gate files (`scripts/check.sh`, `scripts/check_secrets.sh`, `scripts/trust-scanner.sh`, `.githooks/pre-push`) to **LF** — your own rules and their order are preserved (a complete-but-stale block is replaced in place, so a rule after it keeps precedence; the block does not override your other patterns, only the forge's own files), and if the markers are damaged (unclosed, duplicated or a stray end marker) the installer changes nothing and warns you to fix them by hand. A nested `scripts/.gitattributes` can still override the LF policy; the installer checks the effective attributes and warns when one does;
2. copies every skill from `skills/` into `.agents/skills/`;
3. creates `.claude/skills` as a symlink to `.agents/skills` so Claude Code finds the same skills.

Then, in the project:

1. **Before your next commit**, set a GitHub noreply identity: `git config user.email "<id>+<login>@users.noreply.github.com"` (find yours under GitHub → Settings → Emails). The secrets gate flags any other author or committer email in the history. With the hook enabled, that blocks the push before anything is published; CI flags it too, but only after the push.
2. Run the preflight on the existing history: `./scripts/check_secrets.sh`. Requirements: **git 2.40 or newer** (the hook checks it), [gitleaks](https://github.com/gitleaks/gitleaks), Python 3.11+ if you use a `.gitleaks.toml`, git-lfs if the project uses LFS, and a full, non-shallow clone. In an existing project it may report `.env` files, keys or personal emails from the past. Either clean the history before publishing, or, if your team legitimately commits with corporate addresses in a private repository, adjust the identity pattern in `scripts/check_secrets.sh` through a reviewed pull request.
3. Edit `AGENTS.md`: fill in the build and test commands and anything project-specific.
4. Put your real lint and test commands in `scripts/check.sh`. It fails on purpose until you do.
5. Enable the gate: `git config core.hooksPath "$(git rev-parse --path-format=absolute --git-common-dir)/forge-hooks"`. The installer put the gate there, in a **git-private** directory, so it keeps running even when you check out a branch whose tree has no `.githooks/` (a branch from before you adopted the forge); the absolute path makes it resolve the same from a linked worktree, where `.git` is a file; the worktree's `.githooks/pre-push` is the reviewed source, the hook that actually runs is this private copy, and you update it by re-running the installer. If the project already has a `pre-push` hook in `.git/hooks` (Git LFS, for example), the forge's hook runs it after its own gates, and runs `git lfs pre-push` when the pushed commits use LFS. If you already had a custom `core.hooksPath` (husky, lefthook…), record its hook first: `git config forge.previousHook <old-hooks-dir>/pre-push`, then switch. **`core.hooksPath` replaces the whole hooks directory:** other hooks you had (`pre-commit`, `commit-msg`…) stop running unless you copy or symlink them into the `forge-hooks` directory first; the installer lists the ones it finds.
6. Commit on a branch and push it with `FORGE_BOOTSTRAP=1 git push -u origin <branch>`: nothing reviewed exists to scan with yet, so this one push uses the branch's own scanner. Open the pull request and merge it once reviewed.
7. After the merge, pin the reviewed scanner in each clone: `git fetch origin && scripts/trust-scanner.sh refs/remotes/origin/main`. It shows the scanner (links followed) and stores that exact commit, which does not move when you fetch. From now on pushes need no bootstrap; to accept a newer scanner later, run it again and read the diff.
8. Protect `main` and require the `forge-gates` checks: see [docs/enforcement.md](docs/enforcement.md).

## Repository layout

```
AGENTS.md                 Rules for working on this repository itself
template/                 Files the installer copies into a project
  AGENTS.md               Base team rules (edit per project)
  CLAUDE.md               One-line import of AGENTS.md for Claude Code
  .mcp.json               MCP servers for Claude Code
  .vscode/mcp.json        MCP servers for VS Code / Copilot
  .githooks/pre-push      The gate, reviewed source (installer copies it to a
                          git-private hooks dir, which is what git runs)
  scripts/check.sh        Lint + tests (fill in per project)
  scripts/check_secrets.sh  No .env in history, gitleaks, noreply emails
  .github/                CI workflow (forge-gates) and PR template with AI disclosure
skills/                   Shared Agent Skills
  code-review/
  commit-message/
  open-pull-request/
policy/                   Team policy on AI use
docs/                     Per-client guides, MCP notes, enforcement and its limits
scripts/install.sh        Installer
tests/                    Installer and gate integration tests (run in CI)
```

## Contributing

Contributions are welcome, especially new skills and setup guides for more clients. Start with [CONTRIBUTING.md](CONTRIBUTING.md): how to set up your clone, run the checks, and add a skill, a client guide or an MCP server. Please follow the [Code of Conduct](CODE_OF_CONDUCT.md), and report security problems privately as described in [SECURITY.md](SECURITY.md).

## License

[Apache License 2.0](LICENSE)
