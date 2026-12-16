#!/usr/bin/env bash
# The next agent key: its binding, and which agent and client it brings forward.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN="$ROOT/bin/tmux-orchestrator"
. "$ROOT/tests/helpers.sh"
S="tmux-orchestrator-next-agent-$$"
export TMUX_SOCKET=$S
TMP=$(mktemp -d)
RAISE_LOG="$TMP/raise.log"

cleanup() {
	kill "${C1_PID:-}" "${C2_PID:-}" 2>/dev/null || true
	tmux -L "$S" kill-server 2>/dev/null || true
	rm -rf "$TMP"
}
trap cleanup EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "expected [$2], got [$1]"; }
pane_of() { tmux -L "$S" display -p -t "$1" '#{pane_id}'; }
# FORMAT read for client NAME, and the client attached to SESSION.
client_fmt() { tmux -L "$S" list-clients -F "#{client_name} $2" | awk -v c="$1" '$1 == c { print $2 }'; }
client_of() { tmux -L "$S" list-clients -F '#{client_session} #{client_name}' | awk -v s="$1" '$1 == s { print $2 }'; }
# attach SESSION [INPUT]: attach a client, typing what the fifo INPUT gets.
attach() {
	(env -u TMUX TERM=xterm-256color timeout 60 script -qefc "tmux -L $S attach -t $1" "$TMP/$1.log" <"${2:-/dev/null}" >/dev/null 2>&1) &
	local i
	for i in $(seq 1 30); do
		[[ -n $(client_of "$1") ]] && break
		sleep 0.1
	done
}

tmux -L "$S" -f /dev/null new-session -d -s alpha -n main -x 120 -y 40 'sleep 300'
tmux -L "$S" set-option -g @tmux-orchestrator-opencode-auto-install off
tmux -L "$S" split-window -t alpha:main -d 'sleep 300'
tmux -L "$S" new-window -d -t alpha -n other 'sleep 300'
tmux -L "$S" new-session -d -s beta -n agents -x 120 -y 40 'sleep 300'
tmux -L "$S" new-window -d -t beta -n other 'sleep 300'
"$ROOT/tmux-orchestrator.tmux"
P0=$(pane_of alpha:main.0)
P1=$(pane_of alpha:main.1)
PB=$(pane_of beta:agents.0)

# No key is bound by default.  A key binds in the prefix table, or in the
# table the option names, and moves when the table changes.
tmux -L "$S" list-keys | grep -q ' next-agent' && fail 'next agent key bound by default'
tmux -L "$S" set-option -g @tmux-orchestrator-next-agent-key M-a
"$ROOT/tmux-orchestrator.tmux"
tmux -L "$S" list-keys -T prefix M-a | grep -q ' next-agent' || fail 'not bound after the prefix'
tmux -L "$S" set-option -g @tmux-orchestrator-next-agent-table root
"$ROOT/tmux-orchestrator.tmux"
tmux -L "$S" list-keys -T root M-a | grep -q ' next-agent' || fail 'not bound in the root table'
[[ -z $(tmux -L "$S" list-keys -T prefix M-a 2>/dev/null) ]] || fail 'prefix binding left behind'
# A user's own binding is never overwritten.
tmux -L "$S" bind-key -n M-s display-message mine
tmux -L "$S" set-option -g @tmux-orchestrator-next-agent-key M-s
"$ROOT/tmux-orchestrator.tmux"
tmux -L "$S" list-keys -T root M-s | grep -q 'display-message mine' || fail 'user binding overwritten'
[[ -z $(tmux -L "$S" list-keys -T root M-a 2>/dev/null) ]] || fail 'old key left behind'
tmux -L "$S" set-option -gu @tmux-orchestrator-next-agent-key
"$ROOT/tmux-orchestrator.tmux"

tmux -L "$S" set-option -g @tmux-orchestrator-raise-command \
	"printf '%s %s\\n' \"\$TMUX_ORCHESTRATOR_CLIENT\" \"\$TMUX_ORCHESTRATOR_PANE\" >>$RAISE_LOG"
