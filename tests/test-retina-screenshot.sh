#!/usr/bin/env bash

set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT/scripts/retina-screenshot"
TEST_DIR=$(mktemp -d)
cleanup() {
  if [[ -f $TEST_DIR/wl-copy-child ]]; then
    while IFS= read -r pid; do kill "$pid" 2>/dev/null || true; done <"$TEST_DIR/wl-copy-child"
  fi
  if [[ -f $TEST_DIR/freeze-pids ]]; then
    while IFS= read -r pid; do kill "$pid" 2>/dev/null || true; done <"$TEST_DIR/freeze-pids"
  fi
  rm -rf -- "$TEST_DIR"
}
trap cleanup EXIT

BIN="$TEST_DIR/bin"
STATE="$TEST_DIR/state"
OUT="$TEST_DIR/output"
mkdir -p "$BIN" "$STATE" "$OUT"

cat >"$BIN/hyprctl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
state=${MOCK_STATE:?}
log="$state/log"
printf 'hyprctl %s\n' "$*" >>"$log"

# Exercise the Lua API as well as legacy dispatchers. Execute the generated
# expression with a strict Lua stub so outdated name: selectors fail as on 0.57.
if [[ ${1:-} == eval ]]; then
  [[ ${MOCK_LUA:-0} == 1 ]] || exit 1
  if ! converted=$(lua - "${2:-}" <<'LUA'
local function emit(...) for _,v in ipairs({...}) do print(v) end end
local function workspace(value)
  assert(type(value)=='string' and not value:match('^name:'), 'Invalid workspace')
  return value
end
hl = {
  dispatch=function(action) action() end,
  dsp={
    cursor={move=function(a) return function() emit('dispatch','movecursor',a.x..' '..a.y) end end},
    workspace={move=function(a)
      local name=workspace(a.workspace)
      return function() emit('dispatch','moveworkspacetomonitor','name:'..name..' '..a.monitor) end
    end},
    focus=function(a)
      if a.workspace then
        local name=workspace(a.workspace)
        return function() emit('dispatch','workspace','name:'..name) end
      elseif a.window then return function() emit('dispatch','focuswindow',a.window) end
      else return function() emit('dispatch','focusmonitor',a.monitor) end end
    end,
    window=setmetatable({}, {__index=function() return function() return function() end end end})
  },
  monitor=function(a) emit('keyword','monitor',a.output..','..a.mode..',auto,'..a.scale) end,
  config=function(a) for key,value in pairs(a.cursor) do emit('keyword','cursor:'..key,tostring(value)) end end
}
assert(load(arg[1]))()
LUA
  ); then exit 1; fi
  [[ -n $converted ]] || exit 0
  mapfile -t arguments <<<"$converted"
  set -- "${arguments[@]}"
  printf 'hyprctl %s\n' "$*" >>"$log"
fi

workspace=1
[[ -f $state/renumbered ]] && workspace=23
created=0; moved=0
[[ -f $state/created ]] && created=1
[[ -f $state/moved ]] && moved=1

if [[ ${1:-} == output && ${2:-} == create ]]; then
  printf '%s\n' "${4:-}" >"$state/output-name"
  rm -f "$state/reserved-seen" "$state/reserved-ready"
  : >"$state/created"
  exit 0
fi
if [[ ${1:-} == output && ${2:-} == remove ]]; then
  rm -f "$state/created" "$state/output-name"; exit 0
fi
if [[ ${1:-} == keyword && ${2:-} == monitor ]]; then exit 0; fi
if [[ ${1:-} == keyword && ${2:-} == cursor:no_hardware_cursors ]]; then exit 0; fi
if [[ ${1:-} == keyword && ${2:-} == cursor:invisible ]]; then
  [[ ${MOCK_CURSOR_HIDE_FAIL:-0} == 0 || ${3:-} != true ]] || exit 1
  printf '%s' "${3:-}" >"$state/cursor-invisible"
  exit 0
fi
if [[ ${1:-} == getoption && ${2:-} == cursor:invisible ]]; then
  [[ -f $state/cursor-invisible ]] || printf '%s' "${MOCK_CURSOR_INITIAL:-false}" >"$state/cursor-invisible"
  printf '{"bool":%s}\n' "$(cat "$state/cursor-invisible")"
  exit 0
