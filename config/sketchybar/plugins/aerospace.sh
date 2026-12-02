#!/usr/bin/env bash
#
# AeroSpace strip for sketchybar: workspaces grouped by monitor, one icon per
# app inside each workspace (badge = window count) and the focused window.
#
#   AeroSpace   exec-on-workspace-change ─┐
#   AeroSpace   on-focus-changed ─────────┼─▶ sketchybar --trigger aerospace_change ─┐
#   sketchybar  front_app_switched, system_woke, display_change, routine ───────────┼─▶ aerospace.sh render
#                                                                                   │
#        ┌──────────────────────────────────────────────────────────────────────────┘
#        ▼  bar, left side
#      ╭───╮
#      │ 2 │ ▣ ▣² ▣   3   4   9⁷  │  7 ▣          ▣ window title
#      ╰───╯          │       │   │  ╰ visible on another monitor: accent outline, apps shown
#        │            │       │   ╰ divider: next monitor
#        │            │       ╰ collapsed: window count as a badge
#        │            ╰ empty: dimmed
#        ╰ focused: accent fill, apps shown
#
# Every run reads the complete state from the aerospace CLI and reconciles the
# bar against it in one batched sketchybar message: add, update, reorder,
# remove. Nothing is cached, so the bar cannot drift from AeroSpace.
#
# Subcommands, wired up in sketchybarrc:
#   render                      reconcile the strip and the focused window item
#   workspace-click <ws>        left button: focus the workspace; right: move the focused window there
#   app-click <ws> <app-key>    focus the next window of that app in that workspace (cycles)
#
# Runs on /bin/bash 3.2: no associative arrays, the grouping is done in awk.
set -eu -o pipefail

SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
# shellcheck source=../colors.sh
source "$(dirname "$SELF")/../colors.sh"

TITLE_ITEM=focused_window            # created by sketchybarrc; the strip is kept directly before it
LOCK_DIR=/tmp/sketchybar-aerospace.lock
LOCK_STALE_SECONDS=10
SEP=$'\x1f'                          # field separator for aerospace output; unlike tab, read keeps empty fields
NO_BUNDLE_ID=NULL-APP-BUNDLE-ID      # what aerospace prints for apps that are not bundles
NO_FOCUS_MESSAGE="No window is focused"
NO_SERVER_MESSAGE="connect to AeroSpace server"
APP_NAME_KEY_PREFIX=name:            # app key for apps without a bundle id: name:<app-name>

QUERY_TIMEOUT=3                      # seconds; AeroSpace hangs on windows whose app stopped responding
TIMEOUT_STATUS=142                   # exit status of a process killed by SIGALRM

WS_FONT="Hack Nerd Font:Bold:14.0"
BADGE_FONT="Hack Nerd Font:Bold:10.0"
APP_ICON_SCALE=0.5
FALLBACK_APP_ICON=󰖯                  # apps without a bundle have no icon to load
DIVIDER_ICON=│

LOCK_HELD=0
TMP_DIR=""
EXISTING_ITEMS=""                    # newline-separated names of the items currently in the bar
AEROSPACE_DOWN=0                     # AeroSpace server unreachable: the strip renders empty

