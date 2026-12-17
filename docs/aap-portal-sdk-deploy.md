# AAP Portal SDK deployment runbook

This runbook brings up the Portal host and its new AAP authentication packages
on the `feat/portal-sdk-deploy` branch. The first iteration proves the Portal
login against a real AAP controller. The renamed `flightctl-aap-portal-plugin`
checkout provides the Flightctl fleet pages and API integration.

## First iteration: authenticated Portal

Use the native SDK workflow and the `core` profile. It includes the Portal
host and AAP authentication packages while leaving APME and optional content
contributors out of this first boot.

### 1. Check out the deployment branch

In `automation-portal-local`:

```bash
git branch --show-current
```

Use `feat/portal-sdk-deploy`. `PLUGIN_REPO` is a separate checkout of
`ansible-backstage-plugins`; point it at the source revision containing the
Portal SDK and AAP packages compatible with RHDH `next-2.1`.

### 2. Keep the previous environment and prepare the new one

The earlier `.env` is preserved locally as `.env-from-main`. It is ignored by
Git along with `.env`; neither file belongs in a commit. The working `.env`
uses these settings for this iteration:

```dotenv
AAP_MOCK=0
AAP_HOST_URL=https://aap-aap-operator.apps.127.0.0.1.nip.io
AAP_PUBLIC_URL=https://aap-aap-operator.apps.127.0.0.1.nip.io
AAP_HOST_ALIAS=aap-aap-operator.apps.127.0.0.1.nip.io
AAP_TOKEN=<AAP API token>
OAUTH_CLIENT_ID=<Portal OAuth client ID>
OAUTH_CLIENT_SECRET=<Portal OAuth client secret>
PLUGIN_REPO=/path/to/ansible-backstage-plugins
RHDH_IMAGE=quay.io/rhdh-community/rhdh:next-2.1
PORTAL_PROFILE=core
NFS_PACKAGE_MODE=workspace
```

Replace the example values in `.env` only. Keep tokens and the OAuth secret out
of this document and out of Git. `AAP_HOST_URL` must be reachable from the
Portal container; `AAP_PUBLIC_URL` must be reachable by the browser. They can
be the same URL. The supplied local `nip.io` route resolves to loopback on the
host, so `AAP_HOST_ALIAS` maps that hostname to Podman's host gateway for the
RHDH container while preserving the route's Host header and TLS name.

For this first local test, use a read-scoped token for the `admin` account if
normal-user token creation is unavailable. Treat it as temporary and replace
it with a dedicated read-only service account token before shared use.

The RHDH container does not trust this local route's certificate chain by
default. The existing AAP settings use per-provider `checkSSL: false` for these
development requests; keep global Node TLS verification enabled.

`AAP_MOCK=0` disables the local AAP mock and uses the real controller. Do not
start this mode until the controller is reachable and the required values
above are set. If real AAP is not ready, use `AAP_MOCK=1` for a temporary mock
login smoke check; that does not verify real AAP authentication.

`PORTAL_PROFILE=core` is the package selection for this native workflow. It
omits APME, so `PORTAL_ONLY` is unnecessary and `make nfs-dev` will not start
APME.

### 3. Register the Portal OAuth callback

In the AAP OAuth application, register this redirect URI:

```text
http://localhost:7007/api/auth/rhaap/handler/frame
```

For logout testing, also register `http://localhost:7007/` as a post-logout
redirect and confirm the controller advertises the OIDC end-session endpoint
at `/o/logout/`.

The **Sign out** control under Settings → Auth providers clears the Portal's
AAP provider/API session; it does not clear the AAP controller's browser login.
When Backstage identity exists, the Portal profile's AAP **Sign out** action
also redirects through the controller logout endpoint. Before identity exists,
use the controller URL directly to force a fresh login:

```text
https://aap-aap-operator.apps.127.0.0.1.nip.io/o/logout/?client_id=${OAUTH_CLIENT_ID}&post_logout_redirect_uri=http%3A%2F%2Flocalhost%3A7007%2F
```

The `post_logout_redirect_uri` must be registered on the AAP OAuth
application. After AAP confirms logout and returns to Portal, reload
`http://localhost:7007` to retry sign-in.

### 4. Prepare and start the Portal