fi
if [[ ${1:-} == dispatch ]]; then
  if [[ ${2:-} == movecursor ]]; then printf '%s' "${3:-}" >"$state/pointer-position"; fi
  if [[ ${2:-} == moveworkspacetomonitor ]]; then
    if [[ ${3:-} == *RETINA-* ]]; then
      if [[ ${MOCK_LATE_RESERVED:-0} == 1 ]]; then
        if [[ -f $state/reserved-ready ]]; then
          printf 'reservation ready before workspace move\n' >>"$log"
        else
          printf 'reservation missing before workspace move\n' >>"$log"
        fi
      fi
      : >"$state/moved"
      [[ ${MOCK_RENUMBER:-0} == 0 ]] || : >"$state/renumbered"
      rm -f "$state/late-shift"
    else
      if [[ -n ${MOCK_RESTORE_DELAY:-} ]]; then
        printf 'slow restoration started\n' >>"$log"
        if [[ ${MOCK_SIGNAL_AT_RESTORE:-0} == 1 ]]; then
          watchdog_pid=$(cat "$state/watchdog-pid")
          kill -TERM "$watchdog_pid"
          # A repeated TERM must also leave restoration running.
          /usr/bin/sleep 0.1
          kill -TERM "$watchdog_pid"
        fi
        /usr/bin/sleep "$MOCK_RESTORE_DELAY"
        printf 'slow restoration completed\n' >>"$log"
      fi
      [[ ${MOCK_RESTORE_FAIL:-0} == 0 ]] || exit 1
      if [[ -f ${MOCK_TEST_DIR:?}/freeze-pids ]]; then
        freeze_pid=$(tail -n1 "${MOCK_TEST_DIR:?}/freeze-pids")
        if kill -0 "$freeze_pid" 2>/dev/null; then
          printf 'freeze alive during workspace restore\n' >>"$log"
        else
          printf 'freeze missing during workspace restore\n' >>"$log"
        fi
      fi
      rm -f "$state/moved" "$state/late-shift"
    fi
  fi
  exit 0
fi

if [[ ${1:-} == -j && ${2:-} == cursorpos ]]; then
  printf '{"x":400,"y":300}\n'; exit 0
fi
if [[ ${1:-} == -j && ${2:-} == activewindow ]]; then
  cat <<JSON
{"address":"0xabc","mapped":true,"at":[100,50],"size":[800,600],"workspace":{"id":1,"name":"1"},"floating":false,"monitor":1,"class":"mock-app","xwayland":false,"pinned":false,"fullscreen":0,"fullscreenClient":0}
JSON
  exit 0
fi
if [[ ${1:-} == getoption && ${2:-} == cursor:no_hardware_cursors ]]; then
  printf '{"int":2}\n'
  exit 0
fi
if [[ ${1:-} == -j && ${2:-} == monitors ]]; then
  source_workspace=1
  if [[ ( ${MOCK_SELECTION_STATE:-} == switched && -f $state/picker-returned ) ||
        ( ${MOCK_SELECTION_STATE:-} == switched-after-create && $created == 1 ) ]]; then
    source_workspace=2
  fi
  if [[ ${MOCK_SELECTION_STATE:-} == wrong-monitor || ${MOCK_SELECTION_STATE:-} == second-monitor ]]; then
    printf '[{"id":1,"name":"DP-1","width":1920,"height":1080,"x":0,"y":0,"scale":1,"activeWorkspace":{"id":1,"name":"1"}},{"id":3,"name":"DP-2","width":1920,"height":1080,"x":950,"y":0,"scale":1,"activeWorkspace":{"id":4,"name":"4"}}]\n'
    exit 0
  fi
  special='{"name":""}'
  case ${MOCK_SELECTION_STATE:-} in
    special-overlay|special-partial|special-clear) special='{"name":"special:test","id":-99}' ;;
    special-after-picker)
      [[ ! -f $state/picker-returned ]] || special='{"name":"special:test","id":-99}' ;;
    special-after-create)
      [[ $created == 0 ]] || special='{"name":"special:test","id":-99}' ;;
  esac
  if [[ ${MOCK_SELECTION_STATE:-} == special-other-output ]]; then
    printf '[{"id":1,"name":"DP-1","width":1920,"height":1080,"x":0,"y":0,"scale":1,"activeWorkspace":{"id":1,"name":"1"}},{"id":3,"name":"DP-2","width":1920,"height":1080,"x":1920,"y":0,"scale":1,"activeWorkspace":{"id":4,"name":"4"},"specialWorkspace":{"name":"special:test","id":-99}}]\n'
    exit 0
  fi
  if ((created)); then
    output_name=$(cat "$state/output-name")
    headless_reserved='[0,26,0,0]'
    scale=2
    [[ ! -f $state/mode-lost ]] || scale=1
    if [[ ${MOCK_LATE_RESERVED:-0} == 1 && ! -f $state/reserved-seen ]]; then
      headless_reserved='[0,0,0,0]'
      : >"$state/reserved-seen"
    else
      : >"$state/reserved-ready"
    fi
    cat <<JSON