tmux -L "$S" select-window -t alpha:other
tmux -L "$S" select-window -t beta:other
attach alpha
C1_PID=$!
attach beta
C2_PID=$!
C1=$(client_of alpha)
C2=$(client_of beta)

st() { tmux -L "$S" show-options -pv -t "$1" @agent_1_state; }
since() { tmux -L "$S" set-option -p -t "$1" @agent_1_since "$2"; }
at() { tmux -L "$S" set-option -g @tmux-orchestrator-next-agent-at "$1"; }

# Without agents, the client is told so.
"$BIN" next-agent "$C1"
for _ in $(seq 1 30); do
	grep -aFq 'No agents' "$TMP/alpha.log" && break
	sleep 0.1
done
grep -aFq 'No agents' "$TMP/alpha.log" || fail 'no message without agents'

# With nothing that needs attention, the key goes through all agents.
report_state "$P0" idle p0 claude s0
"$BIN" next-agent "$C1"
assert_eq "$(client_fmt "$C1" '#{pane_id}')" "$P0"

# Agents that need attention come first: blocked, then error, then done.
# The blocked agent's session is shown by the other client, so that client
# goes to it, not the one pressing.
NOW=$(date +%s)
report_state "$P0" error p0-error claude s0
report_state "$P1" done p1-done claude s1
report_state "$PB" blocked pb-blocked claude sb
since "$P0" $((NOW - 20))
since "$P1" $((NOW - 30))
since "$PB" $((NOW - 10))

# The status command prints the rollup icon and waiting counts for a desktop
# bar: of every session, with one line per session, or of one session.
assert_eq "$("$BIN" status)" $'◉ ◉1 ×1 ✓1\n× alpha ×1 ✓1\n◉ beta ◉1'
assert_eq "$("$BIN" status beta)" '◉ ◉1'
assert_eq "$("$BIN" status nosuch)" ''
tmux -L "$S" select-window -t alpha:other
"$BIN" next-agent "$C1"
assert_eq "$(client_fmt "$C2" '#{pane_id}')" "$PB"
assert_eq "$(client_fmt "$C1" '#{window_name}')" other
assert_eq "$(tail -n 1 "$RAISE_LOG")" "$C2 $PB"

# From the client viewing it, the next press goes on to the error, which the
# client in its session shows, then to the done agent.
"$BIN" next-agent "$C2"
assert_eq "$(client_fmt "$C1" '#{pane_id}')" "$P0"
assert_eq "$(tail -n 1 "$RAISE_LOG")" "$C1 $P0"
"$BIN" next-agent "$C1"
assert_eq "$(client_fmt "$C1" '#{pane_id}')" "$P1"
for _ in $(seq 1 30); do
	[[ $(st "$P1") == idle ]] && break
	sleep 0.1
done
assert_eq "$(st "$P1")" idle

# The viewed done agent is now idle and last in the list, so the next press
# wraps to the first.
"$BIN" next-agent "$C1"
assert_eq "$(tail -n 1 "$RAISE_LOG")" "$C2 $PB"

# An agent that became urgent since the last press comes before the next one
# in the list; one already urgent at the last press waits its turn.
tmux -L "$S" select-pane -t "$P0"
"$BIN" next-agent "$C1"
assert_eq "$(client_fmt "$C1" '#{pane_id}')" "$P1"
since "$PB" $(($(date +%s) + 50))
"$BIN" next-agent "$C1"
assert_eq "$(tail -n 1 "$RAISE_LOG")" "$C2 $PB"

# With no client in the agent's session, the client pressing the key goes.
kill "$C2_PID" 2>/dev/null || true
C2_PID=
for _ in $(seq 1 30); do
	[[ -z $(client_of beta) ]] && break
	sleep 0.1
done
since "$PB" $(($(date +%s) + 100))
"$BIN" next-agent "$C1"
assert_eq "$(client_fmt "$C1" '#{pane_id}')" "$PB"
assert_eq "$(tail -n 1 "$RAISE_LOG")" "$C1 $PB"

# Without a client, as from a desktop bar, the most recently active client goes.
since "$P0" $(($(date +%s) + 200))
"$BIN" next-agent
assert_eq "$(client_fmt "$C1" '#{pane_id}')" "$P0"
assert_eq "$(tail -n 1 "$RAISE_LOG")" "$C1 $P0"

