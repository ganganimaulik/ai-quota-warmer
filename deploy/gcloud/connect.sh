#!/usr/bin/env bash
# Manage the deployed VM without exposing its dashboard publicly.
set -euo pipefail

PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
ZONE="${ZONE:-us-central1-a}"
INSTANCE="${INSTANCE:-ai-quota-warmer}"
ACTION="${1:-dashboard}"

if [[ -z "$PROJECT_ID" || "$PROJECT_ID" == "(unset)" ]]; then
    echo "Set PROJECT_ID or run: gcloud config set project PROJECT_ID" >&2
    exit 1
fi

remote() {
    gcloud compute ssh "$INSTANCE" --project="$PROJECT_ID" --zone="$ZONE" \
        --tunnel-through-iap --command="$1"
}

case "$ACTION" in
    dashboard)
        echo "Tunneling dashboard 127.0.0.1:5055 and Codex OAuth callback 127.0.0.1:1455."
        echo "Open http://127.0.0.1:5055 while this command is running. Press Ctrl+C to close."
        exec gcloud compute ssh "$INSTANCE" --project="$PROJECT_ID" --zone="$ZONE" \
            --tunnel-through-iap -- -N \
            -L 127.0.0.1:5055:127.0.0.1:5055 \
            -L 127.0.0.1:1455:127.0.0.1:1455
        ;;
    start)
        remote "sudo -u aiquota mkdir -p /home/aiquota/.ai_quota_warmer && \
            sudo -u aiquota touch /home/aiquota/.ai_quota_warmer/cloud.enabled && \
            sudo systemctl start ai-quota-warmer.service && \
            sudo systemctl is-active ai-quota-warmer.service"
        ;;
    stop)
        remote "sudo rm -f /home/aiquota/.ai_quota_warmer/cloud.enabled && \
            sudo systemctl stop ai-quota-warmer.service"
        echo "Adaptive warming is stopped and will remain disabled after reboot."
        ;;
    status)
        remote "sudo systemctl is-active ai-quota-warmer-ui.service ai-quota-warmer.service; \
            cd /opt/ai-quota-warmer && \
            sudo -u aiquota env HOME=/home/aiquota PATH=/opt/ai-quota-warmer/npm/bin:/usr/local/bin:/usr/bin:/bin \
                /usr/bin/python3 quota_warmer.py --status"
        ;;
    logs)
        remote "sudo journalctl -u ai-quota-warmer.service -u ai-quota-warmer-ui.service \
            -n 100 --no-pager"
        ;;
    shell)
        exec gcloud compute ssh "$INSTANCE" --project="$PROJECT_ID" --zone="$ZONE" \
            --tunnel-through-iap
        ;;
    *)
        echo "Usage: $0 {dashboard|start|stop|status|logs|shell}" >&2
        exit 2
        ;;
esac
