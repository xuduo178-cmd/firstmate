#!/usr/bin/env bash
# Live: real Claude in a 40-col tmux pane (lab socket), composer holding text, real fm-send.
set -u
ROOT=$1; EV=$2; shift 2
CASES=${*:-"fixed-trunc base-trunc fixed-draft fixed-plaindraft fixed-wrapped"}
export CLAUDE_CONFIG_DIR=/home/ubuntu/.claude-firstmate; unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE TMUX
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX"); LAB=$(cd "$LAB" && pwd)
"$ROOT/bin/fm-lab-home.sh" create "$LAB" >/dev/null
TD=$("$ROOT/bin/fm-lab-home.sh" tmux-dir "$LAB")
REAL_TMUX=$(command -v tmux)
SOCK="$TD/tmux-$(id -u)/fm-lab"
mkdir -p "$LAB/shim"
cat > "$LAB/shim/tmux" <<SH
#!/usr/bin/env bash
TMUX_TMPDIR="$TD" exec "$REAL_TMUX" -L fm-lab "\$@"
SH
chmod +x "$LAB/shim/tmux"
export PATH="$LAB/shim:$PATH"
cleanup() { [ -S "$SOCK" ] && "$REAL_TMUX" -S "$SOCK" kill-server 2>/dev/null; "$ROOT/bin/fm-lab-home.sh" teardown "$LAB" >/dev/null 2>&1; rm -rf "$LAB"; }
trap cleanup EXIT
# Base (pre-fix) copy of bin for the reproduction case.
cp -a "$ROOT/bin" "$LAB/basebin"
git -C "$ROOT" show fa9858c83d4d9a7f457b9dbbecfad36e33e37f64:bin/fm-task-inbox-lib.sh > "$LAB/basebin/fm-task-inbox-lib.sh"
. "$ROOT/bin/fm-tmux-lib.sh"
tmux new-session -d -s lab -x 40 -y 45 -c "$ROOT"
DOORBELL_TRUNC=': Firstmate instruction waiting: list'
WORK=/tmp/fmprobe-work.IpUT
CLAUDE="CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false CLAUDE_CODE_SEND_FEEDBACK=0 claude --allowedTools Bash Read Glob Grep LS"

