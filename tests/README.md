# Container acceptance

## Fast regressions

Use Node.js 24 and Bash with GNU coreutils. Run on Linux with curl, tar, xz, Git and
PowerShell (`pwsh`) for full coverage. Windows skips the Linux client tests.
The dev-reload tests skip when PowerShell is unavailable.

```sh
bash tests/seed-instances-order.test.sh
bash tests/seed-mod-versions.test.sh
bash tests/default-mod-pack.test.sh
bash tests/regenerate-export-guard.test.sh
bash tests/pin-main-images.test.sh
bash tests/release-notes.test.sh
bash tests/install-external-plugins.test.sh
bash tests/seed-controller-config.test.sh
node --test tests/*.test.cjs
```

CI runs these in `gates`. They need no Docker daemon or external network access. HTTP fixtures use loopback.

| Test | Script under test | What it covers |
|---|---|---|
| `seed-instances-order.test.sh` | `scripts/seed-instances.sh` | No instance config is pushed after `instance assign`, except `instance.auto_start` once every save has arrived; every layout of the same `instance.json` gives the same settings; an unusable file, a refused setting and a save that did not arrive hold the instance back, and the next run continues with it, but never uploads over a world that somebody has played; each seed folder's host is addressed by the id its token names; calls that never answer; no instance is created for a host that is not connected (exit 75 when that is the only failure, 1 beside any other failure) and a later run with the host connected seeds it; an existing instance with a host is skipped even when the host is offline, and one without a host is an error; an `instance list` or `host list` answer that cannot be read creates nothing; what is reported when the export fails |
| `seed-mod-versions.test.sh` | `scripts/seed-mods.sh` | The mod pack gets the numerically highest version of each seed mod, and none of a mod with a zip that could not be uploaded; what is reported when an upload, the mod pack or the change to it fails |
| `default-mod-pack.test.sh` | `scripts/default-mod-pack.sh` | A mod pack is created only when the controller lists none of that name; what is reported when it can't be found, created or set |
| `regenerate-export-guard.test.sh` | `scripts/regenerate-export-data.sh` | A headless host is refused unless `--allow-headless` is given; a failed lookup is refused too |
| `pin-main-images.test.sh` | `.github/scripts/pin-main-images.sh`, `promote-release.yml` | Manual and tag requests, reviewer checks, commit and build validation, digest checks, refusal of direct production pins, workflow failure propagation and retries |
| `release-notes.test.sh` | `.github/scripts/release-notes.sh` | Changes since the previous stable pin, ignoring experimental tags |
| `install-external-plugins.test.sh` | `scripts/install-plugins.sh` | `EXTERNAL_PLUGINS_INSTALL_MODE` (`always`, `auto`, `skip`, invalid refusal) and duplicate `node_modules/@clusterio` removal across all modes |
| `dev-reload.test.cjs` | `tools/dev-reload.ps1` | Offline dry runs and controller restart decisions with and without web reload enabled |
| `dev-web-manifest-reload.test.cjs` | `scripts/patches/dev-web-manifest-reload.js` | Live `dist/web/manifest.json` refresh on `/api/plugins`, mid-write JSON resilience, idempotency, and safe no-op when upstream changes |
| `controller-config.test.cjs` | `scripts/controller-config.cjs` | Seeded `config.json` and `plugins/*.json` discovery, `*.example.json` skipping, `${ENV_VAR}` expansion, protected field filtering, and NUL-delimited CLI output |
| `seed-controller-config.test.sh` | `scripts/seed-controller-config.sh` | Applies seeded plugin settings via `clusteriocontroller config set`, keeps secret values out of logs, and fails loudly on rejected fields |
| `ctl-config.test.cjs` | `scripts/ctl-config.cjs` | Host connection checks use a private copy and leave the shared admin config unchanged |
| `ctl-json.test.cjs` | `scripts/ctl-json.cjs` | Reading `clusterioctl --output json` answers |
| `ctl-timeout.test.cjs` | `scripts/*.sh` | Static check for a timeout and kill grace period on literal npx and .bin controller calls. The seed ordering test exercises hung lookups, changes and uploads |
| `client-cache.test.cjs` | `scripts/factorio-track.sh`, `scripts/download-client.sh`, example seeds | Track selection and overrides, requested archive URLs, cache reuse, offline pins, side-by-side updates, credential redaction and retry after a mismatched archive |
| `download-client.test.cjs` | `scripts/download-client.sh` | Loopback curl transfers, premature EOF and resume offsets, recorded retry delays, credential redaction, SIGTERM from inside the wait, and interrupted or damaged installs |
| `factorio-cache.test.cjs` | `tools/factorio-cache/server.cjs` | Concurrent downloads and refusals, streaming, resume offsets and backoff, sync before publication, and reuse after restart |
| `host-config.test.cjs` | `scripts/configure-host.cjs` | In-memory fresh and saved configuration plans, token precedence including missing and blank files, id repair, paths, ports, retention and pairing responses |
| `host-token.test.cjs` | `scripts/host-token.cjs` | The host id a token names |
| `install-npm-plugins.test.cjs` | `scripts/install-npm-plugins.cjs` | Which `CLUSTERIO_NPM_PLUGINS` values are refused, and what makes an install unusable |
| `install-release.test.cjs` | `scripts/install-release.cjs` | The packages a `CLUSTERIO_PLUGINS` selection installs |
| `plugin-resolution.test.cjs` | `scripts/check-plugin-resolution.cjs` | A duplicate `@clusterio/lib` is reported |
| `provision-hosts.test.cjs` | `scripts/provision-hosts.cjs` | Which host tokens are kept, issued or left alone |
| `smoke-coverage.test.cjs` | `tests/smoke-coverage.cjs` | Complete, partial, missing and unsuccessful case results |
| `consumer-smoke.test.cjs` | `tests/consumer-smoke.mjs`, `tests/smoke-runner.mjs` | Failed-case logs, report checkpoints, terminal-health fast-fail, and cluster/isolated case dependency isolation |
| `spritesheet-pixels.test.cjs` | `tests/spritesheet-pixels.cjs` | The icon counter CI's export check uses |
| `wait-for-log.test.cjs` | `.github/scripts/wait-for-log.sh` | A blocked log writer after a match, early EOF, deadline expiry and instance filtering. Uses Git Bash on Windows |

