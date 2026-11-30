#!/usr/bin/env bash
# Collect the user's GitHub activity within [SINCE, UNTIL) as a JSON object —
# the same schema collect-forgejo.sh emits, plus "source":"github".
#
# Auto-detected: uses the `gh` CLI when it is installed and holds a github.com
# token (`gh auth token`), otherwise a token from the env. The user login is resolved
# via `gh api user` or $GIT_TIMES_GITHUB_USER. Fail-soft: no auth / no user /
# network failure → {"enabled":false,reason,...} with zeroed counts.
# Tokens are read from env / gh and are NEVER printed.
#
# Offline-testable: set GIT_TIMES_GITHUB_FIXTURE=<file> to a raw events JSON
# array and the network is skipped — the parser runs against the fixture.
#
# Usage: collect-github.sh --since <epoch> [--until <epoch>]

set -uo pipefail
# shellcheck source=lib/gittimes-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/gittimes-lib.sh"

SINCE=0; UNTIL=$(date +%s)
while [ $# -gt 0 ]; do
    case "$1" in
        --since) gn_need_val "$1" $#; SINCE="${2:-0}"; shift 2 ;;
        --until) gn_need_val "$1" $#; UNTIL="${2:-$UNTIL}"; shift 2 ;;
        *)       shift ;;
    esac
done

disabled() { gn_collect_fail github "$1"; exit 0; }  # fail-soft payload, then give up

command -v jq >/dev/null 2>&1 || { printf '{"enabled":false,"source":"github","reason":"jq-missing","prs_merged":0,"issues_closed":0,"pushes":0,"prs_opened":0,"issues_opened":0,"events":[]}'; exit 0; }

USER_LOGIN="${GIT_TIMES_GITHUB_USER:-}"
TOKEN="${GIT_TIMES_GITHUB_TOKEN:-${GITHUB_TOKEN:-${GH_TOKEN:-}}}"
FIX="${GIT_TIMES_GITHUB_FIXTURE:-}"

# Every gh call runs under the $GIT_TIMES_CLI_TIMEOUT deadline (gn_timeout returns 124
# when it hit): one stalled connection must not wedge the collect. A call past the
# deadline reports the source as reason timeout, not no-auth or fetch-failed.
_gh() { gn_timeout "$GIT_TIMES_CLI_TIMEOUT" gh "$@"; }
fetch_failed() { [ "$1" -eq 124 ] && disabled "timeout"; disabled "fetch-failed"; }  # fetch_failed <rc>
TIMEOUT_MARK="${GN_US}timeout"
GH_RC=0

if [ -n "$FIX" ] && [ -f "$FIX" ]; then
    RAW="$(cat "$FIX")"
elif command -v gh >/dev/null 2>&1 \
     && { _gh auth token --hostname github.com >/dev/null 2>&1; GH_RC=$?; [ "$GH_RC" -eq 0 ]; }; then
    # gh CLI holds a github.com token. A local lookup for one account: gh auth status
    # probes every account over the network, so offline or with one broken secondary
    # account it failed and the source read as no-auth. The API calls below decide
    # whether the token and the network work: a failed call is fetch-failed. Resolve
    # the login if not pinned, then page the feed.
    [ -n "$USER_LOGIN" ] || USER_LOGIN="$(_gh api user --jq .login 2>/dev/null)" || fetch_failed "$?"
    [ -n "$USER_LOGIN" ] || disabled "no-user"
    # The page fetch runs inside gn_page_feed, in $( ), so it reports a deadline in-band:
    # it drops what the killed call printed and returns one line no JSON body can hold
    # (a raw US byte), which also ends the paging (not an array, so a short page).
    _page() {
        local body rc=0
        body="$(_gh api "/users/${USER_LOGIN}/events?per_page=100&page=$1" 2>/dev/null)" || rc=$?
        if [ "$rc" -eq 124 ]; then printf '%s' "$TIMEOUT_MARK"; return 0; fi
        printf '%s' "$body"; return "$rc"
    }
    RAW="$(gn_page_feed 3 100 _page)"
    # A later page past the deadline keeps the pages read before it, like any other
    # mid-paging failure; a first page past it leaves nothing, and that is a timeout.
    case "$RAW" in *"$TIMEOUT_MARK") RAW="${RAW%"$TIMEOUT_MARK"}"; [ -n "$RAW" ] || disabled "timeout" ;; esac
