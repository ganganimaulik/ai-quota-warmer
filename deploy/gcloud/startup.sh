#!/usr/bin/env bash
# Provision Debian 12 with internal IPv4 for IAP and IPv6 internet access.
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
APP_DIR=/opt/ai-quota-warmer
APP_USER=aiquota
APP_HOME=/home/aiquota
NPM_PREFIX="$APP_DIR/npm"
MARKER_DIR=/var/lib/ai-quota-warmer
MARKER="$MARKER_DIR/.provisioned"

exec > >(tee -a /var/log/ai-quota-warmer-startup.log) 2>&1

if [[ -f "$MARKER" ]]; then
    echo "AI Quota Warmer is already provisioned."
    exit 0
fi

echo "Provisioning AI Quota Warmer at $(date -Is)"

# The e2-micro has 1 GB RAM. Swap keeps CLI installation and concurrent warm-ups
# from being killed by the OOM killer. The 30 GB standard boot disk includes it.
if ! swapon --show=NAME --noheadings | grep -qx '/swapfile'; then
    if [[ ! -f /swapfile ]]; then
        fallocate -l 2G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=progress
    fi
    chmod 600 /swapfile
    mkswap /swapfile
    swapon /swapfile
fi
grep -qE '^/swapfile[[:space:]]' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab

apt-get update
apt-get install -y --no-install-recommends ca-certificates curl gnupg python3

# Debian 12's bundled Node.js is too old for current CLI releases. Use the
# official NodeSource Node.js 22 repository; all required hosts support IPv6.
install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
    | gpg --dearmor --yes -o /etc/apt/keyrings/nodesource.gpg
echo 'deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main' \
    > /etc/apt/sources.list.d/nodesource.list
apt-get update
apt-get install -y --no-install-recommends nodejs

if ! id "$APP_USER" >/dev/null 2>&1; then
    useradd --create-home --shell /bin/bash --comment 'AI Quota Warmer service' "$APP_USER"
fi
chmod 700 "$APP_HOME"
install -d -o "$APP_USER" -g "$APP_USER" -m 0700 "$APP_HOME/.ai_quota_warmer"
install -d -o root -g root -m 0755 "$APP_DIR" "$NPM_PREFIX"

# Install the unmodified official CLIs. No credentials are placed in metadata.
npm install --global --prefix "$NPM_PREFIX" --no-audit --no-fund \
    @anthropic-ai/claude-code @openai/codex

cat > /etc/systemd/system/ai-quota-warmer.service <<'EOF'
[Unit]
Description=AI Quota Warmer adaptive watcher
Wants=network-online.target
After=network-online.target
# The deployer creates this file only after CLI authentication is complete.
ConditionPathExists=/home/aiquota/.ai_quota_warmer/cloud.enabled

[Service]
Type=simple
User=aiquota
Group=aiquota
WorkingDirectory=/opt/ai-quota-warmer
Environment=HOME=/home/aiquota
Environment=PATH=/opt/ai-quota-warmer/npm/bin:/usr/local/bin:/usr/bin:/bin
Environment=PYTHONUNBUFFERED=1
Environment=AI_QUOTA_WARMER_LIVE_CLI=0
Environment=NODE_OPTIONS=--max-old-space-size=384
UMask=0077
ExecStart=/usr/bin/python3 /opt/ai-quota-warmer/quota_warmer.py --loop --no-notify
Restart=always
RestartSec=15
TimeoutStopSec=30
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
StandardOutput=journal
StandardError=journal
SyslogIdentifier=ai-quota-warmer

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/ai-quota-warmer-ui.service <<'EOF'
[Unit]
Description=AI Quota Warmer private loopback dashboard
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=aiquota
Group=aiquota
WorkingDirectory=/opt/ai-quota-warmer
Environment=HOME=/home/aiquota
Environment=PATH=/opt/ai-quota-warmer/npm/bin:/usr/local/bin:/usr/bin:/bin
Environment=PYTHONUNBUFFERED=1
Environment=AI_QUOTA_WARMER_LIVE_CLI=0
Environment=AI_QUOTA_WARMER_OPEN_BROWSER=0
Environment=AI_QUOTA_WARMER_UI_WATCHER=0
Environment=NODE_OPTIONS=--max-old-space-size=384
UMask=0077
ExecStart=/usr/bin/python3 /opt/ai-quota-warmer/app_ui.py
Restart=always
RestartSec=10
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
StandardOutput=journal
StandardError=journal
SyslogIdentifier=ai-quota-warmer-ui

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
# Do not start either service yet: deploy.sh first installs the application.
# The UI is then started immediately; the watcher waits for cloud.enabled.

mkdir -p "$MARKER_DIR"
touch "$MARKER"
node --version
"$NPM_PREFIX/bin/claude" --version
"$NPM_PREFIX/bin/codex" --version
echo "AI Quota Warmer provisioning completed at $(date -Is)"