## Docker acceptance

Build the release selection you intend to test, then run one acceptance command:

```sh
docker build -f Dockerfile.controller --build-arg CLUSTERIO_PLUGINS=none -t acceptance-controller .
docker build -f Dockerfile.host --build-arg CLUSTERIO_PLUGINS=none -t acceptance-host .
node tests/consumer-smoke.mjs acceptance-controller acceptance-host \
  --previous-host ghcr.io/clusterio/clusterio-docker-host:<previous-pin> \
  --previous-controller ghcr.io/clusterio/clusterio-docker-controller:<previous-pin>
```

`<previous-pin>` is a published pin of the previous Clusterio version. The previous images
must be available locally (pull them first when needed). CI pins their
digests (`PREVIOUS_HOST_IMAGE`, `PREVIOUS_CONTROLLER_IMAGE`).
Default expected plugins are `none`; pass `--plugins global_chat` for a selected image, or the
explicit comma-separated six names for a full image. Use `--skip-package` for custom
images: their pnpm workspace is not an npm installation target. The packaged-consumer case
runs on release selections separately. Ordinary CLI verification accepts an explicit
expected plugin array and checks shared package resolution; without an array it reports
discovery without claiming selection coverage.

Options of `tests/consumer-smoke.mjs`, after the controller and host image:

| Option | Effect |
|---|---|
| `--plugins <names>` | The bundled plugins both images must report, comma separated, or `none` (the default). The run fails when an image reports another set |
| `--case <name>` | Run one case from the table below. Default: every case |
| `--skip-package` | Skip the check that packs `seed-data/external_plugins/ci_fixture`, installs it into an image derived from the controller image and starts the cluster on that image |
| `--previous-host <image>` | Run `upgrade`. Without it the case is recorded as unverified |
| `--previous-controller <image>` | With `--previous-host`, run `cluster-upgrade`. Without both it is recorded as unverified |
| `--require-complete` | Fail the run when any case is unverified. Not accepted together with `--case` |