[{"id":1,"name":"DP-1","width":1920,"height":1080,"x":0,"y":0,"scale":1,"transform":0,"reserved":[0,26,0,0],"activeWorkspace":{"id":$source_workspace,"name":"$source_workspace"},"specialWorkspace":$special},{"id":2,"name":"$output_name","width":3840,"height":2160,"x":1920,"y":0,"scale":$scale,"transform":0,"reserved":$headless_reserved,"activeWorkspace":{"id":11,"name":"11"}}]
JSON
  else
    printf '[{"id":1,"name":"DP-1","width":1920,"height":1080,"x":0,"y":0,"scale":1,"transform":0,"reserved":[0,26,0,0],"activeWorkspace":{"id":%s,"name":"%s"},"specialWorkspace":%s}]\n' "$source_workspace" "$source_workspace" "$special"
  fi
  exit 0
fi
if [[ ${1:-} == -j && ${2:-} == clients ]]; then
  target_y=100
  if ((moved)); then
    monitor=2; focused_x=2020; target_x=2920
    [[ -f $state/late-shift ]] && target_y=107
  else
    monitor=1; focused_x=100; target_x=1000
  fi
  clients=$(printf '[{"address":"0xabc","mapped":true,"hidden":false,"at":[%s,50],"size":[800,600],"workspace":{"id":%s,"name":"%s"},"floating":false,"monitor":%s,"class":"focused-app","xwayland":false,"pinned":false,"fullscreen":0,"fullscreenClient":0,"focusHistoryID":0},{"address":"0xdef","mapped":true,"hidden":false,"at":[%s,%s],"size":[600,500],"workspace":{"id":%s,"name":"%s"},"floating":false,"monitor":%s,"class":"selected-app","xwayland":false,"pinned":false,"fullscreen":0,"fullscreenClient":0,"focusHistoryID":1}]\n' "$focused_x" "$workspace" "$workspace" "$monitor" "$target_x" "$target_y" "$workspace" "$workspace" "$monitor")
  jq -c --arg fixture "${MOCK_SELECTION_STATE:-}" '
    def alternate: .[1] | .address = "0xf00" | .focusHistoryID = 0;
    def partial: alternate | .at = [1250,220] | .size = [200,150];
    def scratchpad: partial | .workspace = {name:"special:test",id:-99};
    if $fixture == "inactive-overlap" then
      . + [(alternate | .workspace = {name:"2",id:2})]
    elif $fixture == "inactive-contained" then
      . + [(alternate | .workspace = {name:"2",id:2} | .at = [1090,190] | .size = [220,170])]
    elif $fixture == "inactive-only" then
      .[1].workspace = {name:"2",id:2}
    elif $fixture == "ambiguous" then . + [alternate]
    elif $fixture == "unknown-output" then . + [(alternate | .monitor = 99)]
    elif $fixture == "conflicting-workspace" then . + [(alternate | .workspace.id = 2)]
    elif $fixture == "pinned-overlay" then . + [(alternate | .pinned = true)]
    elif $fixture == "pinned-partial" then . + [(partial | .pinned = true)]
    elif $fixture == "special-overlay" then . + [(alternate | .workspace = {name:"special:test",id:-99})]
    elif $fixture == "special-clear" then . + [(scratchpad | .at = [1600,220])]
    elif $fixture == "special-other-output" then . + [(scratchpad | .monitor = 3)]
    elif $fixture | startswith("special-") then . + [scratchpad]
    elif $fixture == "wrong-monitor" then . + [(alternate | .monitor = 3)]
    elif $fixture == "second-monitor" then
      .[1] |= (.monitor = 3 | .workspace = {name:"4",id:4})
    else . end
  ' <<<"$clients"
  exit 0
fi
if [[ ${1:-} == -j && ${2:-} == workspaces ]]; then
  if ((moved)); then monitor=$(cat "$state/output-name"); id=2; else monitor=DP-1; id=1; fi
  printf '[{"id":%s,"name":"%s","monitor":"%s","monitorID":%s,"windows":2}]\n' "$workspace" "$workspace" "$monitor" "$id"
  exit 0
fi
exit 1
MOCK

cat >"$BIN/sleep" <<'MOCK'
#!/usr/bin/env bash
if [[ ${MOCK_CURSOR_INTERRUPT:-0} == 1 && ${1:-} == 0.1 &&
      $(cat "${MOCK_STATE:?}/cursor-invisible" 2>/dev/null) == true ]]; then
  kill -TERM "$PPID"
  exit 0
