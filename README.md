# Infrastructure

Everything the catalogue stack needs to run in production: TLS, single sign-on,
the three Rust APIs, and optional off-site database backups. All of it is one
Docker Compose project — `compose.yml` — plus a Caddyfile.

```
Internet ──▶ Caddy (80/443)
               ├── auth.<parent>     ──▶ Pocket ID  (OIDC provider + caddy-security portal)
               ├── food.<parent>     ──▶ food-db    (nutrition catalogue, 8082)
               ├── pharma.<parent>   ──▶ pharma-db  (pharmacology catalogue, 8083)
               └── exercise.<parent> ──▶ exercise-db (exercise catalogue, 8084)
```

Only Caddy publishes ports. Pocket ID, the APIs and Litestream stay on the
Compose network. Pocket ID is the identity provider; Caddy Security is the
login portal in front of it.

## Files

| File                 | Purpose                                                          |
| -------------------- | ---------------------------------------------------------------- |
| `compose.yml`        | The stack: Pocket ID, food, pharma, exercise, Caddy, optional Litestream |
| `example.Caddyfile`  | Caddy + caddy-security configuration template                    |
| `caddy.Dockerfile`   | Caddy image with the caddy-security module compiled in           |
| `.env.example`       | Every variable `compose.yml` reads, with placeholders            |
| `.github/workflows/docker.yml` | Builds and publishes the Caddy image for amd64/arm64/armv7 |

`Caddyfile`, `.env` and `pocket-id.pub.pem` are git-ignored: they are created
on the host during installation and stay there.

## Prerequisites

