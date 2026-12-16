# Server setup runbook

Steps to take a fresh VPS to a running staging and production. Each step lists
what must exist first. Section 2 (hardening) was run on the first server on
2026-12-09; the rest
waits for the domain.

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
   `kafeel-backups`, and an R2 API token for rclone limited to them.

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

Open `https://status.<domain>`, create the Uptime Kuma admin account straight
away, and add monitors for `https://api.<domain>/health` and
`https://staging-api.<domain>/health`.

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
sudo cp scripts/backup.env.example /etc/kafeel/backup.env && sudo chmod 600 /etc/kafeel/backup.env
sudo nano /etc/kafeel/backup.env
sudo rclone config                      # remote "r2", type s3, provider Cloudflare
sudo scripts/backup-db.sh production    # test once by hand
sudo cp cron/kafeel.cron /etc/cron.d/kafeel
```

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

Then in Cloudflare → Workers → `kafeel-files-staging` → Settings → Domains,
add the custom domain `staging-files.<domain>`. Put the same key and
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

## 8. Chat translation

Set these in each `compose/app/<env>.api.env`, then redeploy the API. Without
them messages are delivered untranslated.

- **Azure Translator**: in the Azure portal create a "Translator" resource,
  pricing tier F0 (free, 2 million characters a month), region e.g. "West
  Europe". From "Keys and Endpoint" copy Key 1 to `AZURE_TRANSLATOR_KEY` and the
  location to `AZURE_TRANSLATOR_REGION` (e.g. `westeurope`).
- **Google Translate** (Oromo and Twi only): in the Google Cloud project enable
  "Cloud Translation API", then Credentials → Create credentials → API key,
  restricted to that API. Put it in `GOOGLE_TRANSLATE_API_KEY`. Billing must be
  on; the first 500,000 characters a month are free.
- Check: send a chat message between an Arabic-language sponsor and an
  English-language worker; the worker sees it in English with "Show original".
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
- Media uses ports 7881/tcp, 7882/udp (and 3478/udp once TURN is on); keep them
  open in ufw.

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
When the domain is ready: do section 1, set `DOMAIN` and `CADDYFILE=Caddyfile`
in edge.env, update `BETTER_AUTH_URL`, and restart the edge stack.

Before that restart, compare the `trusted_proxies` list at the top of
`caddy/Caddyfile` with <https://www.cloudflare.com/ips/> (it rarely changes) and
add any new range. Caddy believes the visitor address that Cloudflare sends
(`CF-Connecting-IP`) only from those ranges, and the API's sign-in limits count
per visitor address: a missing range would make visitors coming through it
share one limit. Check it again once a year.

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
- Turn on LiveKit's embedded TURN (`livekit/livekit.yaml`) once the domain is
  known.
