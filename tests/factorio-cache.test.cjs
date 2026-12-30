// tools/factorio-cache/server.cjs against a local HTTP server standing in for factorio.com:
// what is asked of factorio.com, what is kept, and what a client gets. No network is used.
const {test} = require("node:test");
const assert = require("node:assert/strict");
const {once} = require("node:events");
const fs = require("node:fs");
const http = require("node:http");
const os = require("node:os");
const path = require("node:path");
const {createCache} = require("../tools/factorio-cache/server.cjs");

const archive = Buffer.from(Array.from({length: 300000}, (_, i) => i % 251));
const LOGIN = "?username=someone&token=secret-token";
const headless = "/get-download/2.1.25/headless/linux64";
const releases = {stable: {headless: "2.1.25", expansion: "2.1.25"}, experimental: {headless: "2.1.28"}};

// Answers like the real site: a redirect to a signed address on another host, which sends the file.
// `download`, `file` and `versions` may answer a request themselves; they get how many there were.
async function setup(t, {download, file, versions} = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "factorio-cache-"));
  const asked = [];
  const logs = [];
  const count = prefix => asked.filter(url => url.startsWith(prefix)).length;
  const upstream = http.createServer((request, response) => {
    asked.push(request.url);
    const url = new URL(request.url, "http://upstream");
    if (url.pathname === "/api/latest-releases") {
      if (versions) versions(response, count("/api/"));
      else response.end(JSON.stringify(releases));
    } else if (url.pathname.startsWith("/get-download/")) {
      if (download && download(request, response, count("/get-download/"))) return;
      response.writeHead(302, {Location: `https://dl.factorio.com/releases/file.tar.xz?signed=${asked.length}`}).end();
    } else if (url.pathname === "/releases/file.tar.xz") {
      if (file && file(request, response, count("/releases/"))) return;
      sendArchive(request, response);
    } else if (url.pathname === "/login") {
      response.writeHead(200, {"Content-Type": "text/html; charset=utf-8"}).end("<html>log in</html>");
    } else {
      response.writeHead(404).end("no such page");
    }
  });
  const listen = async server => {
    server.listen(0, "127.0.0.1");
    await once(server, "listening");
    t.after(() => { server.closeAllConnections(); server.close(); });
    return `http://127.0.0.1:${server.address().port}`;
  };
  const origin = await listen(upstream);
  const start = async () => listen(http.createServer(createCache({
    dir, resumeDelay: 1, log: line => logs.push(line),
    rewrite: url => new URL(url.pathname + url.search, origin),
  })));
  t.after(() => fs.rmSync(dir, {recursive: true, force: true}));
  return {dir, asked, logs, start, base: await start(), count};
}

function sendArchive(request, response, {cut} = {}) {
  const match = /^bytes=(\d+)-$/.exec(request.headers.range || "");
  const start = match ? Number(match[1]) : 0;
  response.writeHead(match ? 206 : 200, {
    "Content-Type": "application/octet-stream",
    "Content-Length": archive.length - start,
    ...match ? {"Content-Range": `bytes ${start}-${archive.length - 1}/${archive.length}`} : {},
  });
  if (cut === undefined) response.end(archive.subarray(start));
  else response.write(archive.subarray(start, start + cut), () => setTimeout(() => response.destroy(), 20));
  return true;
}

const body = async response => Buffer.from(await response.arrayBuffer());
// A client can have the whole file a moment before the cache has stored it.
async function stored(dir) {
  for (let i = 0; i < 200; i++) {
    const files = fs.readdirSync(dir).sort();
    if (files.length && !files.some(name => name.endsWith(".part"))) return files;
    await new Promise(resolve => setTimeout(resolve, 10));
  }
  return fs.readdirSync(dir);
}
const get = async (url, options) => { const response = await fetch(url, options); return {response, data: await body(response)}; };

