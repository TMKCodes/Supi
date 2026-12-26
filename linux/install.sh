#!/bin/sh
# Puts Supi into the menu of the current user. Run it again after an update.
set -e
cd "$(dirname "$0")"
apps="${XDG_DATA_HOME:-$HOME/.local/share}"
mkdir -p "$apps/applications" "$apps/icons/hicolor/256x256/apps"
cp chat.burrow.burrow.png "$apps/icons/hicolor/256x256/apps/"
sed "s|^Exec=.*|Exec=\"$PWD/supi\"|" supi.desktop > "$apps/applications/chat.burrow.burrow.desktop"
echo "Supi is in your menu now. Keep this folder where it is."
