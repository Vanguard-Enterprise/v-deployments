# cliproxy

[CLIProxyAPI](https://github.com/router-for-me/CLIProxyAPI) holds OAuth logins for
Claude Code, Codex, Gemini and other subscription CLIs, and serves them as OpenAI,
Claude and Gemini compatible APIs. `argocd/applications/use1/cliproxy.yaml` deploys
it at `https://cliproxy.vngenterprise.com` from `overlays/use1`.

## Access

- Internal Traefik only. The NetBird DNS zone `vngenterprise.com` has an A record
  for `cliproxy` pointing at it (10.1.50.176). There is no public route: anyone who
  reaches the proxy with a key can spend every logged-in account.
- Clients send `Authorization: Bearer <client API key>`. The first key is
  `client_api_key` in OpenBao `kv/cliproxy/use1`. Add more in the management panel.
- Management panel: `https://cliproxy.vngenterprise.com/management.html`. The key is
  `management_password` in OpenBao `kv/cliproxy/use1` (read at start through
  `MANAGEMENT_PASSWORD`). Five wrong keys ban the client address for about 30 minutes.

## Storage

One replica with Recreate and a 1Gi Longhorn PVC at `/data`:

- `/data/config.yaml` is the live config. The init container seeds it from
  `overlays/use1/config.yaml` only when it is missing, because CLIProxyAPI rewrites
  it (server ID, hashed keys, panel changes). Editing the seed in Git does not
  change a running deployment; change settings in the panel instead.
- `/data/auths` holds the provider logins (refresh tokens). Back up the PVC if
  losing them matters; otherwise log in again.
- `/data/static` is the management panel, downloaded from GitHub on first visit.
  Background panel updates are off.

The PVC and namespace opt out of Argo pruning.

## Logging in to a provider

The Claude, Codex and Antigravity OAuth flows redirect the browser to
`http://localhost:<port>/callback` (Claude 54545, Codex 1455, Antigravity 51121).
That port is inside the pod, so the redirect fails in your browser. That is
expected:

1. In the panel, start the login for the provider and open the link it shows.
2. Approve in the browser. It lands on a `localhost` page that does not load.
3. Copy that full URL from the address bar and paste it into the panel's
   callback field. Without the panel, POST it to the management API:
   `POST /v0/management/oauth-callback` with
   `{"provider":"anthropic","redirect_url":"<url>"}`.

The login window lasts five minutes.

## Network

Default-deny Cilium policy. Ingress only from Traefik on 8317 plus kubelet probes.
Egress only to DNS and the public internet on 443; private ranges are blocked.

## Upgrades

Releases are frequent. Bump the tag in `overlays/use1/kustomization.yaml` and
`workload.yaml` together, then render with
`kubectl kustomize applications/cliproxy/overlays/use1`.
