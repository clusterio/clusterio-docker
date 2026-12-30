# Clusterio Docker

[![Docker Build](https://github.com/clusterio/clusterio-docker/actions/workflows/docker-build.yml/badge.svg)](https://github.com/clusterio/clusterio-docker/actions/workflows/docker-build.yml)
[![Clusterio](https://img.shields.io/badge/clusterio-2.1.2-blue)](https://www.npmjs.com/package/@clusterio/controller)
[![Controller image](https://img.shields.io/badge/ghcr.io-controller-24292f?logo=github)](https://github.com/clusterio/clusterio-docker/pkgs/container/clusterio-docker-controller)
[![Host image](https://img.shields.io/badge/ghcr.io-host-24292f?logo=github)](https://github.com/clusterio/clusterio-docker/pkgs/container/clusterio-docker-host)

Docker images for running [Clusterio](https://github.com/clusterio/clusterio) - a clustered Factorio server manager.

> **Consume, don't build.** `docker compose up -d` **pulls the prebuilt GHCR images** — you do
> not need to build anything to run a cluster. Building from source is a development activity
> (see [Building Locally](#building-locally)). **Agents/automation**: use the prebuilt images;
> do not build from source unless you are developing this repository itself.
> *(CI fails a build when this file does not mention the Dockerfiles' `CLUSTERIO_VERSION`.)*

## Table of Contents

- [Images](#images)
- [Quick Start](#quick-start)
- [Standalone Usage](#standalone-usage)
- [Volume Mounts](#volume-mounts)
- [Environment Variables](#environment-variables)
- [Getting Host Tokens](#getting-host-tokens)
- [Seed Data](#seed-data)
- [Viewing Logs](#viewing-logs)
- [Prometheus Metrics](#prometheus-metrics)
- [Included Plugins](#included-plugins)
- [External Plugins](#external-plugins)
- [Asset Export — game client & export-data](docs/asset-export.md)
- [Plugin Development guide](docs/plugin-development.md)
- [Multi-cluster machines](docs/multi-cluster.md)
- [Clusterio engineering notes](docs/clusterio-engineering-notes.md)
- [Architecture](#architecture)
- [Troubleshooting](#troubleshooting)
- [Building Locally](#building-locally)
- [License](#license)

---

## Images

Pre-built images are published to the GitHub Container Registry:

| Image | Description |
|-------|-------------|
| `ghcr.io/clusterio/clusterio-docker-controller` | Web UI, API, and cluster coordination |
| `ghcr.io/clusterio/clusterio-docker-host` | Factorio server host (runs game instances) |

```bash
docker pull ghcr.io/clusterio/clusterio-docker-controller:latest
docker pull ghcr.io/clusterio/clusterio-docker-host:latest
```

### Image tags & provenance

Image versions **track the Clusterio version**, with a docker-layer revision (`.rN`) for rebuilds
or fixes that ship on the same Clusterio version. Pick a moving tag for "newest", a revision pin
for reproducibility:

| Tag | Meaning | Mutability |
|-----|---------|------------|
| `:2.1.2.rN` | Clusterio version **+** docker revision | **immutable pin — pin the newest one in [Releases](https://github.com/clusterio/clusterio-docker/releases)** |
| `:2.1.2.rN-exp.M` | Experimental preview pin before stable promotion | **immutable prerelease pin** |
| `:2.1.2` | bundled Clusterio version (promoted releases) | moves on stable release |
| `:latest` / `:stable` | newest promoted production revision, same digest as its immutable pin | moves on stable release |
| `:experimental` | experimental soak channel (promoted via `approve-experimental`, or auto-updated from `main` when `AUTO_PROMOTE_EXPERIMENTAL=true`) | moves on experimental release |
| `:main` / `:edge` | newest accepted `main` build | moves on push to `main` |

Increment `.rN` for Docker changes and reset it to `r1` for a new Clusterio version.
Pushing an experimental Git tag requests approval. The workflow creates the production
tag after stable approval. Pushing a production tag does not trigger a release.
`main` also publishes a moving pair tag `:main-clusterio-<version>`.
Custom/fork lines (see Branch model) publish under their branch name instead, e.g.
`:factorio-2.2` + `:factorio-2.2-clusterio-<version>`.

> **The images bundle no Factorio** (see the licensing note below). The host downloads the
> instance's target *headless* version at runtime. The full client is in an image only when that
> image was built with `INSTALL_FACTORIO_CLIENT` (such images must stay private); otherwise a
> host with Factorio credentials downloads it to `/opt/factorio-client` at start. That is why `BUILD_INFO`
> records `clusterioVersion` and `clusterioTarget` and has no `factorioVersion` field: the
> Factorio version is a runtime property of the instance. A `factorio-*` **branch** tag names a
> configuration target (entrypoint defaults, seeded mod pack, DLC enable list, the Factorio
> version CI tests against), not baked game content.

### Choose a release track

Set `CLUSTERIO_IMAGE_TAG` in `.env` for the controller and all hosts together.

| Compose setting | Docker images | Default Factorio for new seeds and client downloads |
|---|---|---|
| `latest` (default) or `stable` | Most recent promoted production release | Exact version selected for that release (`2.1.28`) |
| `experimental` or `2.1.2.r8-exp.1` | Experimental pre-release soak track | `latest`, which can include experimental builds |
| `main` or `edge` | Latest accepted `main` build | `latest`, which can include experimental builds |
| `2.1.2.r7` | Fixed revision | `2.1.28` |

For example, to follow released images and choose the newest **stable game** independently:

```dotenv
CLUSTERIO_IMAGE_TAG=stable
FACTORIO_VERSION=stable
```

Omit `FACTORIO_VERSION` to use the track default, or specify an exact game version.
An explicit `factorio.version` in a seed wins for that game. A host can select a different
download with `FACTORIO_CLIENT_TAG`. Match the client to the games that need it.
The numeric `DEFAULT_FACTORIO_VERSION` configures the mod pack separately.

To refresh, back up your saves, run `docker compose pull` and then `docker compose up -d`.
Changing tracks never rewrites existing instance settings. Games already configured with
a moving channel can still update when restarted. For a repeatable deployment, pin both
the image revision and the game's full version. See [client updates](docs/asset-export.md#updating-a-cached-client).

With your own Compose file or `docker run`, pass `CLUSTERIO_IMAGE_TAG` into both containers
as well as selecting the image tag. Docker cannot tell the entrypoint which alias you
pulled. If the variable is absent, new seeds and client downloads use the `stable` game channel.

### Promote a release

Only [Promote release](.github/workflows/promote-release.yml) publishes production images.
Before the first run, create the GitHub environments `approve-experimental` and
`approve-stable` with required reviewers in **Settings → Environments**. The workflow stops
before publication if it cannot verify both reviewer rules. If you restrict deployment
branches and tags, allow `main` and the experimental tag pattern on both environments.

Wait for the `main` build to pass and publish both images. Start **one** run using either method.

- **Push a new experimental tag** on the verified commit. For example, if the current
  `origin/main` is the build you tested, run

  ```sh
  git fetch origin main
  git tag 2.1.2.r8-exp.1 origin/main
  git push origin refs/tags/2.1.2.r8-exp.1
  ```

  Lightweight and annotated tags both work. Use `<version>.r<N>-exp.<M>` with a
  positive revision and attempt number. The example requests attempt `1` for
  `2.1.2.r8`. Create a new attempt instead of moving a tag. The tagged commit must
  contain the tag trigger and belong to the history of `main`.
- **Dispatch manually** under **Actions → Promote release → Run workflow**. Select
  `main`, enter an unused revision such as `2.1.2.r8` and a positive attempt number
  (default `1`). The commit defaults to the tip of `main`. Equivalently, run
  `gh workflow run promote-release.yml --ref main -f tag=2.1.2.r8 -f exp_number=1`.

Both paths require the same two approvals. Both `:main` images must still name the
selected commit when the preview is pinned.

1. Approve `approve-experimental`. The workflow verifies the image revisions, pins both
   digests as `:2.1.2.r8-exp.1`, moves `:experimental` and creates a GitHub pre-release.
   Deploy the **immutable** preview tag on a test cluster for the soak. A later build
   can move `:experimental` when `AUTO_PROMOTE_EXPERIMENTAL=true`.
2. If testing fails, reject the stable approval. After a fix, use a new attempt number.
   If testing passes, approve `approve-stable` in the same run. The workflow promotes
   the two preview digests without rebuilding, verifies `:2.1.2.r8`, `:stable`, `:latest`
   and `:2.1.2`, then creates the production tag and GitHub Release. Release notes
   cover changes since the previous stable pin.

A registry error stops the step immediately. Tags already written can remain in place.
Inspect both images before retrying the failed job with the same inputs. Matching
digests are safe to retry. An existing immutable pin with a different digest is refused.

### Branch model

`main` builds the `release` target from npm packages pinned by `CLUSTERIO_VERSION`.
The build publishes the following development tags. Production aliases are reserved for
[Promote release](#promote-a-release).

| Branch | Build target | Published as |
|--------|--------------|--------------|
| `main` (**default**) | `release` (npm `@clusterio/*`) | `:main`, `:edge`, `:main-clusterio-<version>` (and `:experimental` when `AUTO_PROMOTE_EXPERIMENTAL=true`) |
| Any other branch without a `/` in its name, e.g. `factorio-<X.Y>` | `custom`: Clusterio source from the branch of the same name in the `solarcloud7/clusterio` fork, or from the fork's default branch when it has none | the branch name |

The `custom` target is for a Factorio line the npm release does not support: branch
`factorio-<X.Y>` off `main` and CI builds it from the fork. `BUILD_INFO`'s `clusterioTarget`
field records which target produced a running image.

Every published image also carries the label `io.clusterio.version` (readable via
`docker inspect -f '{{index .Config.Labels "io.clusterio.version"}}' <image>`) and a
**`/clusterio/BUILD_INFO`** file (`clusterioVersion`, `clusterioTarget`, `gitSha`, `builtAt`) so
a running container can answer "what am I?" with a file read:

```bash
docker exec clusterio-controller cat /clusterio/BUILD_INFO
```

> **Note**: Image names include `-docker-` because CI derives them from the repository name (`clusterio-docker`).

> **Factorio licensing**: these images do **not** bundle Factorio. The host downloads the Factorio headless server from official channels ([factorio.com](https://factorio.com)) at runtime — Wube's [Terms of Service](https://factorio.com/terms-of-service) do not permit redistributing the server. You are responsible for complying with Factorio's terms.

## Quick Start

These images support **Clusterio 2.1.1 and newer**. For an existing cluster, keep the
same volumes and bind mounts when recreating containers. See [persistent state](docs/consumer-integration.md#persistent-state)
and [upgrading from 2.1.1](docs/consumer-integration.md#upgrading-from-211).

### Using Docker Compose (Recommended)

1. Clone this repository:
   ```bash
   git clone https://github.com/clusterio/clusterio-docker.git
   cd clusterio-docker
   ```

2. Create your environment file:
   ```bash
   cp .env.example .env
   ```

3. Edit `.env` and set your admin username:
   ```env
   INIT_CLUSTERIO_ADMIN=your_username
   ```

4. Create the external volume for the Factorio game client (persists across `docker compose down -v`):
   ```bash
   docker volume create factorio-client
   ```

5. Start the cluster:
   ```bash
   docker compose up -d
   ```

6. Access the web UI at http://localhost:8080

The first start also creates what is in `seed-data/`: two example games, `TestInstance` on
`clusterio-host-1` and `TestInst2` on `clusterio-host-2`, and the mod Squeak Through 2 in the default
mod pack. Both games start and are not listed publicly. To begin without them, delete the
folders in `seed-data/hosts/` and the zip in `seed-data/mods/` before step 5. Without a game on
`clusterio-host-1` the setup exports no icons for the web interface;
[export them later](docs/asset-export.md#running-the-export-export_host).

---

## Standalone Usage

**Replacing an existing host?** [Keep its current data mount](#replacing-a-standalone-host)
before using the commands below. The numbered volume names are for new hosts.

The containers find each other by name in a network of their own:

```bash
docker network create clusterio
```

### Controller

```bash
docker run -d \
  --name clusterio-controller \
  --network clusterio \
  --stop-timeout 30 \
  -p 8080:8080 \
  -v controller-data:/clusterio/data \
  -v shared-tokens:/clusterio/tokens \
  -e INIT_CLUSTERIO_ADMIN=your_username \
  -e HOST_COUNT=1 \
  ghcr.io/clusterio/clusterio-docker-controller
```

### Host

```bash
docker run -d \
  --name clusterio-host-1 \
  --network clusterio \
  --stop-timeout 120 \
  -p 34100-34109:34100-34109/udp \
  -v host-1-data:/clusterio/data \
  -v host-1-factorio:/opt/factorio \
  -v shared-tokens:/clusterio/tokens:ro \
  -e HOST_NAME=clusterio-host-1 \
  ghcr.io/clusterio/clusterio-docker-host
```

> **`--stop-timeout`**: stopping a host saves every game first. Docker waits only 10 seconds
> unless told otherwise, and then kills the container, possibly in the middle of a save.

### Replacing a standalone host

The old examples used `host-data`. Docker creates an empty volume if you give it a new
name such as `host-1-data` or `host-3-data`. The host can reconnect under the same ID with none of its
saves. **Reuse the original mount. No volume rename or data transfer is needed.**

1. On the host machine, replace `OLD_HOST` with the existing container name. Record the
   mount for `/clusterio/data` before removing anything.
   ```bash
   docker inspect --format '{{range .Mounts}}{{if eq .Destination "/clusterio/data"}}{{.Type}} {{.Name}} {{.Source}}{{end}}{{end}}' OLD_HOST
   ```
   For a volume, use its name (for example `-v host-data:/clusterio/data`). For a bind mount,
   use the same source directory. If there is no match, stop here and recover the data from
   the old container before replacing it.
2. Stop the old host with `docker stop -t 120 OLD_HOST`. Check that it finished saving.
   In a new, private directory, save a tar archive. This preserves Linux symlinks even on
   Windows. Use Bash or PowerShell 7.4 or newer for binary redirection.
   ```bash
   docker cp OLD_HOST:/clusterio/data - > host-backup.tar
   tar -tf host-backup.tar
   ```
   Check both commands succeeded and verify the config and latest saves in the archive.
   Keep it private because the config contains a token. Back up custom storage outside
   `/clusterio/data` separately.
3. Keep the old container stopped. Use `docker create` in place of `docker run -d`, give the
   replacement a free container name and keep the original `HOST_NAME`, credentials, port
   mappings and data mount. Run the inspection above on the new container. If the volume
   name or bind source differs, **do not start it**.
4. Start the replacement with `docker start NEW_HOST`. Check the host ID, instance assignments
   and latest saves. Keep the backup and old container until verified. To roll back, stop the
   replacement before restarting the old host. Never run both against the same data.

---

## Volume Mounts

The mounts of the default `docker-compose.yml`:

| Container | Volume Mount | Contents |
|-----------|--------------|----------|
| Controller | `/clusterio/data` | Config, database |
| Controller | `/clusterio/mods` | Mod archives |
| Controller | `/clusterio/static` | Exported assets |
| Controller | `/clusterio/logs` | Log files |
| Controller | `/clusterio/tokens` | Admin ctl config and the host tokens the controller issues (shared) |
| Controller | `/clusterio/seed-data` | Seed data for first run (read-only bind mount) |
| Host | `/clusterio/data` | Config, instances |
| Host | `/clusterio/logs` | Log files |
| Host | `/clusterio/tokens` | Token from controller (read-only) |
| Host | `/clusterio/seed-mods` | Mod cache from seed data (read-only bind mount) |
| Host | `/opt/factorio` | Headless Factorio that Clusterio downloads at runtime, one folder per version (unused while the host runs the game client) |
| Host | `/opt/factorio-client` | Runtime-downloaded game client (`external: true`, survives `down -v`) |

### Data Volume Structure

```
# Controller /clusterio/data/
├── config-controller.json    # Controller configuration
└── database/                 # Users, hosts, instances, roles

# Host /clusterio/data/
├── config-host.json          # Host configuration
└── instances/                # Game saves, instance configs
```

> **Note**: Volumes are recommended but not required. Without mounts, data is lost when the container is removed.

### Bind Mount (Direct Host Access)

For direct access to files from your host machine, use folders instead of the two `data` volumes
and the `tokens` volume above:

```bash
docker network create clusterio

# Controller
docker run -d --name clusterio-controller --network clusterio --stop-timeout 30 \
  -p 8080:8080 \
  -v ./data/controller:/clusterio/data \
  -v ./tokens:/clusterio/tokens \
  -e INIT_CLUSTERIO_ADMIN=your_username \
  -e HOST_COUNT=1 \
  ghcr.io/clusterio/clusterio-docker-controller

# Host
docker run -d --name clusterio-host-1 --network clusterio --stop-timeout 120 \
  -p 34100-34109:34100-34109/udp \
  -v ./data/host:/clusterio/data \
  -v host-1-factorio:/opt/factorio \
  -v ./tokens:/clusterio/tokens:ro \
  -e HOST_NAME=clusterio-host-1 \
  ghcr.io/clusterio/clusterio-docker-host
```

The folders are created if they are missing, and their files belong to the container's
`clusterio` user (uid 1001).

---

## Environment Variables

### Controller

| Variable | Default | Description |
|----------|---------|-------------|
| `INIT_CLUSTERIO_ADMIN` | *(required)* | Admin username. [First start only](#settings-that-count-only-on-the-first-start) |
| `CONTROLLER_HTTP_PORT` | `8080` | Web UI / API port. [First start only](#settings-that-count-only-on-the-first-start) |
| `CONTROLLER_PUBLIC_ADDRESS` | *(unset)* | URL under which the controller is reached from outside, such as `https://clusterio.example.com/` (sets `controller.public_url`). [First start only](#settings-that-count-only-on-the-first-start) |
| `HOST_COUNT` | `0` (standalone) / `2` (compose) | Number of hosts (`clusterio-host-1..N`) the controller issues a token for, checked on every start; seeding waits for that many hosts |
| `HOST_WAIT_SECONDS` | `75` | Seconds first-run seeding waits for `HOST_COUNT` hosts to connect. A host still not connected then gets its instances from the background retry below |
| `SEED_RETRY_WAIT_SECONDS` | `1800` | When the only seeding failures are instances whose host is not connected, seeding runs once more in the background, waits up to this many seconds for `HOST_COUNT` hosts and seeds them, then writes `.seed-complete` if nothing failed. `0` turns it off; a value that is not a whole number logs an `ERROR` and turns it off. The wait is for all `HOST_COUNT` hosts, so one host that never connects delays the other late hosts until it runs out. See [Seed Data](docs/seed-data.md#instance-seeding-hosts) |
| `DEFAULT_MOD_PACK` | `Base Game 2.1` (standalone) / `Space Age 2.1` (compose) | Created if missing and made the default until [initial seeding completes](#changing-default_mod_pack-after-first-run). Also selects the pack for seed mods on every start. |
| `DEFAULT_FACTORIO_VERSION` | `2.1` | Factorio version used when creating a new mod pack (only applies when `DEFAULT_MOD_PACK` doesn't match an existing pack) |
| `FACTORIO_USERNAME` | *(unset)* | Factorio account username (for mod portal & multiplayer). [First start only](#settings-that-count-only-on-the-first-start) |
| `FACTORIO_TOKEN` | *(unset)* | Factorio account token from [factorio.com/profile](https://factorio.com/profile). [First start only](#settings-that-count-only-on-the-first-start) |
| `EXPORT_HOST` | `1` (compose) / *(unset)* (standalone) | Number N of the host `clusterio-host-N` (not its host id) whose instance runs `export-data` (web-UI icons/prototypes) during first-run seeding — that host needs the game client for icons (a headless host exports no icons). `0` or empty: no export. See [Asset Export](docs/asset-export.md). |
| `CONTROLLER_STATIC_CACHE_MODE` | `revalidate` | `/static` cache headers: `revalidate` (default — non-hashed web-UI assets stay fresh across upgrades) or `immutable` (stock Clusterio behavior) |
| `CLUSTERIO_NPM_PLUGINS` | *(unset)* | Plugins to install from npm at container start: package names, optionally `@version`, comma or space separated. See [Plugins from npm](#plugins-from-npm) |
| `CLUSTERIO_LOG_TO_STDOUT` | `true` | Mirror the on-disk cluster/host logs (plugin logger output) to container stdout with a `[cluster-log]` prefix |
| `CLUSTERIO_LOG_RETENTION_DAYS` | *(unset: Clusterio's `30`)* | Delete controller log files older than this many days. Written to `controller.log_retention_days` before start on every boot when set. Whole number; `0` keeps logs forever; an invalid value stops the container |

#### Settings that count only on the first start

The controller saves these in its own configuration when it is set up. Changing the variable
later has no effect, or for the port a harmful one. To change them on an existing cluster
(`ctl` stands for
`docker exec clusterio-controller npx clusterioctl --config /clusterio/tokens/config-control.json`):

| Variable | On an existing cluster |
|---|---|
| `INIT_CLUSTERIO_ADMIN` | Manage users in the web interface |
| `CONTROLLER_PUBLIC_ADDRESS` | `ctl controller config set controller.public_url https://clusterio.example.com/` |
| `FACTORIO_USERNAME`, `FACTORIO_TOKEN` (controller) | `ctl controller config set controller.factorio_username <name>` and `… controller.factorio_token <token>` |
| `CONTROLLER_HTTP_PORT` | Leave it. The controller keeps listening on the old port, while the published port and the health check follow the variable. To reach the web interface under another port, change only the left side of the port mapping, for example `"9000:8080"` |

### Host

In the compose file, `.env` reaches every host. Put a setting for one host under its own
`environment:`. `CLUSTERIO_HOST_TOKEN` and `FACTORIO_PORT_RANGE` always belong there.

| Variable | Default | Description |
|----------|---------|-------------|
| `CLUSTERIO_HOST_TOKEN` | *(auto from shared volume)* | Explicit token overrides mounted/saved credentials on every boot and decides the host id. A token the controller rejects stops the container |
| `CONTROLLER_URL` | `http://clusterio-controller:8080/` on fresh hosts | Explicit override; omission preserves a saved endpoint |
| `HOST_NAME` | Container hostname | Host name; `clusterio-host-N` reads the token file `clusterio-host-N.token`, and N picks the default port range |
| `CLUSTERIO_LOG_RETENTION_DAYS` | *(unset: Clusterio's `30`)* | As on the controller, written to `host.log_retention_days` |
| `CLUSTERIO_NPM_PLUGINS` | *(unset)* | As on the controller; set the same list on every host |
| `FACTORIO_USERNAME` | *(unset)* | Factorio.com username — with the token, checks for a matching client on each host start |
| `FACTORIO_TOKEN` | *(unset)* | Factorio.com token from [factorio.com/profile](https://factorio.com/profile) |
| `FACTORIO_CLIENT_BUILD` | `expansion` | Runtime client variant: `expansion` (Space Age) or `alpha` (base game) |
| `FACTORIO_VERSION` | Track default | Version for new seeds without their own version and for runtime game client downloads |
| `FACTORIO_CLIENT_TAG` | `FACTORIO_VERSION` | Override the runtime client download only. The instance selects which version runs. |
| `SKIP_CLIENT` | `false` | Force headless server even when the game client is available |
| `FACTORIO_PORT_RANGE` | Auto from the name's number N: `34000 + N × 100` to `+99` (N=1 → `34100-34199`, N=10 → `35000-35099`) | Override the auto-derived game port range (e.g., `34100-34199`) |

### Build Arguments

These are set at build time with `--build-arg`, or through the `docker-compose.dev.yml` overlay (the base `docker-compose.yml` has no build configuration). The overlay takes `CLUSTERIO_TARGET` and `CLUSTERIO_PLUGINS` from `.env`.

| Variable | Default | Description |
|----------|---------|-------------|
| `CLUSTERIO_TARGET` | `release` | `release` (npm packages) or `custom` (build from the bundled `clusterio/` source) |
| `CLUSTERIO_VERSION` | `2.1.2` | Pinned Clusterio version for the `release` target — all `@clusterio/*` packages install at this version. Ignored by `custom`. |
| `CLUSTERIO_PLUGINS` | `all` | Bundled plugins of a `release` build: `all`, `none`, or a comma-separated selection. See [Selecting bundled plugins](docs/consumer-integration.md#selecting-bundled-plugins-in-release-builds). |
| `NODE_IMAGE` | `node:24-bookworm-slim@sha256:…` | Base Node image, pinned by digest for reproducible builds |
| `BAKE_FACTORIO_HEADLESS` | `false` | Bake Factorio headless into the image. **Default `false`** — images ship no Factorio (Wube's EULA forbids redistributing it); Clusterio downloads it at runtime. Set `true` only for private/offline images, and leave the `host-N-factorio` mount out of the compose file for them: a volume that already has content hides the Factorio baked into a newer image. |
| `FACTORIO_HEADLESS_TAG` | `stable` | Factorio headless version to bake (only used when `BAKE_FACTORIO_HEADLESS=true`) |
| `FACTORIO_HEADLESS_SHA256` | *(unset)* | SHA256 checksum for the baked headless archive (bake-only; skips verification if empty) |
| `INSTALL_FACTORIO_CLIENT` | `false` | Install full game client for graphical asset export (host only) |
| `FACTORIO_CLIENT_BUILD` | `expansion` | Client variant: `alpha` (base game) or `expansion` (Space Age) |
| `FACTORIO_CLIENT_TAG` | `stable` | Factorio client version tag |
| `FACTORIO_CLIENT_SHA256` | *(unset)* | SHA256 checksum for game client archive (skips verification if empty) |
| `CURL_RETRIES` | `8` | Number of curl retry attempts for Factorio downloads |

> **Factorio.com credentials are BuildKit secrets, not build args.** `--build-arg` values are
> visible in `docker history`, so there are no credential build args: passing
> `FACTORIO_CLIENT_USERNAME` / `FACTORIO_CLIENT_TOKEN` has no effect. When
> `INSTALL_FACTORIO_CLIENT=true`, supply the credentials as secrets (the build fails with
> instructions if they are missing):
>
> ```bash
> docker build -f Dockerfile.host --build-arg INSTALL_FACTORIO_CLIENT=true --secret id=factorio_username,env=FACTORIO_USERNAME --secret id=factorio_token,env=FACTORIO_TOKEN .
> ```
>
> The **runtime** download needs none of this: set `FACTORIO_USERNAME` / `FACTORIO_TOKEN` as
> host env vars and no credential reaches the build. Baking the client is for private images
> that cannot reach factorio.com at container start.

---

## Getting Host Tokens

A host starts after the controller accepts its token. An unexpected HTTP status from
`/api/host-pairing/check` stops startup. Check the controller URL and reverse proxy.
On every start, once it answers HTTP, the controller checks hosts `clusterio-host-1` to
`clusterio-host-<HOST_COUNT>`. A token file the controller still accepts is kept. A missing or
rejected one is replaced: the controller creates the host through Clusterio's host pairing
endpoint and writes its token to the shared volume. Raising `HOST_COUNT` and recreating the
controller (`docker compose up -d`) adds hosts; lowering it revokes nothing.

### Option 1: Shared Volume (Docker Compose)

Hosts that mount the shared tokens volume read their token file automatically. They must be
named `clusterio-host-N`, with N from 1 to `HOST_COUNT`:

| Host Name | Token File | Host ID |
|-----------|------------|---------|
| `clusterio-host-1` | `clusterio-host-1.token` | assigned by the controller |
| `clusterio-host-2` | `clusterio-host-2.token` | assigned by the controller |
| `clusterio-host-3` | `clusterio-host-3.token` | assigned by the controller |

The controller assigns host IDs. The host takes `host.id` from its
token on every boot. N picks the token file, the default port range (`34N00-34N99`), the seed
folder and the `EXPORT_HOST` match. Look up ids with:

```bash
docker exec clusterio-controller npx clusterioctl --config /clusterio/tokens/config-control.json host list --output json
```

Token files appear once the controller is up. A host waits for its file (300 s on first boot),
then asks the controller whether it accepts the token before starting. `docker stop` during
these waits ends the container at once (`Stopped before the host started`).

The controller recognises a host by its token file first and only then by the name
`clusterio-host-N`. A host whose `host.name` was changed and whose token file is lost is not
recognised: the controller issues a token for a new host of that name, and the old host's
instances stay assigned to the old id. A wiped host data volume is recognised (same id from
the token file, instances stay assigned), but the instances' saves and files were on that
volume and are gone.

### Option 2: Explicit Token (Remote Host)

For a host that does not mount the shared tokens volume:

> If replacing a host, [reuse its existing data mount](#replacing-a-standalone-host).
> Use `host-3-data` below only for a new host or one already using that volume.

1. Raise `HOST_COUNT` on the controller to cover the host and recreate the controller.
2. Read the token the controller issued:
   ```bash
   docker exec clusterio-controller cat /clusterio/tokens/clusterio-host-3.token
   ```
3. Pass it to the host with `CLUSTERIO_HOST_TOKEN`. It takes precedence over any token file
   and decides the host id:
   ```bash
   docker run -d \
     --name clusterio-host-3 \
     --stop-timeout 120 \
     -p 34300-34309:34300-34309/udp \
     -v host-3-data:/clusterio/data \
     -v host-3-factorio:/opt/factorio \
     -e HOST_NAME=clusterio-host-3 \
     -e CLUSTERIO_HOST_TOKEN=<token> \
     -e CONTROLLER_URL=http://your-controller:8080/ \
     ghcr.io/clusterio/clusterio-docker-host
   ```
   The number in the name picks the ports: `clusterio-host-3` uses 34300 and up.

A host whose `CLUSTERIO_HOST_TOKEN` the controller rejects exits at once.

### Replacing a host's token

A token cannot be rotated in place: `clusterioctl host revoke <host>` deletes the host and
unassigns its instances, and the next controller start issues a new token under a new id.
Clusterio 2.1 has no `clusterioctl host generate-token`, `host revoke-token` or
`host create-config` and no `clusteriocontroller bootstrap generate-host-token`. Upstream's
join requests (`clusterioctl host pending`, `approve <code>`, `reject <code>`) apply to hosts
that start without a token; hosts from these images do not.

If the controller logs `WARNING: clusterio-host-N is registered (host id …) but its token
file is missing` (or "the controller rejects its token file"), it issues nothing for that
name. To issue a new token:

1. Revoke the host (this unassigns its instances):
   ```bash
   docker exec clusterio-controller npx clusterioctl --config /clusterio/tokens/config-control.json host revoke clusterio-host-N
   ```
2. Restart the controller (`docker restart clusterio-controller`). It issues a token under a
   new host id. A host waiting on a rejected token picks up the new file; one that has
   already exited picks it up when it next starts.
3. Once the host has reconnected, assign each of its instances again, using the new id from
   `host list --output json`:
   ```bash
   docker exec clusterio-controller npx clusterioctl --config /clusterio/tokens/config-control.json instance assign <instance> <host id>
   ```

The controller saves its database at an interval (`controller.autosave_interval`) and on a
graceful stop. A controller killed before the first save after it created hosts (first start,
or after raising `HOST_COUNT`) loses them, with anything else done since the last save; on its
next start it issues new tokens under new ids and the hosts follow.

---

## Seed Data

Pre-populate your cluster with users, roles, mods, instances, and saves on first run using the `seed-data/` folder convention:

```
seed-data/
├── controller/
│   └── database/          # users.json, roles.json (copied before controller starts)
├── mods/                  # Factorio mod .zip files (uploaded to controller)
└── hosts/
    └── clusterio-host-1/  # Must match docker-compose hostname
        └── MyInstance/
            ├── instance.json  # Optional: instance config overrides
            └── world.zip      # Save file to upload
```

On first run (clean volumes), the controller automatically:
1. Seeds database files (users, roles)
2. Uploads mods to the controller
3. Creates instances, assigns them to hosts, uploads saves
4. Applies instance configuration from `instance.json` (server settings, plugins, etc.)
5. Starts instances automatically (override with `instance.auto_start: false` in `instance.json`)

Hosts pre-cache mods locally from the seed-data mount on every startup for faster instance starts.

> See [docs/seed-data.md](docs/seed-data.md) for full documentation including examples, config options, and troubleshooting.

---

## Viewing Logs

> **Plugin logs stream to stdout.** Clusterio writes plugin logger output
> (`this.logger.*`) to files on disk, not to the container's stdout. These images mirror those
> files to container stdout, prefixed
> `[cluster-log] `, so `docker logs clusterio-host-1 | grep '\[cluster-log\]'` shows your
> plugin's lines. Opt out with `CLUSTERIO_LOG_TO_STDOUT=false`. The raw files remain at
> `/clusterio/logs/cluster/` (controller) and `/clusterio/logs/host/` (hosts); engine/module
> Lua output stays in the instance's `factorio-current.log`.

> **Log retention.** Clusterio deletes controller and host log files older than
> `controller.log_retention_days` / `host.log_retention_days` (30 days unless set). Set
> `CLUSTERIO_LOG_RETENTION_DAYS` on the controller and each host to change that (`0` keeps
> logs forever).

### Dozzle

[Dozzle](https://github.com/amir20/dozzle) is a lightweight, real-time log viewer for Docker containers with a clean web UI. Great for monitoring multiple containers in one place.

### Docker Desktop 

Docker Desktop provides an excellent built-in log viewer with a merged timeline from all containers:

![Docker Desktop Logs](docs/images/docker-desktop-logs.png)


### Command Line

```bash
# View logs from a specific container
docker logs clusterio-controller

# Follow logs in real-time
docker logs -f clusterio-host-1

# Show last 100 lines
docker logs --tail 100 clusterio-host-2

# Show logs with timestamps
docker logs -t clusterio-controller
```

---

## Prometheus Metrics

The docker-compose setup includes an optional (commented-out) Prometheus container for collecting metrics from the `statistics_exporter` plugin. Uncomment the `prometheus` service in `docker-compose.yml` to enable it.

### Access

- **Prometheus UI**: http://localhost:9090
- **Controller metrics**: http://localhost:8080/metrics — **requires a token** of a user with
  the `core.controller.metrics` permission; other requests are refused. The controller gathers
  host metrics itself; hosts expose no HTTP endpoint.

Mint a scrape token for a dedicated user (a name no player can claim, e.g. starting with `#`):

```bash
docker exec --user clusterio clusterio-controller npx clusterioctl --config /clusterio/tokens/config-control.json role create Prometheus --permissions core.controller.metrics
docker exec --user clusterio clusterio-controller npx clusterioctl --config /clusterio/tokens/config-control.json user create '#prometheus'
docker exec --user clusterio clusterio-controller npx clusterioctl --config /clusterio/tokens/config-control.json user set-roles '#prometheus' Prometheus
# wait for the controller's next autosave (controller.autosave_interval) — or restart it — then:
docker exec --user clusterio clusterio-controller npx clusteriocontroller --config /clusterio/data/config-controller.json bootstrap generate-user-token '#prometheus'
```

The last command is a separate process that reads `users.json` from disk, and a user created
through `clusterioctl` only reaches that file on the controller's next autosave — hence the wait.
Run all four as `clusterio` so the bootstrap process does not leave root-owned log files behind.

### Configuration

Edit [scripts/prometheus.yml](scripts/prometheus.yml) to customize scrape targets. The sample
reads the token from a file mounted into the Prometheus container (or use `credentials: <token>`).
Create that file **before** uncommenting the Prometheus service — Docker turns a missing bind-mount
source into a directory. `*.token` files are gitignored:

```yaml
scrape_configs:
  - job_name: 'clusterio-controller'
    static_configs:
      - targets: ['clusterio-controller:8080']
    metrics_path: /metrics
    authorization:
      credentials_file: /etc/prometheus/clusterio-metrics.token
```

### Available Metrics

Request `/metrics` with the token to list what the controller and the `statistics_exporter`
plugin export.

After changing the scrape configuration, restart Prometheus:
```bash
docker compose restart prometheus
```

---

## Included Plugins

Both images include these official plugins:

- `global_chat` - Cross-server chat
- `player_sync` - Sync player inventories and state between instances
- `player_auth` - Player authentication
- `research_sync` - Sync research progress
- `statistics_exporter` - Prometheus metrics
- `subspace_storage` - Shared item storage

> **`subspace_storage` needs its mod.** An instance that loads the plugin refuses to start
> unless its mod pack contains the `subspace_storage` mod in a version the plugin accepts; the
> error of the failed start names the missing mod. Ways out (`ctl` =
> `docker exec clusterio-controller npx clusterioctl --config /clusterio/tokens/config-control.json`):
>
> - Add the mod and its dependency `clusterio_lib` to the mod pack. A controller with Factorio
>   credentials downloads both zips at start, for the default mod pack's Factorio version,
>   into its mod store, and adds them to no pack. `FACTORIO_USERNAME` / `FACTORIO_TOKEN` reach
>   the controller's config only on its first run; on an existing cluster run
>   `ctl controller config set controller.factorio_username <name>` and
>   `ctl controller config set controller.factorio_token <token>`.
> - Stop an existing instance loading the plugin:
>   `ctl instance config set <instance> subspace_storage.load_plugin false`. For instances
>   seeding creates, put `"subspace_storage.load_plugin": false` in `instance.json`; it does
>   not reach instances that already exist.
> - Controller-wide: `ctl controller config set subspace_storage.load_plugin false`, then
>   restart the controller.
> - Build with a `CLUSTERIO_PLUGINS` selection without it.

---

## External Plugins

The six official plugins are in the images already (see [Included Plugins](#included-plugins)).
Any other plugin is added one of two ways:

| The plugin is | Use |
|---|---|
| published on npm | [`CLUSTERIO_NPM_PLUGINS`](#plugins-from-npm) |
| a folder on disk (your own plugin, or a fork) | [the `external_plugins` mount](#plugins-from-a-folder) |

### Plugins from npm

Name the packages in `CLUSTERIO_NPM_PLUGINS` on the controller and on every host. With the
default `docker-compose.yml`, one line in `.env` reaches all of them:

```
CLUSTERIO_NPM_PLUGINS=<plugin>@<version>,<other-plugin>@<version>
```

For example, [Discord Chat Relay](docs/consumer-integration.md#discord-chat-relay) relays chat
between Factorio and a Discord channel.

- Each entry is an npm package name, optionally with `@version`, separated by commas or
  spaces. Pin the version, so the controller and the hosts install the same one.
- The plugins and their dependencies are installed when the container starts, before
  Clusterio does. The install lives in the container: a `restart` reuses it without npm,
  and a recreated container (`docker compose up -d` after a change, a new image) installs
  again and has to reach the npm registry.
- The container exits with `ERROR: CLUSTERIO_NPM_PLUGINS: …` when a package cannot be
  installed, is not a Clusterio 2.x plugin (no `clusterio-plugin` keyword), or was built for
  another Clusterio version than the image's (its `@clusterio/*` peer ranges are checked).
  Clusterio is not started without a plugin it was told to run; a restart policy then
  retries the install.
- These checks do not prove that a plugin loads. A controller that stops while starting,
  for example because a plugin throws, exits its container; `docker logs` shows the cause.
- Keep `/clusterio/node_modules` in the image. A volume there can hide updated packages.
  If you mounted individual packages, see [Migrating manual plugin mounts](#migrating-manual-plugin-mounts).
- Release images only; a `custom` (source) build refuses the variable.
- Name only packages you trust: a plugin is code that runs inside the controller and the
  hosts, and installing it runs its npm install scripts.
- Plugins installed with Clusterio's own `plugin install` command live in the container the
  same way and are gone when it is recreated. Name them here to keep them.

To bake plugins into your own images instead, so a start needs no network:

```dockerfile
FROM ghcr.io/clusterio/clusterio-docker-controller:<tag>
RUN gosu clusterio node /scripts/install-npm-plugins.cjs "<plugin>@<version> <other-plugin>@<version>"
```

and the same two lines on `clusterio-docker-host`.

### Migrating manual plugin mounts

If you previously kept plugins across upgrades by mounting packages like
`/clusterio/node_modules/my-plugin` or `/clusterio/node_modules/@scope`, npm can fail
with `EBUSY: resource busy or locked, rename`. Linux cannot rename a mount point,
even a writable one. Installing an unrelated plugin can trigger this. Before running
npm, the installer checks for mounts inside `/clusterio/node_modules/` and stops
with the conflicting container paths when it finds them.

1. Back up any modified plugin code. Remove the plugin **and dependency mount mappings**
   from the controller and every affected host. Keep the original files and data volumes.
2. For published plugins, set the same pinned `CLUSTERIO_NPM_PLUGINS` on the controller
   and every host. For a local fork, use a writable [plugin folder](#plugins-from-a-folder)
   at `/clusterio/external_plugins/<plugin-name>` instead. Use the plugin's declared
   name and include its `package.json`. Choose one installation method per plugin.
3. Recreate the affected containers (`docker compose up -d` after editing Compose).
   A restart keeps the old mounts. Check the startup logs and verify the plugin
   appears on the controller and each host.

### Plugins from a folder

Mount a plugins directory into the containers:

1. Uncomment the external plugins volume in `docker-compose.yml` for the controller and each host
2. Place plugin directories (each containing a `package.json`) in the `plugins/` folder
3. Plugins are automatically installed on container startup

> **Important**: The plugins mount must NOT be read-only (`:ro`). The entrypoint runs `npm install` inside each plugin directory.

> **Clusterio plugins are ES modules.** Entrypoint paths in the plugin declaration carry
> the `.js` extension (`controllerEntrypoint: "controller.js"`) and each entrypoint exports a
> default async function; class exports still load with a deprecation warning. A CommonJS
> plugin only registers if its `plugin` export is detectable from the source
> (`module.exports = { plugin }`).

> **Clusterio 2.1 web modules are built with Vite** (`clusterioPlugin` from
> `@clusterio/web_ui/vite.mjs`). A plugin whose web module was built with webpack still loads
> its controller, host and instance code, but its web UI is rejected with a message that it
> must be rebuilt with Vite. Mount plugins with a web
> module prebuilt: the release images do not contain `vite`. Upstream's `docs/devs/plugin-migration-to-2.1.md`
> also covers the new request error classes and renamed `lib` functions.

> **Developing a plugin?** See the [Plugin Development guide](docs/plugin-development.md) —
> dev loop, the require-cache trap, log locations, and a worked example.

### The install contract (what the entrypoint does to your plugin)

For each immediate subdirectory of the mount that contains a `package.json`, on every container
start the entrypoint (`scripts/install-plugins.sh`):

1. `chown -R clusterio:clusterio` on the plugins dir, then runs `npm install --omit=dev` inside
   the plugin **as the clusterio user**.
2. An install failure is **non-fatal**: a `WARNING` is written to stderr (greppable in
   `docker logs`) and startup continues — a broken plugin won't take down the cluster, but it
   also won't be silently absent; check the logs.
3. **Strips `node_modules/@clusterio` from the plugin afterwards**, so the plugin resolves the
   image's copies: npm installs peerDependencies by default, and a second copy of
   `@clusterio/lib` breaks Clusterio. Never ship or bake `@clusterio/*`
   inside a plugin's `node_modules`; keep those as peerDependencies and let the image's copy win.

### When an instance runs without a plugin

A host loads a plugin into an instance only if the controller has that plugin too. The
controller sends its list of plugins when the host connects. A plugin that is missing from the
list is skipped **without an error**, so "the instance runs" does not prove that the plugin does.

Hosts start their auto-start instances after the list has arrived, so an instance needs no extra
restart after `docker compose up -d` or a restart of its host. If a plugin is missing:

1. Look for `Loaded plugin <name>` in `docker logs` of the host. Each start of an instance logs
   one line for each plugin, with the instance's name.
2. If the line is missing, check that the plugin is installed on the controller and that
   `<name>.load_plugin` is not `false` for the instance.
3. After adding the plugin to the controller, restart the controller, then the host.

Also note: instance restarts re-patch save-embedded **Lua** modules, but a host that has already
loaded a plugin's **Node** code keeps serving it from the require cache — after changing plugin
Node code, restart the **host container**, not just the instance.

---

## Architecture

```
                    ┌─────────────────────────────┐
                    │        Prometheus           │
                    │  - Metrics collection       │
                    │  - Query UI (port 9090)     │
                    └──────────────┬──────────────┘
                                   │ scrapes
                                   ▼ /metrics
┌─────────────────────────────────────────────────────────┐
│                    Controller                           │
│  - Web UI (port 8080)                                   │
│  - REST API                                             │
│  - Cluster coordination                                 │
│  - User/role management                                 │
└──────────────────────┬──────────────────────────────────┘
                       │
         ┌─────────────┼─────────────┐
         │             │             │
         ▼             ▼             ▼
┌───────────┐  ┌───────────┐  ┌───────────┐
│  Host 1   │  │  Host 2   │  │  Host N   │
│           │  │           │  │           │
│ Instance  │  │ Instance  │  │ Instance  │
│ Instance  │  │ Instance  │  │ Instance  │
└───────────┘  └───────────┘  └───────────┘
```

---

## Troubleshooting

### `docker exec` cannot find a path in Git Bash

Git Bash on Windows rewrites paths such as `/clusterio/data` to
`C:/Program Files/Git/clusterio/data`. Use PowerShell, or run `export MSYS_NO_PATHCONV=1` first.

### Permission Denied Errors

The entrypoints start as root, `chown` the data directory to the image's `clusterio` user and
drop to that user with `gosu`. If you still see permission errors on a bind mount, give it to
that user's uid:

```bash
CLUSTERIO_UID=$(docker run --rm --entrypoint id ghcr.io/clusterio/clusterio-docker-controller -u clusterio)
sudo chown -R "$CLUSTERIO_UID" ./data/controller ./data/host
```

### Host Can't Connect to Controller

1. Ensure controller is healthy: `docker compose ps`
2. Check controller logs: `docker logs clusterio-controller`
3. Verify `CONTROLLER_URL` is correct (use Docker network name, not localhost). A host that
   gets no answer from the controller, or a 5xx/429 answer (e.g. from a reverse proxy in front
   of a stopped controller), logs `Waiting for the controller to answer before starting the host...`
   and keeps waiting without starting. A URL that is not `http(s)://…` stops the container
   with `Invalid effective host.controller_url`.
4. Check the token is accepted. A host whose token the controller rejects logs
   `The controller rejects this host's token`, waits up to 300 s in total for a new token
   file, then exits; with `CLUSTERIO_HOST_TOKEN` it exits at once. The controller issues token files
   for `clusterio-host-1..HOST_COUNT` when it starts — see
   [Getting Host Tokens](#getting-host-tokens).

### Instance does not start: mod pack lacks required mods

The `subspace_storage` plugin needs its mod in the instance's mod pack — see
[Included Plugins](#included-plugins).

### Container Keeps Restarting

Check logs for errors:
```bash
docker logs clusterio-controller
docker logs clusterio-host-1
```

### Instances fail to start after a host was killed while downloading Factorio

Clusterio takes a Factorio version as installed once `data/changelog.txt` is in its folder, so
a host killed while the download was being unpacked can leave an incomplete version that is
not downloaded again. `/opt/factorio` is a volume, so recreating the container keeps it. The
host log shows `Factorio server unexpectedly shut down` for every instance on that version.
Stop those instances, delete the version's folder and start them again; Clusterio downloads it
anew. Saves are not in that folder.

```bash
docker exec clusterio-host-1 rm -rf /opt/factorio/<version>
```

### Public game listed but unreachable: "conflicting address" in the log

Factorio asks its own servers which public address and UDP port a game has. When they see
different ports for the same game, the instance log shows this, and the public listing can
point to a port nobody can reach:

```text
Received own address message reply with conflicting address (got …, expected …)
Determining own address has failed. Best guess: …
```

Something between the container and the internet is rewriting the outgoing port. To find out
where, run `tools/check-udp-ports.cjs` first on the machine itself, then in the host container,
from the repository root and with a UDP port that is free in both:

```bash
node tools/check-udp-ports.cjs 34382
docker exec -i clusterio-host-1 node - 34382 < tools/check-udp-ports.cjs
```

In PowerShell the second command is:

```powershell
Get-Content -Raw tools/check-udp-ports.cjs | docker exec -i clusterio-host-1 node - 34382
```

The tool sends one STUN request from a single UDP socket to each of three public servers
(Google and Cloudflare) and prints the port each one saw. Exit code 0 means the port was the
same everywhere, 1 that it changed, 2 that a server did not answer.

- **Changes only in the container:** Docker rewrites it. Docker Desktop on Windows does this
  even with matching published ports or host networking; publishing a port covers incoming
  traffic only. For a public listing, run the host where the tool reports a stable port from
  inside the container. Docker on a native Linux machine may be one; we have not tried it there.
- **Changes on the machine too:** the router or the provider rewrites it.
- **Stays the same in both:** check the incoming path. The game port in the instance log has
  to match the published port (`docker port clusterio-host-1`) and the router's forwarding
  rule. The tool does not test incoming traffic; have someone connect from outside.

A game that needs no public listing can set `"visibility": { "public": false }` under
`factorio.settings`. That removes it from the list and does not change the ports.

### RCON answers but plugins seem frozen

A headless server with Factorio's default `auto_pause: true` **pauses at 0 connected players**
— every `on_tick`-driven plugin pipeline silently stops while RCON keeps responding, so the
cluster *looks* alive. Set `"factorio.settings": { "auto_pause": false }` in the instance
config (seedable — see [docs/seed-data.md](docs/seed-data.md)); the seeder logs an INFO when an
instance is created without an explicit setting.

### Changing DEFAULT_MOD_PACK after first run

The controller creates the named pack if missing and makes it the default **until initial
seeding completes**. If setup was interrupted or a host was missing, the next start retries
seeding. Changing `DEFAULT_MOD_PACK` before that retry can change the cluster default.

Once `/clusterio/data/.seed-complete` exists, changing the variable leaves the default and
instance assignments alone. It still selects which existing pack receives mods from
`seed-data/mods/` on each start. To switch an instance to another pack, run the command below.
Avoid `docker compose down -v` because it deletes cluster data.

```bash
docker exec clusterio-controller npx clusterioctl \
  --config /clusterio/tokens/config-control.json \
  instance config set <instance> factorio.mod_pack_id <pack-id>
```

(Repeat per instance; `mod-pack list` shows names and ids.)

### Two clusters on one machine collide

Ports, container names, and **external volume names** are global to the Docker host. See
[docs/multi-cluster.md](docs/multi-cluster.md) for the four collision surfaces and the `.env`
knobs (`HOST1_PORTS`, `HOST2_PORTS`, `FACTORIO_CLIENT_VOLUME`).

---

## Building Locally

The base `docker-compose.yml` is consumer-first — it **pulls** images and contains no build
configuration. Source builds live in the `docker-compose.dev.yml` overlay:

```bash
# Build both images from source (release target = @clusterio/* from npm)
docker compose -f docker-compose.yml -f docker-compose.dev.yml build

# Run what you built (local build overrides the pulled image name)
docker compose -f docker-compose.yml -f docker-compose.dev.yml up -d

# Core development: build from a local Clusterio monorepo checkout instead of npm
#   1. clone your clusterio fork to ./clusterio/
#   2. set CLUSTERIO_TARGET=custom in .env
#   3. build with the overlay as above

# Build individually (without compose)
docker build -f Dockerfile.controller -t clusterio-controller .
docker build -f Dockerfile.host -t clusterio-host .
```

If you create and remove clusters often, the
[local download cache](tools/factorio-cache/README.md) keeps each Factorio version on your
machine, so that it is downloaded from factorio.com only once.

---

## License

MIT License - See [LICENSE](LICENSE) for details.

## Links

- [Clusterio GitHub](https://github.com/clusterio/clusterio)
- [Clusterio Documentation](https://github.com/clusterio/clusterio/blob/master/docs/readme.md)

See the [consumer startup contract](docs/consumer-integration.md#selecting-bundled-plugins-in-release-builds) for minimal builds, pre-start hooks, persistence and repeatable image checks.