From the `automation-portal-local` checkout:

```bash
NFS_PREPARE_ONLY=1 make nfs-dev
SKIP_EXPORT=1 make nfs-dev
```

The first command exports the selected Portal packages and generates the
native overlays without starting services. After it succeeds, the second
command reuses those exports and starts RHDH. To skip the separate preparation
step, run `make nfs-dev` once after `.env` and the AAP OAuth application are
ready.

When the AAP sign-in source or Portal auth config changes, re-export that
package and restart with:

```bash
EXPORT_PLUGINS=aap-app-auth make nfs-dev
```

This exports `aap-app-auth`, prepares the native overlay, and starts the Portal.
Do not set `SKIP_EXPORT=1` when applying these changes. This command has been
run for the current auto-start trial.

Use `make nfs-dev` for this branch's native SDK composition. The legacy
`make dev` and `make start` targets use different overlays. A normal NFS start
preserves the database volume; do not add `WIPE=1` or run `down -v` for this
setup.

Each NFS Compose command now applies the existing Lightspeed-disabled override,
which keeps `lightspeed-core` and `rag-init` behind the inactive `lightspeed`
profile. This prevents them from being started by this workflow.

The base `rhdh-local` compose stack can leave a stopped `lightspeed-core`
container dependent on `rhdh`. NFS startup removes that stopped container only
when it belongs to this checkout; if it is running or belongs elsewhere, the
script stops and asks you to handle it before retrying. The earlier dependent-
container failure happened before this cleanup was added; rerun the command
above to continue.

### 5. Confirm real AAP login

Open <http://localhost:7007>. After the updated app config and `aap-app-auth`
package are loaded, complete the AAP login if prompted and confirm the Portal
shows a Backstage identity. Test sign-out if the post-logout URI is registered.
The `core` profile intentionally omits APME, Content Management, and Edge
Manager pages.

#### Current sign-in investigation

The following observations describe the behavior before the AAP team's
extension-order fix documented below.

The Portal starts and the AAP OAuth provider is configured. The native
`aap-app-auth` frontend module is exposed and its assets are served. The
observed OAuth flow was started from `/settings/auth-providers`; its callback
returned successfully and the AAP provider session refreshed. That Settings
connection only stores an AAP API session. Its **Sign out** control disconnects
that provider session; it does not create a Backstage identity.

The browser's 401 responses from Portal APIs are consistent with having no
Backstage identity yet. Opening `/sign-in` returns 404 in this host, so it is
not a valid direct entry point. The root URL redirects to
`/create/templates?filters[kind]=template&filters[user]=all`, and Settings
shows **No backstage identity**. The generated app config enables
`sign-in-page:app/rhaap`, and the runtime served the AAP frontend module; the
Portal's sign-in entry point is still under investigation. The AAP sign-in UI
briefly appears on the root or template page, then disappears; the same was
reported on earlier branches. Recent backend logs so far show the Settings
provider flow only, not a Backstage sign-in attempt, so the brief display has
not yet been tied to a resolver callback. During the latest reproduction, the
address stayed on `localhost`; the last-five-minute log query had no
`/api/auth/rhaap/start` or callback requests. This points to a transient
frontend render before any AAP OAuth request reaches the backend. The captured
markup is the Backstage sign-in page. Backstage stores the previously selected
provider in browser local storage under
`@backstage/core:SignInPage:provider` and checks for an existing session when
the page mounts. The user checked local storage and found no auth-provider
entry, so a saved sign-in provider does not explain the brief display. The same
behavior occurs in a private browser window, which also rules out an ordinary
browser session/cache explanation. The root URL's redirect to
`/create/templates` is the Portal landing-page behavior; it is separate from
the sign-in component briefly rendering and disappearing while the URL stays
the same.

The first automatic sign-in experiment ran before the root-level selector was
fixed. The Portal showed the landing page without the AAP card and made no
`/api/auth` requests; its first failed call was `POST /api/permission/authorize`
with `401 Missing credentials`, expected while there is no Backstage identity.
After the selector moved to the root, the AAP card returned but still vanished
after about 200 ms. The corrected single-provider auto-start version was
exported. With the AAP provider session signed out, reloading `localhost:7007`
showed the AAP login flow. The callback then returned `302` to
`/api/auth/rhaap/handler/frame`, and later refresh requests returned `200` with
an AAP access token and a `backstageIdentity` for `user:default/aap-user-4`.
However, Settings still showed no host Backstage identity, and the following
`POST /api/permission/authorize` returned `401 Missing credentials` without a
Bearer header. The AAP provider session and the host `identityApi` therefore
remain separate in this setup.

