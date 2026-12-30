# Server setup runbook

Steps to take a fresh VPS to a running staging and production. Each step lists
what must exist first. Section 2 (hardening) was run on the first server on
2026-12-09 and staging runs on temporary sslip.io names; production and the
switch to the real domain are section 13.

## 1. Accounts and DNS (Cloudflare)

1. Add the domain to Cloudflare.
2. DNS records, all pointing to the VPS IP:

   | Name | Proxy | Why |
   | --- | --- | --- |
   | `api` | Proxied | Production API |
   | `staging-api` | Proxied | Staging API |
   | `status` | Proxied | Uptime Kuma |
   | `rtc` | **DNS only** | LiveKit; Cloudflare does not pass WebRTC |

   The files Worker gets its own hostnames (`files`, `staging-files`) as
   Worker custom domains in step 6, not as records pointing to the VPS.

3. SSL/TLS mode: **Full (strict)**.
4. SSL/TLS → Origin Server → Create certificate for `*.<domain>` and `<domain>`.
   Save the two files on the server as `/opt/kafeel/certs/origin.pem` and
   `/opt/kafeel/certs/origin-key.pem` (`chmod 600`).
5. R2: create buckets `kafeel-files-staging`, `kafeel-files-production` and
   `kafeel-backups` (done 2026-12-09), and an R2 API token for the backups
   (section 5).
6. Before switching, run `scripts/use-domain.sh <domain> --check` on the
   server: it checks the certificate and the DNS records and changes nothing.
   The switch itself is section 13.

## 2. Server hardening (Ubuntu 24.04)

First get key-only root access without ever using the root password:

1. On your computer: `ssh-keygen -t ed25519 -C kafeel-vps -f ~/.ssh/kafeel_vps`
   (the private key never leaves that computer).
2. Contabo panel → My Account → Secrets → SSH → add the `.pub` key.
3. Contabo panel → VPS → ⋮ → Reset credentials → SSH-Key → pick that key.
   It applies in a minute or two and keeps the server's data.

```bash
# from your computer
ssh -i ~/.ssh/kafeel_vps root@<server-ip>
# then, as root on the server
apt-get update && apt-get -y install git
git clone https://github.com/qus0i/kafeel-infra.git /opt/kafeel/infra
SSH_PORT=<port> DEPLOY_USER=deploy DEPLOY_SUDO_NOPASSWD=1 DEPLOY_PUBKEY="<your public key>" \
  nohup bash /opt/kafeel/infra/scripts/bootstrap-vps.sh >/root/bootstrap.log 2>&1
chown -R deploy:deploy /opt/kafeel/infra
```

`DEPLOY_SUDO_NOPASSWD=1` skips the sudo password prompt so the script can run
unattended; leave it out to set a sudo password instead. The script also adds a
2 GB swapfile (`SWAP_SIZE` to change it). It is safe to run again.

Then, from a new terminal and before closing the root session:
`ssh -i ~/.ssh/kafeel_vps -p <port> deploy@<server-ip> "sudo -n true"`. After
that, root login and SSH passwords are off and port 22 is closed; admin tasks run
as `deploy` with `sudo`. Check from outside that `root@` and password logins are
refused. Add a `Host` entry with the port, user and key to `~/.ssh/config` so a
plain `ssh kafeel-vps` works.

Enable Contabo's automatic snapshots in the Contabo panel as a second layer.

## 3. Shared services

```bash
cd /opt/kafeel/infra
cp compose/edge/edge.env.example compose/edge/edge.env && chmod 600 compose/edge/edge.env
docker run --rm livekit/livekit-server generate-keys   # paste into LIVEKIT_KEYS
nano compose/edge/edge.env
docker compose -p kafeel-edge -f compose/edge/compose.yml --env-file compose/edge/edge.env up -d
```

Uptime Kuma's first visit creates its admin account, so create it through an
SSH tunnel **before** the domain points at the server (then nobody else can):
`ssh -N -L 3001:127.0.0.1:3001 kafeel-vps` and open `http://localhost:3001`.
Monitors and alerts: section 12.

## 4. Application environments

For each of `staging` and `production`:

