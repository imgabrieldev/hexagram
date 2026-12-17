#!/usr/bin/env bash
# PreToolUse(Bash) — refuse a git commit that carries AI attribution.
#
# This is a SAFETY NET, not the enforcement. It only fires when the commit goes
# through the Bash tool. A commit typed in a terminal, made from an IDE or made
# by any other tool bypasses it entirely. The real guard is the repo's
# .githooks/commit-msg, wired with `git config core.hooksPath .githooks`, which
# strips the trailer no matter who commits.
#
# It exists because a rule that is only written down is a rule that gets skipped.
#
# This file reads the hook's JSON and reports. no-ai-attribution.awk, beside it,
# finds the git commits in the command and reads only their messages.

set -uo pipefail
input=$(cat)

here=${BASH_SOURCE[0]%/*}
[ "$here" = "${BASH_SOURCE[0]}" ] && here=.

# One string field of the payload. jq when it is installed, python3 when it is
# not, so a machine without jq still runs the check. Fails when neither can.
field() {
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$input" | jq -r "$1 // empty"
  elif command -v python3 >/dev/null 2>&1; then
    printf '%s' "$input" | python3 -c '
import json, sys
value = json.loads(sys.stdin.buffer.read())
for key in sys.argv[1].strip(".").split("."):
    value = value.get(key) if isinstance(value, dict) else None
if isinstance(value, str):
    sys.stdout.buffer.write(value.encode("utf-8", "surrogatepass"))
' "$1"
  else
    return 127
  fi
}

# A gate that did not run fails. Exit 0 would let an attributed commit through
# with nothing said, because stderr from an exit-0 hook reaches no one. Exit 2
# blocks the call and shows Claude why, so it is spent only on a call that
# mentions a commit: anything else cannot be one, and goes through.
did_not_run() {
  case $input in
    *commit*)
      printf '%s\n' \
        "hexagram: the AI-attribution check did not run ($1)," \
        "so this call is blocked because it mentions a commit." \
        "Install jq or python3, or make the commit in a terminal, where" \
        ".githooks/commit-msg strips the trailer." >&2
      exit 2 ;;
  esac
  exit 0
}

cmd=$(field .tool_input.command) || did_not_run "neither jq nor python3 could read the call"
case $cmd in *commit*) ;; *) exit 0 ;; esac
cwd=$(field .cwd) || cwd=

hit=$(printf '%s\n' "$cmd" | HOOK_CWD="${cwd:-$PWD}" LC_ALL=C awk -f "$here/no-ai-attribution.awk")
status=$?
case $status in
  0) exit 0 ;;
  10) ;;
  *) did_not_run "awk exited $status" ;;
esac

cat >&2 <<MSG
This commit message carries AI attribution, which the house style forbids:

    $hit

The trailer creates no GitHub contributor, but the commit page renders the
co-author as a linked profile anyway: visible, permanent, and not undone by
rewriting history alone.

Rewrite the message without it. If this repo has .githooks/commit-msg wired
(\`git config core.hooksPath .githooks\`) it would have been stripped anyway.
MSG
exit 2
