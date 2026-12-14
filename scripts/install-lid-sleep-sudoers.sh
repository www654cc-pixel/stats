#!/usr/bin/env bash
set -euo pipefail

# Installs (or uninstalls with --uninstall) a minimal, scoped sudoers rule
# allowing Stats to toggle macOS `pmset -a disablesleep 0/1` without a password.
#
# Usage:
#   sudo bash scripts/install-lid-sleep-sudoers.sh
#   sudo bash scripts/install-lid-sleep-sudoers.sh --uninstall

RULE_PATH="/etc/sudoers.d/stats-lid-sleep"

if [[ "${1:-}" == "--uninstall" ]]; then
    if [[ $EUID -ne 0 ]]; then
        echo "Please run with sudo: sudo bash $0 --uninstall" >&2
        exit 1
    fi
    rm -f "$RULE_PATH"
    /usr/bin/pmset -a disablesleep 0
    echo "Removed $RULE_PATH and restored pmset disablesleep=0."
    exit 0
fi

TARGET_USER="${1:-${SUDO_USER:-$(id -un)}}"

if [[ $EUID -ne 0 ]]; then
    echo "Please run with sudo: sudo bash $0" >&2
    exit 1
fi

if [[ "$TARGET_USER" == "root" ]] || [[ ! "$TARGET_USER" =~ ^[a-zA-Z0-9._-]+$ ]] || ! id "$TARGET_USER" >/dev/null 2>&1; then
    echo "Invalid target user '${TARGET_USER}'; pass your normal macOS username or run via sudo." >&2
    exit 1
fi

TMP_FILE="$(mktemp /tmp/stats-lid-sleep.XXXXXX)"
trap 'rm -f "$TMP_FILE"' EXIT

cat > "$TMP_FILE" <<EOF
# Managed by Stats (lid-closed sleep prevention on external power).
# Scoped strictly to toggling pmset disablesleep 0/1.
${TARGET_USER} ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1
EOF

chmod 0440 "$TMP_FILE"
chown root:wheel "$TMP_FILE"

if ! /usr/sbin/visudo -cf "$TMP_FILE"; then
    echo "visudo validation failed; aborting without modifying $RULE_PATH." >&2
    exit 1
fi

install -m 0440 -o root -g wheel "$TMP_FILE" "$RULE_PATH"
echo "Installed $RULE_PATH for user ${TARGET_USER}."
echo "Verify with: sudo -n /usr/bin/pmset -a disablesleep 0 && pmset -g | grep SleepDisabled"
