#!/usr/bin/env bash
# Deploy using internal IPv4 for IAP and external IPv6 for internet access.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
ZONE="${ZONE:-us-central1-a}"
REGION="${ZONE%-*}"
INSTANCE="${INSTANCE:-ai-quota-warmer}"
NETWORK="${NETWORK:-ai-quota-warmer-network}"
SUBNET="${SUBNET:-ai-quota-warmer-subnet}"
FIREWALL_RULE="${FIREWALL_RULE:-ai-quota-warmer-allow-iap-ssh}"

if [[ -z "$PROJECT_ID" || "$PROJECT_ID" == "(unset)" ]]; then
    echo "Set a project first: gcloud config set project PROJECT_ID" >&2
    exit 1
fi
case "$REGION" in
    us-central1|us-east1|us-west1) ;;
    *)
        echo "ZONE must be in us-central1, us-east1, or us-west1 for the Compute Engine Free Tier." >&2
        exit 1
        ;;
esac

echo "Project: $PROJECT_ID"
echo "VM:      $INSTANCE ($ZONE, e2-micro, 30 GB pd-standard)"
echo "Network: internal IPv4 for IAP + external IPv6 for internet; no external IPv4."
echo "No Cloud NAT gateway or public dashboard will be created."

gcloud services enable compute.googleapis.com iap.googleapis.com --project="$PROJECT_ID"

if ! gcloud compute networks describe "$NETWORK" --project="$PROJECT_ID" >/dev/null 2>&1; then
    gcloud compute networks create "$NETWORK" \
        --project="$PROJECT_ID" --subnet-mode=custom --bgp-routing-mode=regional
fi

if ! gcloud compute networks subnets describe "$SUBNET" \
        --project="$PROJECT_ID" --region="$REGION" >/dev/null 2>&1; then
    gcloud compute networks subnets create "$SUBNET" \
        --project="$PROJECT_ID" --network="$NETWORK" --region="$REGION" \
        --range=10.10.0.0/24 --stack-type=IPV4_IPV6 --ipv6-access-type=EXTERNAL
fi

subnet_stack="$(gcloud compute networks subnets describe "$SUBNET" \
    --project="$PROJECT_ID" --region="$REGION" --format='value(stackType)')"
if [[ "$subnet_stack" != "IPV4_IPV6" ]]; then
    echo "Existing subnet $SUBNET has stack type $subnet_stack; expected IPV4_IPV6." >&2
    echo "Use another SUBNET name or recreate the empty subnet." >&2
    exit 1
fi

# IAP connects to the VM's internal IPv4 address. Outbound internet traffic uses
# free external IPv6. Port 5055 is deliberately not opened: the dashboard remains
# bound to loopback and is reached over SSH/IAP.
if ! gcloud compute firewall-rules describe "$FIREWALL_RULE" --project="$PROJECT_ID" >/dev/null 2>&1; then
    gcloud compute firewall-rules create "$FIREWALL_RULE" \
        --project="$PROJECT_ID" --network="$NETWORK" --direction=INGRESS \
        --action=ALLOW --rules=tcp:22 --source-ranges=35.235.240.0/20 \
        --target-tags=ai-quota-warmer
fi

if ! gcloud compute instances describe "$INSTANCE" \
        --project="$PROJECT_ID" --zone="$ZONE" >/dev/null 2>&1; then
    gcloud compute instances create "$INSTANCE" \
        --project="$PROJECT_ID" --zone="$ZONE" --machine-type=e2-micro \
        --network-interface="network=$NETWORK,subnet=$SUBNET,stack-type=IPV4_IPV6,no-address" \
        --image-family=debian-12 --image-project=debian-cloud \
        --boot-disk-size=30GB --boot-disk-type=pd-standard --boot-disk-auto-delete \
        --tags=ai-quota-warmer --labels=app=ai-quota-warmer \
        --no-service-account --no-scopes \
        --metadata-from-file=startup-script="$SCRIPT_DIR/startup.sh"
else
    echo "VM already exists; skipping resource creation and updating its application files."
fi

instance_stack="$(gcloud compute instances describe "$INSTANCE" \
    --project="$PROJECT_ID" --zone="$ZONE" --format='value(networkInterfaces[0].stackType)')"
if [[ "$instance_stack" != "IPV4_IPV6" ]]; then
    echo "Existing VM $INSTANCE has stack type $instance_stack; expected IPV4_IPV6 for IAP." >&2
    exit 1
fi
external_ipv4="$(gcloud compute instances describe "$INSTANCE" \
    --project="$PROJECT_ID" --zone="$ZONE" --format='value(networkInterfaces[0].accessConfigs[0].natIP)')"
if [[ -n "$external_ipv4" ]]; then
    echo "Refusing paid external IPv4 configuration: $external_ipv4 is attached to $INSTANCE." >&2
    exit 1
fi

remote() {
    gcloud compute ssh "$INSTANCE" --project="$PROJECT_ID" --zone="$ZONE" \
        --tunnel-through-iap --command="$1"
}

echo "Waiting for IAP access and VM provisioning (first boot can take several minutes)..."
echo "Connection retries are quiet; a final error is reported if provisioning times out."
ready=0
for _attempt in $(seq 1 90); do
    if remote 'test -f /var/lib/ai-quota-warmer/.provisioned' >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 10
done
if [[ "$ready" != 1 ]]; then
    echo "Provisioning did not finish within 15 minutes." >&2
    echo "Inspect: gcloud compute ssh $INSTANCE --project=$PROJECT_ID --zone=$ZONE --tunnel-through-iap" >&2
    echo "Then run: sudo tail -n 100 /var/log/ai-quota-warmer-startup.log" >&2
    exit 1
fi

upload_dir=/tmp/ai-quota-warmer-upload
remote "rm -rf $upload_dir && mkdir -p $upload_dir"
gcloud compute scp --project="$PROJECT_ID" --zone="$ZONE" --tunnel-through-iap \
    "$ROOT_DIR/quota_warmer.py" "$ROOT_DIR/usage_detector.py" "$ROOT_DIR/app_ui.py" \
    "$ROOT_DIR/README.md" "$INSTANCE:$upload_dir/"

remote "sudo install -m 0644 $upload_dir/quota_warmer.py $upload_dir/usage_detector.py $upload_dir/app_ui.py $upload_dir/README.md /opt/ai-quota-warmer/ && \
    sudo systemctl daemon-reload && \
    sudo systemctl enable ai-quota-warmer.service ai-quota-warmer-ui.service && \
    sudo systemctl restart ai-quota-warmer-ui.service && \
    if sudo test -f /home/aiquota/.ai_quota_warmer/cloud.enabled; then sudo systemctl restart ai-quota-warmer.service; fi && \
    sudo systemctl is-active --quiet ai-quota-warmer-ui.service"

cat <<EOF

Deployment complete. The dashboard is active; the watcher is waiting for login.

1. Open the private dashboard tunnel:
   $SCRIPT_DIR/connect.sh dashboard

2. Visit http://127.0.0.1:5055 and use Add Account to authenticate Claude/Codex.
   The tunnel also forwards localhost:1455 for Codex's OAuth callback.

3. After authentication succeeds, start unattended warming:
   $SCRIPT_DIR/connect.sh start

Useful commands:
   $SCRIPT_DIR/connect.sh status
   $SCRIPT_DIR/connect.sh logs
   $SCRIPT_DIR/connect.sh stop

Set PROJECT_ID, ZONE, or INSTANCE before running deploy.sh to override defaults.
EOF