```bash
cp compose/app/staging.env.example compose/app/staging.env
cp compose/app/staging.api.env.example compose/app/staging.api.env
chmod 600 compose/app/staging*.env
nano compose/app/staging.env          # POSTGRES_PASSWORD: openssl rand -hex 32 (URL-safe)
nano compose/app/staging.api.env      # BETTER_AUTH_SECRET: openssl rand -base64 32, BETTER_AUTH_URL,
                                      # FILES_URL and FILES_SIGNING_KEY (step 6)
echo "<github token with read:packages>" | docker login ghcr.io -u <github-user> --password-stdin
scripts/deploy.sh staging <image-tag>
scripts/create-admin.sh staging <admin-email> "<admin name>"   # asks for the password
```

Use a different `BETTER_AUTH_SECRET` for staging and production. Changing it
later signs every user out. Admin accounts exist only through
`create-admin.sh`; the apps have no way to create one.

## 5. Backups

```bash
age-keygen -o kafeel-backup-key.txt     # on YOUR computer, not the server
# keep that file safe (password manager); copy only the public key (age1...)
sudo mkdir -p /etc/kafeel
sudo cp scripts/backup.env.example /etc/kafeel/backup.env && sudo chmod 600 /etc/kafeel/backup.env
sudo nano /etc/kafeel/backup.env        # age public key + the three R2_* values
sudo scripts/backup-db.sh staging       # test once by hand (works before production exists)
sudo cp cron/kafeel.cron /etc/cron.d/kafeel
```

The R2 token: Cloudflare → R2 → Manage API tokens → Create Account API token,
permission **Object Read & Write**, "Apply to specific buckets only":
`kafeel-backups`, `kafeel-files-production`, `kafeel-files-staging`. Copy the
Access Key ID and Secret Access Key (shown once) straight into
`/etc/kafeel/backup.env` as `R2_ACCESS_KEY_ID` / `R2_SECRET_ACCESS_KEY`, and
the account id as `R2_ACCOUNT_ID`. The scripts build the rclone remote `r2`
from these, so there is no `rclone config` step and no other copy of the keys.
None of this needs the domain.

What is backed up, and where:

| What | How | Kept |
| --- | --- | --- |
| Production and staging databases | nightly `pg_dump`, encrypted with age, to `kafeel-backups/db/<env>/` | newest 14 each |
| Receipt images (production) | nightly `rclone copy` to `kafeel-backups/files/production/` | copies are never deleted by the copy |
| Whole server disk | Contabo Auto Backup (paid add-on, on) | Contabo's schedule |

The age private key is the only way to read the database backups: keep it in
the password manager and on a second device, never on the server.

Once a month, restore the latest production backup into staging and check the
app works against it:
`scripts/restore-db.sh staging <backup-name> ~/kafeel-backup-key.txt`.

## 6. Files Worker (salary receipts in R2)

Receipt images never pass through the VPS: the API signs short-lived URLs and
the phone talks to a Cloudflare Worker in front of the private R2 bucket. The
Worker's code is `apps/files-worker` in kafeel-platform. For each environment:

```bash
# on your computer, in kafeel-platform, after `npx wrangler login`
openssl rand -base64 32                       # the environment's FILES_SIGNING_KEY
pnpm --filter @kafeel/files-worker exec wrangler secret put FILES_SIGNING_KEY --env staging
pnpm --filter @kafeel/files-worker deploy:staging
```

Production is the same with `--env production` and a new key (never the
staging one). It can be deployed before the domain exists; it then answers on
its `workers.dev` address until the custom domain is added.

Then in Cloudflare → Workers → `kafeel-files-staging` → Settings → Domains,
add the custom domain `staging-files.<domain>` (and `files.<domain>` on
`kafeel-files-production`). Put the same key and
`FILES_URL=https://staging-files.<domain>` in `compose/app/staging.api.env`
and redeploy the API. Check: `curl https://staging-files.<domain>/health`.

Changing the key only breaks links already handed out (they last 15 minutes);
stored images are not affected.

## 7. Sign-in providers and auth emails

Set these in each `compose/app/<env>.api.env`, then redeploy the API.