test("ten requests at once ask factorio.com once, and later ones not at all", async t => {
  const {base, asked, dir, start} = await setup(t);
  const results = await Promise.all(Array.from({length: 10}, () => get(base + headless)));
  for (const {response, data} of results) {
    assert.equal(response.status, 200);
    assert.ok(data.equals(archive));
  }
  assert.equal(asked.length, 2, "one request and the redirect it was sent to");
  assert.deepEqual(await stored(dir), ["2.1.25_headless_linux64"]);
  assert.ok((await get(base + headless)).data.equals(archive));
  assert.ok((await get(await start() + headless)).data.equals(archive), "also after a restart");
  assert.equal(asked.length, 2);
});

test("answers while the file is still arriving", async t => {
  let release;
  const {base} = await setup(t, {file: (request, response) => {
    response.writeHead(200, {"Content-Length": archive.length});
    response.write(archive.subarray(0, 1000));
    release = () => response.end(archive.subarray(1000));
    return true;
  }});
  const response = await fetch(base + headless);
  const reader = response.body.getReader();
  const first = await reader.read();
  assert.ok(first.value.length > 0 && first.value.length <= 1000);
  release();
  let size = first.value.length;
  for (let part; !(part = await reader.read()).done;) size += part.value.length;
  assert.equal(size, archive.length);
});

test("the login is passed on, but not kept or logged", async t => {
  const {base, asked, logs, dir} = await setup(t);
  const client = "/get-download/2.1.25/expansion/linux64";
  assert.ok((await get(base + client + LOGIN)).data.equals(archive));
  await stored(dir);
  assert.equal(asked[0], client + LOGIN);
  assert.ok((await get(`${base + client}?username=other&token=other`)).data.equals(archive));
  assert.equal(asked.length, 2, "another login does not download it again");
  const status = (await get(`${base}/__cache/status`)).data.toString();
  assert.doesNotMatch([...logs, ...fs.readdirSync(dir), status].join("\n"), /secret-token|someone/);
});

test("a wrong login is not held against another client", async t => {
  const client = "/get-download/2.1.25/expansion/linux64";
  for (const page of [false, true]) {
    const arrived = Promise.withResolvers();
    const {base, asked} = await setup(t, {download: (request, response) => {
      if (!request.url.includes("wrong")) return false;
      arrived.resolve();
      setTimeout(() => response.writeHead(page ? 302 : 403, page ? {Location: "/login"} : {}).end(), 100);
      return true;
    }});
    const wrong = [get(`${base + client}?token=wrong`), get(`${base + client}?token=wrong`)];
    await arrived.promise;
    const right = await Promise.all([1, 2].map(() => get(base + client + LOGIN)));
    for (const {response, data} of right) { assert.equal(response.status, 200); assert.ok(data.equals(archive)); }
    for (const {response} of await Promise.all(wrong)) assert.equal(response.status, page ? 200 : 403);
    assert.equal(asked.filter(url => url.startsWith(client)).length, 2, "one request for each login");
  }
});

test("clients that wait together share a 429, whatever their login", async t => {
  const {base, asked} = await setup(t, {download: (request, response) => {
    setTimeout(() => response.writeHead(429).end(), 50);
    return true;
  }});
  const results = await Promise.all(["?token=a", "?token=b", "?token=c"].map(login => get(base + headless + login)));
  assert.deepEqual(results.map(({response}) => response.status), [429, 429, 429]);
  assert.equal(asked.length, 1);
});

test("a refused version list is passed on", async t => {
  const {base, count} = await setup(t, {versions: (response, asked) => {
    if (asked <= 2) response.writeHead(429, {"Retry-After": "900"}).end("slow down");
    else response.end(JSON.stringify(releases));
  }});
  for (const url of ["/get-download/stable/headless/linux64", "/api/latest-releases"]) {
    const {response, data} = await get(base + url);
    assert.equal(response.status, 429);
    assert.equal(response.headers.get("retry-after"), "900");
    assert.equal(data.toString(), "slow down");
  }
  assert.equal(count("/get-download/"), 0);
  assert.ok((await get(`${base}/get-download/stable/headless/linux64`)).data.equals(archive));
});