The colleague's config example exposed a host config mismatch: the overlay had
`signInPage: rhaap` nested under `auth`, and `prepare-nfs.mjs` deletes that
nested key. The sibling AAP auth docs use root-level `signInPage: rhaap`. The
overlay already enables `enableExperimentalRedirectFlow`; it now also sets
`signInPage` at the root. The second auto-start trial uses the single-provider
`provider` form so Backstage can start OAuth when the component mounts. After
re-export, check for `/api/auth/rhaap/start` and then the callback.

The active resolver is `allowNewAAPUserSignIn`, and the native core profile
includes the AAP user provisioner it needs. It creates a missing AAP user in
the catalog during sign-in, so a static User entry is not required for this
resolver. The Portal overlay defines template locations and does not explicitly
add the base `users.yaml` location; it also configures AAP user sync. A static
entity would matter if switching to the existing-user resolver. Before signing
out of AAP, the only auth request observed was
`/api/auth/rhaap/refresh?optional`, which refreshes the separate AAP API
session. The later observed refresh response included a `backstageIdentity`
token, but the Portal's host `identityApi` still did not attach that token to
its own API requests.

#### AAP team's sign-in extension-order fix (verified)

The AAP team identified that RHDH can be sensitive to the order of the sign-in
page extensions. `scripts/prepare-nfs.mjs` now enables
`sign-in-page:app/rhaap` before disabling `sign-in-page:app`; the entries were
moved, not duplicated. No resolver, OAuth callback, or other app extension was
changed.

The first two entries in the generated source are:

```js
config.app.extensions = [
  { "sign-in-page:app/rhaap": true },
  { "sign-in-page:app": false },
  // other app extensions follow
];
```

The generated RHDH app config represents them as:

```yaml
app:
  extensions:
    - sign-in-page:app/rhaap: true
    - sign-in-page:app: false
```

For the current Edge Manager selection, the active generated file is
`overlay/app-config.portal.nfs.core-290d9d184b12.yaml`; the suffix changes with
the selected plugin set. The older un-hashed
`overlay/app-config.portal.nfs.core.yaml` is not the active file for that
composition and still has the previous order.

Before this edit, the full `scripts/prepare-nfs.mjs` was saved at
`/tmp/prepare-nfs.mjs.before-aap-signin-fix`. To restore the exact previous
file, including its earlier uncommitted setup changes, run:

```bash
cp /tmp/prepare-nfs.mjs.before-aap-signin-fix scripts/prepare-nfs.mjs
SKIP_EXPORT=1 make nfs-dev
```

The user ran the normal `make nfs-dev` startup and tested sign-in from
<http://localhost:7007/>. It worked: Settings now shows a Backstage identity,
and the original Portal API 401s stopped.

## Second iteration: Flightctl AAP Portal plugin

### Retest the renamed Flightctl plugin

Set the plugin checkout and Flightctl endpoints in `.env`:

```dotenv
FLIGHTCTL_AAP_PORTAL_PLUGIN_REPO=/path/to/flightctl-aap-portal-plugin
FLIGHTCTL_AAP_PORTAL_PLUGIN_API_BASE_URL=https://api.192.168.1.131.nip.io:3443
FLIGHTCTL_AAP_PORTAL_PLUGIN_UI_BASE_URL=http://localhost:9000
FLIGHTCTL_AAP_PORTAL_PLUGIN_SKIP_TLS_VERIFY=1
```

The checkout variable makes `make nfs-dev` export and mount both packages.

### Test the published CI artifacts

The quoted `0.1.0-alpha.0` tag is not currently published. To test the CI
build instead of a local checkout, unset `FLIGHTCTL_AAP_PORTAL_PLUGIN_REPO` and set:

```dotenv
FLIGHTCTL_AAP_PORTAL_PLUGIN_OCI=oci://quay.io/flightctl/flightctl-aap-portal-plugin:0.1.0-alpha.0-f8f9c4b4
```

