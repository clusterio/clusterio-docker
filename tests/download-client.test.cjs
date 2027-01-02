// scripts/download-client.sh against a local HTTP server that answers like factorio.com can:
// what is resumed, what is retried and after how long, and what stops the download. Then what
// is left when the archive is unpacked, damaged, or the host is stopped halfway.
// `sleep` is replaced by a function that records the seconds, so no test waits.
const {test} = require("node:test");
const assert = require("node:assert/strict");
const {execFileSync, spawn, spawnSync} = require("node:child_process");
const {once} = require("node:events");
const fs = require("node:fs");
const http = require("node:http");
const os = require("node:os");
const path = require("node:path");

const script = path.join(__dirname, "../scripts/download-client.sh");
const archive = Buffer.from(Array.from({length: 1000}, (_, i) => i % 251));
const skip = process.platform === "win32" && "the script runs in the Linux image";

const status = (code, headers = {}) => (request, response) => { response.writeHead(code, headers).end("body"); };
const loginPage = status(200, {"Content-Type": "text/html; charset=utf-8"});

// Serves the archive from the requested byte; `length` cuts the connection after that many bytes.
const send = length => (request, response) => {
  const match = /^bytes=(\d+)-$/.exec(request.headers.range || "");
  const start = match ? Number(match[1]) : 0;
  if (start >= archive.length) {
    response.writeHead(416, {"Content-Range": `bytes */${archive.length}`}).end();
    return;
  }
  response.writeHead(match ? 206 : 200, {
    "Content-Length": archive.length - start,
    "Content-Range": `bytes ${start}-${archive.length - 1}/${archive.length}`,
  });
  if (length === undefined) { response.end(archive.subarray(start)); return; }
  // FIN follows the short body, so curl sees every byte before the premature EOF.
  response.write(archive.subarray(start, start + length), () => response.socket?.end());
};
const ignoresRange = (request, response) => { response.writeHead(200, {"Content-Length": archive.length}).end(archive); };