test("a refusal is passed on and not kept", async t => {
  for (const [status, headers] of [[429, {"Retry-After": "900"}], [403, {}], [404, {}], [500, {}]]) {
    const {base, asked, dir} = await setup(t, {download: (request, response, count) => {
      if (count > 1) return false;
      response.writeHead(status, headers).end("refused");
      return true;
    }});
    const {response, data} = await get(base + headless);
    assert.equal(response.status, status);
    assert.equal(response.headers.get("retry-after"), headers["Retry-After"] ?? null);
    assert.equal(data.toString(), "refused");
    assert.deepEqual(fs.readdirSync(dir), []);
    assert.equal(asked.length, 1, "refused once, asked once");
    assert.ok((await get(base + headless)).data.equals(archive), "the next request asks again");
  }
});

test("a login page is passed on as a page and not kept as an archive", async t => {
  const {base, dir} = await setup(t, {download: (request, response) => {
    response.writeHead(302, {Location: "/login"}).end();
    return true;
  }});
  const {response} = await get(base + headless);
  assert.equal(response.status, 200);
  assert.match(response.headers.get("content-type"), /^text\/html/);
  assert.deepEqual(fs.readdirSync(dir), []);
});

test("a dropped connection to factorio.com is resumed", async t => {
  const {base, dir} = await setup(t, {file: (request, response, count) => count <= 2 && sendArchive(request, response, {cut: 50000})});
  const {data} = await get(base + headless);
  assert.ok(data.equals(archive));
  await stored(dir);
  assert.ok(fs.readFileSync(path.join(dir, "2.1.25_headless_linux64")).equals(archive));
});

test("a connection that stays down for a while does not lose what arrived", async t => {
  const {base, asked, logs} = await setup(t, {
    file: (request, response, count) => count === 1 && sendArchive(request, response, {cut: 50000}),
    download: (request, response, count) => {
      if (count === 2 || count === 3) { request.socket.destroy(); return true; }
      if (count === 4) { response.writeHead(503).end(); return true; }
      return false;
    },
  });
  const {data} = await get(base + headless);
  assert.ok(data.equals(archive));
  assert.equal(asked.filter(url => url.startsWith("/get-download/")).length, 5);
  assert.equal(logs.filter(line => line.includes("at 50000 of 300000 bytes, resuming")).length, 4);
});

test("a finished file is on disk before it gets its name", async t => {
  const {base, dir} = await setup(t);
  const open = fs.promises.open;
  const synced = [];
  t.mock.method(fs.promises, "open", async (...args) => {
    const file = await open(...args);
    const sync = file.sync.bind(file);
    file.sync = async () => { synced.push(fs.readdirSync(dir)); await sync(); };
    return file;
  });
  await get(base + headless);
  assert.deepEqual(synced, [["2.1.25_headless_linux64.part"]]);
});

test("an incomplete file is never kept", async t => {
  const {base, dir, count} = await setup(t, {file: (request, response) => sendArchive(request, response, {cut: 100})});
  await assert.rejects(get(base + headless));
  assert.equal(count("/releases/"), 6, "the first try and five resumes");
  assert.deepEqual(fs.readdirSync(dir), []);
});

test("a file that changed between two parts is not kept", async t => {
  const {base, dir} = await setup(t, {file: (request, response, count) => {
    if (count === 1) return sendArchive(request, response, {cut: 100});
    response.writeHead(206, {"Content-Range": "bytes 100-199999/200000", "Content-Length": 199900}).end();
    return true;
  }});
  await assert.rejects(get(base + headless));
  assert.deepEqual(fs.readdirSync(dir), []);
});

test("what a stopped cache left behind is removed", async t => {
  const {dir, start, count} = await setup(t);
  fs.writeFileSync(path.join(dir, "2.1.25_headless_linux64.part"), "half");
  const base = await start();
  assert.deepEqual(fs.readdirSync(dir), []);
  assert.ok((await get(base + headless)).data.equals(archive));
  assert.equal(count("/get-download/"), 1);
});

