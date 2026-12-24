#!/bin/bash
# Bash 3.2+ (including the macOS system Bash).

read_linux_mounts() {
    local table=$1 scope=$2 encoded
    mounts=()
    [[ -r "$table" ]] || return 1
    while read -r _ _ _ _ encoded _; do
        [[ "$encoded" == /* ]] || return 1
        encoded=${encoded//\\040/ }
        encoded=${encoded//\\011/$'\t'}
        encoded=${encoded//\\012/$'\n'}
        encoded=${encoded//\\134/\\}
        if [[ "$encoded" == "$scope/"* ]]; then mounts+=("$encoded"); fi
    done < "$table"
}

path_hits_mount() {
    local path=$1 mount
    for mount in "${mounts[@]}"; do
        if [[ "$mount" == "$path" || "$mount" == "$path/"* || "$path" == "$mount/"* ]]; then
            return 0
        fi
    done
    return 1
}

# Allow the mount checks to be tested with a disposable mount table.
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then return 0; fi

set -o pipefail
export LC_ALL=C

usage() {
    printf '%s\n' 'Usage: clean.sh [--node] [--audit | --apply]' \
        'Report Rust target/debug directories below the current directory.' \
        '  --node   Include node_modules beside package.json.' \
        '  --audit  Also report Git branches, worktrees, temp space, and configured paths.' \
        '  --apply  Remove the reported build directories. Never applies to audit paths.'
}

include_node=false audit=false apply=false
for arg in "$@"; do
    case "$arg" in
        --node) include_node=true ;;
        --audit) audit=true ;;
        --apply) apply=true ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
if $audit && $apply; then
    printf '%s\n' '--audit is report-only and cannot be combined with --apply.' >&2
    exit 2
fi

# The trailing slash keeps command substitution from trimming newline bytes
# from a directory name. Remove only that slash after capturing the path.
physical_dir() (cd -P -- "$1" >/dev/null && printf '%s/' "$PWD")
root=$(physical_dir .) || exit 1
root=${root%/}
home=$(physical_dir "$HOME") || exit 1
home=${home%/}
if [[ "$root" == / || "$root" == "$home" ]]; then
    printf '%s\n' 'Run from a projects directory or an individual project, not / or $HOME.' >&2
    exit 2
fi

# The optional config is trusted shell code, not a file from the scanned tree.
# Its documented functions only add report-only paths.
audit_paths=() audit_labels=() audit_roots=() config_ok=true
clean_audit_path() {
    [[ $# == 2 && "$2" == /* ]] || { printf '%s\n' 'clean_audit_path needs a label and an absolute path.' >&2; config_ok=false; return 1; }
    audit_labels+=("$1")
    audit_paths+=("$2")
}
clean_audit_root() {
    [[ $# == 1 && "$1" == /* ]] || { printf '%s\n' 'clean_audit_root needs an absolute path.' >&2; config_ok=false; return 1; }
    audit_roots+=("$1")
}
config=${CLEAN_ENV:-${XDG_CONFIG_HOME:-$HOME/.config}/pi-clean/.clean.env}
if [[ "$config" != /* ]]; then
    printf '%s\n' 'CLEAN_ENV (or XDG_CONFIG_HOME) must resolve to an absolute path.' >&2
    exit 2
fi
if [[ -e "$config" || -L "$config" ]]; then
    if [[ ! -f "$config" || ! -r "$config" ]]; then
        printf 'Cannot read config: %s\n' "$config" >&2
        exit 1
    fi
    # Ignore the status of the last command: a false condition there is not an error.
    # Turn on extglob for both the check and the load, so that they parse the same way.
    # -n does not run shopt, so it cannot see a config that turns extglob on itself.
    shopt -s extglob
    # shellcheck source=/dev/null
    if "$BASH" -O extglob -n "$config"; then . "$config"; else config_ok=false; fi
    if ! $config_ok; then
        printf 'Invalid config: %s\n' "$config" >&2
        exit 1
    fi
elif [[ -n ${CLEAN_ENV:-} ]]; then
    printf 'Cannot find config: %s\n' "$config" >&2
    exit 1
fi

human_size() {
    LC_ALL=C awk -v kb="$1" 'BEGIN {
        if (kb >= 1048576) printf "%.1f GiB", kb / 1048576;
        else if (kb >= 1024) printf "%.1f MiB", kb / 1024;
        else printf "%s KiB", kb;
    }'
}

# The size is complete only on success. On failure, any printed value is the
# subtotal of the readable entries; label it as partial or ignore it.
size_kib() {
    local output rc
    output=$(du -skx "$1")
    rc=$?
    output=${output%%$'\t'*}
    if [[ "$output" =~ ^[0-9]+$ ]]; then printf '%s\n' "$output"; else return 1; fi
    return "$rc"
}

rc=0 total=0 count=0
scratch=$(mktemp -d "${TMPDIR:-/tmp}/pi-clean.XXXXXXXX") || exit 1
trap 'rm -f "$scratch/scan" "$scratch/repos" "$scratch/worktrees"; rmdir "$scratch"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

scan() {
    local scan_root=$1
    # -mindepth 1 keeps the prune rules from matching the scan root itself.
    find -P "$scan_root" -xdev -mindepth 1 \
        \( -name .git \( -type d -o -type f \) -print0 -prune \) -o \
        \( -type d \( -name target -o -name node_modules \) -prune \) -o \
        \( -type f \( -name Cargo.toml -o -name package.json \) -print0 \)
}

# Guard the apply path from a separate filesystem mounted on the candidate
# itself. find -xdev also avoids descending into nested mounts while deleting.
os=$(uname -s)
case "$os" in
    # Use the system stat: GNU stat may come first in PATH and reads -f differently.
    Darwin|FreeBSD) device() { /usr/bin/stat -f '%d' "$1"; } ;;
    *) device() { stat -c '%d' "$1"; } ;;
esac

# Fail closed: without a process list, assume that a build is running. Match in Bash,
# so that no other command or temporary file can fail and look like "no build".
rust_build_running() {
    local LC_ALL=C processes name
    processes=$(ps -A -o comm=) || return 0
    [[ -n "$processes" ]] || return 0
    for name in cargo rustc rustdoc; do
        case $'\n'"$processes"$'\n' in *[/$'\n']"$name"$'\n'*) return 0 ;; esac
    done
    return 1
}

record_repo_marker() {
    local marker=
    if [[ -f "$1" ]]; then
        # Some caches create empty .git files to stop parent repo discovery.
        IFS= read -r marker < "$1" || :
        [[ "$marker" == 'gitdir: '* ]] || return 0
    fi
    printf '%s\0' "${1%/*}" >> "$scratch/repos"
}

consider() {
    local dir=$1 path=$2 canonical root_dev path_dev kb action
    # The scan does not enter target, so check here that its contents are visible.
    if [[ -d "${path%/*}" && ! -x "${path%/*}" ]]; then
        printf 'Cannot access; skipped: %s\n' "${path%/*}" >&2
        rc=1
        return
    fi
    [[ -d "$path" ]] || return 0
    if [[ ! -L "$path" ]] && ! canonical=$(physical_dir "$path"); then
        printf 'Cannot access; skipped: %s\n' "$path" >&2
        rc=1
        return
    fi
    if [[ -L "$path" || "${canonical%/}" != "$path" ]]; then
        printf 'Skipped symlink: %s\n' "$path" >&2
        return 0
    fi
    if ! root_dev=$(device "$dir") || ! path_dev=$(device "$path"); then
        printf 'Cannot check filesystem; skipped: %s\n' "$path" >&2
        rc=1
        return
    fi
    if [[ "$root_dev" != "$path_dev" ]]; then
        printf 'Skipped separate filesystem: %s\n' "$path" >&2
        return 0
    fi
    if ! kb=$(size_kib "$path"); then
        printf 'Cannot measure completely; skipped: %s\n' "$path" >&2
        rc=1
        return
    fi
    action=Candidate
    if $apply; then
        # Scanning and measuring take time, so a build can start after the first check.
        if rust_build_running; then
            printf 'Rust build is running, or processes cannot be checked; skipped: %s\n' "$path" >&2
            rc=1
            return
        fi
        # Check mounts immediately before deletion. A Linux bind mount can have the
        # same device number as its parent and pass find's -xdev check.
        if [[ "$os" == Linux ]]; then
            if ! read_linux_mounts /proc/self/mountinfo "$root"; then
                printf 'Cannot recheck mounts; skipped: %s\n' "$path" >&2
                rc=1
                return
            fi
            if path_hits_mount "$path"; then
                printf 'Skipped mounted path: %s\n' "$path" >&2
                return 0
            fi
        fi
        if ! find -P "$path" -xdev -depth -delete; then
            printf 'Could not remove completely: %s\n' "$path" >&2
            rc=1
            return
        fi
        action=Removed
    fi
    printf '%s: %s  %s\n' "$action" "$(human_size "$kb")" "$path"
    total=$((total + kb))
    count=$((count + 1))
}

if $apply; then
    if [[ "$os" == Linux ]] && ! read_linux_mounts /proc/self/mountinfo "$root"; then
        printf '%s\n' 'Cannot check the Linux mount table. Nothing was removed.' >&2
        exit 1
    fi
    if rust_build_running; then
        printf '%s\n' 'A Rust build is running, or processes cannot be checked. Nothing was removed.' >&2
        exit 1
    fi
fi

printf 'Scan root: %s\n' "$root"
if ! scan "$root" > "$scratch/scan"; then
    if $apply; then
        printf '%s\n' 'Project scan was incomplete. Nothing was removed.' >&2
        exit 1
    fi
    printf '%s\n' 'Project scan was incomplete. Results are partial.' >&2
    rc=1
fi
while IFS= read -r -d '' entry; do
    dir=${entry%/*}
    case ${entry##*/} in
        Cargo.toml) consider "$dir" "$dir/target/debug" ;;
        package.json) if $include_node; then consider "$dir" "$dir/node_modules"; fi ;;
        .git) if $audit; then record_repo_marker "$entry"; fi ;;
    esac
