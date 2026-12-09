# wg-easy-sentinel

A small Bash service that checks a wg-easy container and sends peer activity notifications through [Pushover](https://pushover.net/). It runs entirely on the server and needs no client agents. Deploy with [authenticated wg-easy metrics](#run-without-the-docker-socket) to run Sentinel without Docker API access.

Sentinel polls WireGuard handshake timestamps, compares them with persistent state, and queues notifications when a peer becomes active or inactive. WireGuard is silent when idle: **inactive means the last handshake exceeded your threshold, not that the client explicitly disconnected.**

## Quick start

Requires a Linux Docker host, Docker Compose v2, a running wg-easy container, and a Pushover application token and user key.

```sh
git clone https://github.com/valar12/wg-easy-sentinel.git
cd wg-easy-sentinel
(umask 077 && cp .env.example .env)
```

This setup uses [Docker socket access](#security). Configure the wg-easy container name and Pushover credentials in `.env`, or use the [mounted-secret setup](#configuration) to keep credentials out of the container environment.

To use a prebuilt image, follow the [GitHub Container Registry instructions](#github-container-registry-image) after creating and configuring `.env`. To run without granting Sentinel Docker access, use the [metrics setup](#run-without-the-docker-socket).

```sh
docker compose up -d --build
docker compose logs -f wg-easy-sentinel
```

Compose builds the source in this checkout and uses the local `wg-easy-sentinel:local` image. It does not pull the original project's image. State and queued notifications live in `/srv/Appdata/wg-easy-sentinel` on the host, mounted at `/app/data`. Set `SENTINEL_DATA_DIR` in `.env` to use another host directory.

```sh
docker compose down
```

The host data directory persists after `down`. Deleting its contents removes the last observed peer states and pending notifications.

## Run without the Docker socket

Use this deployment when your wg-easy instance provides authenticated JSON metrics. Sentinel runs as a dedicated numeric user, builds an image without the Docker CLI, and mounts only the dedicated state directory and the configured secret files. The regression fixture uses the per-peer JSON fields verified in wg-easy v15.2.0 and v15.5.0. Metrics describe the interface configured in wg-easy and omit disabled peers from Sentinel's observations. Verify the endpoint on your version before switching over. This deployment needs Docker Compose 2.24.4 or later to replace the base service's volume list. [Compose file merge rules](https://docs.docker.com/reference/compose-file/merge/#replace-value)

1. In wg-easy's **Admin Panel → General**, enable JSON metrics and set a dedicated, strong metrics bearer password. Create `secrets/` with mode `0700` and store the original password in `secrets/wg_easy_metrics_password` as a single printable ASCII value without spaces. Keep the metrics route private. If the admin listener is exposed, restrict access to `/metrics/json` at that boundary before enabling it. [wg-easy metrics settings](https://github.com/wg-easy/wg-easy/blob/master/docs/content/guides/admin.md#general-settings)
2. Create a dedicated Docker bridge and attach the wg-easy container to it as well as its existing networks. Replace `wg-easy` with your container name. For a permanent setup, declare the external network `wg-easy-sentinel-metrics` in wg-easy's Compose project and add it to the wg-easy service's existing networks. A manual connection must be repeated if the container is replaced.

   ```sh
   docker network create --internal wg-easy-sentinel-metrics
   docker network connect wg-easy-sentinel-metrics wg-easy
   ```

3. Create a separate configuration file with `(umask 077 && cp .env.example .env.metrics)`. Configure Pushover credentials there or through your mounted-secret override. Set `SENTINEL_DATA_DIR` in `.env.metrics` to a new absolute host path, such as `/srv/Appdata/wg-easy-sentinel-metrics`. Create it with mode `0700` and ownership matching Sentinel's `SENTINEL_UID` and `SENTINEL_GID` (default `10001:10001`). Give that user read access to the metrics password file, ideally as its owner with mode `0400`. Apply the same ownership and mode to any Pushover files mounted into the service. With Docker's default Linux UID mapping, for example:

   ```sh
   sudo install -d -m 0700 -o 10001 -g 10001 /srv/Appdata/wg-easy-sentinel-metrics
   sudo chown 10001:10001 secrets/wg_easy_metrics_password
   sudo chmod 0400 secrets/wg_easy_metrics_password
   ```

   File-backed Compose secrets preserve host file ownership and permissions. If your Docker daemon remaps users, use the mapped host IDs. Keep any custom `STATE_FILE` and `LOCK_FILE` under `/app/data`. Metrics state is scoped to the endpoint URL and configured container/interface. Keep your existing Docker-mode state available for rollback.
4. Set `WG_METRICS_URL` in `.env.metrics` to the full HTTPS endpoint, including `/metrics/json`, with a certificate Sentinel trusts. Use a URL without credentials, query parameters, or a fragment. If the listener only serves HTTP over your dedicated bridge, set `WG_METRICS_URL=http://wg-easy:51821/metrics/json` and `WG_METRICS_ALLOW_HTTP=true`. HTTP sends the bearer password and peer data in cleartext between containers. The default network still provides outbound access to Pushover.
5. Build the socket-free image and run one dry check. Include any Pushover secrets override in the same file list each time.

   ```sh
   docker compose --env-file .env.metrics -f docker-compose.yml -f compose.metrics.yaml config --quiet
   docker compose --env-file .env.metrics -f docker-compose.yml -f compose.metrics.yaml build
   docker compose --env-file .env.metrics -f docker-compose.yml -f compose.metrics.yaml run --rm -e DRY_RUN=true wg-easy-sentinel --once
   ```

   After the check succeeds, stop any previous Sentinel watcher with its original Compose files and start the metrics deployment. The dry check seeds the new state file, so later notifications report new transitions.

   ```sh
   docker compose --env-file .env.metrics -f docker-compose.yml -f compose.metrics.yaml up -d
   docker compose --env-file .env.metrics -f docker-compose.yml -f compose.metrics.yaml logs -f wg-easy-sentinel
   ```

Use the same file list for maintenance commands. To roll back, stop the metrics watcher and restart the original deployment using its original data directory and Compose options.

## GitHub Container Registry image

The default Compose configuration builds locally. To use the published Docker-mode image, create `compose.ghcr.yaml`:

```yaml
services:
  wg-easy-sentinel:
    image: ghcr.io/valar12/wg-easy-sentinel:latest
    pull_policy: always
```

Then run:

```sh
docker compose -f docker-compose.yml -f compose.ghcr.yaml pull
docker compose -f docker-compose.yml -f compose.ghcr.yaml up -d --no-build
```

This preserves the existing data bind mount and environment configuration. For a deployment that mounts Docker's socket, prefer an image digest you have reviewed, using `ghcr.io/valar12/wg-easy-sentinel@sha256:<digest>` in the override. Record the digest before upgrading so you can roll back to the same image. Private packages require `docker login ghcr.io` with package read access. [Pulling by digest](https://docs.github.com/en/packages/working-with-a-github-packages-registry/working-with-the-container-registry#pull-by-digest)

## Configuration

Copy `.env.example` for the common Compose settings. Additional settings can be supplied through the service's `environment` section or `docker run -e`.

| Variable | Default | Purpose |
| --- | --- | --- |
| `WG_CONTAINER_NAME` | `wg-easy` | Container queried with Docker exec. |
| `WG_INTERFACE` | `wg0` | WireGuard interface to monitor. |
| `VPN_NAME` | `wg-vpn` | Label included in notification titles. |
| `POLL_INTERVAL` | `60` | Seconds to wait after each completed monitoring cycle. |
| `TIMEOUT_THRESHOLD` | `180` | Handshake age in seconds that makes a peer inactive. |
| `PUSHOVER_APP_TOKEN` | Required | Pushover application token. |
| `PUSHOVER_USER_KEY` | Required | Pushover user or group key. |
| `PUSHOVER_APP_TOKEN_FILE` | Unset | Read the application token from a mounted secret file. |
| `PUSHOVER_USER_KEY_FILE` | Unset | Read the user key from a mounted secret file. |
| `DRY_RUN` | `false` | Set to `true` to observe without sending or queuing new notifications. |
| `SENTINEL_DATA_DIR` | `/srv/Appdata/wg-easy-sentinel` | Host directory Compose mounts at `/app/data`. |
| `STATE_FILE` | `/app/data/.wg_easy_sentinel_state` | Persistent JSON state and pending notifications. |
| `LOCK_FILE` | `STATE_FILE` with `.lock` appended | Prevent concurrent updates to the same state file. |
| `DOCKER_TIMEOUT` | `10` | Seconds before a Docker observation command is stopped. |
| `HTTP_CONNECT_TIMEOUT` | `5` | Connection timeout for Pushover and metrics requests, in seconds. |
| `HTTP_TIMEOUT` | `15` | Overall timeout for Pushover and metrics requests, in seconds. |
| `NOTIFICATION_BATCH_SIZE` | `5` | Maximum notification attempts in one cycle. |
| `LOG_LEVEL` | `info` | `info` or `debug`. |
| `WG_METRICS_URL` | Unset | Full authenticated wg-easy `/metrics/json` URL. |
| `WG_METRICS_TOKEN_FILE` | Set by metrics override | File containing the wg-easy metrics bearer password. |
| `WG_METRICS_ALLOW_HTTP` | `false` | Allow cleartext metrics requests on a dedicated trusted bridge. |
| `SENTINEL_UID` / `SENTINEL_GID` | `10001` / `10001` | Numeric user and group for the socket-free Compose service. |

Missing credentials are an error unless `DRY_RUN=true`. Use either a direct credential value or its `_FILE` setting. Keep credentials out of Git. Use `chmod 600 .env` for an existing file with credentials. Docker users with inspect access can read direct credential values from container configuration. For values containing `$`, quote them with single quotes in Compose's `.env` file to avoid interpolation.

State is bound to the configured container, interface, and metrics endpoint when used. Use a separate `STATE_FILE` when changing the container, interface, or metrics endpoint. Sentinel rejects files from a different scope. Use distinct state files for independent monitors. Every container using the same state file must also use the same lock file on the shared volume. Both paths must be absolute.

For Docker secrets, mount the files and set the corresponding `_FILE` variables. For example, in `compose.override.yaml`:

```yaml
services:
  wg-easy-sentinel:
    environment:
      PUSHOVER_APP_TOKEN_FILE: /run/secrets/pushover_app_token
      PUSHOVER_USER_KEY_FILE: /run/secrets/pushover_user_key
    secrets:
      - pushover_app_token
      - pushover_user_key

secrets:
  pushover_app_token:
    file: ./secrets/pushover_app_token
  pushover_user_key:
    file: ./secrets/pushover_user_key
```

Leave the direct token and user key empty when using secret files. Restrict access to the secret files and state directory.

## Security

The default deployment uses Docker's socket to query wg-easy. **Socket access grants broad control over the host**, including when the mount is read-only or the process uses the Docker group. Use the [metrics deployment](#run-without-the-docker-socket) to remove that access. [Docker Engine security](https://docs.docker.com/engine/security/)

Compose uses a read-only root filesystem, drops all Linux capabilities, and gives the service writable temporary storage and a dedicated state volume. Keep the host state directory private and grant write access only to the identity that runs Sentinel. State contains peer public keys, names, and notification text. Redact that data and any credentials before sharing diagnostics.

## How it runs

The container starts a Bash polling loop directly. There is no cron daemon or generated environment script. Each cycle reads the selected interface's latest handshakes, obtains friendly names from wg-easy's configuration where possible, and saves peer state and pending notifications atomically before attempting delivery. Request processing time adds to the configured polling delay. Log timestamps always use UTC in ISO 8601 format.

- Recent handshakes mark a peer active; threshold expiry marks it inactive.
- Repeated snapshots of the same state do not create duplicate events.
- A failed or malformed snapshot preserves the previous observations.
- If friendly names are unavailable, Sentinel uses stored names where available, then falls back to peer public keys.
- State persists across restarts. On a fresh installation, currently active peers can generate initial notifications.

Idle peers may become inactive even while their tunnel remains enabled. Pick a threshold suitable for your traffic and keepalive settings. Shorter polling intervals improve detection latency but do not create explicit WireGuard connection events.

## Commands and health

Run these commands inside the Sentinel container. To display help from the host, run `docker compose run --rm wg-easy-sentinel --help` with your deployment’s Compose options. Stop the watcher before running a one-off check against the same state.

```sh
/app/wg-easy-sentinel.sh --watch         # Poll continuously.
/app/wg-easy-sentinel.sh --once          # Perform one cycle.
/app/wg-easy-sentinel.sh --healthcheck   # Check the last successful observation.
/app/wg-easy-sentinel.sh --retry-failed  # Requeue blocked notifications and exit.
/app/wg-easy-sentinel.sh --help
```

The container healthcheck detects stale or missing successful observations. A healthy monitor does not guarantee notification delivery; inspect logs for queued, blocked, or failed requests. Resolve storage or observation-source errors to restore normal monitoring. Compose restart policy restarts exited processes. An unhealthy status by itself does not restart the container.

`--once` exits nonzero if its snapshot fails, an attempted notification fails, or blocked notifications remain. Notifications waiting for their retry time do not by themselves make the check fail. `--watch` logs unsuccessful checks and continues with the next cycle.

## Notification delivery

Pending events survive restarts and failed requests. During a long outage, the queue grows with the number of observed transitions. `NOTIFICATION_BATCH_SIZE` limits requests per cycle. Transport errors and temporary server failures are retried with backoff during later cycles. Invalid requests or credentials block the affected notification for manual retry. A Pushover quota response pauses delivery for the entire queue until the reported reset time, or for one hour if the response has no valid reset time. Sentinel continues observing peers and queuing transitions during the pause.

Success requires HTTP 200 and Pushover's JSON `status: 1`. This confirms API acceptance, not that a person read the message. Notification timestamps reflect when Sentinel detected the event, including delayed deliveries.

Delivery is **at least once**: a response lost after Pushover accepts a message, or a crash before recording success, can result in a duplicate. Dry run updates observations but leaves existing pending notifications untouched and creates no new ones; transitions observed only in dry run are not replayed later.

To retry blocked notifications after correcting the underlying problem, stop the watcher, requeue the notifications, and restart with the same Compose files and options you used to deploy. For the default local build:

```sh
docker compose stop wg-easy-sentinel
docker compose run --rm wg-easy-sentinel /app/wg-easy-sentinel.sh --retry-failed
docker compose up -d wg-easy-sentinel
```

For a GHCR deployment, use this sequence. Add any secrets override you used at deployment to the same `-f` list in each command.

```sh
docker compose -f docker-compose.yml -f compose.ghcr.yaml stop wg-easy-sentinel
docker compose -f docker-compose.yml -f compose.ghcr.yaml run --rm wg-easy-sentinel --retry-failed
docker compose -f docker-compose.yml -f compose.ghcr.yaml up -d --no-build wg-easy-sentinel
```

If your local build uses an override such as `compose.override.yaml` for secrets, include it in the `-f` list whenever you specify the Compose files explicitly.

## Upgrading an existing installation

The default inactivity threshold changes from **120 to 180 seconds**. Set `TIMEOUT_THRESHOLD=120` explicitly if you need the previous behavior.

The default host data path remains `/srv/Appdata/wg-easy-sentinel`, preserving an existing installation's state automatically. If you used a different directory, set `SENTINEL_DATA_DIR` to that directory before starting. Stop the old service, back up the data directory, retain your environment settings, then rebuild and start the new version.

The previous `connected:...` / `handshake:...` state format is migrated to JSON at the same path, `/app/data/.wg_easy_sentinel_state`. Preserve a backup if you may need to roll back: the old version cannot read the new JSON format. Legacy state is interpreted for the configured `WG_INTERFACE`.

## Development

Requires Bash 4.4 or later, `jq`, `curl`, and `flock`. The Docker observation mode also needs the Docker CLI and GNU `timeout`. Tests mock Docker, wg-easy metrics, and Pushover:

```sh
bash tests/run.sh
shellcheck wg-easy-sentinel.sh entrypoint.sh build-and-push.sh tests/run.sh
docker compose build
```

CI checks shell syntax, ShellCheck, regression tests, and the container build. Linux CI is authoritative for the supported runtime. Git Bash can run the mocked tests on Windows, but the locking test is skipped when `flock` is unavailable. Shell scripts use LF line endings so Windows checkouts do not change their executable format.

### Automated image publishing

CI publishes `ghcr.io/valar12/wg-easy-sentinel:latest` and `:sha-<full-commit>` for `linux/amd64` and `linux/arm64` after successful tests on a push or manual workflow run on `main`. GitHub Actions authenticates with its built-in `GITHUB_TOKEN`.

### Manual versioned release

Commit the source and start with a clean checkout. Set `GITHUB_USER_OR_ORG`, `GITHUB_USER`, and `GITHUB_PAT` in your shell, then run `bash build-and-push.sh v1.2.3` with the intended release version. `NEW_TAG` is also supported. The helper checks and builds an archive of the exact commit before asking for confirmation to publish the versioned and `latest` GHCR images and push the Git tag. It does not read credentials from `.env`.

See [CHANGELOG.md](CHANGELOG.md) for upgrade notes. This project is distributed under the [MIT license](LICENSE).
