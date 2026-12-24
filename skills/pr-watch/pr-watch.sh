#!/bin/bash
# Waits for unhandled changes on one GitHub pull request. Never writes to GitHub.
# Each change has a stable key. Handled keys go in an append-only file for the PR,
# so a change is reported until someone acknowledges it or it is undone on GitHub.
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
    comments(last:30){nodes{state databaseId url body lastEditedAt author{login}}}}}
  commits(last:1){nodes{commit{messageHeadline statusCheckRollup{contexts(first:100){totalCount nodes{__typename
    ... on CheckRun{databaseId name status conclusion title summary completedAt detailsUrl checkSuite{databaseId workflowRun{event workflow{databaseId}}}}
    ... on StatusContext{id context state targetUrl}}}}}}}
}}}'

# The PR as {pr, open, checks, warnings, events}. `old` marks an event that is history
# when it is already there the first time we look at the PR.
# shellcheck disable=SC2016 # jq variables, not shell ones
to_events='
def key($t): "\($t):\(.databaseId)" + (if .lastEditedAt then "@\(.lastEditedAt)" else "" end);
def failed: IN("SUCCESS","NEUTRAL","SKIPPED") | not;
def nth($n): if $n > 0 then ":\($n)" else "" end;
.data.viewer.login as $me | .data.repository.pullRequest | . as $p
# GitHub keeps superseded runs. Drop a check only if a newer run of the same workflow
# and event has it too. Other checks that share a name are separate, so keep them all.
| [.commits.nodes[].commit.statusCheckRollup.contexts.nodes[]?] as $all
| [$all[] | . as $c
   | select(any($all[]; $c.checkSuite.workflowRun != null and .name == $c.name
       and .checkSuite.workflowRun == $c.checkSuite.workflowRun and .checkSuite.databaseId > $c.checkSuite.databaseId) | not)
   | if .__typename == "CheckRun"
     then {id: "\(.databaseId)\(if .completedAt then "@\(.completedAt)" else "" end)", name, title, summary, url: .detailsUrl,
       source: (.checkSuite | if .workflowRun then "\(.workflowRun.workflow.databaseId)-\(.workflowRun.event)" else "\(.databaseId)" end), done: (.status == "COMPLETED"), result: .conclusion}
     else {id, name: .context, url: .targetUrl, done: (.state | IN("PENDING","EXPECTED") | not), result: .state} end] as $checks