done < "$scratch/scan"
if $apply; then
    printf 'Removed %s directories (pre-clean size: %s).\n' "$count" "$(human_size "$total")"
else
    printf '%s candidates (%s on disk before cleanup). Nothing removed.\n' "$count" "$(human_size "$total")"
fi

if ! $audit; then exit "$rc"; fi

# Audit roots can add repos outside the scan root, but never cleanup candidates.
for dir in "${audit_roots[@]}"; do
    if ! canonical=$(physical_dir "$dir") || [[ "$canonical" == // ]]; then
        printf 'Skipped audit root: %s\n' "$dir" >&2
        rc=1
        continue
    fi
    dir=${canonical%/}
    if ! scan "$dir" > "$scratch/scan"; then
        printf 'Audit root scan was incomplete: %s\n' "$dir" >&2
        rc=1
    fi
    while IFS= read -r -d '' entry; do
        if [[ ${entry##*/} == .git ]]; then record_repo_marker "$entry"; fi
    done < "$scratch/scan"
done

report_path() {
    local label=$1 path=$2 real kb note=
    if [[ -d "$path" ]]; then
        real=$(physical_dir "$path") || return 1
        real=${real%/}
    elif [[ -f "$path" ]]; then
        real=$path
    else
        printf '  %s: not present (%s)\n' "$label" "$path"
        return 0
    fi
    if ! kb=$(size_kib "$real" 2>/dev/null); then note=' (visible entries only)'; fi
    if [[ -n "$kb" ]]; then
        printf '  %s: %s%s  %s\n' "$label" "$(human_size "$kb")" "$note" "$path"
    else
        printf '  %s: unable to measure  %s\n' "$label" "$path"
    fi
}

printf '\nReport-only paths (may overlap):\n'
report_path 'Temporary files' /tmp
report_path 'Temporary files' /var/tmp
for i in "${!audit_paths[@]}"; do report_path "${audit_labels[$i]}" "${audit_paths[$i]}"; done
printf '\nFree space on the scan filesystem:\n'
df -h "$root"

if ! command -v git >/dev/null 2>&1; then
    printf '\nGit audit skipped: git is not installed.\n' >&2
    exit 1
fi

# Audit the discovered repositories, not a repo selected by inherited variables.
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_NAMESPACE
# git status must not refresh the worktree index or start a file monitor.
export GIT_OPTIONAL_LOCKS=0
repo_git() { git -C "$repo" -c core.fsmonitor=false "$@"; }

report_branches() {
    local default_ref base ref oid track checked branch long_lived merged rows local_only
    default_ref=$(repo_git symbolic-ref -q refs/remotes/origin/HEAD) || default_ref=
    base=
    for ref in "$default_ref" refs/remotes/origin/main refs/remotes/origin/master; do
        if [[ -n "$ref" ]] && repo_git show-ref --verify --quiet "$ref"; then base=$ref; break; fi
    done
    if [[ -n "$base" ]]; then
        printf '  Merged into cached %s (no fetch):\n' "${base#refs/remotes/}"
        long_lived=${base#refs/remotes/origin/}
        merged=$(repo_git for-each-ref --merged="$base" --format='%(refname)%09%(if)%(worktreepath)%(then)checked%(end)' refs/heads/) || return 1
        if [[ -n "$merged" ]]; then
            while IFS=$'\t' read -r ref checked; do
                branch=${ref#refs/heads/}
                case "$branch" in main|master|trunk|develop|"$long_lived") continue ;; esac
                if [[ -z "$checked" ]]; then printf '    Merged, not checked out: %s\n' "$branch"; fi
            done <<< "$merged"
        fi
    else
        printf '%s\n' '  Merge status unknown (no cached origin default branch).'
    fi
    rows=$(repo_git for-each-ref --format='%(refname:short)%09%(objectname)%09%(upstream:track)' refs/heads/) || return 1
    [[ -n "$rows" ]] || return 0
    # One walk for all branches. Keep only the tips that no cached remote ref contains,
    # because a repository without remote refs lists its whole history here.
    local_only=$(repo_git rev-list --branches --not --remotes |
        awk -F '\t' 'NR == FNR {tips[$2]; next} $1 in tips' <(printf '%s\n' "$rows") -) || return 1
    while IFS=$'\t' read -r branch oid track; do
        [[ -n "$oid" ]] || continue
        if [[ "$track" == '[gone]' ]]; then printf '    Upstream missing locally: %s\n' "$branch"; fi
        if [[ $'\n'"$local_only"$'\n' == *$'\n'"$oid"$'\n'* ]]; then printf '    Tip not in cached remote refs: %s\n' "$branch"; fi
    done <<< "$rows"
}

report_worktrees() {
    local field wt primary=true status note kb
    repo_git worktree list --porcelain -z > "$scratch/worktrees" || return 1
    while IFS= read -r -d '' field; do
        [[ "$field" == 'worktree '* ]] || continue
        if $primary; then primary=false; continue; fi
        wt=${field#worktree }
        if [[ ! -d "$wt" ]]; then
            printf '  Worktree registration missing on disk: %s\n' "$wt"
            continue
        fi
        note=clean
        if ! status=$(git -C "$wt" -c core.fsmonitor=false status --porcelain=v1 --untracked-files=normal); then
            note='status unknown'
        elif [[ -n "$status" ]]; then
            note='local changes'
        fi
        if kb=$(size_kib "$wt" 2>/dev/null); then
            printf '  Worktree: %s, %s  %s\n' "$note" "$(human_size "$kb")" "$wt"
        else
            printf '  Worktree: %s, incomplete size  %s\n' "$note" "$wt"
        fi
    done < "$scratch/worktrees"
}

printf '\nGit inventory (read-only; candidates are not deletion decisions):\n'
seen=()
if [[ -f "$scratch/repos" ]]; then
    while IFS= read -r -d '' repo; do
        if ! common=$(repo_git rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
            printf 'Cannot resolve Git directory: %s\n' "$repo" >&2
            rc=1
            continue
        fi
        duplicate=false
        for item in "${seen[@]}"; do if [[ "$item" == "$common" ]]; then duplicate=true; break; fi; done
        if $duplicate; then continue; fi
        seen+=("$common")
        printf 'Repository: %s\n' "${common%/.git}"
        report_branches || rc=1
        report_worktrees || rc=1
    done < "$scratch/repos"
fi
exit "$rc"