cleanup() {
  if [ -n "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
  if [ "$LOCK_HELD" = 1 ]; then
    rm -rf "$LOCK_DIR"
  fi
}
trap cleanup EXIT

# ---------------------------------------------------------------- locking
# sketchybar starts one process per event. A workspace switch fires three
# events within milliseconds; without the lock the stalest render could win.
acquire_lock() {
  until mkdir "$LOCK_DIR" 2>/dev/null; do
    if lock_is_stale; then
      rm -rf "$LOCK_DIR"
      continue
    fi
    # A render is running: ask it for one more pass and leave.
    if touch "$LOCK_DIR/rerun" 2>/dev/null; then
      exit 0
    fi
  done
  LOCK_HELD=1
}

lock_is_stale() {
  local mtime
  mtime=$(stat -f %m "$LOCK_DIR" 2>/dev/null) || return 1
  [ $(( $(date +%s) - mtime )) -gt "$LOCK_STALE_SECONDS" ]
}

render() {
  acquire_lock
  TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/sketchybar-aerospace.XXXXXX")
  while :; do
    rm -f "$LOCK_DIR/rerun"
    reconcile
    # rmdir fails only when a rerun request arrived during reconcile.
    if rmdir "$LOCK_DIR" 2>/dev/null; then
      LOCK_HELD=0
      return 0
    fi
  done
}

# ---------------------------------------------------------------- state
# Runs a command with a deadline. macOS has no timeout(1); the alarm survives
# the exec, so the command itself dies with TIMEOUT_STATUS.
with_timeout() {
  perl -e 'alarm shift; exec @ARGV' "$QUERY_TIMEOUT" "$@"
}

# The queries run concurrently; each aerospace call costs tens of milliseconds.
# AeroSpace not running is a state, not an error: the strip renders empty and
# the routine run fills it again once the server is back.
fetch_state() {
  local pids=() pid status failed=0
  AEROSPACE_DOWN=0
  : > "$TMP_DIR/stderr"
  with_timeout aerospace list-workspaces --monitor all --format "%{workspace}${SEP}%{monitor-id}" > "$TMP_DIR/workspaces" 2>> "$TMP_DIR/stderr" & pids+=($!)
  with_timeout aerospace list-workspaces --monitor all --visible > "$TMP_DIR/visible" 2>> "$TMP_DIR/stderr" & pids+=($!)
  with_timeout aerospace list-workspaces --focused > "$TMP_DIR/focused" 2>> "$TMP_DIR/stderr" & pids+=($!)
  with_timeout aerospace list-windows --all --format "%{workspace}${SEP}%{app-bundle-id}${SEP}%{app-name}" > "$TMP_DIR/windows" 2>> "$TMP_DIR/stderr" & pids+=($!)
  focused_window "%{app-bundle-id}${SEP}%{app-name}${SEP}%{window-title}" > "$TMP_DIR/focused_window" 2>> "$TMP_DIR/stderr" & pids+=($!)
  sketchybar --query bar > "$TMP_DIR/bar" & pids+=($!)
  for pid in "${pids[@]}"; do
    status=0
    wait "$pid" || status=$?
    if [ "$status" -eq "$TIMEOUT_STATUS" ]; then
      echo "aerospace query timed out after ${QUERY_TIMEOUT}s" >> "$TMP_DIR/stderr"
    fi
    if [ "$status" -ne 0 ]; then
      failed=1
    fi
  done
  EXISTING_ITEMS=$(jq -r '.items[]' "$TMP_DIR/bar")
  if [ "$failed" -eq 0 ]; then
    return 0
  fi
  if grep -q "$NO_SERVER_MESSAGE" "$TMP_DIR/stderr"; then
    AEROSPACE_DOWN=1
    return 0
  fi
  sort -u "$TMP_DIR/stderr" >&2
  return 1
}

# Prints the focused window in the given aerospace format, nothing when no
# window is focused (an empty workspace), and fails on anything else.
focused_window() {
  local out status=0
  out=$(with_timeout aerospace list-windows --focused --format "$1" 2>&1) || status=$?
  if [ "$status" -eq 0 ]; then
    printf '%s\n' "$out"
    return 0
  fi
  if [ "$out" = "$NO_FOCUS_MESSAGE" ]; then
    return 0
  fi
  if [ "$status" -eq "$TIMEOUT_STATUS" ]; then
    out="timed out after ${QUERY_TIMEOUT}s"
  fi
  printf 'aerospace list-windows --focused: %s\n' "$out" >&2
  return 1
}

# ---------------------------------------------------------------- plan
# Turns the raw state into one line per bar element, in bar order:
#   monitor <id>
#   ws      <item> <workspace> <focused|visible|occupied|empty> <window-count>
#   app     <item> <workspace> <app-key> <bundle-id> <window-count> <expanded 0|1>
build_plan() {
  {
    echo "## workspaces"; cat "$TMP_DIR/workspaces"
    echo "## visible";    cat "$TMP_DIR/visible"
    echo "## focused";    cat "$TMP_DIR/focused"
    echo "## windows";    cat "$TMP_DIR/windows"
  } | awk -F "$SEP" -v OFS="$SEP" -v no_bundle="$NO_BUNDLE_ID" -v name_prefix="$APP_NAME_KEY_PREFIX" '
    function id(s) { gsub(/[^A-Za-z0-9._-]/, "_", s); return s }
    /^## / { section = substr($0, 4); next }
    $0 == "" { next }
    section == "workspaces" { n++; ws[n] = $1; mon[n] = $2 + 0; if (mon[n] > maxmon) maxmon = mon[n]; next }
    section == "visible"    { visible[$1] = 1; next }
    section == "focused"    { focused = $1; next }
    section == "windows" {
      w = $1; bundle = $2; app = $3
      key = (bundle == no_bundle) ? (name_prefix app) : bundle
      if (!((w, key) in count)) {
        napps[w]++
        order[w, napps[w]] = key
        appbundle[w, key] = bundle
      }
      count[w, key]++
      total[w]++
      next
    }
    END {
      for (m = 1; m <= maxmon; m++) {
        started = 0
        for (i = 1; i <= n; i++) {
          if (mon[i] != m) continue
          if (!started) { print "monitor", m; started = 1 }
          w = ws[i]
          if (w == focused) state = "focused"
          else if (w in visible) state = "visible"
          else if (total[w] > 0) state = "occupied"
          else state = "empty"
          expanded = (state == "focused" || state == "visible") ? 1 : 0
          print "ws", "workspace." id(w), w, state, total[w] + 0
          for (k = 1; k <= napps[w]; k++) {
            key = order[w, k]
            print "app", "workspace." id(w) ".app." id(key), w, key, appbundle[w, key], count[w, key], expanded
          }
        }
      }
    }'
}

# ---------------------------------------------------------------- reconcile
in_list() {   # $1 newline-separated list, $2 entry
  case $'\n'"$1"$'\n' in
    *$'\n'"$2"$'\n'*) return 0 ;;
  esac
  return 1
}