- **Resend** (password-reset and email-confirmation codes): create an account,
  add a sending domain such as `mail.<domain>`, and add the DNS records Resend
  shows in Cloudflare (DNS only, not proxied). When Resend says "Verified",
  create an API key with "Sending access" and set `RESEND_API_KEY` and
  `EMAIL_FROM=Kafeel <no-reply@mail.<domain>>`. Without them the API refuses
  reset requests, so set them before real users sign up. Check: "Forgot your
  password?" in the app sends an email.
- **Google**: in Google Cloud Console create a project, configure the OAuth
  consent screen (app name, support email, the `<domain>` as authorised
  domain), then Credentials → Create OAuth client ID → "Web application" with
  the authorised redirect URI `https://<api host>/api/auth/callback/google`
  (one per environment, or one client with both URIs). Put the client id and
  secret in `GOOGLE_CLIENT_ID` / `GOOGLE_CLIENT_SECRET`. Publish the consent
  screen ("In production") before release, otherwise only test users can sign in.
- **Apple**: in the Apple Developer account, Identifiers → the sponsor bundle
  id → enable "Sign in with Apple". EAS picks up the capability from the app
  config on the next iOS build. `APPLE_BUNDLE_IDS` is that bundle id; signing
  in needs no key because the app signs in natively.
  Deleting an account must revoke its Apple tokens (Apple's account-deletion
  rule): Keys → "+" → enable "Sign in with Apple" for the sponsor app id →
  download the `.p8` (only once). Put the Team ID (top right of the account),
  the key's Key ID and the `.p8` text (one line, `\n` for line breaks) in
  `APPLE_TEAM_ID`, `APPLE_KEY_ID`, `APPLE_PRIVATE_KEY`, then redeploy the API.

## 8. Chat translation and listening

Set these in each `compose/app/<env>.api.env`, then redeploy the API. Without
them messages are delivered untranslated and the app has no listen button.

- **Azure Translator**: in the Azure portal create a "Translator" resource,
  pricing tier F0 (free, 2 million characters a month), region e.g. "West
  Europe". From "Keys and Endpoint" copy Key 1 to `AZURE_TRANSLATOR_KEY` and the
  location to `AZURE_TRANSLATOR_REGION` (e.g. `westeurope`).
- **Google Translate** (Oromo and Twi, and every language while there is no
  Azure key): in the Google Cloud project enable
  "Cloud Translation API", then Credentials → Create credentials → API key,
  restricted to that API. Put it in `GOOGLE_TRANSLATE_API_KEY`. Billing must be
  on; the first 500,000 characters a month are free.
- **Listen button** (Gemini text-to-speech): in the same Google Cloud project
  enable "Generative Language API" (Gemini API) and create a second API key
  restricted to it. Google binds Gemini keys to a service account: choose
  "Create new account" and give it no roles. Do not pick the Firebase one, which
  has wide permissions. Put the key (it starts with `AQ.`) in `GEMINI_API_KEY`.
  Gemini is prepaid: buy credit for the project's billing account at
  <https://aistudio.google.com/billing> (at least 5 USD, not refundable, valid
  for 12 months, auto-reload optional). Without credit every call answers 402, so
  leave `GEMINI_API_KEY` empty until then: the key alone makes the button show.
  Never use the free tier: there Google may use the texts, which are private
  messages, to improve its products. Price from 1 January 2027: 18 USD per
  million audio tokens at 25 tokens a second, so about 2 USD per 1,000 short
  messages listened to. Voices: Arabic, English, Amharic, Tigrinya, Luganda and
  Twi; no button for Oromo and Kirundi.
- Set a budget alert on the project (Billing, Budgets & alerts).
- Check: send a chat message between an Arabic-language sponsor and an
  English-language worker; the worker sees it only in English, and the speaker
  button reads it aloud.
- Real-time messages use a WebSocket at `/realtime` on the API host; Caddy and
  Cloudflare pass it through without extra settings.

## 9. Screen sharing (LiveKit)

LiveKit runs in the edge stack (`rtc.<domain>`). The API only needs to mint
tokens and close rooms:

- In each `compose/app/<env>.api.env` set `LIVEKIT_URL=wss://rtc.<domain>` and
  copy one pair from `LIVEKIT_KEYS` in `compose/edge/edge.env` (written as
  `key: secret`) into `LIVEKIT_API_KEY` / `LIVEKIT_API_SECRET`. Staging and
  production may share the pair; rooms are named per session, so they never mix.
