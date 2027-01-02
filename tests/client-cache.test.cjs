// Run the host's cache selection against isolated, miniature Factorio installs.
// Only the network and the container-specific chown are stubbed.
const {test} = require("node:test");
const assert = require("node:assert/strict");
const {spawnSync} = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");
const os = require("node:os");
const skip = process.platform === "win32" && "the client runs in the Linux host";

test("the image tag supplies a default only when no game version is selected", {skip}, () => {
  function selected(tag, version="") {
    const script = path.join(__dirname, "../scripts/factorio-track.sh");
    return spawnSync("bash", ["-ec", 'source "$1"; printf %s "$FACTORIO_VERSION"', "bash", script], {
      encoding:"utf8", env:{PATH:process.env.PATH,CLUSTERIO_IMAGE_TAG:tag,FACTORIO_VERSION:version},
    });
  }
  const stable = selected("stable");
  assert.equal(stable.status, 0, stable.stderr);
  assert.match(stable.stdout, /^\d+\.\d+\.\d+$/);
  for (const [tag, version, expected] of [
    ["latest", "", stable.stdout], ["2.1.2.r7", "", stable.stdout],
    ["main", "", "latest"], ["edge", "", "latest"], ["experimental", "", "latest"],
    ["2.1.2.r8-exp.1", "", "latest"], ["", "", "stable"],
    ["experimental", "stable", "stable"], ["stable", "2.1.25", "2.1.25"],
  ]) {
    const result = selected(tag, version);
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.stdout, expected, tag);
  }
});

test("both examples inherit the track and explicit game versions win", () => {
  const {settings} = require("../scripts/instance-config.cjs");
  for (const game of ["clusterio-host-1/TestInstance", "clusterio-host-2/TestInst2"]) {
    const file = path.join(__dirname, "../seed-data/hosts", game, "instance.json");
    const config = JSON.parse(fs.readFileSync(file));
    for (const version of ["stable", "latest", "2.1.28", "experimental"]) {
      assert.equal(Object.fromEntries(settings(config, version))["factorio.version"], version);
      const own = {...config, "factorio.version":"2.1.25"};
      assert.equal(Object.fromEntries(settings(own, version))["factorio.version"], "2.1.25");
    }
  }
});