reconcile() {
  fetch_state
  local plan=""
  if [ "$AEROSPACE_DOWN" -eq 0 ]; then
    plan=$(build_plan)
  fi

  local args=() desired=() desired_nl=""
  local kind f1 f2 f3 f4 f5 f6 item click groups=0

  while IFS=$SEP read -r kind f1 f2 f3 f4 f5 f6; do
    if [ -z "$kind" ]; then
      continue
    fi
    case $kind in
      monitor)
        groups=$((groups + 1))
        if [ "$groups" -eq 1 ]; then
          continue
        fi
        item=divider.$f1
        desired+=("$item")
        if ! in_list "$EXISTING_ITEMS" "$item"; then
          args+=(--add item "$item" left
                 --set "$item" icon="$DIVIDER_ICON" icon.font="$WS_FONT" icon.color="$TEXT_MUTED_COLOR"
                       icon.padding_left=6 icon.padding_right=0 label.drawing=off
                       padding_left=0 padding_right=0)
        fi
        ;;
      ws)
        item=$f1
        desired+=("$item")
        if ! in_list "$EXISTING_ITEMS" "$item"; then
          printf -v click '%q workspace-click %q' "$SELF" "$f2"
          args+=(--add item "$item" left
                 --set "$item" icon="$f2" icon.font="$WS_FONT" icon.padding_left=7
                       label.font="$BADGE_FONT" label.color="$TEXT_COLOR" label.padding_left=0 label.padding_right=7 label.y_offset=4
                       background.height=21 background.corner_radius=5
                       padding_left=6 padding_right=0 click_script="$click")
        fi
        # Collapsed workspaces carry their window count as a badge; expanded ones show the apps instead.
        if [ "$f4" -gt 0 ] && [ "$f3" != focused ] && [ "$f3" != visible ]; then
          args+=(--set "$item" label="$f4" label.drawing=on icon.padding_right=1)
        else
          args+=(--set "$item" label.drawing=off icon.padding_right=7)
        fi
        case $f3 in
          focused)  args+=(icon.color="$ACCENT_TEXT_COLOR" background.drawing=on background.color="$ACCENT_COLOR" background.border_width=0) ;;
          visible)  args+=(icon.color="$ACCENT_COLOR" background.drawing=on background.color=0x00000000 background.border_width=1 background.border_color="$ACCENT_COLOR") ;;
          occupied) args+=(icon.color="$TEXT_COLOR" background.drawing=off) ;;
          empty)    args+=(icon.color="$TEXT_MUTED_COLOR" background.drawing=off) ;;
          *) echo "unknown workspace state: $f3" >&2; return 1 ;;
        esac
        ;;
      app)
        item=$f1
        desired+=("$item")
        if ! in_list "$EXISTING_ITEMS" "$item"; then
          printf -v click '%q app-click %q %q' "$SELF" "$f2" "$f3"
          args+=(--add item "$item" left
                 --set "$item" icon.padding_left=3 icon.padding_right=0
                       label.font="$BADGE_FONT" label.color="$TEXT_COLOR" label.padding_left=0 label.padding_right=1 label.y_offset=4
                       background.drawing=off padding_left=0 padding_right=0 click_script="$click")
          if [ "$f4" = "$NO_BUNDLE_ID" ]; then
            args+=(icon="$FALLBACK_APP_ICON" icon.font="$WS_FONT" icon.color="$TEXT_COLOR")
          else
            args+=(icon="" icon.background.drawing=on icon.background.image="app.$f4" icon.background.image.scale="$APP_ICON_SCALE")
          fi
        fi
        if [ "$f6" -eq 1 ]; then
          args+=(--set "$item" drawing=on)
        else
          args+=(--set "$item" drawing=off)
        fi
        if [ "$f5" -gt 1 ]; then
          args+=(label="$f5" label.drawing=on)
        else
          args+=(label.drawing=off)
        fi
        ;;
      *) echo "unknown plan entry: $kind" >&2; return 1 ;;
    esac
  done <<< "$plan"
  # bash 3.2 treats an empty array as unbound under set -u, hence the guards.
  if [ "${#desired[@]}" -gt 0 ]; then
    desired_nl=$(printf '%s\n' "${desired[@]}")
  fi

  # Drop items of vanished workspaces and apps; remember the surviving order.
  local current="" it
  while read -r it; do
    case $it in
      workspace.*|divider.*) ;;
      *) continue ;;
    esac
    if in_list "$desired_nl" "$it"; then
      current+="$it"$'\n'
    else
      args+=(--remove "$it")
    fi
  done <<< "$EXISTING_ITEMS"
  current=${current%$'\n'}

  # Items appeared or the order changed: rebuild the chain in front of the title.
  if [ "${#desired[@]}" -gt 0 ] && [ "$current" != "$desired_nl" ]; then
    if in_list "$EXISTING_ITEMS" "$TITLE_ITEM"; then
      args+=(--move "${desired[0]}" before "$TITLE_ITEM")
    fi
    local prev=""
    for it in "${desired[@]}"; do
      if [ -n "$prev" ]; then
        args+=(--move "$it" after "$prev")
      fi
      prev=$it
    done
  fi

  if in_list "$EXISTING_ITEMS" "$TITLE_ITEM"; then
    local bundle="" name="" title=""
    if [ -s "$TMP_DIR/focused_window" ]; then
      IFS=$SEP read -r bundle name title < "$TMP_DIR/focused_window"
    fi
    if [ -z "$name" ]; then
      args+=(--set "$TITLE_ITEM" drawing=off)
    else
      if [ -z "$title" ]; then
        title=$name
      fi
      args+=(--set "$TITLE_ITEM" drawing=on label="$title")
      if [ "$bundle" = "$NO_BUNDLE_ID" ]; then
        args+=(icon="$FALLBACK_APP_ICON" icon.background.drawing=off)
      else
        args+=(icon="" icon.background.drawing=on icon.background.image="app.$bundle")
      fi
    fi
  fi

  if [ "${#args[@]}" -gt 0 ]; then
    sketchybar "${args[@]}"
  fi
}

