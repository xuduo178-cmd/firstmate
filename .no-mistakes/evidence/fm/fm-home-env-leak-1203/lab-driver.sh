#!/usr/bin/env bash
# run.sh <code-root> <label> <kind:ship|secondmate> <allowlist:on|off> <evidence-dir>
set -u
ROOT=$1 LABEL=$2 KIND=$3 ALLOW=$4 EV=$5
LAB=$(mktemp -d /tmp/fm-lab.XXXXXX)
OUT="$EV/$LABEL.txt"
: > "$OUT"
log() { printf '%s\n' "$*" | tee -a "$OUT"; }
TM() { TMUX_TMPDIR="$LAB/tmux" tmux -L fm-lab "$@"; }
mkdir -p "$LAB/tmux" "$LAB/claude-cfg" "$LAB/treehouse"
MAIN="$LAB/main-home"; "$ROOT/bin/fm-lab-home.sh" create "$MAIN" >/dev/null
ID="leak-$KIND-a1"
if [ "$KIND" = ship ]; then
  W="$LAB/secondmate-home"; "$ROOT/bin/fm-lab-home.sh" create "$W" >/dev/null
  SPAWN_HOME=$W; WANT=$W
  PROJ="$LAB/proj"; mkdir -p "$PROJ"; git -C "$PROJ" init -q -b main
  echo hi > "$PROJ/README"; git -C "$PROJ" add README; git -C "$PROJ" -c user.name=t -c user.email=t@e.invalid commit -qm init
  ARGS=("$ID" "$PROJ" --mode local-only --yolo off --harness claude)
else
  P="$LAB/primary-home"; "$ROOT/bin/fm-lab-home.sh" create "$P" >/dev/null
  SPAWN_HOME=$P
  SM="$LAB/sm-home"; mkdir -p "$SM/bin" "$SM/data"
  printf '# Firstmate\n' > "$SM/AGENTS.md"; printf '%s\n' "$ID" > "$SM/.fm-secondmate-home"
  printf 'charter for %s\n' "$ID" > "$SM/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$SM/.gitignore"
  git -C "$SM" init -q -b main
  WANT=$SM
  ARGS=("$ID" "$SM" --secondmate --harness claude)
fi
mkdir -p "$SPAWN_HOME/data/$ID"
printf '# Task\n## Captain'"'"'s intent\nLab probe. Do nothing.\n\n## Firstmate spec\nDo nothing.\n' > "$SPAWN_HOME/data/$ID/brief.md"
[ "$ALLOW" = on ] && : > "$SPAWN_HOME/config/launch-env-allowlist"
log "label=$LABEL code-root=$ROOT kind=$KIND launch-env-allowlist=$ALLOW"
log "foreign main home (in tmux session env): $MAIN"
log "spawning home: $SPAWN_HOME ; expected worker home: $WANT"
env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u FM_HOME -u TMUX \
  TMUX_TMPDIR="$LAB/tmux" tmux -L fm-lab new-session -d -s firstmate -x 200 -y 50 -n spawner -e FM_HOME="$MAIN" -e TREEHOUSE_ROOT="$LAB/treehouse"
