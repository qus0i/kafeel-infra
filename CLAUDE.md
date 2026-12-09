# Working in kafeel-infra

- Never commit real env files, keys, certificates, IPs or customer data. Only
  `*.example` files; `.gitignore` enforces the rest. This repository may be public.
- Shell scripts: bash, `set -euo pipefail` (via `scripts/lib.sh`), must pass
  `shellcheck -x scripts/*.sh`.
- Compose changes must pass `docker compose config -q` with the example env
  files (see `.github/workflows/ci.yml`), and the Caddyfile must pass
  `caddy validate`.
- Staging and production share one server: anything that is per-environment
  goes in `compose/app/` and its env files, never hard-coded.
- Update `docs/runbook.md` when a manual step changes.