function fixture(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "client-cache-"));
  t.after(() => fs.rmSync(root, {recursive: true, force: true}));
  const cache = path.join(root, "volume");
  const index = path.join(root, "index");
  function install(dir, version) {
    fs.mkdirSync(path.join(dir, "bin/x64"), {recursive:true});
    fs.mkdirSync(path.join(dir, "data/space-age"), {recursive:true});
    fs.writeFileSync(path.join(dir, "bin/x64/factorio"), version, {mode:0o755});
    fs.writeFileSync(path.join(dir, "data/space-age/info.json"), "{}");
    fs.writeFileSync(path.join(dir, "data/changelog.txt"), "----\nVersion: "+version+"\nVersion: 1.0.0\n");
  }
  const fresh = path.join(root, "factorio");
  install(fresh, "2.1.28");
  function start(env = {}) {
    const requests = path.join(root, "requests");
    fs.writeFileSync(requests, "");
    const result = spawnSync("bash", ["-c", `set -eo pipefail
      source "$1"
      chown() { :; }
      curl() {
        if [ "$1" = -fL ]; then
          IFS='?' read -r url _
          echo "$url" >> "$REQUESTS"
          tar -cJf "$5" factorio
          echo '200|application/octet-stream||'
          return
        fi
        if [ "$OFFLINE" = true ]; then return 22; fi
        echo '{"stable":{"expansion":"2.1.28"},"experimental":{"expansion":"2.1.29"}}'
      }
      select_client "$PWD/volume" "$PWD/image" "$PWD/index"
      echo "directory=$CLIENT_DIR"`, "bash", path.join(__dirname,"../scripts/download-client.sh")], {
      cwd:root, encoding:"utf8", timeout:10000,
      env:{PATH:process.env.PATH, TMPDIR:root, REQUESTS:requests, FACTORIO_USERNAME:"fixture-user", FACTORIO_TOKEN:"fixture-token", ...env},
    });
    if (result.error) throw result.error;
    const output = result.stdout + result.stderr;
    return {
      status: result.status, output,
      directory: /^directory=(.*)$/m.exec(result.stdout)?.[1],
      downloads: fs.readFileSync(requests, "utf8").split("\n").filter(Boolean)
        .map(line => line.replace(/^url = "/, "")),
    };
  }
  return {cache, index, install, fresh, start};
}

const archiveUrl = "https://factorio.com/get-download/2.1.28/expansion/linux64";

test("fresh client downloads stable once and a pin works offline", {skip}, t => {
  const {start, cache} = fixture(t);
  const target = path.join(cache, "versions/expansion/2.1.28");
  const fresh = start();
  assert.doesNotMatch(fresh.output, /fixture-user|fixture-token/);
  assert.equal(fresh.status, 0, fresh.output);
  assert.deepEqual(fresh.downloads, [archiveUrl]);
  assert.equal(fresh.directory, target);

  for (const env of [{}, {FACTORIO_CLIENT_TAG:"2.1.28", OFFLINE:"true"}, {OFFLINE:"true"}, {FACTORIO_TOKEN:""}]) {
    const cached = start(env);
    assert.doesNotMatch(cached.output, /fixture-user|fixture-token/);
    assert.equal(cached.status, 0, cached.output);
    assert.deepEqual(cached.downloads, []);
    assert.equal(cached.directory, target);
    if (env.OFFLINE && !env.FACTORIO_CLIENT_TAG) assert.match(cached.output, /Keeping cached clients/);
  }
});

test("the track supplies the client version unless the host has its own selector", {skip}, t => {
  const {start} = fixture(t);
  const track = start({FACTORIO_VERSION:"2.1.28", OFFLINE:"true"});
  assert.doesNotMatch(track.output, /fixture-user|fixture-token/);
  assert.equal(track.status, 0, track.output);
  assert.deepEqual(track.downloads, [archiveUrl]);
  const pinned = start({FACTORIO_VERSION:"latest", FACTORIO_CLIENT_TAG:"2.1.28", OFFLINE:"true"});
  assert.doesNotMatch(pinned.output, /fixture-user|fixture-token/);
  assert.equal(pinned.status, 0, pinned.output);
  assert.deepEqual(pinned.downloads, []);
  assert.doesNotMatch(pinned.output, /Keeping cached clients/);
});

test("a previous direct client survives a stable refresh and stays available to pinned games", {skip}, t => {
  const {cache, install, index, start} = fixture(t);
  install(cache,"2.1.25");
  for (const [env, directory, downloads] of [
    [{FACTORIO_USERNAME:""}, cache, []], [{}, index, [archiveUrl]],
    [{}, index, []], [{FACTORIO_CLIENT_TAG:"2.1.25"}, index, []],
  ]) {
    const result = start(env);
    assert.doesNotMatch(result.output, /fixture-user|fixture-token/);
    assert.equal(result.status, 0, result.output);
    assert.equal(result.directory, directory);
    assert.deepEqual(result.downloads, downloads);
    if (directory === index) {
      for (const v of ["2.1.25","2.1.28"]) {
        assert.equal(fs.readFileSync(path.join(index,v,"bin/x64/factorio"),"utf8"),v);
      }
    }
  }
});

test("a wrong release is never published, a subsequent retry succeeds", {skip}, t => {
  const {cache, install, fresh, start} = fixture(t);
  install(cache,"2.1.25");
  install(fresh,"2.1.29");
  const refused = start();
  assert.doesNotMatch(refused.output, /fixture-user|fixture-token/);
  assert.equal(refused.status, 1, refused.output);
  assert.deepEqual(refused.downloads, [archiveUrl]);
  assert.match(refused.output, /does not contain the requested Factorio/);
  assert.equal(fs.readFileSync(path.join(cache,"bin/x64/factorio"),"utf8"),"2.1.25");
  assert.ok(!fs.existsSync(path.join(cache,"versions/expansion/2.1.28/bin")));
  install(fresh,"2.1.28");
  const retry = start();
  assert.doesNotMatch(retry.output, /fixture-user|fixture-token/);
  assert.equal(retry.status, 0, retry.output);
  assert.deepEqual(retry.downloads, [archiveUrl]);
  assert.equal(fs.readFileSync(path.join(cache,"versions/expansion/2.1.28/bin/x64/factorio"),"utf8"),"2.1.28");
});

test("a cached base game does not satisfy a request for Space Age", {skip}, t => {
  const {cache, install, start} = fixture(t);
  install(cache,"2.1.28");
  fs.unlinkSync(path.join(cache,"data/space-age/info.json"));
  for (const downloads of [[archiveUrl], []]) {
    const result = start();
    assert.doesNotMatch(result.output, /fixture-user|fixture-token/);
    assert.equal(result.status, 0, result.output);
    assert.deepEqual(result.downloads, downloads);
    assert.equal(result.directory, path.join(cache, "versions/expansion/2.1.28"));
  }
});

test("an unresolved release cannot start a fresh download", {skip}, t => {
  const {start} = fixture(t);
  for (const [env, reason] of [
    [{OFFLINE:"true"}, /no client is cached/],
    [{FACTORIO_CLIENT_TAG:"../invalid"}, /FACTORIO_CLIENT_TAG must be/],
  ]) {
    const result = start(env);
    assert.doesNotMatch(result.output, /fixture-user|fixture-token/);
    assert.equal(result.status, 1, result.output);
    assert.match(result.output, reason);
    assert.deepEqual(result.downloads, []);
  }
});
