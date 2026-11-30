#!/bin/zsh
# Builds nightshift-plus and (re)starts it as a login agent.
# Uninstall: launchctl bootout gui/$UID/com.user.nightshiftplus
#            rm ~/Library/LaunchAgents/com.user.nightshiftplus.plist ~/bin/nightshift-plus
set -euo pipefail

LABEL=com.user.nightshiftplus
SRC="${0:A:h}"
DEST="$HOME/Library/Application Support/NightShiftPlus"
BIN="$DEST/nightshift-plus"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/nightshift-plus.log"

mkdir -p "$DEST" "$HOME/bin" "$HOME/Library/LaunchAgents"
swiftc -O "$SRC/main.swift" -o "$BIN.new"
mv -f "$BIN.new" "$BIN"
ln -sf "$BIN" "$HOME/bin/nightshift-plus"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$BIN</string>
        <string>run</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
    <key>StandardOutPath</key>
    <string>$LOG</string>
    <key>StandardErrorPath</key>
    <string>$LOG</string>
</dict>
</plist>
EOF

launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
for _ in {1..20}; do
    launchctl print "gui/$UID/$LABEL" >/dev/null 2>&1 || break
    sleep 0.25
done
launchctl bootstrap "gui/$UID" "$PLIST"
echo "Installed. Try: nightshift-plus status"
