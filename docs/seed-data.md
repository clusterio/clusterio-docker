# Seed Data

Pre-populate your Clusterio cluster with instances, saves, users, and roles on first run using the seed-data folder convention.

## Directory Structure

```
seed-data/
├── controller/
│   └── database/                      # Database files (copied before controller starts)
│       ├── users.json                 # Pre-create user accounts
│       └── roles.json                 # Custom permission roles
├── mods/                              # Factorio mod .zip files (uploaded to controller)
│   ├── my-mod_1.0.0.zip
│   └── another-mod_2.1.0.zip
├── external_plugins/                  # External Clusterio plugins (mounted read-write)
│   └── my_plugin/
│       └── package.json
└── hosts/
    ├── clusterio-host-1/              # Must match hostname in docker-compose
    │   ├── Instance1/
    │   │   ├── instance.json           # Native Clusterio instance config (optional)
    │   │   └── world.zip              # Save file to upload
    │   └── Instance2/
    │       └── save.zip
    └── clusterio-host-2/
        └── Instance3/
            ├── instance.json
            └── backup.zip
```

## Seeding Approaches

This uses a **hybrid approach**:

| What | Method | When |
|------|--------|------|
| Users, Roles | Direct database copy | Before controller starts |
| Mods | API upload (`clusterioctl mod upload`) | After controller starts |
| Instances, Saves | API (`clusterioctl`) | After controller starts |

## Database Seeding (Users, Roles)

Place JSON files in `seed-data/controller/database/` to pre-populate the database.

### users.json

```json
[
    {
        "name": "my_factorio_name",
        "roles": [0],
        "is_admin": true,
        "is_banned": false,
        "is_whitelisted": true,
        "instances": [],
        "instance_stats": [],
        "updated_at_ms": 0,
        "is_deleted": false
    }
]
```

### roles.json

```json
[
    {
        "id": 0,
        "name": "Cluster Admin",
        "description": "Full access to everything",
        "permissions": ["core.admin"],
        "updated_at_ms": 0,
        "is_deleted": false
    },
    {
        "id": 1,
        "name": "Player", 
        "description": "Default player role",
        "permissions": [
            "core.control.connect",
            "core.instance.list",
            "core.host.list"
        ],
        "updated_at_ms": 0,
        "is_deleted": false
    }
]
```

> **Note:** Example files are provided with `.example.json` extension. Copy and rename to `.json` to use.

## Mod Seeding

Place Factorio mod `.zip` files in `seed-data/mods/` to upload them to the controller when it starts.

```
seed-data/
└── mods/
    ├── my-mod_1.0.0.zip
    └── another-mod_2.1.0.zip
```

**How it works:**

