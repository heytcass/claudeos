#!/usr/bin/env bash
# Live check of the window tools on the real desktop. The unit tests
# (*.test.ts) prove the logic against a simulated Hyprland; this proves the
# real one takes the same commands, which is where both window bugs were
# found (2026-12-23).
#
#   bash plugin/tests/live-windows.sh            # the plugin in this checkout
#
# It opens two throwaway terminals on an empty workspace, has a headless
# Claude session call each acting tool on them in a fixed order, checks every
# raw tool result, and closes them. Your own windows are never named. One
# step pins a throwaway window, which shows it on your screen for a few
# seconds. It ends by checking that focus and the visible workspace are where
# they started. It needs a live Hyprland session, so it is not run in CI, and
# it spends a little model usage (about twenty tool calls).
set -euo pipefail

plugin_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
for need in hyprctl jq claude ghostty; do
  command -v "$need" >/dev/null || { echo "live-windows: $need is not on PATH" >&2; exit 2; }
done
hyprctl version >/dev/null 2>&1 || { echo "live-windows: no Hyprland session here" >&2; exit 2; }

a_class=claudeos.livetest.a
b_class=claudeos.livetest.b
work=$(mktemp -d)

address_of() { hyprctl -j clients | jq -r --arg c "$1" '.[] | select(.class == $c) | .address' | head -n1; }
focused() { hyprctl -j activewindow | jq -r '.address // ""'; }
shown() { hyprctl -j monitors | jq -c '[.[] | {name, workspace: .activeWorkspace.name}]'; }

cleanup() {
  for class in "$a_class" "$b_class"; do
    address=$(address_of "$class")
    [ -n "$address" ] && hyprctl dispatch "hl.dsp.window.close({ window = \"address:$address\" })" >/dev/null 2>&1 || true
  done
  if [ -n "${LIVE_KEEP:-}" ]; then echo "live-windows: session log kept in $work"; else rm -rf "$work"; fi
}
trap cleanup EXIT

# An empty workspace to work on, and a second one to move a window to.
used=$(hyprctl -j workspaces | jq -r '.[].name')
spare=()
for candidate in 9 8 7 6 5; do
  grep -qx "$candidate" <<<"$used" || spare+=("$candidate")
done
[ "${#spare[@]}" -ge 2 ] || { echo "live-windows: need two empty workspaces among 5-9" >&2; exit 2; }
home=${spare[0]}
other=${spare[1]}

focus_before=$(focused)
shown_before=$(shown)

for class in "$a_class" "$b_class"; do
  hyprctl dispatch "hl.dsp.exec_cmd(\"ghostty --class=$class -e sleep 600\", { workspace = \"$home silent\" })" >/dev/null
  for _ in $(seq 1 40); do
    [ -n "$(address_of "$class")" ] && break
    sleep 0.25
  done
  [ -n "$(address_of "$class")" ] || { echo "live-windows: the throwaway window $class did not open" >&2; exit 2; }
done

# Each line: the call the session makes, then the pattern its result must match.
steps=(
  "window_swap window='$a_class' with='$b_class'|^Swapped:"
  "window_resize window='$a_class' width=700 height=1032|tiled, 700x"
  "window_resize window='$b_class' width=700 height=1032|tiled, 700x"
  "window_move window='$b_class' direction='left'|^Moved: .*tiled"
  "window_set window='$b_class' floating=true|^Now: .*floating"
  "window_resize window='$b_class' width=800 height=600|floating, 800x600"
  "window_move window='$b_class' x=100 y=100|800x600 at 100,100"
  "window_set window='$a_class' fullscreen='maximized'|tiled, maximized"
  "window_set window='$a_class' fullscreen='fullscreen'|tiled, fullscreen"
  "window_set window='$a_class' fullscreen='off'|^Now: [^,]*\\[workspace $home on [^,]*, tiled, [0-9]"
  "window_set window='$b_class' pinned=true|floating, pinned"
  "window_set window='$b_class' pinned=false|^Now: .*floating, [0-9]"
  "window_move window='$b_class' workspace=$other|workspace $other on"
  "window_move window='$b_class' workspace='not a name!'|Nothing was changed"
  "window_move window='$a_class' monitor='NOPE-1'|No monitor named"
  "window_focus window='claudeos.livetest'|matches 2 windows. Nothing was changed"
  "window_close window='$b_class'|^Closed $b_class"
  "window_close window='$a_class'|^Closed $a_class"
)

prompt="You are running a fixed tool check. Make exactly these tool calls, in this order, one at a time. Each tool's full name is mcp__claudeos__ followed by the name shown. Call nothing else, skip none, retry none, whatever a result says. Then reply with the single word done."
number=0
for step in "${steps[@]}"; do
  number=$((number + 1))
  prompt+=$'\n'"$number. ${step%%|*}"
done

echo "live-windows: ${#steps[@]} calls on two throwaway windows (workspace $home)..."
(cd "$work" && claude -p "$prompt" \
  --plugin-dir "$plugin_dir" \
  --allowedTools 'mcp__claudeos__window_swap,mcp__claudeos__window_resize,mcp__claudeos__window_move,mcp__claudeos__window_set,mcp__claudeos__window_focus,mcp__claudeos__window_close' \
  --model sonnet --output-format stream-json --verbose >"$work/run.jsonl" 2>"$work/run.err") || true

# The results of the claudeos calls only, in order: the session may first make
# a call of its own to load the tools, and that is not one of the steps.
jq -sc '
  ([.[] | select(.type == "assistant") | .message.content[]?
    | select(.type == "tool_use" and (.name | startswith("mcp__claudeos__"))) | .id]) as $ours
  | .[] | select(.type == "user") | .message.content[]?
  | select(.type == "tool_result" and (.tool_use_id as $id | $ours | index($id)))
  | (.content | if type == "array" then map(.text? // "") | join("") else . end)' \
  "$work/run.jsonl" >"$work/results" || true

failed=0
got=$(wc -l <"$work/results")
if [ "$got" -ne "${#steps[@]}" ]; then
  echo "FAIL  the session made $got tool calls, expected ${#steps[@]}"
  failed=1
fi
number=0
for step in "${steps[@]}"; do
  number=$((number + 1))
  result=$(sed -n "${number}p" "$work/results" | jq -r '.' 2>/dev/null || true)
  if grep -Eq -- "${step#*|}" <<<"$result"; then
    echo "ok    ${step%%|*}"
  else
    echo "FAIL  ${step%%|*}"
    echo "      wanted: ${step#*|}"
    echo "      got:    ${result:-(no result)}"
    failed=1
  fi
done

sleep 0.5
if [ "$(focused)" = "$focus_before" ]; then echo "ok    focus is on the window that had it"; else echo "FAIL  focus moved to another window"; failed=1; fi
if [ "$(shown)" = "$shown_before" ]; then echo "ok    every monitor shows the workspace it did"; else echo "FAIL  a monitor now shows a different workspace"; failed=1; fi

[ "$failed" -eq 0 ] && echo "live-windows: all passed" || echo "live-windows: FAILED"
exit "$failed"
