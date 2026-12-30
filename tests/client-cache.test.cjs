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
    const result = spawnSync("bash", ["-ec", 'source "$1"; printf %s "$FACTORIO_VERSION"', "bash", script], {
      encoding:"utf8", env:{PATH:process.env.PATH,CLUSTERIO_IMAGE_TAG:tag,FACTORIO_VERSION:version},
    });
    assert.equal(result.status, 0, result.stderr);
    return result.stdout;
  }
  const pin = selected("stable");
  assert.match(pin, /^\d+\.\d+\.\d+$/);
  assert.equal(selected("latest"),pin);
  assert.equal(selected("2.1.2.r7"),pin);
  assert.equal(selected("main"),"latest");
  assert.equal(selected("edge"),"latest");
  assert.equal(selected("experimental"),"latest");
  assert.equal(selected("2.1.2.r8-exp.1"),"latest");
  assert.equal(selected(""),"stable");
  assert.equal(selected("experimental","stable"),"stable");
  assert.equal(selected("stable","2.1.25"),"2.1.25");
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
  function start(env = {}, fails = false) {
    const result = spawnSync("bash", ["-c", `set -eo pipefail
      source "$1"
      chown() { :; }
      curl() {
        if [ "$1" = -fL ]; then
          read -r config
          [[ "$config" = *"/get-download/2.1.28/expansion/linux64?"* ]] || return 2
          echo download >&2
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
      env:{PATH:process.env.PATH, TMPDIR:root, FACTORIO_USERNAME:"fixture-user", FACTORIO_TOKEN:"fixture-token", ...env},
    });
    const output = result.stdout + result.stderr;
    assert.doesNotMatch(output, /fixture-user|fixture-token/);
    assert.equal(result.status, fails ? 1 : 0, output);
    return output;
  }
  return {cache, index, install, fresh, start};
}

test("fresh client downloads stable once and a pin works offline", {skip}, t => {
  const {start, cache} = fixture(t);
  const target = path.join(cache, "versions/expansion/2.1.28");
  assert.match(start(), /download\n/);
  assert.ok(start().includes("directory="+target));
  assert.doesNotMatch(start(), /download\n/);
  assert.ok(start({FACTORIO_CLIENT_TAG:"2.1.28", OFFLINE:"true"}).includes("directory="+target));
  assert.match(start({OFFLINE:"true"}), /Keeping cached clients/);
  assert.ok(start({FACTORIO_TOKEN:""}).includes("directory="+target));
});

test("the track supplies the client version unless the host has its own selector", {skip}, t => {
  const {start} = fixture(t);
  assert.match(start({FACTORIO_VERSION:"2.1.28", OFFLINE:"true"}), /download\n/);
  assert.doesNotMatch(start({FACTORIO_VERSION:"latest", FACTORIO_CLIENT_TAG:"2.1.28", OFFLINE:"true"}), /download\n/);
});

test("a previous direct client survives a stable refresh and stays available to pinned games", {skip}, t => {
  const {cache, install, index, start} = fixture(t);
  install(cache,"2.1.25");
  assert.ok(start({FACTORIO_USERNAME:""}).includes("directory="+cache));
  assert.ok(start().includes("directory="+index));
  for (const v of ["2.1.25","2.1.28"]) {
    assert.equal(fs.readFileSync(path.join(index,v,"bin/x64/factorio"),"utf8"),v);
  }
  assert.doesNotMatch(start(), /download\n/);
  assert.doesNotMatch(start({FACTORIO_CLIENT_TAG:"2.1.25"}), /download\n/);
});

test("a wrong release is never published, a subsequent retry succeeds", {skip}, t => {
  const {cache, install, fresh, start} = fixture(t);
  install(cache,"2.1.25");
  install(fresh,"2.1.29");
  assert.match(start({},true), /does not contain the requested Factorio/);
  assert.equal(fs.readFileSync(path.join(cache,"bin/x64/factorio"),"utf8"),"2.1.25");
  assert.ok(!fs.existsSync(path.join(cache,"versions/expansion/2.1.28/bin")));
  install(fresh,"2.1.28");
  assert.match(start(), /download\n/);
});

test("a cached base game does not satisfy a request for Space Age", {skip}, t => {
  const {cache, install, start} = fixture(t);
  install(cache,"2.1.28");
  fs.unlinkSync(path.join(cache,"data/space-age/info.json"));
  assert.match(start(), /download\n/);
  assert.doesNotMatch(start(), /download\n/);
});

test("an unresolved release cannot start a fresh download", {skip}, t => {
  const {start} = fixture(t);
  assert.match(start({OFFLINE:"true"},true), /no client is cached/);
  assert.match(start({FACTORIO_CLIENT_TAG:"../invalid"},true), /FACTORIO_CLIENT_TAG must be/);
});