# With focus-events on, the client whose terminal window has focus goes, even
# when another one was active later.  No client shows the agent's session, so
# the client brought to it is the one that presses.
kill "$C1_PID" 2>/dev/null || true
C1_PID=
for _ in $(seq 1 30); do
	[[ -z $(client_of alpha) ]] && break
	sleep 0.1
done
tmux -L "$S" new-session -d -s gamma -x 120 -y 40 'sleep 300'
tmux -L "$S" new-session -d -s delta -x 120 -y 40 'sleep 300'
mkfifo "$TMP/gamma.in" "$TMP/delta.in"
exec 7<>"$TMP/gamma.in" 8<>"$TMP/delta.in"
attach gamma "$TMP/gamma.in"
C1_PID=$!
attach delta "$TMP/delta.in"
C2_PID=$!
CF=$(client_of gamma)
CR=$(client_of delta)
# Waits until FORMAT of client NAME matches the pattern WANT.
wait_client() {
	local i
	for i in $(seq 1 50); do
		[[ $(client_fmt "$1" "$2") == $3 ]] && return 0
		sleep 0.1
	done
	fail "client $1: $2 is not $3"
}
FOCUSED='#{m:*focused*,#{client_flags}}'
# press_from_desktop REPORT: puts both clients back in their own sessions, sends
# CF the focus REPORT (I or O) and CR a focus-out, types in CR so that it was
# active later, and runs next-agent without a client.  PRESSED is the client
# that went to the agent.  The reports come after switch-client, because tmux
# marks a client it switches as focused.
press_from_desktop() {
	local want=0 i
	[[ $1 == I ]] && want=1
	tmux -L "$S" switch-client -c "$CF" -t gamma
	tmux -L "$S" switch-client -c "$CR" -t delta
	printf '\033[%s' "$1" >&7
	printf '\033[O' >&8
	wait_client "$CF" "$FOCUSED" "$want"
	wait_client "$CR" "$FOCUSED" 0
	sleep 1.1
	printf x >&8
	for i in $(seq 1 50); do
		(($(client_fmt "$CR" '#{client_activity}') > $(client_fmt "$CF" '#{client_activity}'))) && break
		sleep 0.1
	done
	(($(client_fmt "$CR" '#{client_activity}') > $(client_fmt "$CF" '#{client_activity}'))) ||
		fail 'typing did not make the client the most recently active'
	since "$PB" $(($(date +%s) + 300))
	: >"$RAISE_LOG"
	"$BIN" next-agent
	PRESSED=$(awk 'END { print $1 }' "$RAISE_LOG")
}
assert_eq "$(tmux -L "$S" show-options -gv focus-events)" on
press_from_desktop I
assert_eq "$PRESSED" "$CF"

# With another application in front, the most recently active client goes.
press_from_desktop O
assert_eq "$PRESSED" "$CR"

# With focus-events off the focused flag means nothing.  tmux then ignores the
# reports, so the flags are set before it is turned off.
press_from_desktop I
assert_eq "$PRESSED" "$CF"
tmux -L "$S" switch-client -c "$CF" -t gamma
tmux -L "$S" set-option -g focus-events off
assert_eq "$(client_fmt "$CF" "$FOCUSED")" 1
assert_eq "$(client_fmt "$CR" "$FOCUSED")" 0
since "$PB" $(($(date +%s) + 300))
"$BIN" next-agent
assert_eq "$(tail -n 1 "$RAISE_LOG")" "$CR $PB"
tmux -L "$S" set-option -g focus-events on

# When tmux calls both focused, the most recently active one goes.
tmux -L "$S" switch-client -c "$CF" -t gamma
tmux -L "$S" switch-client -c "$CR" -t delta
assert_eq "$(client_fmt "$CR" "$FOCUSED")" 1
since "$PB" $(($(date +%s) + 300))
"$BIN" next-agent
assert_eq "$(tail -n 1 "$RAISE_LOG")" "$CR $PB"

printf 'next agent tests passed\n'
