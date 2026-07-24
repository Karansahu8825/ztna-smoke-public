# ztna-smoke

CI smoke test that brings up the headless ZTNA tunnel on a GitHub-hosted runner
and verifies connectivity to every application registered in the control plane
(HTTP, SSH, MongoDB).

This repo intentionally contains **only a prebuilt Linux binary** of the
headless client (`bin/ztna-client`, `linux/amd64`) — no source. It exists so the
smoke workflow can run on free public-repo GitHub Actions.

## What runs

`.github/workflows/smoke-apps.yml` (manual trigger → **Actions → smoke-apps → Run workflow**):

1. Brings the tunnel up with the prebuilt client (`--tofu`, routes `10.8.0.1/32` + `10.99.0.0/16`).
2. Fetches the app catalogue (`GET /api/v1/applications`) with the service-account token.
3. Programs `/etc/hosts` — HTTP apps → gateway `10.8.0.1`, TCP/SSH apps → their per-app VIP.
4. Probes each app: HTTP via `curl` (client mTLS), SSH via `ssh`, MongoDB via `mongosh`.
5. Reports `OK` / `FAIL` per app and tears the tunnel down.

## Required repository secrets

Settings → Secrets and variables → Actions → **Secrets**:

| Secret | Value |
|---|---|
| `ZTNA_CP_URL`   | control-plane URL, e.g. `https://cp.qclair.com:4000` |
| `ZTNA_ORG_ID`   | organisation UUID |
| `ZTNA_SA_TOKEN` | `nhi_…` service-account token (must be authorised for the apps) |
| `SSH_KEY`       | contents of the SSH private key (`key.pem`) for the target VMs |
| `MONGO_URI`     | `mongodb://admin:…@mongodb.internal.qclair.com/` |

## Rebuilding the binary

From the private `ztna-client-go` source tree:

```bash
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build \
  -trimpath -ldflags="-s -w" -o bin/ztna-client ./cmd/ztna-client
```
