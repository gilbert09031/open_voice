#!/bin/bash
# Removes the installed app. User data is kept; the folders that remain are listed.
set -euo pipefail
source "$(cd "$(dirname "$0")" && pwd)/common.sh"

if [[ -e "$INSTALLED" || -L "$INSTALLED" ]]; then
    require_ours "$INSTALLED"
    INSTALLED="$(cd "$INSTALL_DIR" && pwd -P)/VoiceInput.app"
    quit_app "$INSTALLED"
    rm -rf "$INSTALLED"
    echo "Removed $INSTALLED"
else
    echo "Not installed at $INSTALLED"
fi

echo
echo "Data that remains (delete by hand if you no longer need it):"
found=0
for path in \
    "$HOME/Library/Application Support/VoiceInput" \
    "$HOME/Library/Application Support/$BUNDLE_ID" \
    "$HOME/Library/Preferences/$BUNDLE_ID.plist" \
    "$HOME/Library/Caches/$BUNDLE_ID" \
    "$HOME/Library/HTTPStorages/$BUNDLE_ID" \
    "$HOME/Library/Saved Application State/$BUNDLE_ID.savedState"; do
    if [[ -e "$path" ]]; then echo "  $path"; found=1; fi
done
[[ $found == 1 ]] || echo "  (none found)"
echo "Microphone and Accessibility entries may remain in System Settings > Privacy & Security."
