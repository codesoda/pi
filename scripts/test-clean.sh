#!/bin/bash
set -euo pipefail

script=$(cd -P -- "$(dirname "$0")" && pwd -P)/clean.sh
fixture=$(mktemp -d "${TMPDIR:-/tmp}/pi-clean-test.XXXXXXXX")
trap 'rm -rf "$fixture"' EXIT
# macOS commonly exposes a symlinked TMPDIR under /var.
fixture=$(cd -P -- "$fixture" && pwd -P)
export HOME="$fixture/home" XDG_CONFIG_HOME="$fixture/config"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset CLEAN_ENV
root="$fixture/projects"
repo="$root/rust app"
wt="$fixture/linked worktree"
external="$fixture/external"
private="$fixture/private build cache"
mkdir -p "$HOME" "$repo/target/debug" "$repo/target/release" "$repo/node_modules/nested" \
    "$external/extra/target/debug" "$private" "$fixture/shims" "$XDG_CONFIG_HOME/pi-clean"
: > "$repo/Cargo.toml"
: > "$repo/package.json"
: > "$repo/target/debug/artifact"
: > "$repo/target/release/keep"
: > "$repo/node_modules/nested/package.json"
: > "$external/extra/target/debug/artifact"
: > "$private/keep"
mkdir -p "$root/cache marker"
: > "$root/cache marker/.git"
printf 'touch %q\n' "$fixture/config-from-cwd-ran" > "$root/.clean.env"
ln -s "$external/extra" "$root/linked-project"
mkdir -p "$root/symlink target/target"
: > "$root/symlink target/Cargo.toml"
ln -s "$external/extra/target/debug" "$root/symlink target/target/debug"
printf 'clean_audit_path %q %q\nclean_audit_root %q\n' 'Private cache' "$private" "$external" \
    > "$XDG_CONFIG_HOME/pi-clean/.clean.env"

make_repo() {
    git -C "$1" init -q -b main
    git -C "$1" -c user.name=Fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m base
}
make_repo "$repo"
make_repo "$external/extra"
git -C "$repo" update-ref refs/remotes/origin/main HEAD
git -C "$repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
git -C "$repo" branch merged-topic
git -C "$repo" worktree add -q -b checked-out "$wt"
git -C "$wt" -c user.name=Fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m local
: > "$wt/untracked"

# Process detection is deterministic even if the test host is building Rust.
{
    printf '%s\n' '#!/bin/bash' 'printf "%s\n" "${PI_CLEAN_TEST_PROCESS:-bash}"'
} > "$fixture/shims/ps"
chmod +x "$fixture/shims/ps"
export PATH="$fixture/shims:$PATH"

run() { (cd "$root" && "$script" "$@"); }
contains() { if ! grep -Fq -- "$2" <<< "$1"; then printf 'Expected %s in:\n%s\n' "$2" "$1" >&2; exit 1; fi; }
excludes() { if grep -Fq -- "$2" <<< "$1"; then printf 'Unexpected %s in:\n%s\n' "$2" "$1" >&2; exit 1; fi; }

report=$(run 2> "$fixture/stderr")
contains "$report" "$repo/target/debug"
contains "$report" '1 candidates'
excludes "$report" 'node_modules'
excludes "$report" 'Private cache'
contains "$(< "$fixture/stderr")" 'Skipped symlink'
[[ -f "$repo/target/debug/artifact" && ! -e "$fixture/config-from-cwd-ran" ]]

report=$(run --node --audit 2> "$fixture/stderr")
excludes "$(< "$fixture/stderr")" 'Cannot resolve Git directory'
contains "$report" "$repo/node_modules"
contains "$report" 'Private cache:'
contains "$report" "Repository: $external/extra"
contains "$report" 'Merged, not checked out: merged-topic'
excludes "$report" 'Merged, not checked out: checked-out'
contains "$report" 'Tip not in cached remote refs: checked-out'
contains "$report" 'Worktree: local changes'
contains "$report" "$wt"
contains "$report" '/var/tmp'