The native NFS workflow installs both image layers as `internal-backstage-plugin-flightctl-aap-portal-plugin` and its backend, without exporting source or bind-mounting `dist-dynamic`. Set either the checkout variable or the OCI image, not both. Prepare and start with the usual commands:

```bash
NFS_PREPARE_ONLY=1 make nfs-dev
SKIP_EXPORT=1 make nfs-dev
```
The native overlay shares the host AAP auth API with the frontend and configures
the backend Flightctl endpoint. The TLS bypass is for this local certificate;
remove it when the endpoint has a trusted certificate.

If the plugin reports `connect ECONNREFUSED <IP>:3443`, the Portal reached
the configured IP but no service accepted TCP connections on that port. This
is a network/listener issue, not an AAP authentication or TLS verification
failure. Compare reachability from the host and Portal container:

```bash
curl -k --connect-timeout 4 -sS -o /dev/null -w 'HTTP %{http_code}\n' \
  https://api.192.168.1.131.nip.io:3443/api/v1/auth/permissions

podman exec -e NODE_OPTIONS= rhdh node -e 'const https = require("node:https"); const req = https.get({ hostname: "api.192.168.1.131.nip.io", port: 3443, path: "/api/v1/auth/permissions", rejectUnauthorized: false }, res => { console.log("HTTP", res.statusCode); res.resume(); }); req.on("error", e => console.log(e.code || e.message));'
```

An HTTP status (often 401 without a token) means the API is reachable. If the
host also gets connection refused, verify the Flightctl API is running and
listening on port `3443`. The `curl -k` flag is only for this connectivity
probe; it does not change the Portal's TLS settings.

For this setup, the host listener is on `0.0.0.0:3443`, and the RHDH
container can reach the same port through `host.containers.internal`. The NFS
overlay maps the API hostname from
`FLIGHTCTL_AAP_PORTAL_PLUGIN_API_BASE_URL` to Podman's host gateway, preserving
the `api.192.168.1.131.nip.io` hostname for HTTPS. Since
the renamed plugin source must be exported before startup, run:

```bash
make nfs-dev
```

Then open <http://localhost:7007/edge-management/fleets>. If the UI has no AAP
provider session, connect it under Settings → Auth providers first. After
signing out and back in, check the selected organization's fleets. An empty
fleet list is expected when that organization has no fleets. In DevTools,
confirm Flightctl plugin requests carry an `Authorization: Bearer …` header;
do not paste the token value.

## Progress

- [x] `automation-portal-local` is on `feat/portal-sdk-deploy`.
- [x] Previous `.env` saved as `.env-from-main`; new `.env` configured for real
  AAP, with the controller URL, OAuth application, and read-scoped admin token
  kept locally.
- [x] Core native exports prepared from the updated plugin checkout; parity
  passed for 10 Portal packages plus stock RBAC. No services were started.
- [x] AAP URL saved locally. Host access returned HTTP 200; container access
  returned HTTP 200 with the hostname mapped to Podman's host gateway.
- [x] AAP route responds from the host and through Podman's host gateway.
- [x] Register the OAuth callback and set the read-scoped `admin` token in
  local `.env`.
- [x] Run `SKIP_EXPORT=1 make nfs-dev`; the Portal starts, with AAP sign-in
  still under investigation (see above).
- [x] Move `signInPage` to the documented root-level config.
- [x] Retry single-provider auto-start with the corrected selector.
- [x] Re-export `aap-app-auth`; after signing out of the AAP provider session,
  reloading now shows the AAP login flow.
- [x] Apply the AAP team's sign-in extension ordering fix with a full-file
  rollback copy saved under `/tmp`.
- [x] Run the ordered-extension sign-in trial; Backstage identity now appears
  and the original Portal API 401s stopped.
- [x] Configure the renamed Flightctl plugin API and UI URLs in local `.env`.
- [x] Previously export and start the Edge Manager checkout with `make nfs-dev`.
- [x] Previously load fleet rows from `ansible-backstage-plugins/demoData.yaml`
  in Edge Manager.
- [x] Retest the renamed Flightctl AAP Portal plugin with `make nfs-dev`; the
  `/edge-management/fleets` route loads.