- Redeploy the API. Check: in the sponsor app open a worker, "Ask to see screen";
  the worker accepts; the sponsor sees her screen; either side stops it.
- Nothing is recorded: there is no Egress service, and the API never asks for one.
- Media uses ports 7881/tcp, 7882/udp, and once TURN is on 3478/udp plus the
  relay ports 30000-30099/udp; keep them open in ufw (`bootstrap-vps.sh` opens
  them; on the first server add the relay range by hand:
  `sudo ufw allow 30000:30099/udp`).
- The LiveKit version is pinned by `LIVEKIT_VERSION` in `compose/edge/edge.env`
  (`scripts/check-env.sh` refuses `latest` for production). To upgrade, read
  the release notes (github.com/livekit/livekit/releases), set the new
  version, then on staging check screen sharing as above:

  ```bash
  docker compose -p kafeel-edge -f compose/edge/compose.yml --env-file compose/edge/edge.env pull livekit
  docker compose -p kafeel-edge -f compose/edge/compose.yml --env-file compose/edge/edge.env up -d livekit
  ```
- TURN (a relay for phones on strict mobile networks) is turned on by
  `scripts/use-domain.sh`: it needs `rtc.<domain>` to point at the server.
  Check after the switch with a phone on mobile data, or with
  https://livekit.io/connection-test (needs a token from the API).

## 10. Push notifications (Firebase) and store pages

Push on Android goes through Firebase Cloud Messaging; Expo's push service
sends to it, so the API needs nothing new.

- Firebase is added to the Google Cloud project `Kafeel` (Blaze plan; FCM is
  free). Android apps registered: `com.kafeel.sponsor`, `com.kafeel.worker`.
- `google-services.json` (both apps) is an EAS "file" environment variable
  `GOOGLE_SERVICES_JSON` (visibility secret) on the sponsor and worker EAS
  projects, for `preview` and `production`. The local copy stays in the
  operator's secrets folder, never in git.
- The FCM V1 service-account key is uploaded to each app's Android credentials
  on expo.dev (Project → Credentials → Android → FCM V1 service account key).
- iOS push (sponsor app) needs an APNs key from the Apple Developer account;
  `eas build` creates it once that account exists.
- Store listings link to the API's public pages: `/legal/privacy`,
  `/legal/terms` and `/legal/delete-account` (`?lang=en` for English). Set
  `LEGAL_OPERATOR` and `SUPPORT_EMAIL` in the API env file first.

## 11. In-app subscription (App Store and Google Play)

The sponsor subscription is sold inside the app through Apple and Google
(store rules; platform decision 0005). One auto-renewing monthly product,
id `kafeel_sponsor_monthly` (`STORE_PRODUCT_ID`), in both stores. Set the
env below in `compose/app/<env>.api.env` and redeploy the API; each store
turns on by itself once its variables are set.

**App Store Connect** (Apple Developer account, Paid Apps agreement signed,
bank and tax filled in):

1. App → Subscriptions → create a group "Kafeel", then a subscription with
   product id `kafeel_sponsor_monthly`, duration 1 month, the price, and a
   display name and description in Arabic and English. Add the review
   screenshot of the subscription card.
2. App Information → copy the numeric Apple ID into `APPLE_APP_ID`.
3. App Information → App Store Server Notifications → Version 2, both
   Production and Sandbox URL:
   `https://<api host>/v1/billing/store/apple/notifications`.
4. Testing: Users and Access → Sandbox → add a sandbox tester; TestFlight and
   App Review buy in the sandbox, which the API accepts.

**Google Play Console** (payments profile set up):

1. Monetize → Subscriptions → create `kafeel_sponsor_monthly` with a base
   plan: monthly, auto-renewing, the price. Activate it.
2. Google Cloud project `Kafeel`: enable "Google Play Android Developer API",
   create a service account and a JSON key. In Play Console → Users and
   permissions, invite the service account's email with "View financial data"
   and "Manage orders and subscriptions". Put the JSON on one line in
   `GOOGLE_PLAY_SERVICE_ACCOUNT`.