if run --audit --apply >/dev/null 2>&1; then printf '%s\n' 'Audit must not allow apply' >&2; exit 1; fi
if PI_CLEAN_TEST_PROCESS=/usr/bin/rustc run --apply >/dev/null 2>&1; then
    printf '%s\n' 'Apply must refuse when rustc is running' >&2; exit 1
fi
[[ -f "$repo/target/debug/artifact" ]]
report=$(run --apply 2>/dev/null)
contains "$report" 'Removed 1 directories'
[[ ! -e "$repo/target/debug" && -f "$repo/target/release/keep" && -d "$repo/node_modules" ]]
report=$(run --apply --node 2>/dev/null)
contains "$report" 'Removed 1 directories'
[[ ! -e "$repo/node_modules" && -L "$root/symlink target/target/debug" ]]
[[ -f "$external/extra/target/debug/artifact" && -f "$private/keep" && -f "$wt/untracked" ]]
[[ ! -e "$fixture/config-from-cwd-ran" ]]

# A physical invocation path ending in a newline must not select its sibling.
plain="$fixture/odd project"
odd="$plain"$'\n'
mkdir -p "$plain/target/debug" "$odd/target/debug"
: > "$plain/Cargo.toml"
: > "$odd/Cargo.toml"
(cd "$odd" && "$script" --apply) > "$fixture/odd-report"
[[ ! -e "$odd/target/debug" && -d "$plain/target/debug" ]]

# A project that is itself named target must still be scanned.
named="$fixture/target"
mkdir -p "$named/target/debug"
: > "$named/Cargo.toml"
contains "$(cd "$named" && "$script")" "$named/target/debug"

# A false condition on the last config line is not an error. A bad call or bad syntax is.
printf '%s\n' '[[ -d /nonexistent ]] && clean_audit_path Missing /nonexistent' > "$fixture/env-false"
contains "$(cd "$named" && CLEAN_ENV="$fixture/env-false" "$script")" '1 candidates'
# Extglob patterns work with or without shopt, and the lines after them still run.
for first in 'shopt -s extglob' ':'; do
    printf '%s\n' "$first" 'for p in /nonexistent/!(tmp); do :; done' \
        "clean_audit_path 'After extglob' /nonexistent" > "$fixture/env-extglob"
    report=$(cd "$named" && CLEAN_ENV="$fixture/env-extglob" "$script" --audit 2> "$fixture/stderr") || true
    contains "$report$(< "$fixture/stderr")" 'After extglob'
    excludes "$(< "$fixture/stderr")" 'syntax error'
done
printf '%s\n' 'clean_audit_path Relative not/absolute' ':' > "$fixture/env-bad-call"
printf '%s\n' 'if true; then' > "$fixture/env-bad-syntax"
for bad in "$fixture/env-bad-call" "$fixture/env-bad-syntax"; do
    if (cd "$named" && CLEAN_ENV="$bad" "$script" --apply) > /dev/null 2> "$fixture/stderr"; then
        printf 'Config must be rejected: %s\n' "$bad" >&2; exit 1
    fi
    contains "$(< "$fixture/stderr")" "Invalid config: $bad"
done
[[ -d "$named/target/debug" ]]

# macOS and FreeBSD must not pick up another stat from PATH. Elsewhere, a stat failure is an error.
mkdir "$fixture/badstat"
printf '%s\n' '#!/bin/bash' 'exit 1' > "$fixture/badstat/stat"
chmod +x "$fixture/badstat/stat"
status=0
report=$(cd "$named" && PATH="$fixture/badstat:$PATH" "$script" 2> "$fixture/stderr") || status=$?
case $(uname -s) in
    Darwin|FreeBSD)
        contains "$report" '1 candidates'
        [[ $status == 0 ]] ;;
    *)
        contains "$(< "$fixture/stderr")" 'Cannot check filesystem'
        [[ $status == 1 ]] ;;
esac