fi
if [[ ${MOCK_INTERRUPT:-0} == 1 && ${1:-} == 0.5 ]]; then
  kill -TERM "$PPID"
  exit 0
fi
if [[ ${MOCK_LATE_Y_SHIFT:-0} == 1 && ${1:-} == 0.5 ]]; then
  : >"${MOCK_STATE:?}/late-shift"
fi
if [[ ${1:-} == "${RETINASHOT_RESTORE_DELAY:-0.12}" && -f ${MOCK_TEST_DIR:?}/freeze-pids ]]; then
  freeze_pid=$(tail -n1 "${MOCK_TEST_DIR:?}/freeze-pids")
  if kill -0 "$freeze_pid" 2>/dev/null; then
    printf 'freeze alive during visual settle\n' >>"${MOCK_STATE:?}/log"
  else
    printf 'freeze missing during visual settle\n' >>"${MOCK_STATE:?}/log"
  fi
fi
exec /usr/bin/sleep "$@"
MOCK

cat >"$BIN/omarchy-capture-region" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf 'picker %s\n' "$*" >>"${MOCK_STATE:?}/log"
printf 'picker-stdin %s\n' "$(readlink /proc/$$/fd/0)" >>"${MOCK_STATE:?}/log"

keep_freeze=0
for arg in "$@"; do
  [[ $arg == --keep-freeze ]] && keep_freeze=1
done

if ((keep_freeze)); then
  /usr/bin/sleep 30 </dev/null >/dev/null 2>&1 &
  freeze_pid=$!
  printf '%s\n' "$freeze_pid" >>"${MOCK_TEST_DIR:?}/freeze-pids"
fi

if [[ ${MOCK_PICKER_HANG:-0} == 1 ]]; then
  printf '%s\n' "$$" >"${MOCK_STATE:?}/picker-pid"
  sleep 30
fi
((keep_freeze)) && printf '%s\n' "$freeze_pid"
[[ ${MOCK_PICKER_CANCEL:-0} == 0 ]] || exit 1
: >"$MOCK_STATE/picker-returned"
case ${1:-region} in
  region) printf '1100,200 200x150\n' ;;
  windows) printf '1000,100 600x500\n' ;;
  *) exit 1 ;;
esac
MOCK

cat >"$BIN/grim" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf 'grim %s\n' "$*" >>"${MOCK_STATE:?}/log"
[[ $(cat "${MOCK_STATE:?}/pointer-position") == '1 1' ]] || exit 1
[[ $(cat "${MOCK_STATE:?}/cursor-invisible") == true ]] || { echo 'pointer visible during capture' >&2; exit 1; }
for arg in "$@"; do [[ $arg != -c ]] || exit 1; done
has_output=0; has_geometry=0
for arg in "$@"; do
  [[ $arg == -o ]] && has_output=1
  [[ $arg == -g ]] && has_geometry=1