test("stable and latest are looked up in the version list, once", async t => {
  const {base, dir, count} = await setup(t);
  for (const version of ["stable", "2.1.25", "stable", "latest", "experimental"]) {
    assert.ok((await get(`${base}/get-download/${version}/headless/linux64`)).data.equals(archive));
  }
  assert.deepEqual(await stored(dir), ["2.1.25_headless_linux64", "2.1.28_headless_linux64"]);
  assert.equal(count("/api/"), 1);
  assert.equal(count("/get-download/"), 2);
  assert.deepEqual(JSON.parse((await get(`${base}/api/latest-releases`)).data), releases);
  assert.equal(count("/api/"), 1);
});

test("simultaneous requests share one look at the version list", async t => {
  const {base, count} = await setup(t, {versions: response => setTimeout(() => response.end(JSON.stringify(releases)), 50)});
  const results = await Promise.all([1, 2, 3].map(() => get(`${base}/get-download/stable/headless/linux64`)));
  for (const {data} of results) assert.ok(data.equals(archive));
  assert.equal(count("/api/"), 1);
});

test("an unknown version or path is passed on", async t => {
  const {base, asked} = await setup(t);
  const unknown = await fetch(`${base}/get-download/nonsense/headless/linux64`, {redirect: "manual"});
  assert.equal(unknown.status, 302);
  assert.equal((await fetch(`${base}/profile`)).status, 404);
  assert.deepEqual(asked.filter(url => !url.startsWith("/api/")), ["/get-download/nonsense/headless/linux64", "/profile"]);
  assert.equal((await fetch(base + headless, {method: "POST"})).status, 405);
});

test("a redirect away from factorio.com is not followed", async t => {
  const {base, asked} = await setup(t, {download: (request, response) => {
    response.writeHead(302, {Location: "https://example.com/file"}).end();
    return true;
  }});
  assert.equal((await fetch(base + headless)).status, 502);
  assert.equal(asked.length, 1);
});

test("sends the part a client asks for, as curl -C - does", async t => {
  const {base} = await setup(t);
  for (const phase of ["while downloading", "from the cache"]) {
    const {response, data} = await get(base + headless, {headers: {Range: "bytes=299000-"}});
    assert.equal(response.status, 206, phase);
    assert.equal(response.headers.get("content-range"), "bytes 299000-299999/300000");
    assert.ok(data.equals(archive.subarray(299000)));
  }
  assert.ok((await get(base + headless, {headers: {Range: "bytes=10-19"}})).data.equals(archive.subarray(10, 20)));
  const past = await fetch(base + headless, {headers: {Range: "bytes=300000-"}});
  assert.equal(past.status, 416);
  assert.equal(past.headers.get("content-range"), "bytes */300000");
  const head = await fetch(base + headless, {method: "HEAD"});
  assert.equal(head.headers.get("content-length"), "300000");
});

test("answers with a failure on request", async t => {
  const {base, asked} = await setup(t);
  const fail = query => fetch(`${base}/__cache/fail?${query}`, {method: "POST"});
  assert.equal((await fail("status=429&times=2&retry-after=60")).status, 200);
  for (const status of [429, 429, 200]) {
    const response = await fetch(base + headless);
    assert.equal(response.status, status);
    assert.equal(response.headers.get("retry-after"), status === 429 ? "60" : null);
    await body(response);
  }
  assert.equal(asked.length, 2, "factorio.com is not asked for a made-up failure");
  await fail("drop=1000");
  await assert.rejects(get(base + headless));
  assert.ok((await get(base + headless)).data.equals(archive));
  for (const query of ["", "status=200", "drop=0", "status=429&times=x"]) assert.equal((await fail(query)).status, 400, query);
  assert.equal((await get(base + headless)).response.status, 200);
});
