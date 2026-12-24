# Shared Pi prompts, agents and model config

Keep one checkout per machine. The installer links `prompts`, `agents`, `models.json` and `skills/pr-watch` under `~/.pi/agent` to the matching paths here. Leave the checkout in place. Settings, logins, sessions, extensions and all other skills stay local.

## Install on macOS or Linux

```sh
gh repo clone codesoda/pi ~/projects/pi
cd ~/projects/pi
./install.sh
```

If any of these paths already exists, the installer compares each file with this checkout and with the pushed history of `origin/main`, as of the last fetch. If every file matches the checkout or an earlier pushed version, it links the path without asking. If any file has unpushed changes, it lists those files and stops before linking anything. Save any changes you want to share, then run `./install.sh --backup` to link anyway.

In both cases it first moves existing paths to the printed backup directory under `~/.pi`. It does not merge files. To undo, unlink only the installed symlinks and move the saved paths back.

## Pi extensions

`install.sh` does not install extensions. Run `pi list` to compare installed packages with the list below. To add a package, use `pi install` followed by its source. For example, the shared agents use `pi install git:github.com/codesoda/pi-subagents@v0.10.4-launch-context`.

### Git sources

- `git:github.com/codesoda/pi-dynamic-workflows@main`
- `git:github.com/codesoda/pi-event-monitor@feat/command-pre-approval`
- `git:github.com/codesoda/pi-fast-mode`
- `git:github.com/codesoda/pi-graft@fix/retrieval-as-message`
- `git:github.com/codesoda/pi-openai-server-compaction`
- `git:github.com/codesoda/pi-rpc-cache-miss`
- `git:github.com/codesoda/pi-subagents@v0.10.4-launch-context`
- `git:github.com/codesoda/SoL-Pi`
- `git:github.com/arpagon/pi-rewind`
- `git:github.com/ghoseb/pi-askuserquestion`

### npm sources

- `npm:@porche/pi-usage`
- `npm:pi-agent-browser-native`
- `npm:pi-autoname`
- `npm:pi-autoresearch`
- `npm:pi-btw`
- `npm:pi-claude-oauth-adapter`
- `npm:pi-codex-image-gen`
- `npm:pi-goal`
- `npm:pi-subdir-context`
- `npm:pi-updater`
- `npm:pi-web-access`

### Local extension

[aislop.ts](extensions/aislop.ts) adds Aislop feedback after successful edits and writes. Install the `aislop` CLI separately and make sure it is on your `PATH`, or set `AISLOP_BIN` to its executable path.

To install the extension from the repository root, run these commands and restart Pi. The copy skips any existing file.

```sh
mkdir -p ~/.pi/agent/extensions
cp -n extensions/aislop.ts ~/.pi/agent/extensions/
```

## Watch pull requests

The [pr-watch](skills/pr-watch/SKILL.md) skill watches a GitHub PR in the background, with one `pr-watcher` agent per PR. A script checks GitHub once a minute without using a model. When something changes, the watcher reports it and ends. The main agent handles the report and starts a new watcher, until the PR is merged or closed. It needs `gh`, `jq` and `git`. Test it with `skills/pr-watch/test.sh`.

## Project cleanup

Run `~/projects/pi/scripts/clean.sh` from `~/projects` or from a single project. It scans from the current directory, not from the Pi checkout. It runs on macOS and Linux with Bash and standard system tools. The Git audit also needs Git with `worktree list --porcelain -z` support.

```sh
~/projects/pi/scripts/clean.sh                 # report local Cargo debug artifacts
~/projects/pi/scripts/clean.sh --node          # also report node_modules
~/projects/pi/scripts/clean.sh --audit         # include Git, temp space, and private paths
~/projects/pi/scripts/clean.sh --apply         # remove only the local debug artifacts
~/projects/pi/scripts/clean.sh --node --apply  # also remove node_modules
```

Review the report and stop builds and package installs before using `--apply`. It only scans the current tree and acts on `target/debug` beside `Cargo.toml` and, with `--node`, `node_modules` beside `package.json`. It does not run `cargo clean`, follow symlinked directories, or remove release outputs. The sizes are measured before cleanup, not a promise of space reclaimed. If the project scan cannot read a directory, a report shows partial results and exits with status 1, and `--apply` removes nothing. If only the contents of one candidate are unreadable, the script skips that candidate.

The audit never removes branches, worktrees, temporary files, or external caches. Git results use locally cached remote refs, without fetching. A missing upstream is not proof that a branch is safe to remove. Worktree sizes can include ignored build output, so do not add them to the cleanup total.

For machine-specific paths, create `$XDG_CONFIG_HOME/pi-clean/.clean.env` (default: `~/.config/pi-clean/.clean.env`). This file stays out of the checkout. Set `CLEAN_ENV` to an absolute file path to use a different config. The script sources it as Bash code; only use a config you trust. It does not load a config from the scanned directory.

```bash
# Report the size of this external directory; never clean it with --apply.
clean_audit_path 'Build cache' "$HOME/.cache/my-build-runner"
# Also discover Git repositories under this root during --audit.
clean_audit_root "$HOME/other-projects"
```

Run `bash scripts/test-clean.sh` to test cleanup on disposable fixtures.

## Sync

From `~/projects/pi`, run `git pull --ff-only` before editing. Edits through any linked Pi path change this checkout. Review `git status` and `git diff`, then add the intended files, commit and push. On the other machine, run `git pull --ff-only`. Use `/reload` for prompt templates, open `/model` to reload `models.json`, and restart Pi if agent definitions or skills changed. If branches diverge, reconcile the commits instead of forcing a push.

`models.json` caps large-context Anthropic models at 360K tokens. A new model needs its own entry under `modelOverrides`. Never put API keys in this file; use `/login` or environment variables.

Agent definitions require a compatible subagent extension and access to the configured models. `dep-auditor` and `markdown-inspector` expect `dependa-audit` and `markdown-navigation` respectively under `~/.agents/skills/`. Install those skills separately.