1. On every startup, all `.zip` files in `seed-data/mods/` are uploaded to the **controller** via the API (a mod the controller already has is replaced; an upload that fails is tried two more times, then logged as an `ERROR` with the reason, and the others continue). While the cluster is being set up, no instances are created until every mod is there, because Factorio removes from a save what belongs to a missing mod
2. Uploaded mods are added to the pack named by `DEFAULT_MOD_PACK` (for example, "Space Age 2.1"). Until initial seeding completes, the controller creates this pack if missing and sets it as the default on each start. [After seeding](../README.md#changing-default_mod_pack-after-first-run), the named pack must already exist and may differ from the cluster default. If a zip fails to upload, the pack's existing entry for that mod stays unchanged.
3. **Hosts** pre-cache mods locally from the same seed-data mount on every startup — no network download needed
4. **Instances** automatically get symlinks to the host's cached mods when they start

> **Important:** You only need to place mods in `seed-data/mods/`. Do **not** manually copy mods to hosts or instances — Clusterio handles distribution automatically. Both the controller upload and host-side caching run on every startup, so new mods added to `seed-data/mods/` are picked up without requiring a full volume wipe (`docker compose down -v`).

> **Filename convention:** Mod zips must follow Factorio's naming convention: `modname_version.zip` (e.g., `squeak-through-2_0.1.3.zip`). The name and version are parsed from the filename to add the mod to the mod pack.

You can also manage mod packs manually via the Web UI or CLI:

```bash
# Create a mod pack
docker exec clusterio-controller npx clusterioctl --config /clusterio/tokens/config-control.json mod-pack create "My Pack" 2.1 --mods my-mod:1.0.0

# List uploaded mods
docker exec clusterio-controller npx clusterioctl --config /clusterio/tokens/config-control.json mod list
```

## Instance Seeding (Hosts)

On **first run** (no `config-controller.json` exists) or if a previous first run was interrupted (`.seed-complete` marker missing):

1. The `seed-instances.sh` script scans `seed-data/hosts/` for directories
2. Each host folder **must match** a hostname from docker-compose (e.g., `clusterio-host-1`)
3. Instance folders under each host are created, each only when its host is connected. An existing instance of that name that has a host is skipped, even when that host is offline; one without a host is an `ERROR` and is left as it is (see [Troubleshooting](#existing-instance-without-a-host)). An instance that an earlier start began and did not finish is continued
4. If an `instance.json` is present, its configuration is applied (server settings, plugins, etc.) — **while the instance is still unassigned**, so the push cannot reach a host that has the instance mid-start
5. The instance is assigned to that host, which delivers the finished config in a single push
6. Any `.zip` files are uploaded as saves to that instance. After that `instance.auto_start` is applied, so that a host never starts an instance whose saves have not arrived
7. If `EXPORT_HOST` is set and matches the number N in the folder name `clusterio-host-N`, `export-data` runs once before starting the first instance on that host (requires game client)
8. Instances are **started automatically** by default (override with `instance.auto_start: false` in `instance.json`)

The controller is healthy before this begins, so hosts that wait for it can start.
Seeding first waits up to `HOST_WAIT_SECONDS` (default 75) for `HOST_COUNT` hosts to connect,
and for each host with a name of its own that has a folder in `seed-data/hosts`.
A host that is still not connected when its instances come up (one that downloads the game
client first takes minutes) gets no instance yet. When those are the only failures,
seeding runs once more in the background: it waits up to
`SEED_RETRY_WAIT_SECONDS` (default 1800, `0` turns this off) for `HOST_COUNT` hosts, seeds
the instances of the hosts that are connected then, and writes `.seed-complete` if nothing
failed. The wait ends only when all `HOST_COUNT` hosts are connected, so one host that
never connects delays the others until it runs out. When anything is still missing, the
next controller start seeds again.

## Host Folder Naming

The folder name **must exactly match** the container hostname:

| Docker Compose Hostname | Seed Data Folder |
|------------------------|------------------|
| `clusterio-host-1` | `seed-data/hosts/clusterio-host-1/` |
| `clusterio-host-2` | `seed-data/hosts/clusterio-host-2/` |
| `my-custom-host-3` | `seed-data/hosts/my-custom-host-3/` |

The folder name is not a host id: since Clusterio 2.1 the controller assigns host ids. Seeding
resolves each folder to the host it assigns instances to, in this order:

1. The ID in `/clusterio/tokens/<folder>.token`, if that host is registered.
2. The only registered host with that name.

If the name is missing or ambiguous and the token cannot identify a registered host,
seeding logs `ERROR: no registered host matches seed folder '…'` and skips
that folder's instances. If the controller's host list cannot be read, it logs
`ERROR: could not list the controller's hosts, so seed folder '…' has no host to go to` and
skips them too. The number N in the folder name is still what `EXPORT_HOST` matches.

## Examples

### Single Host Setup

```
seed-data/
└── hosts/
    └── clusterio-host-1/
        ├── Production/
        │   ├── instance.json
        │   └── world.zip
        └── Testing/
            └── test-save.zip
```

### Multi-Host Setup

```
seed-data/
└── hosts/
    ├── clusterio-host-1/
    │   ├── Server-EU/
    │   │   ├── instance.json
    │   │   └── eu-save.zip
    │   └── Server-US/
    │       ├── instance.json
    │       └── us-save.zip
    └── clusterio-host-2/
        └── Server-Asia/
            ├── instance.json
            └── asia-save.zip
```

## Instance Configuration

Place a native Clusterio `instance.json` in your instance folder to configure server settings, plugins, and behavior. This is the same format Clusterio uses internally.

Any valid JSON works, however it is laid out. You can copy the config of an existing instance from a running container, in PowerShell or bash:

```bash
docker exec clusterio-host-1 cat /clusterio/data/instances/MyInstance/instance.json > seed-data/hosts/clusterio-host-1/MyInstance/instance.json
```

Windows PowerShell 5.1 garbles letters such as "ö" in the copy. PowerShell 7 and bash do not.

### Example instance.json

```json
{
  "instance.auto_start": true,
  "factorio.version": "stable",
  "factorio.settings": {
    "name": "My Server",
    "description": "A Factorio server",
    "visibility": { "public": true, "lan": true },
    "max_players": 100,
    "auto_pause": false
  },
  "global_chat.load_plugin": true,
  "research_sync.load_plugin": false,
  "subspace_storage.load_plugin": false
}
```

> **`factorio.version`**: This example explicitly chooses the stable game channel.
> The shipped examples omit this field to inherit `FACTORIO_VERSION` or the
> [release track](../README.md#choose-a-release-track). Clusterio resolves a channel each
> time the game starts. A partial version like `2.1` can select an experimental build.
> A headless host downloads the requested version. A full client host checks for updates
> at host startup. [Refresh the client](asset-export.md#updating-a-cached-client) if a new
> stable release appeared while it was running. Editing a seed does not update an existing game.

> **Game port**: leave `factorio.game_port` out. Each instance then gets a free port of its host,
> starting at 34100 for `clusterio-host-1` and 34200 for `clusterio-host-2`. The compose file
> opens the first ten of them (`34100-34109`). An eleventh instance on a host runs, but nobody can
> reach it until you open more ports there.

> **`subspace_storage`**: an instance that loads this plugin refuses to start unless its mod
> pack contains the `subspace_storage` mod. Either set
> `"subspace_storage.load_plugin": false` as above, or add `subspace_storage` and its
> dependency `clusterio_lib` to the mod pack. `instance.json` applies only to instances
> seeding creates; for an instance that already exists run
> `docker exec clusterio-controller npx clusterioctl --config /clusterio/tokens/config-control.json instance config set <instance> subspace_storage.load_plugin false`.

> **`auto_pause` foot-gun**: a headless server with `auto_pause: true` (Factorio's default)
> **pauses at 0 connected players** — which silently freezes every `on_tick`-driven plugin
> pipeline while RCON keeps answering, so everything *looks* alive. If any plugin does asynchronous on-tick work, set it `false` explicitly (the
> seeder logs an INFO when an instance is created without it).

Every other field of Clusterio's instance configuration is seeded the same way. Their
defaults are Clusterio's;
`docker exec clusterio-controller npx clusterioctl --config /clusterio/tokens/config-control.json instance config list <instance>`
shows the values in effect. For example:

| Field | Notes |
|-------|-------|
| `factorio.enable_lua_udp` | UDP messaging between the host and the Factorio server. Required by plugins that declare the `LuaUdp` feature. Needs Factorio 2.1.10 or newer. |
| `factorio.lua_udp_port` | Port on localhost inside the host container — no Compose port mapping is needed. Give each instance on a host a different port if you set it. |
| `player_sync.sync_controller`, `sync_force`, `sync_appearance`, `sync_inventories`, `sync_logistics`, `sync_quick_bar`, `sync_settings`, `sync_recipe_notifications` | Choose which parts of a player Player Sync covers on this instance. |
| `instance.restart_after_crash` | Start the instance again when it crashes. |
| `instance.crash_retry_attempts` | Restarts after a crash before giving up; `0` for no limit. |

### Skipped Fields

The following fields are **automatically skipped** during seeding because they are runtime or environment-specific:

| Field | Reason |
|-------|--------|
| `instance.id` | Auto-assigned by controller on create |
| `instance.name` | Taken from folder name |
| `instance.assigned_host` | Determined by folder structure |
| `factorio.host_assigned_game_port` | Runtime only |
| `factorio.rcon_port` | Auto-generated |
| `factorio.rcon_password` | Auto-generated |
| `factorio.mod_pack_id` | Numeric ID varies across clusters |
| `_warning` | Clusterio metadata |

All other fields (server settings, plugin toggles, factorio version, etc.) are applied via the Clusterio API.

A setting of a plugin that the cluster does not have is reported as a `WARNING` and skipped. Any
other setting that Clusterio refuses is an `ERROR`, and the instance does not start without it
(see [Troubleshooting](#instancejson-was-refused)).

> **Tip:** `instance.auto_start` is both applied to the instance config via the API and used to decide whether to start the instance after seeding. On subsequent restarts, Clusterio's built-in auto-start mechanism takes over. Without it in the file, seeding starts the instance once, and later restarts of the host do not.

## Usage

1. Create a folder matching your hostname in `seed-data/hosts/`
   ```
   seed-data/hosts/clusterio-host-1/
   ```

2. Create instance folders inside:
   ```
   seed-data/hosts/clusterio-host-1/MyInstance/
   ```

3. Add your `.zip` save files:
   ```
   seed-data/hosts/clusterio-host-1/MyInstance/world.zip
   ```

4. Start fresh (removes existing data):
   ```bash
   docker compose down -v
   docker compose up -d
   ```

5. Check logs to verify seeding:
   ```bash
   docker logs clusterio-controller | grep -i "seed\|instance\|host"
   ```

## Notes

- Instance/save seeding runs on **first startup** or if a previous first run was interrupted (`.seed-complete` marker missing)
- Mod seeding runs on **every startup** — new mods added to `seed-data/mods/` are picked up without a volume wipe
- Host folder names must match docker-compose hostnames exactly
- Instance names come from folder names - use valid names
- Save files must be valid Factorio `.zip` saves
- The `seed-data/` folder is mounted read-only
- After seeding, manage instances via Web UI or `clusterioctl`

## Troubleshooting

### Instance not created

- Verify host folder name matches docker-compose hostname exactly
- Check instance folder exists under the host folder
- Check controller logs for errors. `ERROR: no registered host matches seed folder` means the
  host has no token yet (is `HOST_COUNT` at least N?) or never registered; `ERROR: could not
  list the controller's hosts` means the controller did not answer `host list`

### instance.json was refused

- `ERROR: …/instance.json can't be used, so instance '…' is not seeded: <reason>`: the file is
  not valid JSON, or `instance.auto_start` is not `true` or `false`. Nothing was created.
  Correct the file and restart the controller
- `ERROR: setting '…' of '…' failed`, followed by Clusterio's reason: the instance was created,
  but it gets no host and does not start. Correct the file and restart the controller: seeding
  applies all settings again and continues with the same instance
- `WARNING: '…' was started before all settings of … were applied.`: somebody assigned and started
  the instance in the meantime. Seeding leaves it as it is
- `WARNING: '…' was started before seeding had finished it, and has no host now.`: seeding leaves
  it as it is. Assign it to a host by hand

### A save did not arrive

- `NOT starting '…': a save is missing, so it would create a new world.`: a save upload failed,
  with the reason above that line. The instance does not start, not even with its host. The next
  start of the controller uploads the missing save. To do that, restart the controller
- `WARNING: a save of '…' never arrived, but somebody has started the instance or given it another
  save since then.`: seeding leaves that instance as it is. A seed save
  uploaded now would be the newest one, and an instance loads its newest save. Upload it by hand
  if you want it: `… instance save upload <instance> <file>`

What seeding has begun and not finished is noted in `/clusterio/data/.seed-unfinished`, one file
per instance.

### A seeding command got no answer

- `ERROR: … got no answer within …s; stopped waiting. The controller may still have applied it.`:
  the controller did not answer an `instance create`, an `instance assign` (60 s) or a save
  upload (300 s) in time. The next controller start continues with that instance: it creates no
  second one, and it uploads a save only if it is not there yet
- `ERROR: could not list the controller's instances, so cannot tell whether '…' exists. Not
  creating it.`: the controller did not answer `instance list` (60 s). Nothing was created
  for that instance; the next controller start tries again
- `ERROR: could not read the controller's instance list (exit …), so cannot tell whether '…'
  exists. Not creating it.`: `instance list` answered, but not with the JSON list seeding
  reads. Nothing was created; the next controller start tries again
- `ERROR: could not read the controller's host list, so cannot tell whether host … is
  connected. Not creating '…'.`: `host list` failed or did not answer with JSON just before
  the instance would have been created. Nothing was created; the next controller start
  tries again

### Host not connected yet

- `WARNING: host … (id …) is not connected, so instance '…' is not created yet.`: the host
  had not connected when seeding reached its instances. When all failures are of this kind,
  the controller logs `Seeding continues in the background: waiting up to …s for the hosts
  that are not connected yet.` and seeds those instances once the hosts are connected (see
  [Instance Seeding](#instance-seeding-hosts)). If the wait runs out first, or
  `SEED_RETRY_WAIT_SECONDS` is `0`, the next controller start seeds them

### Existing instance without a host

- `ERROR: instance '…' exists but has no host. Seeding leaves it as it is: assign it to a
  host by hand, or delete it and restart the controller so seeding creates it again.`: an
  instance with the seed folder's name exists, was not begun by seeding, and is not assigned. Seeding does not
  configure, assign, upload to or start it, and `.seed-complete` is not written while it
  stays that way. Assign it with
  `docker exec clusterio-controller npx clusterioctl --config /clusterio/tokens/config-control.json instance assign <instance> <host-id>`
  (it then gets no `instance.json` and no seed save), or delete it with `… instance delete
  <instance>` and restart the controller

### Instance created but not started

- `WARNING: instance '…' cannot start: its mod pack lacks mods a loaded plugin requires`,
  followed by the controller's error: the instance loads `subspace_storage` without the
  `subspace_storage` mod in its mod pack. See the note under
  [Example instance.json](#example-instancejson)
- `WARNING: instance '…' did not reach running within 120s`: check the host's logs

### Instance on wrong host

- The host is determined by folder structure, not instance.json
- Move instance folder to correct host folder

### Save not uploaded

- Verify file has `.zip` extension
- Check it's a valid Factorio save
- Look for upload errors in controller logs