// Runs the download. The last answer repeats. `partial` is what an earlier run left behind.
async function download(t, answers, {partial, stopDuringWait = false} = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "download-client-"));
  t.after(() => fs.rmSync(dir, {recursive: true, force: true}));
  const ranges = [];
  const server = http.createServer((request, response) => {
    ranges.push(request.headers.range);
    answers[Math.min(ranges.length, answers.length) - 1](request, response);
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening", {signal: t.signal});
  t.after(() => { server.close(); server.closeAllConnections(); });
  const file = path.join(dir, "archive");
  if (partial) fs.writeFileSync(file, partial);
  // In the background job $$ still names the parent Bash. Signal it on entry,
  // then block on the original stdin (the download itself reads a here-string).
  const child = spawn("bash", ["-c", `set -eo pipefail
source "$1"
exec 3<&0
sleep() {
  echo "$1" >> "$SLEEPS"
  if [[ "$STOP_DURING_WAIT" = yes ]]; then
    kill -TERM "$$"
    read -r _ <&3
  fi
}
date() {
  if [[ "$1" = +%s ]]; then echo 1767225600; else command date "$@"; fi
}
download_client_archive "$2" <<< "url = \\"$URL\\""
echo "download returned"`, "bash", script, file], {
    timeout: 15000, killSignal: "SIGKILL",
    env: {
      ...process.env, STOP_DURING_WAIT: stopDuringWait ? "yes" : "no",
      SLEEPS: path.join(dir, "sleeps"),
      URL: `http://127.0.0.1:${server.address().port}/client?username=someone&token=secret-token`,
    },
  });
  let output = "";
  for (const stream of [child.stdout, child.stderr]) {
    stream.on("data", data => { output += data; });
  }
  child.once("exit", () => child.stdin.destroy()); // Release the reader even if the trap failed.
  const [code] = await once(child, "close", {signal: t.signal});
  const read = name => (fs.existsSync(path.join(dir, name)) ? fs.readFileSync(path.join(dir, name)) : null);
  const sleeps = String(read("sleeps") || "").split("\n").filter(Boolean).map(Number);
  return {code, output, ranges, sleeps, file: read("archive"), done: output.includes("download returned")};
}

test("downloads the archive with one request", {skip}, async t => {
  const result = await download(t, [send()]);
  assert.doesNotMatch(result.output, /secret-token|someone/);
  assert.equal(result.code, 0);
  assert.deepEqual(result.ranges, [undefined]);
  assert.ok(result.done);
  assert.deepEqual(result.file, archive);
  assert.deepEqual(result.sleeps, []);
});

test("follows a redirect", {skip}, async t => {
  const result = await download(t, [status(302, {Location: "/archive"}), send()]);
  assert.doesNotMatch(result.output, /secret-token|someone/);
  assert.ok(result.done);
  assert.deepEqual(result.file, archive);
});

test("resumes a dropped connection after 5 seconds", {skip}, async t => {
  const result = await download(t, [send(400), send(300), send()]);
  assert.doesNotMatch(result.output, /secret-token|someone/);
  assert.ok(result.done);
  assert.deepEqual(result.file, archive);
  assert.deepEqual(result.ranges, [undefined, "bytes=400-", "bytes=700-"]);
  assert.deepEqual(result.sleeps, [5, 5]);
});

test("starts over when the server cannot resume", {skip}, async t => {
  const result = await download(t, [ignoresRange], {partial: "partial"});
  assert.doesNotMatch(result.output, /secret-token|someone/);
  assert.ok(result.done);
  assert.deepEqual(result.file, archive);
  assert.deepEqual(result.ranges, ["bytes=7-", undefined]);
});

test("uses an archive that was completed before the container stopped", {skip}, async t => {
  const result = await download(t, [send()], {partial: archive});
  assert.doesNotMatch(result.output, /secret-token|someone/);
  assert.ok(result.done);
  assert.deepEqual(result.file, archive);
  assert.equal(result.ranges.length, 1);
  assert.deepEqual(result.sleeps, []);
});

test("discards a partial archive that does not fit", {skip}, async t => {
  for (const first of [send(), status(416)]) {
    const result = await download(t, [first, send()], {partial: Buffer.alloc(1500)});
    assert.doesNotMatch(result.output, /secret-token|someone/);
    assert.ok(result.done);
    assert.deepEqual(result.file, archive);
    assert.deepEqual(result.sleeps, [5]);
  }
});

test("retries server errors after 30 seconds and gives up after 30 attempts", {skip}, async t => {
  const recovered = await download(t, [status(503), status(500), send()]);
  assert.doesNotMatch(recovered.output, /secret-token|someone/);
  assert.ok(recovered.done);
  assert.deepEqual(recovered.sleeps, [30, 30]);

  const failed = await download(t, [status(503)]);
  assert.doesNotMatch(failed.output, /secret-token|someone/);
  assert.equal(failed.code, 1);
  assert.equal(failed.ranges.length, 30);
  assert.match(failed.output, /ERROR: game client download failed after 30 attempts \(last: HTTP 503\)/);
});

test("429 retries outlast the attempt budget, cap at an hour and reset after a dropped transfer", {skip}, async t => {
  const result = await download(t, [...Array(31).fill(status(429)), send(400), status(429), send()]);
  assert.doesNotMatch(result.output, /secret-token|someone/);
  assert.ok(result.done);
  assert.deepEqual(result.file, archive);
  assert.deepEqual(result.sleeps, [300, 600, 1200, 2400, ...Array(27).fill(3600), 5, 300]);
  assert.match(result.output, /limiting downloads from this address \(HTTP 429\)\. Trying again in 5 minute/);
});

test("waits as long as Retry-After asks, from a minute up to a day", {skip}, async t => {
  // The shell clock is fixed at 2026-01-01 00:00 UTC. GNU date still parses headers.
  const result = await download(t, [
    ...["900", "0", "0120", "99999999", "99999999999999999999", "nonsense", "Thu, 01 Jan 2026 00:00:00 GMT"]
      .map(value => status(429, {"Retry-After": value})),
    status(429, {"Retry-After": "Thu, 01 Jan 2026 00:10:00 GMT"}),
    send(),
  ]);
  assert.doesNotMatch(result.output, /secret-token|someone/);
  assert.ok(result.done);
  // Too long to be a number of seconds or not a date: the 5th and 6th wait without the header
  assert.deepEqual(result.sleeps, [900, 60, 120, 86400, 3600, 3600, 60, 600]);
});

test("keeps the partial archive while waiting for the limit", {skip}, async t => {
  const result = await download(t, [send(400), status(429), send()]);
  assert.doesNotMatch(result.output, /secret-token|someone/);
  assert.ok(result.done);
  assert.deepEqual(result.ranges, [undefined, "bytes=400-", "bytes=400-"]);
  assert.deepEqual(result.file, archive);
});

test("a refused request is sent once, and the container waits an hour before it exits", {skip}, async t => {
  for (const [answer, message] of [
    [status(401), /HTTP 401\. Check FACTORIO_USERNAME and FACTORIO_TOKEN/],
    [status(403), /HTTP 403\. Check FACTORIO_USERNAME and FACTORIO_TOKEN/],
    [status(404), /HTTP 404\. Check FACTORIO_CLIENT_BUILD and FACTORIO_CLIENT_TAG/],
    [loginPage, /a web page instead of the archive\. Check FACTORIO_USERNAME and FACTORIO_TOKEN/],
  ]) {
    const result = await download(t, [answer]);
    assert.doesNotMatch(result.output, /secret-token|someone/);
    assert.equal(result.code, 1);
    assert.ok(!result.done);
    assert.equal(result.ranges.length, 1);
    assert.deepEqual(result.sleeps, [3600]);
    assert.match(result.output, message);
    assert.equal(result.file, null, "leaves no web page behind as an archive");
  }
});

test("a login page does not discard a partial archive", {skip}, async t => {
  const result = await download(t, [loginPage], {partial: "partial"});
  assert.doesNotMatch(result.output, /secret-token|someone/);
  assert.equal(result.code, 1);
  assert.equal(result.ranges.length, 1);
  assert.equal(String(result.file), "partial");
});

test("SIGTERM interrupts the active rate-limit and refusal waits", {skip}, async t => {
  for (const [answer, seconds, message] of [[status(429), 300, /HTTP 429/], [status(403), 3600, /exits in 1 hour/]]) {
    const result = await download(t, [answer], {stopDuringWait: true});
    assert.doesNotMatch(result.output, /secret-token|someone/);
    assert.match(result.output, message);
    assert.deepEqual(result.sleeps, [seconds]);
    assert.equal(result.code, 143);
    assert.match(result.output, /Stopped before the host started/);
    assert.equal(result.ranges.length, 1);
  }
});

// Unpacks a client archive into `dir`/client. `tamper` changes the archive, `before` the target.
function install(t, {before = {}, tamper, setup = ""} = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "install-client-"));
  t.after(() => fs.rmSync(dir, {recursive: true, force: true}));
  const write = (root, files) => {
    for (const [name, text] of Object.entries(files)) {
      fs.mkdirSync(path.dirname(path.join(root, name)), {recursive: true});
      fs.writeFileSync(path.join(root, name), text);
    }
  };
  write(path.join(dir, "factorio"), {"bin/x64/factorio": "new", "data/base/info.json": "new", "config-path.cfg": "new"});
  const file = path.join(dir, "archive");
  execFileSync("tar", ["-cJf", file, "-C", dir, "factorio"]);
  if (tamper) fs.writeFileSync(file, tamper(fs.readFileSync(file)));
  const target = path.join(dir, "client");
  write(target, before);
  const result = spawnSync("bash", ["-c", `set -eo pipefail
source "$1"
sleep() { echo "$1" >> "$SLEEPS"; }
${setup}
install_client_archive "$2" "$3" "$(id -u):$(id -g)"
echo "install returned"`, "bash", script, file, target], {encoding: "utf8", env: {...process.env, SLEEPS: path.join(dir, "sleeps")}});
  const read = name => (fs.existsSync(path.join(dir, name)) ? fs.readFileSync(path.join(dir, name), "utf8") : null);
  return {
    code: result.status, output: result.stdout + result.stderr, sleeps: read("sleeps"), archive: fs.existsSync(file),
    binary: read("client/bin/x64/factorio"), data: read("client/data/base/info.json"),
    files: fs.existsSync(target) ? fs.readdirSync(target).sort() : [], read,
  };
}