3. Real-time notifications: Pub/Sub → create topic `play-billing`, grant
   `google-play-developer-notifications@system.gserviceaccount.com` the
   Publisher role on it, then a push subscription to
   `https://<api host>/v1/billing/store/google/notifications?token=<GOOGLE_PLAY_RTDN_TOKEN>`.
   In Play Console → Monetize → Monetization setup, set the topic
   `projects/<project>/topics/play-billing` and send a test notification.
4. Testing: Setup → License testing → add tester accounts; their purchases
   are free and renew every few minutes.

Keep `BILLING_GATEWAY=none` in production: store builds must not offer any
other way to pay.

## 12. Monitoring (Uptime Kuma)

Uptime Kuma runs in the edge stack. Open it through the tunnel
(`ssh -N -L 3001:127.0.0.1:3001 kafeel-vps`, then `http://localhost:3001`) or,
after the switch, at `https://status.<domain>`.

1. Settings → Notifications → add one: Telegram (a bot from @BotFather and the
   chat id) or email (SMTP, e.g. Resend's SMTP once the domain is verified).
   Tick "Default enabled".
2. HTTP monitors, every 60 s, alert after 3 failures:
   - `https://api.<domain>/health` (production)
   - `https://staging-api.<domain>/health`
   - `https://files.<domain>/health` (files Worker)
   - `https://rtc.<domain>` (LiveKit answers "OK")
3. Push monitors, heartbeat interval 90000 s (25 hours), one per nightly job:
   "Backup DB production", "Backup files production", "Backup DB staging".
   Copy each push URL, change the host to `http://127.0.0.1:3001`, and put it
   in `/etc/kafeel/backup.env` as `PUSH_URL_DB_PRODUCTION`,
   `PUSH_URL_FILES_PRODUCTION`, `PUSH_URL_DB_STAGING`, each in single quotes
   (the file is read by bash and the URL contains `&`). A backup that fails or
   does not run then raises an alert the next day.
4. Kuma lives on the same server, so it cannot report that the server itself
   is down. Add one outside check as well: a free UptimeRobot (or similar)
   HTTP monitor on `https://api.<domain>/health`, alerting the same email.

## 13. Going live with the domain (switch day)

Order matters: each step needs the ones before it.

1. Domain bought in Cloudflare; section 1 done (DNS records, Full (strict),
   origin certificate on the server). `ACME_EMAIL` set in `edge.env`.
2. `scripts/use-domain.sh <domain> --check` passes. Compare the
   `trusted_proxies` list at the top of `caddy/Caddyfile` with
   <https://www.cloudflare.com/ips/> and add any new range: Caddy believes
   the visitor address Cloudflare sends only from those ranges, and the API's
   sign-in limits count per visitor, so visitors coming through a missing
   range would share one limit. Check the list again once a year.
3. Production files Worker deployed with its own key, custom domains
   `files.<domain>` and `staging-files.<domain>` added (section 6).
4. `scripts/use-domain.sh <domain>`: Caddy moves to the domain, TURN goes on,
   the API URLs move, the edge stack and the APIs restart. Old env files are
   kept as `*.bak-<time>`. The sslip.io names stop working, so set
   `EXPO_PUBLIC_API_URL=https://staging-api.<domain>` in EAS (`preview`) and send
   an over-the-air update (section 14): it does not go through our server, so
   test phones get the new address. Test APKs from before section 14 existed
   need a rebuild.
5. Resend sending domain `mail.<domain>`, Google OAuth client with the
   redirect URIs, Apple keys (section 7), store notification URLs (section 11).
6. Production env files from the examples (section 4), every secret new, then
   `scripts/check-env.sh production` until it shows 0 errors. It runs again
   automatically on every production deploy.
7. Deploy the tag already tested on staging:
   `scripts/deploy.sh production sha-xxxxxxx`, then
   `scripts/create-admin.sh production <email> "<name>"`.
8. Backups (section 5) and monitors (section 12). Run
   `sudo scripts/backup-db.sh production` once by hand and see it in R2.
9. EAS production builds with `EXPO_PUBLIC_API_URL=https://api.<domain>`
   (kafeel-platform `docs/test-builds.md`), then publish them (section 14).

## 14. App updates

People who have the apps get changes without uninstalling. How to send one, what
kind it is and how to undo it: kafeel-platform `docs/app-updates.md`. The server
side, once per environment:

1. `openssl rand -base64 32` → `RELEASE_TOKEN` in `compose/app/<env>.api.env`,
   and the same value in the operator's secrets folder (the release command on
   the operator's computer needs it). Redeploy the API.
2. Deploy the files Worker again (section 6): it serves the APK files, from
   `apk/<app>/<version>.apk` in the environment's bucket.
3. Check:
   `curl "https://<api host>/v1/releases/latest?app=worker&platform=android"`
   answers `{"release":null}` before the first build is published, and
   `https://<api host>/download/worker` leads to the newest APK after it.

Deploy the API before sending an update that needs it. Changing the token breaks
nothing on phones; only the release command needs the new value.

## Before the domain exists (temporary staging)

Until the real domain is bought, staging runs on free `sslip.io` names that point
at the server IP, with Let's Encrypt certificates. No Cloudflare, no R2, so
receipt uploads are off (`FILES_URL` empty).

```bash
cd /opt/kafeel/infra
# edge.env: DOMAIN=<ip-with-dashes>.sslip.io, CADDYFILE=Caddyfile.no-domain,
# ACME_EMAIL empty, LIVEKIT_KEYS from `docker run --rm livekit/livekit-server generate-keys`
docker compose -p kafeel-edge -f compose/edge/compose.yml --env-file compose/edge/edge.env up -d caddy livekit

# staging.env: API_IMAGE=kafeel-api, POSTGRES_PASSWORD=$(openssl rand -hex 32)
# staging.api.env: BETTER_AUTH_SECRET=$(openssl rand -base64 32),
#   BETTER_AUTH_URL=https://staging-api.<DOMAIN>, FILES_URL and FILES_SIGNING_KEY removed
TAG=$(scripts/build-api.sh main | tail -1)
scripts/deploy.sh staging "$TAG"
curl -fsS https://staging-api.<DOMAIN>/health
```

Uptime Kuma is not exposed in this mode (its first visit creates the admin).
When the domain is ready: section 13 (`scripts/use-domain.sh` does the edge
and URL changes).

## Admin panels (Portainer + Cockpit)

Two web panels, both bound to `127.0.0.1` on the server, so the only way in is
an SSH tunnel from a computer that has the server key:

- **Portainer CE** (port 9443): every container with its status, logs, CPU and
  memory; restart a container.
- **Cockpit** (port 9090): the server itself: CPU/memory/disk graphs, system
  logs, services, pending OS updates, a browser terminal.

```bash
# on the server, once
docker compose -p kafeel-tools -f compose/tools/compose.yml up -d
sudo scripts/install-cockpit.sh
```

On your computer, one tunnel for both:
`ssh -N -L 9443:127.0.0.1:9443 -L 9090:127.0.0.1:9090 kafeel-vps`, then open
`https://localhost:9443` and `https://localhost:9090` (accept the self-signed
certificate warnings).

- Portainer: create the admin user within 5 minutes of the first start, or
  Portainer locks setup and needs `docker restart kafeel-tools-portainer-1`.
- Cockpit signs in with a Linux user and password. SSH stays key-only, so give
  the deploy user a password only for Cockpit (and sudo prompts):
  `ssh -t kafeel-vps sudo passwd deploy`. Root is refused.
- Keep both passwords in your password manager.

Not installed on purpose: cPanel/Plesk/aaPanel/CyberPanel (built for shared
hosting, would fight the Docker + Caddy setup), Coolify/CapRover/Dokploy (would
take over deploys and the reverse proxy).

## Later hardening

- Allow 443/tcp only from Cloudflare's IP ranges for the proxied hosts (rtc
  needs to stay open, so this means splitting rtc onto its own port or IP).
- TURN over TLS (port 5349 or 443) for networks that block all UDP and every
  port but 443. It needs a public certificate for `rtc.<domain>` inside the
  LiveKit container; ICE over TCP 7881 covers most of these networks already.
- Cloudflare Access (free for up to 50 users) in front of `status.<domain>`,
  so only you can open the Uptime Kuma login page.
