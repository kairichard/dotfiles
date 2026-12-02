#!/usr/bin/env bash

LOCAL_TIME=$(date '+%a %d %b %H:%M')
DXB_TIME=$(TZ='Asia/Dubai' date '+%H:%M')
UTC_TIME=$(TZ='UTC' date '+%H:%M')

sketchybar -m --set $NAME label="$LOCAL_TIME | DXB $DXB_TIME | UTC $UTC_TIME"
