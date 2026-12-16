# kafeel-infra

Everything needed to run the Kafeel platform on one VPS: Docker Compose stacks,
Caddy, self-hosted LiveKit, monitoring and backups. The application code is in
the `kafeel-platform` repository. `kafeel` is a working name.

```
compose/
  edge/   Caddy (HTTPS), LiveKit (screen sharing), Uptime Kuma. One per server.
  app/    Postgres 17 + API. Runs twice: kafeel-staging and kafeel-production.
caddy/    Caddyfile: api., staging-api., status., rtc. subdomains
livekit/  LiveKit config (no secrets; keys come from the environment)
scripts/  bootstrap-vps, deploy, backup-db, backup-files, restore-db,
          check-env (pre-production check), use-domain (switch to the real domain)
cron/     Nightly backup schedule
docs/     Server setup runbook
```

## How it fits together

```
phone ──HTTPS──> Cloudflare (proxied) ──> Caddy ──> api-production / api-staging ──> Postgres
phone ──WebRTC──────────────────────────> LiveKit (rtc., DNS only, ports 7881/tcp 7882/udp)
receipts ──> Cloudflare Worker ──> R2 (private bucket)
nightly: pg_dump → age encryption → separate R2 backup bucket (14 kept)
```

Staging and production share the server, Caddy and LiveKit, but each has its own
database, API container, env file and R2 bucket.

## Secrets

Only `*.example` files are committed. Real values live on the server in
`compose/edge/edge.env`, `compose/app/<env>.env`, `compose/app/<env>.api.env`
and `/etc/kafeel/backup.env`, each `chmod 600`. The backup encryption private
key is kept off the server.

## Common tasks

| Task | Command (on the server, from the repo folder) |
| --- | --- |
| First-time server setup | see [docs/runbook.md](docs/runbook.md) |
| Deploy an API version | `scripts/deploy.sh staging <tag>` |
| Backup now | `sudo scripts/backup-db.sh production` |
| Check production env files | `scripts/check-env.sh production` |
| Move to the real domain | `scripts/use-domain.sh <domain> --check`, then without `--check` |
| Monthly restore test | `scripts/restore-db.sh staging <backup-name> <age-key-file>` |
| Logs | `docker compose -p kafeel-production -f compose/app/compose.yml --env-file compose/app/production.env logs -f api` |

CI checks every pull request with ShellCheck, `docker compose config` on both
stacks, and `caddy validate`.