RESULTS=()
wait_ready() { local i=0 v; while [ $i -lt 60 ]; do v=$(fm_tmux_composer_state "lab:$1"); [ "$v" = empty ] && return 0; i=$((i+1)); sleep 1; done; echo "ready verdict=$v"; return 1; }
snap() { tmux capture-pane -p -t "lab:$1" > "$EV/$2"; }
run_case() {
  local c=$1 bin home task win acted rec handled text expect out i
  case $c in
    fixed-trunc) bin=$ROOT/bin; text=$DOORBELL_TRUNC; expect=submit ;;
    base-trunc) bin=$LAB/basebin; text=$DOORBELL_TRUNC; expect=skip ;;
    fixed-draft) bin=$ROOT/bin; text=': Firstmate instruction waiting: list my own draft'; expect=skip ;;
    fixed-plaindraft) bin=$ROOT/bin; text='a half-typed note for later'; expect=skip ;;
    fixed-wrapped) bin=$ROOT/bin; text=FULL; expect=submit ;;
  esac
  home="$LAB/home-$c"; "$ROOT/bin/fm-lab-home.sh" create "$home" >/dev/null
  task="t-$c"; win="w-$c"; acted="$LAB/acted-$c"
  rec="$home/state/$task.inbox/001.msg"; handled="$home/state/$task.inbox/handled/001.msg"
  tmux new-window -d -t lab: -n "$win" -c "$WORK" -- bash -lc "export FM_TASK_INBOX=$(printf '%q' "$home/state/$task.inbox"); $CLAUDE"
  if ! wait_ready "$win"; then snap "$win" "$c.notready.txt"; RESULTS+=("$c: NOT READY"); return; fi
  echo "=== $c: pane width $(tmux display -p -t "lab:$win" '#{pane_width}')"
  printf 'window=lab:%s\nkind=ship\nharness=claude\n' "$win" > "$home/state/$task.meta"
  if [ "$text" = FULL ]; then
    mkdir -p "$home/state/$task.inbox"
    text=$(FM_STATE_OVERRIDE="$home/state" bash -c '. "$1"; fm_task_inbox_doorbell_line "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$rec")
  fi
  tmux send-keys -t "lab:$win" -l -- "$text"; sleep 2
  snap "$win" "$c.1-composer-before-send.txt"
  echo "composer state before send: $(fm_tmux_composer_state "lab:$win")"
  out=$(FM_HOME="$home" "$bin/fm-send.sh" "$task" "Firstmate live check: run exactly this shell command now: touch $acted - then follow the mv instruction you were given for this message. Reply with one short line." 2>&1); echo "fm-send rc=$? output:"; printf '%s\n' "$out" | sed 's/^/  | /'
  printf '%s\n' "$out" > "$EV/$c.2-fm-send-output.txt"
  sleep 3; snap "$win" "$c.3-pane-after-send.txt"
  if [ "$expect" = skip ]; then
    sleep 5
    rr=$(FM_HOME="$home" bash -c '. "$1"; fm_task_inbox_ring tmux "$2" "$3"; echo $?' _ "$bin/fm-task-inbox-lib.sh" "lab:$win" "$rec" 2>/dev/null | tail -1)
    echo "watcher re-ring rc=$rr (1 = skipped as pending)" | tee "$EV/$c.3b-watcher-rering.txt"
    sleep 2; snap "$win" "$c.4-pane-final.txt"
    if printf '%s' "$out" | grep -q 'doorbell skipped' && tr -d '[:space:]' < "$EV/$c.4-pane-final.txt" | grep -qF "$(printf '%s' "$text" | tr -d '[:space:]')" && [ ! -e "$acted" ] && [ ! -f "$handled" ]; then
      RESULTS+=("$c: SKIPPED as expected; composer text left untouched; record pending")
    else RESULTS+=("$c: UNEXPECTED (expected skip)"); fi
  else
    i=0; while [ $i -lt 120 ]; do [ -f "$handled" ] && [ -e "$acted" ] && break
      if [ $i -ge 10 ] && [ -z "${rerung:-}" ] && ! tmux capture-pane -p -t "lab:$win" | grep -q 'esc to interrupt' && [ "$(fm_tmux_composer_state "lab:$win")" = empty ]; then
        snap "$win" "$c.3c-pane-before-watcher-rering.txt"
        rr=$(FM_HOME="$home" bash -c '. "$1"; fm_task_inbox_ring tmux "$2" "$3"; echo $?' _ "$bin/fm-task-inbox-lib.sh" "lab:$win" "$rec" 2>/dev/null | tail -1)
        rerung=1; echo "watcher re-ring at ${i}s rc=$rr" | tee "$EV/$c.3b-watcher-rering.txt"
      fi
      sleep 1; i=$((i+1)); done; rerung=
    snap "$win" "$c.4-pane-final.txt"
    if ! printf '%s' "$out" | grep -q 'doorbell skipped' && [ -f "$handled" ] && [ -e "$acted" ]; then
      RESULTS+=("$c: SUBMITTED; worker acted (touch) and acked (mv to handled/) after ${i}s")
    else RESULTS+=("$c: UNEXPECTED skip=$(printf '%s' "$out" | grep -c 'doorbell skipped') acted=$([ -e "$acted" ] && echo y || echo n) acked=$([ -f "$handled" ] && echo y || echo n)"); fi
  fi
  tmux kill-window -t "lab:$win"
}
echo "claude $(claude --version | head -1)"
for c in $CASES; do run_case "$c"; done
echo "=== RESULTS"; printf '%s\n' "${RESULTS[@]}"