| any(.commits.nodes[].commit.statusCheckRollup; (.contexts.totalCount // 0) > 100) as $unread
# Base and conflict can return to an earlier value, so number each change of them.
| ($last[0] // {}) as $was
| {head: .headRefOid, base: .baseRefName, base_n: (($was.base_n // 0) + (if ($was.base // .baseRefName) != .baseRefName then 1 else 0 end)),
   conflict: (if .mergeable == "UNKNOWN" then $was.conflict == true and $was.head == .headRefOid and $was.base == .baseRefName else .mergeable == "CONFLICTING" end)}
| .conflict_n = (($was.conflict_n // 0) + (if .conflict and $was.conflict == false then 1 else 0 end)) | . as $now | $p
| {pr: $pr, title, url, head: .headRefOid, branch: .headRefName, base: .baseRefName, state, draft: .isDraft,
   mergeable, open: (.state == "OPEN"), last: $now,
   checks: {passed: ([$checks[] | select(.done and (.result | IN("SUCCESS","SKIPPED")))] | length),
     neutral: ([$checks[] | select(.result == "NEUTRAL")] | length),
     failed: ([$checks[] | select(.done and (.result | failed))] | length), running: ([$checks[] | select(.done | not)] | length)},
   warnings: [
     (if .reviews.totalCount > 100 then "Only the last 100 reviews were read." else empty end),
     (if .comments.totalCount > 100 then "Only the last 100 general comments were read." else empty end),
     (if .reviewThreads.totalCount > 100 then "Only the last 100 review threads were read." else empty end),
     (if $unread then "Only the first 100 checks were read, so a pass is not reported." else empty end)],
   events: [
     {key: "commit:\(.headRefOid)", type: "new_commit", sha: .headRefOid, title: .commits.nodes[0].commit.messageHeadline, old: true},
     {key: "base:\(.baseRefName)\(nth($now.base_n))", type: "base_branch", base: .baseRefName, old: true},
     (if .state != "OPEN" then {key: "state:\(.state):\(.closedAt)", type: (.state | ascii_downcase), old: false} else empty end),
     (if $now.conflict then {key: "conflict:\(.baseRefName):\(.headRefOid)\(nth($now.conflict_n))", type: "merge_conflict", base: .baseRefName, old: false} else empty end),
     ($checks[] | select(.done and (.result | failed))
      | {key: "check:\(.id):\(.result)", type: "check_failed", name, result, url, old: false}),
     # Neutral can mean that a check gave up, so it is not a pass. Bots retry, so
     # report each outcome once per commit and do not wait for the other checks. A retry
     # has the same source: the workflow and event, or the check suite of another app.
     ($checks[] | select(.result == "NEUTRAL")
      | {key: "neutral:\($p.headRefOid):\(.source):\(.name):\(.title)" | gsub("\\s+"; " "), type: "check_neutral", name, title, summary, url, old: false}),
     (if ($unread | not) and ($checks | length) > 0 and all($checks[]; .done and (.result | failed | not))
      then [$checks[] | select(.result == "NEUTRAL").name] as $neutral
        | {key: "checks:\($p.headRefOid):\([$checks[] | select(.result != "NEUTRAL").id] | sort | join(","))", names: [$checks[].name], old: true}
        | if $neutral == [] then .type = "checks_passed" else .key += ":neutral" | .type = "checks_finished" | .neutral = $neutral end
      else empty end),
     (.reviews.nodes[] | select(.state != "PENDING") | select((.body // "") != "" or .state != "COMMENTED")
      | {key: key("review"), type: "review", id: .databaseId, author: .author.login, state, url, body,
         old: (.author.login == $me or .commit.oid != $p.headRefOid)}),
     (.comments.nodes[]
      | {key: key("comment"), type: "comment", id: .databaseId, author: .author.login, url, body, old: true}),
     (.reviewThreads.nodes[] | .comments.nodes |= map(select(.state != "PENDING")) | . as $t | .comments.nodes[-1].databaseId as $last | .comments.nodes[]
      | {key: key("thread"), type: "thread_comment", id: .databaseId, reply_to: $t.first.nodes[0].databaseId,
         path: $t.path, line: $t.line, resolved: $t.isResolved, author: .author.login, url, body,
         old: ($t.isResolved or .databaseId != $last or .author.login == $me)})
   ]}'

# The --only group of an event. Merged and closed have none, so they always pass.
# shellcheck disable=SC2016
groups='{review: "comments", comment: "comments", thread_comment: "comments", check_failed: "failures",
  check_neutral: "failures",
  checks_passed: "passes", checks_finished: "passes", merge_conflict: "conflicts", new_commit: "commits", base_branch: "base"}'

set_pr() { # sets owner, repo, number, pr, seen
  [[ $1 =~ ^(https://github\.com/)?([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)(#|/pull/)([0-9]+)([/?#].*)?$ ]] ||
    die "expected owner/repo#N or a pull request URL, got: $1"
  number=${BASH_REMATCH[5]}
  # GitHub ignores case here, so use one spelling for the state files.
  owner=$(tr '[:upper:]' '[:lower:]' <<< "${BASH_REMATCH[2]}")
  repo=$(tr '[:upper:]' '[:lower:]' <<< "${BASH_REMATCH[3]}")
  case $owner/$repo in ./*|../*|*/.|*/..) die "not a repository: $1" ;; esac
  pr=$owner/$repo#$number
  seen=$state/$owner/$repo/$number.seen last=$state/$owner/$repo/$number.last
  mkdir -p "$(dirname "$seen")"
}

# Read the PR once and write its unhandled changes to $tmp/report.
scan() {
  gh api graphql -f query="$query" -f o="$owner" -f r="$repo" -F n="$number" > "$tmp/raw" 2> "$tmp/error" || return 1
  [ -e "$last" ] || : > "$last"
  jq -ce --arg pr "$pr" --slurpfile last "$last" "$to_events" "$tmp/raw" > "$tmp/pr" 2> "$tmp/error" || return 1
  jq -c .last "$tmp/pr" > "$last.new" && mv "$last.new" "$last"
  if ! grep -qx init "$seen" 2>/dev/null; then
    { jq -r '.events[] | select(.old) | .key' "$tmp/pr"; echo init; } >> "$seen"
    # Kept for this run, because the scan after the settle time is no longer the first.
    jq -c '{first_look: {skipped_comments: ([.events[] | select(.old and (.type | IN("review","comment","thread_comment")))] | length)}}' \
      "$tmp/pr" > "$tmp/look"
  fi
  jq --rawfile seen "$seen" --slurpfile look "$tmp/look" --arg only "$only" "$groups"' as $group
    | ($seen | split("\n") | map({(.): true}) | add) as $s | ($only | split(",")) as $only
    | .events |= map(select($s[.key] | not) | select($group[.type] as $g | $g == null or any($only[]; . == $g)) | del(.old)) | del(.last)
    | {status: (if (.events | length) > 0 then "changed" elif .open then "idle" else "closed" end)} + . + ($look[0] // {})' \
    "$tmp/pr" > "$tmp/report"
}
status() { jq -r .status "$tmp/report"; }

# shellcheck disable=SC2329 # called by the exit trap
finish() {
  [ -z "$sleeper" ] || kill "$sleeper" 2>/dev/null || true
  rm -rf "$tmp"
  [ "$(cat "$lock" 2>/dev/null)" != $$ ] || rm -f "$lock"
}
# Bash handles a signal during `wait`, but not until a foreground sleep ends.
pause() { sleep "$1" > /dev/null 2>&1 & sleeper=$!; wait "$sleeper"; sleeper=''; }

lock_owner() { # prints the PID if a live watcher holds the lock
  local pid
  pid=$(cat "$lock" 2>/dev/null) || return 0
  [[ $pid =~ ^[0-9]+$ ]] || return 0
  if ps -o command= -p "$pid" 2>/dev/null | grep -q pr-watch; then echo "$pid"; fi
}

# One watcher per PR. `ln` publishes a lock that already holds our PID, and the
# guard directory lets only one watcher at a time replace a lock left by a kill.
take_lock() {
  local guard=$lock.guard
  echo $$ > "$tmp/pid"
  cp "$tmp/pid" "$lock.$$"
  if ! ln "$lock.$$" "$lock" 2>/dev/null; then
    find "$guard" -maxdepth 0 -mmin +1 -exec rmdir {} + 2>/dev/null || true
    if [ -z "$(lock_owner)" ] && mkdir "$guard" 2>/dev/null; then
      if [ -z "$(lock_owner)" ]; then rm -f "$lock"; ln "$lock.$$" "$lock" 2>/dev/null || true; fi
      rmdir "$guard"
    fi
  fi
  rm -f "$lock.$$"
  if [ "$(cat "$lock" 2>/dev/null)" != $$ ]; then
    echo "pr-watch: $pr is already being watched (pid $(lock_owner))" >&2
    exit 4
  fi
}

wait_for_change() {
  local interval=60 settle=60 max=14400 failures=0 first=1 batch name target='' all=comments,failures,passes,conflicts,commits,base
  only=$all
  while [ $# -gt 0 ]; do
    case $1 in
      --only)
        only=${2:-}; only=${only//[[:space:]]/}
        [[ $only =~ ^[a-z]+(,[a-z]+)*$ ]] || die "bad --only list: ${2:-}"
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
  lock=${seen%.seen}.lock sleeper=''; tmp=$(mktemp -d); trap finish EXIT; trap 'exit 143' TERM INT HUP
  : > "$tmp/look"
  take_lock
  while :; do
    if scan; then
      failures=0
      if [ "$(status)" = changed ]; then
        # Let the rest of a review arrive, and let the caller record its own replies.
        pause "$settle"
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
    if [ "$SECONDS" -ge "$max" ]; then
      [ "$failures" -eq 0 ] || die "cannot read GitHub: $(head -c 500 "$tmp/error")"
      jq '.status = "timeout"' "$tmp/report"; return
    fi
    pause "$interval"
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
