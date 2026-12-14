# Shared Pi prompts and agents

Keep one checkout per machine. The installer links `~/.pi/agent/prompts` and `~/.pi/agent/agents` to the matching directories here. Leave the checkout in place. Settings, logins, sessions, skills and extensions stay local.

## Install on macOS or Linux

```sh
gh repo clone codesoda/pi ~/projects/pi
cd ~/projects/pi
./install.sh
```

If either path exists, the installer stops before linking anything. Compare existing directories with `diff -ru ~/.pi/agent/prompts prompts` and `diff -ru ~/.pi/agent/agents agents`. Save any changes you want to share, then run `./install.sh --backup`. It moves existing paths to the printed backup directory under `~/.pi` before linking. It does not merge files. To undo, unlink only the installed symlinks and move the saved directories back.

## Sync

From `~/projects/pi`, run `git pull --ff-only` before editing. Edits through either Pi path change this checkout. Review `git status` and `git diff`, then add the intended files, commit and push. On the other machine, run `git pull --ff-only`. Use `/reload` for prompt templates and restart Pi if agent definitions changed. If branches diverge, reconcile the commits instead of forcing a push.

Agent definitions require a compatible subagent extension and access to the configured models. `dep-auditor` and `markdown-inspector` expect `dependa-audit` and `markdown-navigation` respectively under `~/.agents/skills/`. Install those skills separately.
