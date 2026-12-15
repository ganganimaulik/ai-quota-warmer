# Google Cloud Compute Engine deployment

This setup runs AI Quota Warmer on a **dual-stack `e2-micro` VM** with internal
IPv4 for IAP and external IPv6 for internet access. It creates no external IPv4
address, Cloud NAT gateway, load balancer, snapshot, or public web firewall rule.

## Cost guardrails

The default configuration targets Google's Compute Engine Free Tier:

- One non-preemptible `e2-micro` in `us-central1-a` (Free Tier regions are
  `us-central1`, `us-east1`, and `us-west1`).
- One 30 GB standard persistent boot disk.
- Internal IPv4 for IAP plus external IPv6 for internet access; Google currently
  does not charge for VM external IPv6 addresses. No external IPv4 is attached.
- No paid NAT64/Cloud NAT. The Debian, NodeSource, npm, Claude, and OpenAI
  endpoints used by the deployment support IPv6 directly.

Free Tier usage is aggregated per billing account. Existing `e2-micro` hours,
standard-disk usage, other resources, and outbound traffic above the Free Tier
can still cost money. Google can change Free Tier terms; monitor Billing and set
a budget alert. A budget alert does not automatically stop spending.

## Deploy

Prerequisites: authenticated `gcloud`, a selected billing-enabled project, and
permission to manage Compute Engine and IAP.

```bash
gcloud config set project YOUR_PROJECT_ID
./deploy/gcloud/deploy.sh
```

Defaults can be overridden without editing the script:

```bash
PROJECT_ID=my-project ZONE=us-west1-a INSTANCE=ai-quota-warmer \
  ./deploy/gcloud/deploy.sh
```

First boot installs Python, Node.js 22, the official Claude Code and Codex CLIs,
and 2 GB of swap for the 1 GB VM. It writes no OAuth credentials to instance
metadata. The app runs as the unprivileged Linux user `aiquota`; the VM has no
attached Google Cloud service account.

## Authenticate and start

1. Start the private tunnel:

   ```bash
   ./deploy/gcloud/connect.sh dashboard
   ```

2. Leave that command running and open <http://127.0.0.1:5055>.
3. Use **Sign in again** for a default account or **Add Account** for another
   account. Complete the provider's normal browser sign-in. Claude may show a
   code to paste into the dashboard. The tunnel also forwards local port `1455`
   to the VM for Codex's OAuth callback.
4. After the dashboard reports successful sign-in, start the adaptive watcher:

   ```bash
   ./deploy/gcloud/connect.sh start
   ```

The watcher is enabled for future boots only after `start` creates
`/home/aiquota/.ai_quota_warmer/cloud.enabled`. This prevents unauthenticated
warm-up attempts immediately after deployment.

## Manage

```bash
./deploy/gcloud/connect.sh status    # service state, quota windows, and history
./deploy/gcloud/connect.sh logs      # last 100 watcher/dashboard log lines
./deploy/gcloud/connect.sh stop      # stop warming now and after future reboots
./deploy/gcloud/connect.sh shell     # administrative SSH shell over IAP
./deploy/gcloud/deploy.sh            # update app files on the existing VM
```

For a shell as the service user, run `sudo -iu aiquota` after `connect.sh shell`.
The app is in `/opt/ai-quota-warmer`; credentials and state persist in
`/home/aiquota` on the boot disk.

## Security and platform differences

- The dashboard remains bound to `127.0.0.1`; no inbound port `5055` firewall
  rule exists. Access it only through the authenticated IAP/SSH tunnel.
- The firewall permits SSH only from IAP's IPv4 range `35.235.240.0/20` and
  only to tagged instances. IAP terminates at the VM's internal IPv4 address.
- `systemd` replaces Windows Startup/Task Scheduler. Windows-only dashboard
  controls are hidden, and desktop notifications are disabled.
- The dashboard's own watcher is disabled in cloud mode so it cannot duplicate
  the `systemd` watcher.
- `AI_QUOTA_WARMER_LIVE_CLI=0` prevents the optional billed `/cost` probe.

## Troubleshooting

Provisioning log:

```bash
./deploy/gcloud/connect.sh shell
sudo tail -n 100 /var/log/ai-quota-warmer-startup.log
```

Check that the VM has internal IPv4 plus external IPv6, but no paid external IPv4
(`networkInterfaces[0].accessConfigs` should be absent):

```bash
gcloud compute instances describe ai-quota-warmer \
  --zone=us-central1-a --format='yaml(networkInterfaces)'
```

If a provider removes IPv6 support in the future, do not attach an external
IPv4 address or NAT gateway unless you accept its separate charges.
