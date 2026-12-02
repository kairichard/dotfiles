#!/usr/bin/env bash

# Claude session watcher for SketchyBar
# Creates separate items per session for per-project coloring
# ● = busy (green), ○ = waiting (yellow)

STATE_FILE="/tmp/claude_sessions.json"
ITEMS_FILE="/tmp/claude_sessions_items.txt"

GREEN=0xffa3be8c    # waiting - nothing to do
YELLOW=0xffebcb8b   # busy - working
ORANGE=0xffd08770   # permission - needs approval
RED=0xffbf616a      # edit - needs edit approval
GRAY=0xff4c566a
BG=0xff57627A

# Get current tracked items
CURRENT_ITEMS=""
if [[ -f "$ITEMS_FILE" ]]; then
    CURRENT_ITEMS=$(cat "$ITEMS_FILE")
fi

cleanup_items() {
    for item in $CURRENT_ITEMS; do
        sketchybar --remove "$item" 2>/dev/null
    done
    echo "" > "$ITEMS_FILE"
}

# Check if state file exists or no jq
if [[ ! -f "$STATE_FILE" ]] || ! command -v jq &>/dev/null; then
    cleanup_items
    sketchybar --set "$NAME" icon="󰚩" icon.color=$GRAY label="" drawing=on
    exit 0
fi

TOTAL_SESSIONS=$(jq '.sessions | length' "$STATE_FILE" 2>/dev/null || echo 0)

if [[ "$TOTAL_SESSIONS" -eq 0 ]]; then
    cleanup_items
    sketchybar --set "$NAME" icon="󰚩" icon.color=$GRAY label="" drawing=on
    exit 0
fi

# Hide main item - we'll use dynamic items only
sketchybar --set "$NAME" drawing=off

NEW_ITEMS=""

# Process each session
while IFS= read -r line; do
    PROJECT=$(echo "$line" | cut -d'|' -f1)
    STATUS=$(echo "$line" | cut -d'|' -f2)

    SAFE_PROJECT=$(echo "$PROJECT" | tr -cd 'a-zA-Z0-9_-')
    ITEM_NAME="claude.${SAFE_PROJECT}"
    NEW_ITEMS="$NEW_ITEMS $ITEM_NAME"

    case "$STATUS" in
        busy)
            SYMBOL="●"
            COLOR=$YELLOW
            ;;
        waiting)
            SYMBOL="○"
            COLOR=$GREEN
            ;;
        permission)
            SYMBOL="◉"
            COLOR=$ORANGE
            ;;
        edit)
            SYMBOL="◉"
            COLOR=$RED
            ;;
        *)
            SYMBOL="○"
            COLOR=$GRAY
            ;;
    esac

    # Create item if doesn't exist
    if ! sketchybar --query "$ITEM_NAME" &>/dev/null; then
        sketchybar --add item "$ITEM_NAME" right \
            --set "$ITEM_NAME" \
                icon.font="Hack Nerd Font:Bold:12.0" \
                label.font="Hack Nerd Font:Bold:12.0" \
                background.color=$BG \
                background.height=21 \
                background.corner_radius=5 \
                background.padding_right=7
    fi

    sketchybar --set "$ITEM_NAME" \
        icon="$SYMBOL" \
        icon.color="$COLOR" \
        icon.padding_left=8 \
        icon.padding_right=2 \
        label="$PROJECT" \
        label.color="$COLOR" \
        label.padding_right=8 \
        drawing=on
done < <(jq -r '.sessions | to_entries[] | .value.project + "|" + .value.status' "$STATE_FILE" 2>/dev/null)

# Add icon item (added last = appears leftmost)
ICON_ITEM="claude.icon"
NEW_ITEMS="$NEW_ITEMS $ICON_ITEM"

if ! sketchybar --query "$ICON_ITEM" &>/dev/null; then
    sketchybar --add item "$ICON_ITEM" right
fi

sketchybar --set "$ICON_ITEM" \
    icon="󰚩" \
    icon.font="Hack Nerd Font:Bold:14.0" \
    icon.padding_left=8 \
    icon.padding_right=8 \
    label="" \
    background.color=$BG \
    background.height=21 \
    background.corner_radius=5 \
    drawing=on

# Remove items that no longer exist
for item in $CURRENT_ITEMS; do
    if [[ ! " $NEW_ITEMS " =~ " $item " ]]; then
        sketchybar --remove "$item" 2>/dev/null
    fi
done

# Save current items
echo "$NEW_ITEMS" > "$ITEMS_FILE"