done
((has_output == 0 || has_geometry == 0)) || exit 2
[[ ${MOCK_GRIM_FAIL:-0} == 0 ]] || exit 1
[[ $1 != -t ]] || exit 0
[[ ${@: -1} == - ]] || exit 1
[[ -z $(find "$XDG_RUNTIME_DIR" -name capture.png -o -name selection) ]]
dimensions=${2##* }
scale=2
[[ ${MOCK_GRIM_WRONG_SIZE:-0} == 0 ]] || scale=1
{
  printf '\211PNG\r\n\032\n\000\000\000\015IHDR'
  for dimension in "${dimensions%x*}" "${dimensions#*x}"; do
    for shift in 24 16 8 0; do
      printf "\\$(printf '%03o' "$((dimension * scale >> shift & 255))")"
    done
  done
}
[[ ${MOCK_GRIM_MODE_LOST:-0} == 0 ]] || : >"$MOCK_STATE/mode-lost"
MOCK

cat >"$BIN/wl-copy" <<'MOCK'
#!/usr/bin/env bash
cat >/dev/null
printf 'wl-copy %s\n' "$*" >>"${MOCK_STATE:?}/log"
if [[ ${MOCK_WL_COPY_HOLD:-0} == 1 ]]; then
  sleep 30 </dev/null >/dev/null 2>&1 &
  printf '%s\n' "$!" >>"${MOCK_TEST_DIR:?}/wl-copy-child"
fi
MOCK

cat >"$BIN/omarchy-notification-send" <<'MOCK'
#!/usr/bin/env bash
printf 'notify %s\n' "$*" >>"${MOCK_STATE:?}/log"
MOCK

chmod +x "$BIN"/* "$SCRIPT"

WATCHDOG=()
run_capture() {
  PATH="$BIN:$PATH" \
  HOME="$TEST_DIR/home" \
  MOCK_STATE="$STATE" \
  MOCK_TEST_DIR="$TEST_DIR" \
  XDG_RUNTIME_DIR="$TEST_DIR" \
  RETINASHOT_SETTLE_DELAY="${RETINASHOT_SETTLE_DELAY_OVERRIDE:-0}" \
  RETINASHOT_RESTORE_DELAY=0.01 \
  RETINASHOT_HYPRCTL_BIN="$BIN/hyprctl" \
  RETINASHOT_GRIM_BIN="$BIN/grim" \
  RETINASHOT_WL_COPY_BIN="$BIN/wl-copy" \
  RETINASHOT_PICKER_BIN="$BIN/omarchy-capture-region" \
    "${WATCHDOG[@]}" "$SCRIPT" --output-dir "$OUT" "$@"
}

: >"$STATE/log"
result=$(MOCK_WL_COPY_HOLD=1 run_capture)
[[ -f $result ]]
grep -q 'picker region' "$STATE/log"
grep -q 'picker region --keep-freeze' "$STATE/log"
grep -q 'picker-stdin /dev/null' "$STATE/log"
grep -q 'keyword cursor:no_hardware_cursors 0' "$STATE/log"
grep -q 'output create headless RETINA-' "$STATE/log"
grep -q 'keyword monitor RETINA-.*3840x2160@60,auto,2' "$STATE/log"
grep -q 'moveworkspacetomonitor name:1 RETINA-' "$STATE/log"
grep -q 'grim -g 3020,200 200x150' "$STATE/log"
grep -q 'moveworkspacetomonitor name:1 DP-1' "$STATE/log"
grep -q 'freeze alive during workspace restore' "$STATE/log"
grep -q 'freeze alive during visual settle' "$STATE/log"
grep -q 'output remove RETINA-' "$STATE/log"
grep -q 'focuswindow address:0xabc' "$STATE/log"
grep -q 'keyword cursor:no_hardware_cursors 2' "$STATE/log"
[[ ! -f $STATE/created && ! -f $STATE/moved ]]
[[ $(cat "$STATE/cursor-invisible") == false ]]
freeze_pid=$(tail -n1 "$TEST_DIR/freeze-pids")
! kill -0 "$freeze_pid" 2>/dev/null
(
  exec 8>"$TEST_DIR/retina-screenshot.lock"
  flock -n 8
)

: >"$STATE/log"
result=$(run_capture --window)
[[ -f $result ]]
grep -q 'picker windows' "$STATE/log"
grep -q 'grim -g 2920,100 600x500' "$STATE/log"
[[ ! -f $STATE/created && ! -f $STATE/moved ]]

# The picker only identifies a rectangle. Resolve its owner against the
# active workspace of each monitor, in both selection modes.
for mode in --region --window; do
  for fixture in inactive-overlap wrong-monitor second-monitor special-inactive special-clear special-other-output; do
    expected_monitor=DP-1
    [[ $fixture != second-monitor ]] || expected_monitor=DP-2
    result=$(MOCK_SELECTION_STATE=$fixture run_capture "$mode" --diagnose)
    jq -e --arg monitor "$expected_monitor" '.window == "0xdef" and .monitor == $monitor' \
      <<<"$result" >/dev/null
  done
  for fixture in inactive-only ambiguous unknown-output conflicting-workspace pinned-overlay pinned-partial \
    special-overlay special-partial special-after-picker special-after-create switched switched-after-create; do
    : >"$STATE/log"
    rm -f "$STATE/picker-returned"
    if MOCK_SELECTION_STATE=$fixture run_capture "$mode" >/dev/null 2>&1; then
      echo "expected selection failure ($mode, $fixture)" >&2; exit 1
    fi
    if grep -Eq 'moveworkspacetomonitor .*RETINA-|^grim |^wl-copy ' "$STATE/log"; then
      echo "invalid selection reached capture ($mode, $fixture)" >&2; exit 1
    fi
    if [[ $fixture != *after-create ]] && grep -q 'focuswindow address:0xdef' "$STATE/log"; then
      echo "invalid selection raised the target ($mode, $fixture)" >&2; exit 1
    fi
    [[ ! -f $STATE/created && ! -f $STATE/moved ]]
  done
done
result=$(MOCK_SELECTION_STATE=inactive-contained run_capture --region --diagnose)
jq -e '.window == "0xdef"' <<<"$result" >/dev/null

# Both Shell launchers opt in to reading the current persisted layout entry.
mkdir -p "$TEST_DIR/home/.config/omarchy"
settings="$TEST_DIR/home/.config/omarchy/shell.json"
for entry in \
  '"mark.retina-screenshot"' \
  '{"id":"mark.retina-screenshot","saveScreenshot":false}' \
  '{"id":"mark.retina-screenshot","copyToClipboard":false}' \
  '{"id":"mark.retina-screenshot","copyToClipboard":false,"saveScreenshot":false}' \
  '{"id":"mark.retina-screenshot","copyToClipboard":"true","saveScreenshot":null}'; do
  printf '{"version":1,"bar":{"layout":{"right":[%s]}}}\n' "$entry" >"$settings"
  : >"$STATE/log"
  case $entry in
    *'"saveScreenshot":false}'|*'"saveScreenshot":null}' ) save=0 ;;
    *) save=1 ;;
  esac
  case $entry in
    *'"copyToClipboard":false'*|*'"copyToClipboard":"true"'*) copy=0 ;;
    *) copy=1 ;;
  esac
  before=$(find "$OUT" -maxdepth 1 -type f | wc -l)
  if ((copy || save)); then
    run_capture --omarchy-settings >/dev/null
    [[ $(find "$OUT" -maxdepth 1 -type f | wc -l) == "$((before + save))" ]]
    [[ $(grep -c '^wl-copy ' "$STATE/log" || true) == "$copy" ]]
  else
    if run_capture --omarchy-settings >/dev/null 2>&1 ||
       grep -Eq '^(picker |hyprctl |grim |wl-copy )' "$STATE/log"; then
      echo "disabled destinations reached capture" >&2; exit 1
    fi
  fi
done
for malformed in '{}' '{"version":1,"bar":{"layout":{"left":["mark.retina-screenshot"],"right":["mark.retina-screenshot"]}}}'; do
  printf '%s\n' "$malformed" >"$settings"
  if run_capture --omarchy-settings >/dev/null 2>&1 ||
     grep -Eq '^(picker |hyprctl |grim |wl-copy )' "$STATE/log"; then
    echo "missing or conflicting settings reached capture" >&2; exit 1
  fi
done

: >"$STATE/log"
result=$(MOCK_LATE_Y_SHIFT=1 RETINASHOT_SETTLE_DELAY_OVERRIDE=0.5 run_capture)
[[ -f $result ]]
grep -q 'grim -g 3020,207 200x150' "$STATE/log"
[[ ! -f $STATE/created && ! -f $STATE/moved ]]

: >"$STATE/log"
result=$(MOCK_LATE_RESERVED=1 run_capture)
[[ -f $result ]]
grep -q 'reservation ready before workspace move' "$STATE/log"
! grep -q 'reservation missing before workspace move' "$STATE/log"
[[ ! -f $STATE/created && ! -f $STATE/moved ]]

: >"$STATE/log"
if MOCK_GRIM_FAIL=1 run_capture --window >/dev/null 2>&1; then
  echo "expected grim failure" >&2
  exit 1
fi
grep -q 'moveworkspacetomonitor name:1 DP-1' "$STATE/log"
grep -q 'freeze alive during workspace restore' "$STATE/log"
grep -q 'freeze alive during visual settle' "$STATE/log"
grep -q 'output remove RETINA-' "$STATE/log"
[[ ! -f $STATE/created && ! -f $STATE/moved ]]
[[ $(cat "$STATE/cursor-invisible") == false ]]
freeze_pid=$(tail -n1 "$TEST_DIR/freeze-pids")
! kill -0 "$freeze_pid" 2>/dev/null

: >"$STATE/log"
result=$(MOCK_PICKER_CANCEL=1 run_capture)
[[ -z $result ]]
freeze_pid=$(tail -n1 "$TEST_DIR/freeze-pids")
! kill -0 "$freeze_pid" 2>/dev/null

: >"$STATE/log"
start_seconds=$SECONDS
result=$(MOCK_PICKER_HANG=1 RETINASHOT_PICKER_TIMEOUT=0.2 run_capture)
[[ -z $result ]]
((SECONDS - start_seconds < 3))
picker_pid=$(cat "$STATE/picker-pid")
! kill -0 "$picker_pid" 2>/dev/null
freeze_pid=$(tail -n1 "$TEST_DIR/freeze-pids")
! kill -0 "$freeze_pid" 2>/dev/null
grep -q 'picker-stdin /dev/null' "$STATE/log"
(
  exec 8>"$TEST_DIR/retina-screenshot.lock"
  flock -n 8
)

# Cleanup must follow the target window when Omarchy renumbers the workspace.
: >"$STATE/log"
if MOCK_RENUMBER=1 run_capture >/dev/null 2>&1; then
  echo "expected renumbered capture to fail" >&2; exit 1
fi
grep -q 'moveworkspacetomonitor name:23 DP-1' "$STATE/log"
! grep -q 'moveworkspacetomonitor name:1 DP-1' "$STATE/log"
grep -q 'workspace name:23' "$STATE/log"
[[ ! -f $STATE/created && ! -f $STATE/moved ]]
rm -f "$STATE/renumbered"

# An interrupted or 1× frame must never reach the clipboard or screenshot directory.
for fixture in MOCK_GRIM_WRONG_SIZE MOCK_GRIM_MODE_LOST; do
  : >"$STATE/log"
  before=$(find "$OUT" -maxdepth 1 -type f | wc -l)
  if (export "$fixture=1"; run_capture >/dev/null 2>&1); then
    echo "expected invalid high-DPI frame to fail ($fixture)" >&2; exit 1
  fi
  [[ $(find "$OUT" -maxdepth 1 -type f | wc -l) == "$before" ]]
  ! grep -q '^wl-copy ' "$STATE/log"
  [[ ! -f $STATE/created && ! -f $STATE/moved ]]
  rm -f "$STATE/mode-lost"
done

# A failed capture still restores the current, renumbered workspace.
: >"$STATE/log"
if MOCK_RENUMBER=1 MOCK_GRIM_FAIL=1 run_capture >/dev/null 2>&1; then
  echo "expected capture failure" >&2; exit 1
fi
grep -q 'moveworkspacetomonitor name:23 DP-1' "$STATE/log"
[[ ! -f $STATE/created && ! -f $STATE/moved ]]
rm -f "$STATE/renumbered"

# TERM during repaint must also restore the renumbered workspace.
: >"$STATE/log"
if MOCK_RENUMBER=1 MOCK_INTERRUPT=1 RETINASHOT_SETTLE_DELAY_OVERRIDE=0.5 run_capture >/dev/null 2>&1; then
  echo "expected interrupted capture" >&2; exit 1
fi
grep -q 'moveworkspacetomonitor name:23 DP-1' "$STATE/log"
[[ ! -f $STATE/created && ! -f $STATE/moved ]]
rm -f "$STATE/renumbered"

# Keep only the recovery record when restoration fails, including clipboard-only captures.
for save_option in --save --no-save; do
  : >"$STATE/log"
  if MOCK_RESTORE_FAIL=1 run_capture "$save_option" >/dev/null 2>&1; then
    echo "expected restoration failure ($save_option)" >&2; exit 1
  fi
  grep -q '^grim -g ' "$STATE/log"
  [[ -f $STATE/created && -f $STATE/moved ]]
  ! grep -q 'output remove\|^wl-copy ' "$STATE/log"
  grep -q 'temporary output retained for recovery' "$STATE/log"
  recovery_dirs=("$TEST_DIR"/retina-screenshot.*/)
  [[ ${#recovery_dirs[@]} == 1 ]]
  jq -e '.temporaryOutput == "RETINA-SCREENSHOT" and .monitor == "DP-1"' \
    "${recovery_dirs[0]}state.json" >/dev/null
  [[ $(find "${recovery_dirs[0]}" -mindepth 1 -printf '%f\n') == state.json ]]
  freeze_pid=$(tail -n1 "$TEST_DIR/freeze-pids")
  ! kill -0 "$freeze_pid" 2>/dev/null
  (
    exec 8>"$TEST_DIR/retina-screenshot.lock"
    flock -n 8
  )
  rm -rf -- "${recovery_dirs[0]}"
  rm -f "$STATE/created" "$STATE/moved" "$STATE/output-name"
done

# Use the production QML watchdog arguments with short deadlines where needed.
# Exercise expiry during repaint and TERM during EXIT restoration.
cat >"$BIN/timeout" <<'MOCK'
#!/usr/bin/env bash
if [[ ${1:-} == --foreground ]]; then
  printf '%s\n' "$$" >"$MOCK_STATE/watchdog-pid"
fi
exec /usr/bin/timeout "$@"
MOCK
chmod +x "$BIN/timeout"
for launcher in Service.qml Panel.qml; do
  mapfile -t WATCHDOG < <(grep '"timeout",' "$ROOT/$launcher" | grep -o '"[^"]*"' | tr -d '"')
  [[ "${WATCHDOG[*]}" == 'timeout --foreground --signal=TERM --kill-after=75s 180s' ]]
  : >"$STATE/log"
  before=$(find "$OUT" -maxdepth 1 -type f | wc -l)
  status=0
  if [[ $launcher == Service.qml ]]; then
    WATCHDOG[4]=2s
    MOCK_RESTORE_DELAY=4 run_capture --delay 30 >/dev/null 2>&1 || status=$?
  else
    MOCK_RESTORE_DELAY=4 MOCK_SIGNAL_AT_RESTORE=1 MOCK_RESTORE_FAIL=1 \
      run_capture --no-save >/dev/null 2>&1 || status=$?
  fi
  [[ $status == 124 || $status == 130 ]]
  grep -q '^slow restoration completed$' "$STATE/log"
  if grep -q '^wl-copy ' "$STATE/log"; then
    echo "watchdog-interrupted capture reached the clipboard" >&2; exit 1
  fi
  [[ $(find "$OUT" -maxdepth 1 -type f | wc -l) == "$before" ]]
  if [[ $launcher == Panel.qml ]]; then
    grep -q '^grim -g ' "$STATE/log"
    [[ -f $STATE/created && -f $STATE/moved ]]
    recovery_dirs=("$TEST_DIR"/retina-screenshot.*/)
    [[ ${#recovery_dirs[@]} == 1 ]]
    [[ $(find "${recovery_dirs[0]}" -mindepth 1 -printf '%f\n') == state.json ]]
    rm -rf -- "${recovery_dirs[0]}"
    rm -f "$STATE/created" "$STATE/moved" "$STATE/output-name"
  else
    [[ ! -f $STATE/created && ! -f $STATE/moved ]]
    [[ -z $(find "$TEST_DIR" -name state.json) ]]
  fi
  (
    exec 8>"$TEST_DIR/retina-screenshot.lock"
    flock -n 8
  )
done

# Watchdog expiry while the picker is still writing must stop the picker
# group and release the lock without leaving a selection file behind.
WATCHDOG[4]=1s
: >"$STATE/log"
status=0
MOCK_PICKER_HANG=1 run_capture >/dev/null 2>&1 || status=$?
[[ $status == 124 ]]
picker_pid=$(cat "$STATE/picker-pid")
freeze_pid=$(tail -n1 "$TEST_DIR/freeze-pids")
for pid in "$picker_pid" "$freeze_pid"; do
  process_state=$(ps -o stat= -p "$pid" || true)
  [[ -z $process_state || $process_state == Z* ]]
done
[[ -z $(find "$TEST_DIR" -type d -name 'retina-screenshot.*') ]]
(
  exec 8>"$TEST_DIR/retina-screenshot.lock"
  flock -n 8
)
WATCHDOG=()

# Successful capture hides the pointer before sampling and restores it afterward.
: >"$STATE/log"
result=$(run_capture)
[[ -f $result && $(cat "$STATE/cursor-invisible") == false ]]
[[ $(cat "$STATE/pointer-position") == '400 300' ]]
awk '/keyword cursor:invisible true/ {hidden=1} /^grim / {if (!hidden) exit 1; captured=1} /keyword cursor:invisible false/ {if (!captured) exit 1; restored=1} END {if (!restored) exit 1}' "$STATE/log"

# Already-hidden cursors must stay hidden; never unconditionally show them.
rm -f "$STATE/cursor-invisible"
: >"$STATE/log"
result=$(MOCK_CURSOR_INITIAL=true run_capture)
[[ -f $result && $(cat "$STATE/cursor-invisible") == true ]]
! grep -q 'keyword cursor:invisible false' "$STATE/log"
rm -f "$STATE/cursor-invisible"

# TERM while hidden must unhide the pointer even before grim has started.
: >"$STATE/log"
if MOCK_CURSOR_INTERRUPT=1 run_capture >/dev/null 2>&1; then
  echo "expected capture interruption while cursor is hidden" >&2; exit 1
fi
[[ $(cat "$STATE/cursor-invisible") == false ]]
[[ ! -f $STATE/created && ! -f $STATE/moved ]]

# A failed hide must abort and restore, rather than save a pointer-bearing shot.
: >"$STATE/log"
if MOCK_CURSOR_HIDE_FAIL=1 run_capture >/dev/null 2>&1; then
  echo "expected cursor hide failure" >&2; exit 1
fi
! grep -q '^grim ' "$STATE/log"
[[ $(cat "$STATE/cursor-invisible") == false ]]
[[ ! -f $STATE/created && ! -f $STATE/moved ]]

printf 'ok: capture, picker, lock, cursor, restoration, and watchdog cleanup paths\n'
