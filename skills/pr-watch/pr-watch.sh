#!/bin/bash
# Waits for unhandled changes on one GitHub pull request. Never writes to GitHub.
# Each change has a stable key. Handled keys go in an append-only file for the PR,
# so a change is reported until someone acknowledges it.
set -euo pipefail

state=${PR_WATCH_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/pr-watch}
usage() {
  cat >&2 <<'EOF'
pr-watch.sh wait [--only LIST] [--interval S] [--settle S] [--max-wait S] PR
    Block until something unhandled changes, then print one JSON report.
    LIST is comma-separated: comments, failures, passes, conflicts, commits, base.
    The default is all of them. A merge or close is always reported.
pr-watch.sh ack BATCH
    Mark every change in that report as handled.
pr-watch.sh mine PR KEY...
    Ignore our own activity: commit:FULL_SHA, thread:ID (a thread reply),
    comment:ID (a general comment) or review:ID.
PR is owner/repo#N or a GitHub pull request URL.
EOF
  exit 2
}
die() { echo "pr-watch: $*" >&2; exit 3; }

# shellcheck disable=SC2016 # GraphQL variables, not shell ones
query='query($o:String!,$r:String!,$n:Int!){viewer{login} repository(owner:$o,name:$r){pullRequest(number:$n){
  url title state closedAt isDraft mergeable headRefOid headRefName baseRefName
  reviews(last:100){totalCount nodes{databaseId url state body lastEditedAt author{login} commit{oid}}}
  comments(last:100){totalCount nodes{databaseId url body lastEditedAt author{login}}}
  reviewThreads(last:100){totalCount nodes{isResolved path line first:comments(first:1){nodes{databaseId}}
    comments(last:30){nodes{databaseId url body lastEditedAt author{login}}}}}
  commits(last:1){nodes{commit{messageHeadline statusCheckRollup{contexts(first:100){totalCount nodes{__typename
    ... on CheckRun{databaseId name status conclusion detailsUrl}
    ... on StatusContext{id context state targetUrl}}}}}}}
}}}'

# The PR as {pr, open, checks, warnings, events}. `old` marks an event that is history
# when it is already there the first time we look at the PR.
# shellcheck disable=SC2016 # jq variables, not shell ones
to_events='
def key($t): "\($t):\(.databaseId)" + (if .lastEditedAt then "@\(.lastEditedAt)" else "" end);
def failed: IN("FAILURE","ERROR","TIMED_OUT","CANCELLED","ACTION_REQUIRED","STARTUP_FAILURE");
.data.viewer.login as $me | .data.repository.pullRequest | . as $p
| [.commits.nodes[].commit.statusCheckRollup.contexts.nodes[]?
   | if .__typename == "CheckRun"
     then {id: .databaseId, name, url: .detailsUrl, done: (.status == "COMPLETED"), result: .conclusion}
     else {id, name: .context, url: .targetUrl, done: (.state | IN("PENDING","EXPECTED") | not), result: .state} end] as $checks