- A host with Docker Engine and the Compose plugin.
- Ports `80`, `443/tcp` and `443/udp` reachable from the internet (Caddy needs
  them for Let's Encrypt and HTTP/3).
- DNS records for four names under your parent domain: the auth host, the food
  host, the pharma host and (if used) the exercise host. Point all of them at
  the host's public IP.
- The API images published at `ghcr.io/wildego/food-db:latest`,
  `ghcr.io/wildego/pharma-db:latest` and `ghcr.io/wildego/exercise-db:latest`
  (built from the sibling repositories), or substitute your own image names in
  `compose.yml`.

## First start

```bash
cd infrastructure
cp .env.example .env
cp example.Caddyfile Caddyfile
```

Fill in `.env` (see below) and generate the two things Pocket ID and Caddy
cannot start without.

**The encryption key** — Pocket ID seals its signing keys with it. Generate once
and keep it:

```bash
openssl rand -base64 32   # paste into POCKET_ID_ENCRYPTION_KEY
```

**The token verification key** — Caddy checks Pocket ID access tokens offline,
so it needs Pocket ID's public signing key as a PEM file next to `Caddyfile`.
Pocket ID publishes it as JWKS; convert it once on the host (needs Python 3 and
the `cryptography` package — `pip install cryptography` if it is missing):

```bash
AUTH_DOMAIN=$(grep '^AUTH_DOMAIN=' .env | cut -d= -f2)
curl -fsSL "https://$AUTH_DOMAIN/.well-known/jwks.json" | python3 -c '
import base64, json, sys
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.hazmat.primitives import serialization

keys = json.load(sys.stdin)["keys"]
if not keys:
    sys.exit("no keys in JWKS")
if len(keys) > 1:
    print(len(keys), "keys published; using the first (", keys[0]["kid"], ")", file=sys.stderr)
num = lambda s: int.from_bytes(base64.urlsafe_b64decode(s + "=" * (-len(s) % 4)), "big")
key = keys[0]
pub = rsa.RSAPublicNumbers(num(key["e"]), num(key["n"])).public_key()
open("pocket-id.pub.pem", "wb").write(
    pub.public_bytes(serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo))
print("wrote pocket-id.pub.pem for kid", key["kid"])
'
```

The file must exist before Caddy starts: `compose.yml` mounts it read-only at
`/etc/caddy/pocket-id.pub.pem`, and Caddy refuses to boot without it. Then:

```bash
docker compose up -d --build
```

### `.env`

| Variable                   | Meaning                                                                    |
| -------------------------- | -------------------------------------------------------------------------- |
| `PARENT_DOMAIN`            | Base domain, e.g. `example.com`. The portal cookie is scoped to it.        |
| `AUTH_DOMAIN`              | Public name of the auth host, e.g. `auth.example.com`.                     |
| `POCKET_ID_URL`            | Public URL of Pocket ID. Must equal its `APP_URL`, e.g. `https://auth.example.com`. |
| `POCKET_ID_ENCRYPTION_KEY` | Encrypts Pocket ID's signing keys. Required. Rotating it signs everyone out and invalidates client secrets. |
| `POCKET_ID_CLIENT_ID`      | Client ID of the **Caddy portal** client in Pocket ID (confidential).      |
| `POCKET_ID_CLIENT_SECRET`  | Its secret.                                                                |
| `POCKET_ID_UPSTREAM`       | Inside the network, defaults to `pocket-id:1411`.                          |
| `FOOD_DOMAIN` / `PHARMA_DOMAIN` / `EXERCISE_DOMAIN` | Public host names for each API.             |
| `FOOD_UPSTREAM` / `PHARMA_UPSTREAM` / `EXERCISE_UPSTREAM` | Compose service addresses, `food:8082`, `pharma:8083`, `exercise:8084`. |
| `USDA_API_KEY`             | Optional; enables USDA FoodData Central results in the food catalogue.     |
| `LITESTREAM_*`             | Optional backup destinations (see [Backups](#backups)).                    |

`POCKET_ID_UPSTREAM` uses the Compose service name, but `POCKET_ID_URL` must be
the public HTTPS URL: the issuer in every token is that URL, and the dashboard
and the iOS app validate against it.

## Pocket ID setup

The very first visit to `https://<AUTH_DOMAIN>` asks you to register the
administrator. Do that once, add a passkey, and keep that account for
administration only.

Then create **three OIDC clients** under **Administration → OIDC Clients**:

| Client       | Type         | Callback URLs                                                                 | Used by |
| ------------ | ------------ | ----------------------------------------------------------------------------- | ------- |
| `caddy-portal` | Confidential | `https://<AUTH_DOMAIN>/caddy-security/oauth2/generic/authorization-code-callback` | Caddy's login portal (`POCKET_ID_CLIENT_ID` / `POCKET_ID_CLIENT_SECRET`) |
| `management-dashboard` | Public | `https://<dashboard-host>/auth/callback` and `http://localhost:5173/auth/callback` for development | The React Router dashboard in `../management` |
| `ios-app`    | Public       | `com.luisbizarro.hypertr0phy://auth/callback`                                  | The native app in `../app` |

Notes for each:

- **caddy-portal** is a normal web client: copy the generated secret into
  `POCKET_ID_CLIENT_SECRET` before you leave the page (Pocket ID shows it once),
  put the client ID in `POCKET_ID_CLIENT_ID`, and turn PKCE on.
- **management-dashboard** is a public client — no secret. Pocket ID requires
  PKCE for public clients. Add a **Logout Callback URL** (for example
  `https://<dashboard-host>/`) so signing out returns to the dashboard. In
  `../management/.env` set `AUTH_CLIENT_ID` to its client ID — leave
  `AUTH_CLIENT_SECRET` empty, which is how the dashboard knows it is a public
  client (PKCE only).
- **ios-app** is a public client too. Its callback is the app's custom URL
  scheme, not a web URL. The app's default client ID is `ios-app` and can be
  changed under Settings → Identity Provider.

### Groups

The catalogue APIs only accept writes from users in `food-admin`,
`pharma-admin` or `exercise-admin`. Create all three under **Administration →
User Groups**, add the publishers to them, and optionally restrict each client's
**Allowed User Groups** so only those users can sign in at all.

Pocket ID sends group names in the `groups` claim only when the client requests
the `groups` scope. All three request it:

- the portal (`scopes openid email profile groups` in `Caddyfile`),
- the dashboard (`AUTH_SCOPES`, default `openid profile email groups`),
- the iOS app (`openid profile email groups offline_access`).

Group claims appear by **name** (`food-admin`), not by the friendly display
name shown in the admin UI. Keep the names lowercase and hyphenated exactly as
above.

### Claims in the access token

Requesting a scope is not enough for the APIs: Pocket ID releases the profile
claims in the **ID token** and in the userinfo response, while the **access
token** is an RFC 9068 token carrying only `sub`, `iss`, `aud`, `iat`, `exp` and
`type`. Verified against the released image (`v2`, 2.19.3): only
`applyIDTokenClaims` adds claims, so the access token never has them, whatever
scopes it was granted.

Caddy verifies whichever token the caller sends, so today:

- a client that sends its **ID token** gets its identity forwarded — signature,
  issuer and claims all check out;
- a client that sends its **access token** verifies but identifies nobody, and
  the request is served anonymously (see [API authorization](#api-authorization)).

Putting the claims into the access token needs Pocket ID's **claim mapping
policies**, which are not in a release yet:

| Image                                   | Version      | Claim mapping | State |
| --------------------------------------- | ------------ | ------------- | ----- |
| `ghcr.io/pocket-id/pocket-id:v2` (`latest`) | 2.19.3    | no            | Starts; access tokens stay claim-less. Custom claims are ID-token only. |
| `ghcr.io/pocket-id/pocket-id:next`      | 2.19.2-next  | partial       | **Does not start**: `failed to bootstrap the built-in claim mapping policy: SQL logic error: no such table: claim_mapping_policies`. |

That is why `compose.yml` pins `v2`. The `next` tag is an older snapshot of the
unreleased branch, not the v3 release, and it cannot build its database from
scratch — nor, with no migration for the new table, from an existing one.

When claim mapping ships, the procedure is: **Administration → Claim mapping
policies**, add a policy starting from the built-in one, tick **Access token**
for `preferred_username` (from `username`), `name` (from `full_name`), `email`
and `groups`, and assign every client that calls the APIs (the dashboard and
the iOS app) to that policy. A client's **OIDC data preview** then shows the
claims in the access token, and no client change is needed.

Until then, the identity headers only appear for callers sending the ID token.
The dashboard and the native app both request `openid`, so both receive one;
switching them to send `id_token` instead of `access_token` is the workaround.
It relies on `api-policy` not checking `aud` — caddy-security's policies have no
audience match — which is also why a token minted for another of your clients
validates.

## Caddy and Caddy Security

`example.Caddyfile` does three things:

1. Loads caddy-security and declares one generic OIDC identity provider pointed
   at Pocket ID (`POCKET_ID_URL`, `/.well-known/openid-configuration`).
2. Runs the login portal on the auth host: `/caddy-security/*` is handled by
   caddy-security, every other path is proxied to Pocket ID. Because Pocket ID
   is the provider *and* sits behind the same host, there is one sign-in page
   and one session.
3. Proxies the API hosts to their services with *optional* authentication:
   any `Remote-*` header a client sent is stripped, then a bearer token is
   verified and the identity injected only when it checks out.

The portal cookie is scoped to `.<PARENT_DOMAIN>` (`cookie domain`), which is
what lets a sign-in on the auth host be recognised on the other hosts.

`caddy.Dockerfile` compiles Caddy with `github.com/greenpau/caddy-security`. CI
publishes it as `ghcr.io/<owner>/caddy:latest` for amd64, arm64 and armv7; the
Compose file pulls `ghcr.io/wildego/caddy:latest`. If you fork or rename the
repository, change the image in `compose.yml` (or build locally with
`docker build -f caddy.Dockerfile -t ghcr.io/wildego/caddy:latest .`).

### API authorization

The API hosts serve everyone: reads are public, and a caller that presents a
Pocket ID access token also gets its identity forwarded. Both browser clients
(the dashboard) and the native app send `Authorization: Bearer <access token>`;
the token is an RS256 JWT signed by Pocket ID.

`api-policy` verifies that token offline against `pocket-id.pub.pem` (the
public key from `https://<AUTH_DOMAIN>/.well-known/jwks.json`, converted to PEM
and mounted read-only at `/etc/caddy/pocket-id.pub.pem`), requires Pocket ID as
issuer, and injects:

| Header          | From claim           |
| --------------- | -------------------- |
| `Remote-User`   | `preferred_username` |
| `Remote-Email`  | `email`              |
| `Remote-Name`   | `name`               |
| `Remote-Groups` | `groups`             |

Pocket ID signs **RFC 9068 access tokens that carry only `sub`, `iss`, `aud`,
`iat`, `exp` and `type`**. The profile claims in the table above (and the
groups) live in the ID token and the userinfo response instead, so a policy that
verifies an access token cannot map them unless Pocket ID is told to put them in
the token — which no release does yet. See
[Claims in the access token](#claims-in-the-access-token).

Until that is configured, a token verifies but identifies nobody: caddy-security
still authorizes it and defaults its roles to `anonymous, guest`. The loopback
check therefore only reports success when `Remote-User` was filled, so such a
token is served like an anonymous request — publicly, without identity headers —
rather than reaching the API as a signed-in guest.

An anonymous request, an expired token, a forged or tampered one, a token
without profile claims, or a token from another issuer is not an error: the
policy fails, Caddy drops the identity and proxies the request anyway, so public
reads keep working and nothing is ever redirected to the portal. Any valid token
from this Pocket ID is accepted; the APIs themselves decide which groups
(`food-admin`, `pharma-admin`) may write.

The authorization check runs against a loopback listener (`http://127.0.0.1:9091`,
bound to localhost and never published). caddy-security's `authorize` is hard
wired to answer a denial with a redirect to the portal, so the API proxy happens
*inside* the check's response handlers and the redirect never reaches the client.

Things to keep in mind:

- **Rotate the pinned key with Pocket ID.** If the signing key in Pocket ID
  changes, replace `pocket-id.pub.pem` and recreate the Caddy container, or every
  token stops validating (reads keep working, writes answer `403`).
- **The token's audience is not checked.** caddy-security policies have no
  audience match, so a token minted for a different Pocket ID client of yours is
  accepted too. Signature and issuer are what bind the token to this instance.
- **The portal session cookie is not used by the APIs.** Signing in at the auth
  host is still how you reach Pocket ID's dashboard, but API identity comes from
  the bearer token only — the native app cannot hold a portal cookie.

Whenever Pocket ID's signing key changes (a reset `POCKET_ID_ENCRYPTION_KEY`, a
restored volume, or a rotation), regenerate `pocket-id.pub.pem` with the command
from [First start](#first-start) and recreate Caddy:

```bash
docker compose up -d --force-recreate caddy
```

A restart alone is not enough: `compose.yml` passes the environment at creation
time, and Caddy only re-reads the mounted Caddyfile on recreate.

## Backups

Litestream replicates the SQLite catalogues off-site. It is behind the `backup`
profile, so a plain `docker compose up -d` leaves it out:

```bash
docker compose --profile backup up -d
docker compose logs -f litestream-food litestream-pharma litestream-exercise
```

Fill in the credentials and bucket for any of the three destinations in `.env`
(Tigris, Filebase, Supabase Storage S3); a destination without credentials is
skipped instead of failing. The databases use the same bucket under different
object paths (`nutrition.db`, `pharma.db`, `exercise.db`).

Restore one database from a destination — stop the API first so it cannot keep
writing, and use `--no-deps` so `run` does not start the API again:

```bash
docker compose stop food
docker compose --profile backup run --rm --no-deps litestream-food restore filebase
docker compose start food
```

## Operations

```bash
docker compose ps                 # health and status
docker compose logs -f caddy      # TLS, proxy and portal errors
docker compose logs -f pocket-id
docker compose pull && docker compose up -d   # update images
```

### Upgrading Pocket ID

Pocket ID migrates its database by itself on start, but only forwards: a
restore is the way back. Before `docker compose pull`:

```bash
docker compose stop pocket-id caddy
docker run --rm -v hypertr0phy_pocket-id-data:/data -v "$PWD:/backup" \
  alpine tar czf /backup/pocket-id-data.tgz -C /data .
```

The upgrade from v1 to the v2 image regenerates the signing keys (v2 moved them
into the database), so **regenerate `pocket-id.pub.pem`** and recreate Caddy
afterwards, and every user signs in again.

Pocket ID keeps its data in the `pocket-id-data` volume; back that volume up the
same way as anything else that matters. Changing `POCKET_ID_ENCRYPTION_KEY`
invalidates existing sessions and client secrets, and changing
`POCKET_ID_URL`/`APP_URL` changes the issuer, which breaks every registered
client until its configuration matches again.

## Troubleshooting

| Symptom | Likely cause |
| ------- | ------------ |
| `redirect_uri` / callback mismatch on sign-in | The URL is not byte-for-byte identical to the client's callback URL in Pocket ID (`https`, trailing slash, port). |
| `issuer` mismatch, or the app cannot load OpenID configuration | `POCKET_ID_URL` does not equal Pocket ID's `APP_URL`, or the auth host is not reachable from inside the container. Check `curl https://<AUTH_DOMAIN>/.well-known/openid-configuration`. |
| Portal login loops | Cookie domain: `cookie domain .{$PARENT_DOMAIN}` must cover every host, and the browser must see HTTPS. |
| Writes return `403` | No `Remote-Groups` reached the API — the token failed verification; see [API authorization](#api-authorization). |
| Caddy fails with `failed to perform replacement` or a missing file | `pocket-id.pub.pem` is absent — regenerate it (see [First start](#first-start)) and recreate Caddy. |
| Groups are missing from a token | The client did not request the `groups` scope, or the user is not in a group. |
| An authenticated call reaches the API with no `Remote-*` headers | The caller sent an access token, which carries no profile claims in any released Pocket ID. Send the ID token instead, or wait for claim mapping — see [Claims in the access token](#claims-in-the-access-token). |
| Caddy will not start after an edit | Run `docker compose exec caddy caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile`. |