elif [ -n "$TOKEN" ] && [ -n "$USER_LOGIN" ]; then
    # No gh, but a token + login were provided: hit the REST API directly. The token-
    # bearing auth header goes into a mode-600 -K config file (not -H on argv, where ps
    # would expose it); removed on every exit path by the trap.
    command -v curl >/dev/null 2>&1 || disabled "curl-missing"
    # A signal exits (143) and the EXIT trap removes the file: a trap that only removed
    # it let the collector page on without credentials and print a payload.
    AUTHCF="$(mktemp "${TMPDIR:-/tmp}/gt-gh.XXXXXX")" || disabled "tmp-failed"
    trap 'rm -f "$AUTHCF"' EXIT
    trap 'exit 143' INT TERM HUP
    printf 'header = "Authorization: token %s"\n' "$TOKEN" > "$AUTHCF"
    _page() { curl -sS --max-time 5 -K "$AUTHCF" \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/users/${USER_LOGIN}/events?per_page=100&page=$1" 2>/dev/null; }
    RAW="$(gn_page_feed 3 100 _page)"
else
    [ "$GH_RC" -eq 124 ] && disabled "timeout"   # the gh token lookup itself stalled
    disabled "no-auth"
fi
[ -n "$RAW" ] || disabled "fetch-failed"

# GitHub timestamps are always UTC ("...Z"); the shared toepoch def parses that
# (and a trailing +/-offset, would the API ever change). Map types to shared counts.
printf '%s\n' "$RAW" | jq -s --argjson since "$SINCE" --argjson until "$UNTIL" "$(gn_toepoch_jq)$(gn_dark_jq)$(gn_wire_cap_jq)"'
    . as $pages
    # No array among the pages means every body was an API error object (HTTP 401/
    # 403/5xx; curl exits 0 on 4xx, so the error body flows through the slurp). Treat
    # the source as dark, not enabled-with-zero-activity. A genuinely empty feed is
    # [] (an array) and takes the else branch below with zero counts instead.
    | ($pages | map(select(type=="array")) | add) as $rows
    | if $rows == null then ($pages | gn_dark("github"))
    else
    # Objects beside real rows (an error body on a later page) are dropped here.
    $rows
    | map(. + {ts: (.created_at | (toepoch? // 0))})
    | map(select(.ts >= $since and .ts < $until))
    | unique_by(.id // "\(.type)|\(.created_at)|\(.repo.name // "")")
    | {
        enabled: true,
        source: "github",
        # Since the 2025-10-07 payload trim a merge arrives as action merged (the
        # pull_request object has no merged flag and no title); the older shape is
        # action closed with pull_request.merged. Count each PR (repo + number) once,
        # so a merge reported in both shapes never counts twice.
        prs_merged:    (map(select(.type=="PullRequestEvent"
                                   and (.payload.action=="merged"
                                        or (.payload.action=="closed" and .payload.pull_request.merged==true))))
                        | unique_by((.payload.pull_request.number // .payload.number) as $n
                                    | if $n == null then "event \(.id // .created_at)" else "\(.repo.name // "")#\($n)" end)
                        | length),
        issues_closed: (map(select(.type=="IssuesEvent" and .payload.action=="closed"))        | length),
        pushes:        (map(select(.type=="PushEvent"))                                         | length),
        prs_opened:    (map(select(.type=="PullRequestEvent" and .payload.action=="opened"))    | length),
        issues_opened: (map(select(.type=="IssuesEvent" and .payload.action=="opened"))         | length),
        events: (map({
            type: .type,
            kind: (if   .type=="PushEvent"        then "push"
                   elif .type=="PullRequestEvent" then "pr"
                   elif .type=="IssuesEvent"      then "issue"
                   else "other" end),
            repo: (.repo.name // "?"),
            ts:   .ts,
            title:(
              # Since 2025-10-07 the Events API PushEvent payload carries no commits (only
              # repository_id, push_id, ref, head, before), so title it from the ref and the
              # head sha: no extra API call. An older payload with commits keeps its message.
              (if   .type=="PushEvent"        then ((.payload.commits // [] | last | .message)
                    // ((if (.payload.ref | type) == "string" then .payload.ref else "" end) as $r
                        | (if (.payload.head | type) == "string" then .payload.head[0:7] else "" end) as $h
                        | (if ($r | startswith("refs/tags/")) then "pushed tag " + $r[10:]
                           elif $r != "" then "pushed to " + ($r | ltrimstr("refs/heads/"))
                           else "pushed" end)
                          + (if $h != "" then " · " + $h else "" end)))
               elif .type=="PullRequestEvent" then (.payload.pull_request.title
                    // ((.payload.pull_request.number // .payload.number) as $n
                        | if $n == null then "pull request" else "PR #\($n)" end))
               elif .type=="IssuesEvent"      then (.payload.issue.title // "issue")
               else .type end) | tostring | gsub("\n";" ") | .[0:60]),
            source:"github"
        }) | gn_wire_cap(12))
      }
    end
' 2>/dev/null || disabled "parse-failed"