The runner starts the shared cluster only for cases that use it. Each of
`rotation`, `overrides`, `saved-identity` and `hook-identity` starts with its own
volume copied from the stopped host's saved configuration and hook marker.
Restarts within a case reuse that volume. A failed case fails the run. If the
shared cluster fails, dependent cases are marked `unverified` and standalone
cases still run.

The `npm-plugins` case
runs on release-target images only and needs no network: it starts `tests/npm-registry.cjs`
in a container of the host image, which serves the two packages under `tests/npm-fixture/`
(a plugin with `@clusterio/*` peer ranges, and its dependency), and points the host at it
with `NPM_CONFIG_REGISTRY`. It checks that a mount on a dependency stops the host before
npm runs, then reuses the same host data without that mount and verifies the install
and a restart with the registry offline. npm also asks a registry about the `@clusterio/*` packages the
plugin names as peers; the fixture registry answers from the image's own installation and
serves none of their tarballs. The case fails when npm requests anything the registry does
not hold; the requests are in the report as `npmRegistryRequests`.

Hosts the cases restart are stopped before they are replaced, and count as ready only when
they are healthy **and** their own log contains `Started host`: the controller keeps a killed
container's session as connected for a while, which would otherwise satisfy readiness.
Real host tokens reach containers through the docker client's environment, not argv.

| Case | Contract |
|---|---|
| lifecycle | Fresh boot, non-root hooks, recreation, persisted configuration/mods/assets/logs, served asset bytes, appending to restored root-owned logs on both services, writable mods and static directories, and refusal of read-only log storage. After both containers are killed and recreated, the host runs under the id its token file names (whether or not the controller had saved the hosts it created) |
| first-setup | A first setup is done again by the next start when the admin's name was missing (exit 1, nothing written), when the container was killed in its last step, when a seeded `users.json` was broken and has been corrected, and on a volume that an image up to `2.1.2.r6` left with a config file and no users (its settings stay, and a repair that is killed itself is repeated); each ends healthy with a working admin login, and a restart does not set it up again |
| shutdown | `docker stop` reaches the controller and host processes (graceful shutdown, no kill) and a controller setting changed just before the stop survives |
| stale-lock | A killed host leaves a lock naming PID 1 (followed by the process start time); recreated with no configuration writes before start, the host logs `Removing stale host lock file(s) from a previous run`, starts and reconnects. Clusterio 2.1 also treats such a lock as stale by itself, so the case proves the entrypoint removes it, not that the removal is still needed |
| rotation | An explicit token of another host (paired with the admin token) wins over the mounted token and decides the host id; omitting the override restores the file's token and id; unrelated configuration survives; a revoked host's token is rejected |
| overrides | Explicit URL/port changes apply; omitted inputs preserve saved values |
| saved-identity | A container renamed to a name without a token file keeps its saved name, token and id, and readiness still passes |
| hook-identity | A hook that sets another host's token and the id that token names, plus a URL, drives readiness; restoring both returns the original id |
| zero-id | A fresh host named `…-01` takes its id from its token and the port range 34100-34199 from its name |
| host-wipe | A host whose data volume is wiped comes back with the same id from its token file, is not registered as a new host, is connected, and its (save-less) instance stays assigned |
| scale-out | Recreating the controller (stopped gracefully, as `docker compose up -d` does) with a raised `HOST_COUNT` issues the new host's token, keeps the existing tokens, and a second recreation does not register the host twice |
| controller-wipe | After the controller data volume is wiped, a host started first logs that it is waiting for the controller; once the controller starts, the host logs `configuring the host again`, takes the re-issued token and its id, and keeps its saved name |
| seeded-hosts-later | With the image's own health check, the controller is healthy before it has seeded an instance; a host started only then is waited for, and the first seeding pass creates and assigns its instance |
| failures | A failed hook prevents server startup |
| refused-mod | A damaged seed mod is reported with Clusterio's reason, stays out of the mod pack and keeps the setup from being marked as complete; with the file removed, the next start completes it |
| default-mod-pack | With a `DEFAULT_FACTORIO_VERSION` that Clusterio refuses, the controller becomes healthy, logs the reason and does not mark the setup as complete; with a corrected value the next start creates the mod pack, makes it the default and completes the setup; a third start creates no second one |
| npm-plugins | Release images only. Tests mount refusal, installation and offline restart against the fixture registry described above |
| upgrade | The previous image (Clusterio 2.1.1 or newer) writes configuration with a stale host ID using its native CLI. The candidate must use the ID from the token and preserve the other settings and stored files |
| cluster-upgrade | A cluster created by the previous controller and host images (Clusterio 2.1.1 or newer) restarts on the candidates. Both hosts keep their tokens, including the host that never connected. The connected host retains its ID and instance assignment. No host is registered twice. |

