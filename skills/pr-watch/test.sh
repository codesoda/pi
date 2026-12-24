#!/bin/bash
# Runs pr-watch.sh against a fake gh. No network.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
export PR_WATCH_STATE=$t/state FAKE=$t PATH=$t/bin:$PATH
mkdir "$t/bin"
cat > "$t/bin/gh" <<'EOF'
#!/bin/bash
[ ! -e "$FAKE/fail" ] || { echo "HTTP 401" >&2; exit 1; }
cat "$FAKE/pr.json"
[ ! -e "$FAKE/fail-next" ] || mv "$FAKE/fail-next" "$FAKE/fail"
[ ! -e "$FAKE/next.json" ] || mv "$FAKE/next.json" "$FAKE/pr.json"
EOF
chmod +x "$t/bin/gh"
sha() { printf "%040d" "$1"; }
pr='o/r#1'
watch() { "$here/pr-watch.sh" "$@"; }
look() { watch wait --interval 0 --settle 0 --max-wait 0 "$@" "$pr"; }
edit() { jq "$1" "$t/pr.json" > "$t/new" && mv "$t/new" "$t/pr.json"; }
P=.data.repository.pullRequest
count=0
is() { # name, expected, actual
  count=$((count + 1))
  [ "$2" = "$3" ] || { printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3"; exit 1; }
}
keys() { jq -r '[.events[].key] | join(" ")'; }
handle() { watch ack "$(jq -r .batch)"; }

jq -n --arg head "$(sha 1)" '
def c($id; $who; $body): {databaseId: $id, url: "u\($id)", body: $body, lastEditedAt: null, author: {login: $who}};
def th($resolved; $cs): {isResolved: $resolved, path: "a.rs", line: 3, first: {nodes: [$cs[0]]}, comments: {nodes: $cs}};
{data: {viewer: {login: "me"}, repository: {pullRequest: {
  url: "u", title: "T", state: "OPEN", closedAt: null, isDraft: false, mergeable: "MERGEABLE", headRefOid: $head,
  headRefName: "b", baseRefName: "main",
  reviews: {totalCount: 2, nodes: [
    (c(1; "bot"; "summary of this head") + {state: "COMMENTED", commit: {oid: $head}}),
    (c(2; "me"; "") + {state: "COMMENTED", commit: {oid: $head}})]},
  comments: {totalCount: 1, nodes: [c(3; "bot"; "old general")]},
  reviewThreads: {totalCount: 4, nodes: [
    th(false; [c(10; "bot"; "answered"), c(11; "me"; "fixed")]),
    th(false; [c(12; "bot"; "asked"), c(13; "me"; "fixed"), c(14; "bot"; "not fixed")]),
    th(false; [c(15; "bot"; "unanswered")]),
    th(true; [c(16; "bot"; "resolved")])]},
  commits: {nodes: [{commit: {messageHeadline: "m", statusCheckRollup: {contexts: {totalCount: 1, nodes: [
    {__typename: "CheckRun", databaseId: 50, name: "ci", status: "COMPLETED", conclusion: "SUCCESS", detailsUrl: "d"}]}}}}]}
}}}}' > "$t/pr.json"

out=$(look)
is 'first look keeps open feedback, including a follow-up after our reply' 'review:1 thread:14 thread:15' "$(keys <<<"$out")"
is 'first look counts what it skipped' 6 "$(jq '.first_look.skipped_comments' <<<"$out")"
is 'a reply targets the first comment in the thread' 12 "$(jq '.events[] | select(.id == 14).reply_to' <<<"$out")"
is 'the saved report is what was printed' "$out" "$(cat "$(jq -r .file <<<"$out")")"
again=$(look)
is 'unhandled changes are reported again' 'review:1 thread:14 thread:15' "$(keys <<<"$again")"
is 'an unchanged report keeps its name' "$(jq -r .batch <<<"$out")" "$(jq -r .batch <<<"$again")"
handle <<<"$again"
is 'handled changes stay quiet' timeout "$(look | jq -r .status)"

edit "$P.reviewThreads.nodes[0].comments.nodes += [{databaseId: 17, url: \"u\", body: \"mine\", lastEditedAt: null, author: {login: \"me\"}}] | $P.headRefOid = \"$(sha 2)\""
watch mine "$pr" thread:17 "commit:$(sha 2)" "checks:x" 2>/dev/null && is 'bad keys are refused' refused accepted
is 'a refused call records nothing' "commit:$(sha 2) checks:$(sha 2):50 thread:17" "$(look | keys)"
watch mine "$pr" thread:17 "commit:$(sha 2)"
out=$(look)
is 'our own commit and reply are ignored' "checks:$(sha 2):50" "$(keys <<<"$out")"
handle <<<"$out"

edit "$P.comments.nodes += [{databaseId: 18, url: \"u\", body: \"from the user\", lastEditedAt: null, author: {login: \"me\"}}]"
out=$(look)
is 'a comment from the shared account still counts' comment:18 "$(keys <<<"$out")"
handle <<<"$out"
edit "$P.comments.nodes[-1].lastEditedAt = \"T2\""
out=$(look); is 'an edit is a change' comment:18@T2 "$(keys <<<"$out")"; handle <<<"$out"

edit "$P.comments.nodes += [{databaseId: 21, url: \"u\", body: \"x\", lastEditedAt: null, author: {login: \"bot\"}}]"
is 'changes outside --only are quiet' timeout "$(look --only failures,conflicts | jq -r .status)"
out=$(look --only comments)
is 'and are kept for a later run' comment:21 "$(keys <<<"$out")"
handle <<<"$out"
is 'options may follow the PR' timeout "$(watch wait "$pr" --only failures --interval 0 --settle 0 --max-wait 0 | jq -r .status)"
code=0; watch wait "$pr" 'o/r#2' 2>/dev/null || code=$?
is 'two PRs are refused' 2 "$code"
is 'spaces in --only are ignored' timeout "$(look --only 'comments, failures' | jq -r .status)"
code=0; look --only , 2>/dev/null || code=$?
is 'an empty --only list is refused' 3 "$code"
code=0; watch mine '../..#1' thread:1 2>/dev/null || code=$?
is 'a path is not a repository' 3 "$code"
is 'letter case does not matter' o/r#1 "$(watch wait --interval 0 --settle 0 --max-wait 0 O/R#1 | jq -r .pr)"
code=0; look --only typo 2>/dev/null || code=$?
is 'an unknown --only value is refused' 3 "$code"
is 'a URL names the same PR' timeout "$(watch wait --interval 0 --settle 0 --max-wait 0 https://github.com/o/r/pull/1#discussion_r5 | jq -r .status)"

"$here/pr-watch.sh" wait --interval 30 --settle 0 "$pr" > /dev/null & pid=$!
for _ in $(seq 50); do [ -s "$t/state/o/r/1.lock" ] && break; sleep 0.1; done
code=0; look 2>/dev/null || code=$?
is 'a second watcher on the PR is refused' 4 "$code"
start=$SECONDS; kill "$pid"; wait "$pid" 2>/dev/null || true
is 'a stopped watcher ends at once' yes "$([ $((SECONDS - start)) -le 5 ] && echo yes)"
is 'a stopped watcher removes its lock' gone "$([ -e "$t/state/o/r/1.lock" ] || echo gone)"
echo 999999 > "$t/state/o/r/1.lock"
is 'a stale lock is replaced' timeout "$(look | jq -r .status)"
echo 999999 > "$t/state/o/r/1.lock"; pids=()
for i in 1 2 3 4 5 6; do "$here/pr-watch.sh" wait --interval 30 --settle 0 "$pr" > /dev/null 2>&1 & pids+=($!); done
sleep 2; live=0; for i in "${pids[@]}"; do ! kill -0 "$i" 2>/dev/null || live=$((live + 1)); done
is 'only one of many watchers takes a stale lock' 1 "$live"
kill "${pids[@]}" 2>/dev/null || true; wait 2>/dev/null || true
is 'only state files are left' '1.last 1.seen' "$(cd "$t/state/o/r" && echo *)"

C="$P.commits.nodes[0].commit.statusCheckRollup.contexts.nodes[0]"
edit "$C.status = \"IN_PROGRESS\" | $C.conclusion = null"
is 'a running check is quiet' timeout "$(look | jq -r .status)"
edit "$C.status = \"COMPLETED\" | $C.conclusion = \"FAILURE\" | $P.mergeable = \"CONFLICTING\""
out=$(look); is 'a failure and a conflict are changes' "conflict:main:$(sha 2):1 check:50:FAILURE" "$(keys <<<"$out")"; handle <<<"$out"

N="$P.commits.nodes[0].commit.statusCheckRollup.contexts"
run() { echo "{databaseId: $1, workflowRun: {event: \"$2\", workflow: {databaseId: 7}}}"; }
edit "$N.nodes[0].checkSuite = $(run 1 pull_request)"
edit "$N.nodes += [$N.nodes[0] | .databaseId = 51 | .conclusion = \"SUCCESS\" | .checkSuite = $(run 2 pull_request)]"
out=$(look); is 'a second pass on one commit is a change, without the superseded run' "checks:$(sha 2):51" "$(keys <<<"$out")"
is 'counts skip the superseded run' '{"passed":1,"neutral":0,"failed":0,"running":0}' "$(jq -c .checks <<<"$out")"
handle <<<"$out"
cp "$t/pr.json" "$t/saved"
for other in "$(run 2 pull_request)" "$(run 3 push)" null; do
  edit "$N.nodes += [$N.nodes[1] | .databaseId = 60 | .conclusion = \"FAILURE\" | .checkSuite = $other]"
  is 'a separate check with the same name still counts' check:60:FAILURE "$(look | keys)"
  cp "$t/saved" "$t/pr.json"
done
edit "$N.nodes[0].checkSuite = null | $N.nodes[1].checkSuite = null"
is 'without a workflow, both checks count' '{"passed":1,"neutral":0,"failed":1,"running":0}' "$(look | jq -c .checks)"
cp "$t/saved" "$t/pr.json"
edit "$N.nodes[1].conclusion = \"NEUTRAL\" | $N.nodes[1].databaseId = 53 | $N.nodes[1].title = \"Did not finish\""
is 'a neutral check is not a pass' 'check_neutral checks_finished' "$(look | jq -r '[.events[].type] | join(" ")')"
is 'and says why' 'Did not finish' "$(look --only failures | jq -r '.events[0].title')"
edit "$N.nodes += [$N.nodes[1] | .databaseId = 61 | .name = \"slow\" | .status = \"IN_PROGRESS\" | .conclusion = null]"
is 'a neutral check does not wait for others' "neutral:$(sha 2):7-pull_request:ci:Did not finish" "$(look | keys)"
edit "$N.nodes[2].status = \"COMPLETED\" | $N.nodes[2].conclusion = \"FAILURE\""
is 'and is not hidden by a failure' "check:61:FAILURE neutral:$(sha 2):7-pull_request:ci:Did not finish" "$(look | keys)"
edit "del($N.nodes[2])"
is 'and has its own count' '{"passed":0,"neutral":1,"failed":0,"running":0}' "$(look | jq -c .checks)"
cp "$t/state/o/r/1.seen" "$t/seen"; look | handle
edit "$N.nodes[1].databaseId = 54"
is 'a retry with the same outcome is quiet' timeout "$(look | jq -r .status)"
cp "$t/pr.json" "$t/retried"
edit "$N.nodes += [$N.nodes[1] | .databaseId = 62 | .checkSuite.workflowRun.workflow.databaseId = 8]"
is 'the same outcome from another workflow is a change' "neutral:$(sha 2):8-pull_request:ci:Did not finish" "$(look | keys)"
cp "$t/retried" "$t/pr.json"
edit "$N.nodes += [$N.nodes[1] | .databaseId = 63 | .checkSuite = {databaseId: 90, workflowRun: null}]"
out=$(look); is 'and from another app' "neutral:$(sha 2):90:ci:Did not finish" "$(keys <<<"$out")"; handle <<<"$out"
edit "$N.nodes[2].databaseId = 64"
is 'a retry by that app is quiet' timeout "$(look | jq -r .status)"
cp "$t/retried" "$t/pr.json"
edit "$N.nodes[1].databaseId = 55 | $N.nodes[1].conclusion = \"SUCCESS\""
is 'a retry that passes is a change' "checks:$(sha 2):55" "$(look | keys)"
cp "$t/seen" "$t/state/o/r/1.seen"
cp "$t/saved" "$t/pr.json"
edit "$N.nodes += [$N.nodes[1] | .databaseId = 52 | .checkSuite = $(run 4 pull_request)]"
edit "$N.totalCount = 101"
is 'a pass is not claimed when checks are unread' timeout "$(look | jq -r .status)"
edit "$N.totalCount = 1 | $N.nodes[2].conclusion = \"STALE\""
out=$(look); is 'a stale check is not a pass' "check:52:STALE" "$(keys <<<"$out")"; handle <<<"$out"

edit "$P.mergeable = \"UNKNOWN\""
is 'a handled conflict stays quiet while GitHub recalculates' timeout "$(look | jq -r .status)"
cp "$t/pr.json" "$t/saved"; cp "$t/state/o/r/1.last" "$t/last"
edit "$P.headRefOid = \"$(sha 3)\""
is 'an old conflict is not carried to a new commit' "commit:$(sha 3)" "$(look --only conflicts,commits | keys)"
cp "$t/last" "$t/state/o/r/1.last"; cp "$t/saved" "$t/pr.json"
edit "$P.baseRefName = \"dev\""
is 'or to a new base' base:dev:1 "$(look --only conflicts,base | keys)"
cp "$t/last" "$t/state/o/r/1.last"; cp "$t/saved" "$t/pr.json"
edit "$P.mergeable = \"MERGEABLE\""; look > /dev/null
edit "$P.mergeable = \"CONFLICTING\""
out=$(look); is 'a conflict that returns is a change' "conflict:main:$(sha 2):2" "$(keys <<<"$out")"; handle <<<"$out"
edit "$P.mergeable = \"MERGEABLE\" | $P.baseRefName = \"dev\""
out=$(look); is 'a new base is a change' base:dev:1 "$(keys <<<"$out")"; handle <<<"$out"
edit "$P.baseRefName = \"main\""
out=$(look); is 'a base that returns is a change' base:main:2 "$(keys <<<"$out")"; handle <<<"$out"

edit "$P.reviews.nodes += [$P.reviews.nodes[0] | .databaseId = 30 | .state = \"PENDING\"] |
  $P.reviewThreads.nodes[2].comments.nodes += [$P.reviewThreads.nodes[2].comments.nodes[0] | .databaseId = 31 | .state = \"PENDING\"]"
is 'a draft review is quiet' timeout "$(look | jq -r .status)"
edit "($P.reviews.nodes[] | select(.databaseId == 30)).state = \"COMMENTED\" |
  ($P.reviewThreads.nodes[2].comments.nodes[] | select(.databaseId == 31)).state = \"SUBMITTED\""
out=$(look); is 'a submitted review is a change' 'review:30 thread:31' "$(keys <<<"$out")"; handle <<<"$out"

edit "$P.comments.nodes += [{databaseId: 19, url: \"u\", body: \"one\", lastEditedAt: null, author: {login: \"bot\"}}]"
jq "$P.comments.nodes += [{databaseId: 20, url: \"u\", body: \"two\", lastEditedAt: null, author: {login: \"bot\"}}]" "$t/pr.json" > "$t/next.json"
out=$(look); is 'changes that arrive together are one report' 'comment:19 comment:20' "$(keys <<<"$out")"; handle <<<"$out"

edit "$P.reviewThreads.totalCount = 101 | $P.state = \"MERGED\" | $P.closedAt = \"T3\""
out=$(look --only failures)
is 'a merge is a change, whatever --only says' state:MERGED:T3 "$(keys <<<"$out")"
is 'unread threads are flagged' 'Only the last 100 review threads were read.' "$(jq -r '.warnings[0]' <<<"$out")"
handle <<<"$out"
is 'nothing left to watch' closed "$(look | jq -r .status)"

touch "$t/fail-next"; edit "$P.state = \"OPEN\""
code=0; err=$(watch wait --interval 1 --settle 0 --max-wait 1 "$pr" 2>&1) || code=$?
is 'a timeout after failed reads is an error' '3 pr-watch: cannot read GitHub: HTTP 401' "$code $err"
code=0; err=$(look 2>&1) || code=$?
is 'a failed first read stops at once' '3 pr-watch: cannot read GitHub: HTTP 401' "$code $err"
echo "ok, $count checks"