| {pr: $pr, title, url, head: .headRefOid, branch: .headRefName, base: .baseRefName, state, draft: .isDraft,
   mergeable, open: (.state == "OPEN"),
   checks: {passed: ([$checks[] | select(.done and (.result | failed | not))] | length),
     failed: ([$checks[] | select(.done and (.result | failed))] | length), running: ([$checks[] | select(.done | not)] | length)},
   warnings: [
     (if .reviews.totalCount > 100 then "Only the last 100 reviews were read." else empty end),
     (if .comments.totalCount > 100 then "Only the last 100 general comments were read." else empty end),
     (if .reviewThreads.totalCount > 100 then "Only the last 100 review threads were read." else empty end),
     (if any(.commits.nodes[].commit.statusCheckRollup; (.contexts.totalCount // 0) > 100) then "Only the first 100 checks were read." else empty end)],
   events: [
     {key: "commit:\(.headRefOid)", type: "new_commit", sha: .headRefOid, title: .commits.nodes[0].commit.messageHeadline, old: true},
     {key: "base:\(.baseRefName)", type: "base_branch", base: .baseRefName, old: true},
     (if .state != "OPEN" then {key: "state:\(.state):\(.closedAt)", type: (.state | ascii_downcase), old: false} else empty end),
     (if .mergeable == "CONFLICTING" then {key: "conflict:\(.headRefOid)", type: "merge_conflict", base: .baseRefName, old: false} else empty end),
     ($checks[] | select(.done and (.result | failed))
      | {key: "check:\(.id):\(.result)", type: "check_failed", name, result, url, old: false}),
     (if ($checks | length) > 0 and all($checks[]; .done and (.result | failed | not))
      then {key: "checks:\($p.headRefOid):\($checks | length)", type: "checks_passed", names: [$checks[].name], old: true} else empty end),
     (.reviews.nodes[] | select((.body // "") != "" or .state != "COMMENTED")
      | {key: key("review"), type: "review", id: .databaseId, author: .author.login, state, url, body,
         old: (.author.login == $me or .commit.oid != $p.headRefOid)}),
     (.comments.nodes[]
      | {key: key("comment"), type: "comment", id: .databaseId, author: .author.login, url, body, old: true}),
     (.reviewThreads.nodes[] | . as $t | .comments.nodes[-1].databaseId as $last | .comments.nodes[]
      | {key: key("thread"), type: "thread_comment", id: .databaseId, reply_to: $t.first.nodes[0].databaseId,
         path: $t.path, line: $t.line, resolved: $t.isResolved, author: .author.login, url, body,
         old: ($t.isResolved or .databaseId != $last or .author.login == $me)})
   ]}'

# The --only group of an event. Merged and closed have none, so they always pass.
# shellcheck disable=SC2016
groups='{review: "comments", comment: "comments", thread_comment: "comments", check_failed: "failures",
  checks_passed: "passes", merge_conflict: "conflicts", new_commit: "commits", base_branch: "base"}'

set_pr() { # sets owner, repo, number, pr, seen
  [[ $1 =~ ^(https://github\.com/)?([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)(#|/pull/)([0-9]+)([/?#].*)?$ ]] ||
    die "expected owner/repo#N or a pull request URL, got: $1"
  owner=${BASH_REMATCH[2]} repo=${BASH_REMATCH[3]} number=${BASH_REMATCH[5]}
  pr=$owner/$repo#$number
  seen=$state/$owner/$repo/$number.seen
  mkdir -p "$(dirname "$seen")"
}

# Read the PR once and write its unhandled changes to $tmp/report.
scan() {
  gh api graphql -f query="$query" -f o="$owner" -f r="$repo" -F n="$number" > "$tmp/raw" 2> "$tmp/error" || return 1
  jq -ce --arg pr "$pr" "$to_events" "$tmp/raw" > "$tmp/pr" 2> "$tmp/error" || return 1
  if ! grep -qx init "$seen" 2>/dev/null; then
    { jq -r '.events[] | select(.old) | .key' "$tmp/pr"; echo init; } >> "$seen"
    # Kept for this run, because the scan after the settle time is no longer the first.
    jq -c '{first_look: {skipped_comments: ([.events[] | select(.old and (.type | IN("review","comment","thread_comment")))] | length)}}' \
      "$tmp/pr" > "$tmp/look"
  fi
  jq --rawfile seen "$seen" --slurpfile look "$tmp/look" --arg only "$only" "$groups"' as $group
    | ($seen | split("\n") | map({(.): true}) | add) as $s | ($only | split(",")) as $only
    | .events |= map(select($s[.key] | not) | select($group[.type] as $g | $g == null or any($only[]; . == $g)) | del(.old))
    | {status: (if (.events | length) > 0 then "changed" elif .open then "idle" else "closed" end)} + . + ($look[0] // {})' \
    "$tmp/pr" > "$tmp/report"
}
status() { jq -r .status "$tmp/report"; }

# shellcheck disable=SC2329 # called by the exit trap
finish() { rm -rf "$tmp"; [ -z "$lock" ] || rm -f "$lock"; }

# One watcher per PR. A lock left by a killed watcher is replaced.
take_lock() {
  local file=${seen%.seen}.lock pid
  if ! (set -C; echo $$ > "$file") 2>/dev/null; then
    pid=$(cat "$file" 2>/dev/null || true)
    if [[ $pid =~ ^[0-9]+$ ]] && ps -o command= -p "$pid" 2>/dev/null | grep -q pr-watch; then
      echo "pr-watch: $pr is already being watched (pid $pid)" >&2
      exit 4
    fi
    echo $$ > "$file"
  fi
  lock=$file
}

wait_for_change() {
  local interval=60 settle=60 max=14400 failures=0 first=1 batch name target='' all=comments,failures,passes,conflicts,commits,base
  only=$all
  while [ $# -gt 0 ]; do
    case $1 in
      --only)
        only=${2:-}
        [ -n "$only" ] || usage
        for name in ${only//,/ }; do [[ ,$all, == *",$name,"* ]] || die "unknown --only value: $name"; done ;;
      --interval|--settle|--max-wait)
        [[ ${2:-} =~ ^[0-9]+$ ]] || usage
        case $1 in --interval) interval=$2 ;; --settle) settle=$2 ;; *) max=$2 ;; esac ;;
      -*) usage ;;
      *)
        [ -z "$target" ] || usage
        target=$1; shift; continue ;;
    esac
    shift 2
  done
  [ -n "$target" ] || usage
  set_pr "$target"
  lock=''; tmp=$(mktemp -d); trap finish EXIT; trap 'exit 143' TERM INT HUP
  : > "$tmp/look"
  take_lock
  while :; do
    if scan; then
      failures=0
      if [ "$(status)" = changed ]; then
        # Let the rest of a review arrive, and let the caller record its own replies.
        sleep "$settle"
        cp "$tmp/report" "$tmp/before"
        scan || cp "$tmp/before" "$tmp/report"
      fi
      [ "$(status)" = idle ] || break
    else
      failures=$((failures + 1))
      # A failure on the first read is usually a wrong PR or a missing login.
      if [ -n "$first" ] || [ "$failures" -ge 5 ]; then die "cannot read GitHub: $(head -c 500 "$tmp/error")"; fi
    fi
    first=''
    if [ "$SECONDS" -ge "$max" ]; then jq '.status = "timeout"' "$tmp/report"; return; fi
    sleep "$interval"
  done
  if [ "$(status)" = changed ]; then
    # The name depends only on the content, so an unhandled report keeps its name.
    batch=$(jq -c '[.pr, .events[].key]' "$tmp/report" | git hash-object --stdin | cut -c1-12)
    mkdir -p "$state/batches"
    jq --arg batch "$batch" --arg file "$state/batches/$batch.json" '{batch: $batch, file: $file} + .' "$tmp/report" > "$tmp/out"
    mv "$tmp/out" "$state/batches/$batch.json"
    cat "$state/batches/$batch.json"
  else
    cat "$tmp/report"
  fi
}

ack() {
  [[ $# -eq 1 && $1 =~ ^[0-9a-f]{12}$ ]] || usage
  local file=$state/batches/$1.json
  [ -f "$file" ] || die "no such report: $1"
  set_pr "$(jq -r .pr "$file")"
  jq -r '.events[].key' "$file" >> "$seen"
  rm -f "$file"
}

mine() {
  [ $# -ge 2 ] || usage
  set_pr "$1"; shift
  local key
  for key in "$@"; do
    [[ $key =~ ^(commit:[0-9a-f]{40}|(thread|comment|review):[0-9]+)$ ]] || die "bad key: $key"
  done
  printf '%s\n' "$@" >> "$seen"
}

command=${1:-}; [ $# -eq 0 ] || shift
# Bash reads a script as it runs. Exit inside this block, which is read in full
# first, so that an update to this file cannot break a watcher that is waiting.
{
  case $command in
    wait) wait_for_change "$@" ;;
    ack) ack "$@" ;;
    mine) mine "$@" ;;
    *) usage ;;
  esac
  exit
}