The all-cases run also invokes `native-host-config.cjs` inside the host image. It checks
real CLI reads and writes, mounted token handling, invalid numeric writes that return
exit code zero, and unreadable configuration preservation. The host writes settings
individually and verifies them with one read after the batch. An interrupted batch
can leave some changes applied.

`coverageComplete` in `result.json` is true only when every listed case passed.
A successful `--case` run reports `PASS` with `coverageComplete: false`.
In an all-cases run, missing previous images leave the corresponding upgrades
`unverified`. Custom targets also leave `npm-plugins` unverified. These gaps fail
the run with `--require-complete`, which CI sets for release candidates.
The separate packaged-plugin check is controlled by `--skip-package`.

A passing run covers only its listed cases and build configuration. Tests use no game
world or client download. `cluster-upgrade` starts the candidates on a controller database
(hosts, instances), tokens and host configuration written by the previous images; it starts
no instance. Saves, game data and disaster recovery remain uncovered.

Reports and redacted, bounded logs are under `ci-artifacts/cd-smoke-*/`. Each completed
case updates `result.json`. Failed cases save `<case>-<container>.log` before the next
case can replace a container. Final cleanup saves `<container>.log` and writes the
verdict and cleanup status. A report without a verdict is incomplete.
Reports identify the images and their BUILD_INFO. `harnessSha256` hashes the bytes of
`consumer-smoke.mjs`, `smoke-coverage.cjs` and `smoke-runner.mjs` in that order. Each run owns labelled
containers, volumes and a network; cleanup failure fails the run. A force-killed harness
may leave labelled resources, so inspect ownership before cleanup. Local images remain
for inspection.

## CI and local custom builds

CI tests minimal and selected release images with independent BuildKit cache scopes.
The `build` job builds the actual release/custom target and runs acceptance on those
loaded full images, with `--require-complete` on the release target. The `publish` job
loads the same images from the run's artifact, checks their ids and pushes them without
rebuilding; on a pull request it pushes nothing. Existing seeded
integration continues to cover Factorio instance startup.

For a custom source test, use the existing canonical Clusterio checkout (Clusterio `2.1.1` or
newer: the entrypoints use the host pairing endpoint and `clusterioctl --output json`):

```sh
python tools/build-custom-context.py ../clusterio --build
node tests/consumer-smoke.mjs clusterio-custom-controller clusterio-custom-host --plugins global_chat,player_sync,player_auth,research_sync,statistics_exporter,subspace_storage --skip-package
```

The helper archives tracked source files and this repository's Docker build inputs;
it creates no checkout and excludes local dependencies and Git metadata. It records
the source revision, tracked modifications and context hash. Adjust the expected plugin
list deliberately when testing a fork with a different supported set.

## Recording a run

Record an acceptance run in the pull request it supports: the command, the image ids, and
each case as passed, failed or unverified. `result.json` in the run's report directory holds
all of these. `ci-artifacts/` is not tracked, so a report directory name alone identifies
nothing to another reader.

CI uploads the reports of its own runs as the `publication-candidate-acceptance` and
`consumer-smoke-<plugins>` artifacts. `publication-candidate-images` is the image archive
`build` hands to `publish`, kept for one day. "Re-run failed jobs" does not run `build` again
when it passed, so after a day `publish` finds no archive: re-run all jobs.
