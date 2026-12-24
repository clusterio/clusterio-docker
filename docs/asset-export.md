# Asset Export — the Factorio game client & `export-data`

Clusterio's web UI needs icon spritesheets, prototype data, and locale strings. Prototypes,
locale and settings export from any host, but the icons need the **full game client** — the
headless server ships no graphics, so an export from a headless host succeeds but exports no
icons (an empty spritesheet). This repo automates the whole flow: getting a client onto one host, and running
`export-data` against it.

**Licensing**: the client is downloaded with **your** factorio.com credentials and is never
redistributed. Never push an image with a baked-in client to a public registry.

## How the host picks its Factorio directory (resolution order)

On every start, `host-entrypoint.sh` resolves `factorio_directory` in this order:

1. **Volume-installed client** (`/opt/factorio-client`, the external `factorio-client` volume) —
   preferred; survives `docker compose down -v`.
2. **Image-baked client** (only if the image was built with `INSTALL_FACTORIO_CLIENT=true` —
   private images only).
3. **Headless multi-version directory** — Clusterio auto-downloads the instance's target
   headless version at runtime (no credentials needed).

Setting `SKIP_CLIENT=true` on a host forces option 3 even when a client is present (the default
for `clusterio-host-2` in the example compose).

## Getting the client: runtime download (recommended)

Set both credentials in `.env` (find your token at factorio.com → profile):

```bash
FACTORIO_USERNAME=your_username
FACTORIO_TOKEN=your_token
```

At startup, a host with credentials and **without** `SKIP_CLIENT=true` downloads any missing
client release into the `factorio-client` volume.

