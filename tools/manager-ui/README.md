# Manager UI

A small web front end for [`manage-model-servers`](../../MODEL_SERVERS.md),
served by Node.js 26 from the router CT on HTTP port 80. It has no npm
dependencies: `server.mjs` (HTTP, auth, streaming), `commands.mjs` (the
allowed commands and how their arguments are built) and `public/` (the page).

The router CT's config repository (`/app/config-repo`) does not carry this
folder, so copy it in from a clone of this repository on the CT's Proxmox host
and run its installer there:

```bash
tar -C tools -czf - manager-ui | pct exec <CT_ID> -- tar -xzf - -C /root
pct exec <CT_ID> -- bash /root/manager-ui/install.sh
# → Manager UI: http://<ct-ip>/  (user: admin)   Password: … (shown once)
```

The page and `manage-model-servers` in the CT have to be from the same version:
a page older or newer than the script offers tiers or commands the script does
not know. `CT_ID=<CT_ID> bash tools/update-router-services.sh --host` (which
`tools/upgrade-all.sh` runs) updates the script, then the UI where it is
installed.

The installer downloads the newest Node.js 26 from nodejs.org into
`/opt/node` (checked against the release's `SHASUMS256.txt`), copies the UI to
`/opt/osr-manager-ui`, writes a random password to
`/etc/osr-manager-ui/password` and enables `osr-manager-ui.service`. Re-run it
to update the UI alone. `NODE_VERSION=26.x.y` pins a release,
`UI_PORT=8081` changes the port (kept on later runs), `--uninstall` removes the unit and the app.

## What it does

The page lists every `manage-model-servers` command as a form: inspect
(`status`, `list`, `models`, `discover`), servers, models, cloud models and
ComfyUI, secrets, alerts, `apply` and `commit`. Output streams into the page
as the script runs, so a long `apply` shows its health checks as they happen.
The page shows the command line it is about to run before you run it.

**API keys** (top bar) lists every server kind that takes an API key (LM
Studio, Strata, Basalt, Maya, Xolotl, Avalon, Kindi, Colibri, PolyStrata,
Magnitude, TrashCanAI): its
`secrets.env` variable, how many configured servers are of that kind and
whether a key is stored. Each row sets, replaces or clears that kind's key
(`set-<kind>-token`, applied afterwards unless you untick it). The page reads
`manage-model-servers key-status` through `GET /api/keys`, which reports only
set or not set: a stored key is never sent back to the browser.

## Security

* **Root.** `manage-model-servers` is root-only, so the service runs as root.
  It is not under `services/` because the repo tests require those units to
  run as `osr-router` with no capabilities.
* **Authentication.** HTTP Basic, user `admin`, password from
  `/etc/osr-manager-ui/password`. The server refuses to start without a
  password. After 10 failed logins, an address is blocked for 5 minutes.
* **Plain HTTP.** Port 80 has no TLS, so the password and any token you type
  cross the network in clear text. Use it on a trusted LAN only, or put a TLS
  reverse proxy in front.
* **No shell parsing of input.** Commands run with `spawn(argv)` through a
  fixed `sh -c` wrapper that takes the program and its arguments as `"$0" "$@"`,
  so no value is ever parsed as shell code. Only commands in
  `commands.mjs` run. Tiers and kinds must be on its lists, and no value may
  start with `-` unless the spec allows that value (`--off`, `--generate`,
  `-1`).
* **Secrets.** Tokens and API keys go to the script on stdin, the way its
  "enter, confirm" prompt reads them. They never appear on the command line or
  in the log. Webhook URLs and a custom router API key are not handled this
  way, because the script takes them only as arguments. Webhook arguments are
  redacted from the UI service log.
* **CSRF.** A browser sends Basic credentials along with requests from any
  site. To block forged requests, `POST /api/run` requires a JSON body and an
  `X-OSR-UI` header, and it refuses a foreign `Origin`. A strict CSP and
  `X-Frame-Options: DENY` are set on every page.
* **One write at a time.** A second writing command gets HTTP 409 while one
  is running. The script's own config lock still applies (`CONFIG_LOCK_WAIT=5`).
* **No interruptions.** Closing the tab does not stop a running command, and
  the unit uses `KillMode=process`, so restarting the UI does not stop one
  either. Each job writes to private files under `/var/lib/osr-manager-ui/jobs`
  instead of pipes, so the script never writes into a dead pipe. A job's files
  are removed when it finishes. If the UI restarts while a job runs, the new
  instance picks it up: the page shows a banner, follows the output (what the
  job printed before the restart and after) and shows its exit code, which a
  small `sh` wrapper records. A writing job keeps other writes out (HTTP 409)
  until it ends. A job stays listed until you dismiss it. The newest 20 are
  kept (`KEEP_INTERRUPTED`).
* **Timeouts.** Each job runs in its own process group. After
  `JOB_TIMEOUT_SECONDS` (default 1800), SIGTERM and then SIGKILL stop the script
  and everything it started.

## Development

```bash
node --test tools/manager-ui/manager-ui.test.mjs
# run against a fake script:
UI_PASSWORD=dev PORT=8099 JOB_DIR=/tmp/osr-manager-ui-jobs MMS_BIN=/path/to/fake node tools/manager-ui/server.mjs
```
