#!/bin/sh
LOG=/app/logs/tdarr-swap.log
touch "$LOG"
chmod 0666 "$LOG"
exec tail -n 0 -F "$LOG"