- `FACTORIO_CLIENT_BUILD` — `expansion` (default, includes Space Age) or `alpha` (base game).
- `FACTORIO_CLIENT_TAG` overrides the download selected by `FACTORIO_VERSION` or the [release track](../README.md#choose-a-release-track).
- The token is passed to curl via a **stdin config** (`-K -`), so it never appears in the
  process list.
- Create the volume once before first use: `docker volume create factorio-client`.
- A dropped connection resumes where it stopped. When factorio.com limits downloads from your
  address (HTTP 429), the host waits 5 minutes, then longer, up to an hour between requests,
  and starts once the download worked. Restarting the container sends another request sooner.
- Wrong credentials, or a wrong build or tag, are reported once as `ERROR: factorio.com refused
  the game client download`, and the container exits an hour later. Correct `.env` and run
  `docker compose up -d`.
- `SKIP_CLIENT=true` starts a host that is waiting without the client.

The build-time alternative (`INSTALL_FACTORIO_CLIENT=true` in the dev overlay / `Dockerfile.host`)
exists for offline/private images — prefer the runtime path. If you do bake, credentials are
**BuildKit secrets**, not build args: `--secret id=factorio_username,env=FACTORIO_USERNAME
--secret id=factorio_token,env=FACTORIO_TOKEN` (there are no `FACTORIO_CLIENT_USERNAME` /
`FACTORIO_CLIENT_TOKEN` build args — see CLAUDE.md pitfall #8).

## Updating a cached client

With credentials, the host looks up the requested release
at startup. A matching client avoids the large download. New releases go under
`/opt/factorio-client/versions/<build>/<version>`. Older direct installs remain in place.
Allow space for each release and its temporary archive. Nothing prunes older clients
automatically, since a pinned game may still need one.

If stable changes while the host is running, schedule a host restart before starting a
game on the new release. Back up saves before upgrading. From the Compose project run
`docker compose restart clusterio-host-1`, or `docker compose up -d clusterio-host-1` if
you changed credentials or other settings. Then regenerate the export as described below.

Without credentials the host reuses installed clients. If the release lookup fails, it
warns and keeps cached clients, or stops if none are installed. A failed download or
unpack leaves earlier versions in place. Correct the reported problem and restart.
An instance requesting a missing version cannot run until that version is available.
To keep a game on a known release, set both its `factorio.version` and the host's
`FACTORIO_CLIENT_TAG` to the same full version. The mod pack's `DEFAULT_FACTORIO_VERSION`
remains numeric.

## Running the export: `EXPORT_HOST`

Set in `.env` (controller env):

```bash
EXPORT_HOST=1        # N of the host clusterio-host-N that has the game client; 0/empty = skip export
```

`EXPORT_HOST` names the host by the number in its name, not by its host id (since Clusterio
2.1 the controller assigns host ids).

During first-run seeding, the controller runs `clusterioctl instance export-data` **once**,
against the first auto-start instance on that host, before starting it. Failure is a logged
WARNING, not fatal: the cluster still comes up, without export data.

**If that host has no game client the export still succeeds** — prototypes, locale and settings
are exported, but no icons are (the spritesheet is empty), so the web UI has no icons. The
host log has a WARN saying that the base game's icon files were not found.
Seeding logs a NOTE when this happens. Once the host has a client, regenerate (below).

With one client, the host points `host.factorio_directory` at that install. With multiple
versions, it builds a per-container directory of links at `/run/clusterio-clients` so
Clusterio can find the matching client for each game. Headless hosts use `/opt/factorio`.

**After any Factorio / client / mod-pack version change, regenerate** — the seed-time export
does not re-run, so a version bump otherwise ships stale prototypes and icons:

```bash
docker exec clusterio-controller /scripts/regenerate-export-data.sh <instance-name>
```

(The script stops the instance, retries `export-data` up to 6×, and restarts it. When
`export-data` gets no answer within 300 s, the script stops waiting, does not retry,
tries to start the instance and exits 1; the host may still be exporting.)

**An export replaces the mod pack's whole export manifest.** A headless export run after a
client export therefore swaps the good spritesheet for an empty one; the old file stays in
`/clusterio/static`, but nothing points at it any more. `regenerate-export-data.sh` guards
against this: it checks the instance's host first and **refuses (exit 3, nothing stopped or
changed) when that host is headless**. If it cannot tell — the instance is unassigned or its
host does not answer — it refuses with exit 4. Pass `--allow-headless` to export anyway — useful to
refresh prototypes, locale and settings on a cluster that has no client at all:

```bash
docker exec clusterio-controller /scripts/regenerate-export-data.sh <instance-name> --allow-headless
```

"Headless" is inferred from configuration, not from the host's files: the script treats a
host as headless when its `host.factorio_directory` is exactly `/opt/factorio`, the directory
these images use when no client is installed. A host **not** built from these images that has
the full game installed at that path is therefore refused too — pass `--allow-headless` for it.
The reverse also holds: a client-less host whose Factorio directory is anywhere else (a
non-default `FACTORIO_HOME`) is not recognised as headless, and the script exports from it.

The raw `clusterioctl instance export-data` command and the web UI's export action are
upstream Clusterio and have **no such guard** — on a headless host they overwrite silently.

Misconfiguration guard: when `EXPORT_HOST` (set in `.env`, so it reaches the host) designates a
host that resolves to the headless directory, the host logs a **WARNING at startup**.

## What export-data produces

The default mod pack's `ExportManifest` assets, served to the web UI:

- `settings` / `prototypes` — JSON dumps of mod settings and all game prototypes
- `locale` — flattened en locale strings
- `spritesheet` — a single PNG containing all icon categories
- `metadata` — sprite coordinates + category membership (item, recipe, signal, technology,
  planet, quality, entity, static)

See [consumer-integration.md](consumer-integration.md#automatic-asset-export-export-data) for
the consumer setup.

## Troubleshooting

- **An instance does not start because its Factorio version cannot be found** (the error is
  in the *host* log, not the instance's factorio-current.log): the resolved Factorio directory doesn't contain the version an
  instance pins. The entrypoint logs which version(s) it found at startup — compare against
  `factorio.version` in the instance config. A client install is a *single* version; keep the
  client's `FACTORIO_CLIENT_TAG` aligned with your instances' target version.
- **No icons in the web UI**: the last export ran on a headless host (credentials missing,
  or `SKIP_CLIENT=true`). The export host's log has a WARN that the base game's icon files
  were not found. Get a client onto the export host, then regenerate.
- **`regenerate-export-data.sh` exits 3 or 4**: 3 means the instance's host is headless; 4
  means the instance is unassigned or its host could not be queried. Nothing was changed —
  see "An export replaces…" above.
- **Export WARNING during seeding**: the export itself failed (instance or host problem) —
  check the host log.
- **Icons missing/stale in the web UI** after changing mods: regenerate (see above) — seeding
  only runs the export on first boot.