test("unpacks the client over what a stopped host left, and keeps other files", {skip}, t => {
  const result = install(t, {before: {
    ".unpacking/bin/x64/factorio": "half", "data/base/info.json": "old", "data/stale": "old", "saves/a.zip": "save",
  }});
  assert.equal(result.code, 0, result.output);
  assert.deepEqual(result.files, ["bin", "config-path.cfg", "data", "saves"]);
  assert.equal(result.binary, "new");
  assert.equal(result.data, "new");
  assert.equal(result.read("client/data/stale"), null);
  assert.equal(result.archive, false);
});

test("stops after extraction, at chown or before publishing bin leave no installed client", {skip}, t => {
  for (const [stage, setup] of [
    ["extracted", 'tar() { command tar "$@" || return; echo extracted >&2; kill -TERM "$$"; }'],
    ["chown", 'chown() { echo chown >&2; kill -KILL "$$"; }'],
    ["publish", 'mv() { case "$1" in */bin) echo publish >&2; kill -KILL "$$";; *) command mv "$@";; esac; }'],
  ]) {
    const result = install(t, {setup});
    assert.match(result.output, new RegExp("^" + stage + "$", "m"));
    assert.notEqual(result.code, 0);
    if (stage === "extracted") {
      assert.equal(result.code, 143);
      assert.match(result.output, /Stopped before the host started/);
    }
    assert.doesNotMatch(result.output, /install returned/);
    assert.equal(result.binary, null, setup);
    assert.ok(result.archive, "the archive is kept for the next start");
  }
});

test("a damaged archive is removed, and the container waits an hour before it exits", {skip}, t => {
  const result = install(t, {tamper: data => { data[data.length >> 1] ^= 0xff; return data; }});
  assert.equal(result.code, 1);
  assert.match(result.output, /ERROR: the game client archive is damaged and was removed/);
  assert.equal(result.archive, false);
  assert.deepEqual(result.files, []);
  assert.equal(result.sleeps, "3600\n");
});

test("an intact archive that cannot be unpacked is kept", {skip}, t => {
  const result = install(t, {setup: "tar() { return 2; }"});
  assert.equal(result.code, 1);
  assert.match(result.output, /ERROR: .*could not be unpacked .* check the free disk space/);
  assert.ok(result.archive);
  assert.deepEqual(result.files, []);
  assert.equal(result.sleeps, "3600\n");
});
