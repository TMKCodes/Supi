#!/usr/bin/env bash
# Starts the app like a user would, and waits until it has made its database. That
# takes the encrypted SQLite, the system's key store, the plugins and a window.
set -u
program=$1
case "$RUNNER_OS" in
  Linux) data="$HOME/.local/share/chat.burrow.burrow" ;;
  macOS) data="$HOME/Library/Containers/chat.burrow.burrow/Data/Library/Application Support/chat.burrow.burrow" ;;
  Windows) data="$(cygpath "$LOCALAPPDATA")/Supi/Supi" ;;
esac
if [ "$RUNNER_OS" = Linux ]; then
  dbus-run-session -- bash -c '
    echo | gnome-keyring-daemon --unlock --components=secrets > /dev/null
    exec xvfb-run -a -s "-screen 0 1024x900x24" "$0"' "$program" > app.log 2>&1 &
else
  "$program" > app.log 2>&1 &
fi
app=$!
for _ in $(seq 60); do
  [ -s "$data/burrow.db" ] && break
  sleep 1
done
sleep 5
cat app.log
kill -0 $app || { echo "::error::It ended by itself"; exit 1; }
kill $app
if [ ! -s "$data/burrow.db" ]; then
  ls -la "$data"
  echo "::error::It made no database"
  exit 1
fi
if head -c 15 "$data/burrow.db" | grep -q "SQLite format"; then
  echo "::error::The database is not encrypted"
  exit 1
fi
