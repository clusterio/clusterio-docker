const {test} = require("node:test");
const assert = require("node:assert/strict");
const {execFileSync, spawnSync} = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const script = path.resolve(__dirname, "../.github/scripts/wait-for-log.sh").replaceAll("\\", "/");
// On Windows, run Git Bash directly so the deadlock guard targets Bash, not a launcher.
const bash = process.platform === "win32"
  ? path.resolve(execFileSync("git", ["--exec-path"], {encoding: "utf8"}).trim(), "../../../usr/bin/bash.exe")
  : "bash";

function run(t, producer, {seconds = 30, game = "", since = ""} = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "wait-for-log-"));
  t.after(() => fs.rmSync(dir, {recursive: true, force: true}));
  fs.writeFileSync(path.join(dir, "docker"), `#!/bin/bash
printf '%s\\n' "$@" > args
${producer}
`, {mode: 0o755});
  const bin = process.platform === "win32" ? path.dirname(bash) : "/usr/bin:/bin";
  const result = spawnSync(bash, [script, String(seconds), "host", "[cluster-log]", game, since], {
    env: {...process.env, PATH: dir + path.delimiter + bin},
    cwd: dir, encoding: "utf8", timeout: 5000, killSignal: "SIGKILL",
  });
  if (result.error) throw result.error;
  const args = fs.readFileSync(path.join(dir, "args"), "utf8").trim().split("\n");
  return {status: result.status, stderr: result.stderr, args};
}

test("a match releases a TERM-resistant writer with more than a pipe of replay left", t => {
  const result = run(t, `
    trap '' TERM
    echo '[cluster-log] ready'
    printf '%1048576s' x
  `);
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(result.args, ["logs", "--follow", "host"]);
});

test("end of stream before a literal match fails immediately", t => {
  const result = run(t, "echo 'cluster-log without brackets'");
  assert.equal(result.status, 1);
  assert.match(result.stderr, /Did not see '\[cluster-log\]' in host logs/);
});

test("the deadline stops a follower whose stream stays open", t => {
  const start = performance.now();
  const result = run(t, "exec tail -f /dev/null", {seconds: 1});
  assert.equal(result.status, 1);
  assert.match(result.stderr, /Did not see '\[cluster-log\]' in host logs/);
  assert.ok(performance.now() - start >= 1000, "the follower ended before the one-second deadline");
});

test("only the requested instance can satisfy the match, including on stderr", t => {
  const other = `echo '[cluster-log] {"instance_name":"Game2"}'`;
  const wrong = run(t, other, {game: "Game"});
  assert.equal(wrong.status, 1);
  assert.match(wrong.stderr, /in host logs for Game/);

  const since = "2027-01-02T01:00:00Z";
  const right = run(t, `${other}
    echo '[cluster-log] {"instance_name":"Game"}' >&2`, {game: "Game", since});
  assert.equal(right.status, 0, right.stderr);
  assert.deepEqual(right.args, ["logs", "--follow", "--since", since, "host"]);
});