TM set-environment -t firstmate FM_HOME "$MAIN"
log "tmux session env: $(TM show-environment -t firstmate FM_HOME)"
q() { printf '%q' "$1"; }
cmd="FM_HOME=$(q "$SPAWN_HOME") TREEHOUSE_ROOT=$(q "$LAB/treehouse") CLAUDE_CONFIG_DIR=$(q "$LAB/claude-cfg") FM_SPAWN_NO_GUARD=1 $(q "$ROOT/bin/fm-spawn.sh")"
for a in "${ARGS[@]}"; do cmd="$cmd $(q "$a")"; done
cmd="$cmd > $(q "$LAB/spawn.out") 2>&1; echo rc=\$? >> $(q "$LAB/spawn.out"); tmux wait-for -S spawned"
TM send-keys -t firstmate:spawner -l "$cmd"; TM send-keys -t firstmate:spawner Enter
timeout 240 env TMUX_TMPDIR="$LAB/tmux" tmux -L fm-lab wait-for spawned || log "spawn wait timed out"
log "--- fm-spawn output"; cat "$LAB/spawn.out" | tee -a "$OUT"
WIN="firstmate:fm-$ID"
PANE_PID=$(TM display-message -p -t "$WIN" '#{pane_pid}' 2>/dev/null)
log "worker window $WIN pane shell pid=$PANE_PID"
if [ -z "$PANE_PID" ]; then log "NO WORKER WINDOW"; TM kill-server; chmod -R u+w "$LAB"; rm -rf "$LAB"; exit 1; fi
log "pane shell initial environ FM_HOME (inherited from tmux session): $(tr '\0' '\n' < /proc/$PANE_PID/environ | grep '^FM_HOME=')"
sleep 8
desc() { local c; for c in $(pgrep -P "$1"); do echo "$c"; desc "$c"; done; }
WSH=$PANE_PID
th=$(pgrep -P "$PANE_PID" -x treehouse | head -1)
[ -z "$th" ] || WSH=$(pgrep -P "$th" | head -1)
log "worker shell (where pre-launch exports land) pid=$WSH comm=$(cat /proc/$WSH/comm)"
ps -o pid,ppid,comm --forest -g "$(ps -o sid= -p $PANE_PID | tr -d ' ')" >> "$OUT"
for c in $(desc "$WSH"); do
  [ "$(cat /proc/$c/comm 2>/dev/null)" = claude ] && log "agent pid=$c FM_HOME seen by agent: $(tr '\0' '\n' < /proc/$c/environ | grep '^FM_HOME=')"
done
TM capture-pane -p -t "$WIN" > "$EV/$LABEL.agent-pane.txt"
# Stop the agent so the worker shell is back at its prompt.
for c in $(desc "$WSH"); do kill -TERM "$c" 2>/dev/null; done
sleep 3
for c in $(desc "$WSH"); do kill -KILL "$c" 2>/dev/null; done
sleep 1
TM send-keys -t "$WIN" C-c; sleep 0.5; TM send-keys -t "$WIN" C-u
probe="printf 'WORKER_PANE_FM_HOME=%s\n' \"\$FM_HOME\"; $(q "$ROOT/bin/fm-captain-hold.sh") hold pane-probe --reason 'captain call from worker window' --title 'pane probe'; echo hold-rc=\$?; tmux wait-for -S probed"
TM send-keys -t "$WIN" -l "$probe"; TM send-keys -t "$WIN" Enter
timeout 60 env TMUX_TMPDIR="$LAB/tmux" tmux -L fm-lab wait-for probed || log "probe wait timed out"
sleep 0.5
TM capture-pane -p -t "$WIN" -S -15 > "$EV/$LABEL.worker-pane.txt"
log "--- worker window pane (tail)"; grep -v '^$' "$EV/$LABEL.worker-pane.txt" | tail -8 | tee -a "$OUT"
log "--- backlog result"
for h in "$MAIN" "$WANT"; do
  if [ -f "$h/data/backlog.md" ] && grep -q 'pane-probe' "$h/data/backlog.md"; then log "pane-probe hold FOUND in $h/data/backlog.md"; else log "pane-probe hold absent from $h"; fi
done
seen=$(grep -o 'WORKER_PANE_FM_HOME=[^ ]*' "$EV/$LABEL.worker-pane.txt" | tail -1)
if [ "$seen" = "WORKER_PANE_FM_HOME=$WANT" ]; then log "VERDICT: worker pane FM_HOME is its own home (PASS)"; else log "VERDICT: worker pane FM_HOME leaked: $seen (FAIL)"; fi
TM kill-server 2>/dev/null
chmod -R u+w "$LAB"; rm -rf "$LAB"