# An unreadable directory limits a report, but stops --apply. Root can read it anyway.
if [[ $(id -u) != 0 ]]; then
    mkdir "$named/locked"
    chmod 000 "$named/locked"
    status=0
    report=$(cd "$named" && "$script" --audit 2> "$fixture/stderr") || status=$?
    contains "$report" '1 candidates'
    contains "$report" 'Git inventory'
    contains "$(< "$fixture/stderr")" 'scan was incomplete'
    [[ $status == 1 ]]
    status=0
    (cd "$named" && "$script" --apply) > /dev/null 2>&1 || status=$?
    chmod 755 "$named/locked"
    [[ $status == 1 && -d "$named/target/debug" ]]
    for locked in "$named/target/debug" "$named/target"; do
        chmod 000 "$locked"
        status=0
        (cd "$named" && "$script") > /dev/null 2> "$fixture/stderr" || status=$?
        chmod 755 "$locked"
        contains "$(< "$fixture/stderr")" "Cannot access; skipped: $locked"
        [[ $status == 1 ]]
    done
fi

# Without remote refs, report every branch, including two on the same root commit.
mkdir "$fixture/no-remote"
make_repo "$fixture/no-remote"
git -C "$fixture/no-remote" branch second
report=$(cd "$fixture/no-remote" && "$script" --audit 2>/dev/null)
contains "$report" 'Tip not in cached remote refs: main'
contains "$report" 'Tip not in cached remote refs: second'

# A build that starts after the first process check must still protect the directory.
mkdir "$fixture/lateps"
{
    printf '%s\n' '#!/bin/bash'
    printf 'if [[ -e %q ]]; then echo rustc; else : > %q; echo bash; fi\n' "$fixture/ps-ran" "$fixture/ps-ran"
} > "$fixture/lateps/ps"
chmod +x "$fixture/lateps/ps"
status=0
(cd "$named" && PATH="$fixture/lateps:$PATH" "$script" --apply) > /dev/null 2> "$fixture/stderr" || status=$?
contains "$(< "$fixture/stderr")" 'Rust build is running'
[[ $status == 1 && -d "$named/target/debug" ]]

# The build check must refuse when it cannot tell: an empty process list, or a ps that fails.
mkdir "$fixture/emptyps" "$fixture/badps"
printf '%s\n' '#!/bin/bash' > "$fixture/emptyps/ps"
printf '%s\n' '#!/bin/bash' 'echo bash' 'exit 1' > "$fixture/badps/ps"
chmod +x "$fixture/emptyps/ps" "$fixture/badps/ps"
for shim in emptyps badps; do
    status=0
    (cd "$named" && PATH="$fixture/$shim:$PATH" "$script" --apply) \
        > /dev/null 2> "$fixture/stderr" || status=$?
    contains "$(< "$fixture/stderr")" 'Rust build is running'
    [[ $status == 1 && -d "$named/target/debug" ]]
done

# Use a fake mount table so this also works without permission to create mounts.
# shellcheck source=clean.sh
. "$script"
encoded_root=${root// /\\040}
{
    printf '%s\n' '1 0 8:1 / / rw - ext4 /dev/test rw'
    printf '2 1 8:1 /other %s/mounted/target/debug rw - ext4 /dev/test rw\n' "$encoded_root"
    printf '3 1 8:1 /other %s/nested/target/debug/with\\040space rw - ext4 /dev/test rw\n' "$encoded_root"
    printf '4 1 8:1 /other %s/ancestor/target rw - ext4 /dev/test rw\n' "$encoded_root"
} > "$fixture/mountinfo"
read_linux_mounts "$fixture/mountinfo" "$root"
path_hits_mount "$root/mounted/target/debug"
path_hits_mount "$root/nested/target/debug"
path_hits_mount "$root/ancestor/target/debug"
if path_hits_mount "$root/mounted/target/debug-other"; then
    printf '%s\n' 'Do not match a sibling that shares a mount path prefix' >&2; exit 1
fi
[[ "${mounts[1]}" == "$root/nested/target/debug/with space" ]]
printf '%s\n' 'PASS: report, audit, apply, worktree/branch status, path isolation, and build/mount guards'