# ---------------------------------------------------------------- clicks
workspace_click() {   # $1 workspace; sketchybar passes the mouse button in BUTTON
  case ${BUTTON:-left} in
    right) aerospace move-node-to-workspace "$1" ;;
    *)     aerospace workspace "$1" ;;
  esac
  sketchybar --trigger aerospace_change
}

app_click() {         # $1 workspace, $2 app key
  local ids focused rotated id err
  ids=$(app_window_ids "$1" "$2")
  if [ -z "$ids" ]; then
    echo "no windows of $2 in workspace $1" >&2
    return 1
  fi
  focused=$(focused_window '%{window-id}')
  # Start after the focused window so repeated clicks cycle through the app's windows.
  rotated=$(printf '%s\n' "$ids" | awk -v focused="$focused" '
    { ids[NR] = $0; if ($0 == focused) at = NR }
    END { for (i = 1; i <= NR; i++) print ids[(at + i - 1) % NR + 1] }')
  # AeroSpace keeps listing windows of apps that stopped responding but refuses
  # to focus them; skip those and say so.
  for id in $rotated; do
    if err=$(with_timeout aerospace focus --window-id "$id" 2>&1); then
      sketchybar --trigger aerospace_change
      return 0
    fi
    echo "focus --window-id $id: $err" >&2
  done
  echo "no focusable window of $2 in workspace $1" >&2
  return 1
}

app_window_ids() {    # $1 workspace, $2 app key → window ids in aerospace order
  case $2 in
    "$APP_NAME_KEY_PREFIX"*)
      aerospace list-windows --workspace "$1" --format "%{app-name}${SEP}%{window-id}" \
        | awk -F "$SEP" -v name="${2#"$APP_NAME_KEY_PREFIX"}" '$1 == name { print $2 }'
      ;;
    *)
      aerospace list-windows --workspace "$1" --app-bundle-id "$2" --format '%{window-id}'
      ;;
  esac
}

# ---------------------------------------------------------------- main
main() {
  case ${1:-} in
    render)          render ;;
    workspace-click) workspace_click "$2" ;;
    app-click)       app_click "$2" "$3" ;;
    *)
      echo "usage: $0 render | workspace-click <workspace> | app-click <workspace> <app-key>" >&2
      exit 2
      ;;
  esac
}

main "$@"
