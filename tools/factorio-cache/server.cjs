// Local cache for Factorio downloads. Development only, see README.md in this folder.
//
// Answers for factorio.com and www.factorio.com on the Docker network `factorio-cache`. A file
// under /get-download/ is fetched once and kept; everything else is passed on. The username
// and token of a game client download are forwarded and are neither logged nor stored.
const {execFileSync} = require("node:child_process");
const {EventEmitter, once} = require("node:events");
const dns = require("node:dns");
const fs = require("node:fs");
const http = require("node:http");
const https = require("node:https");
const path = require("node:path");
const {pipeline} = require("node:stream/promises");
// Look up setTimeout at call time so node:test can replace it after this module loads.
const timers = require("node:timers/promises");
const tls = require("node:tls");

const DOWNLOAD = /^\/get-download\/([\w.-]+)\/([\w-]+)\/([\w-]+)$/;
const EXACT_VERSION = /^\d+\.\d+\.\d+$/;
const RELEASES_URL = "https://factorio.com/api/latest-releases";
const RELEASES_MAX_AGE = 10 * 60e3;
const RESUMES = 5;

// `lookup` resolves the real addresses, `rewrite` lets the tests send requests elsewhere.
function createCache({dir, lookup, rewrite = url => url, log = console.log, openFile = fs.promises.open}) {
  const active = new Map();
  let releases = null;
  let releasesLookup = null;
  let failure = null;

  fs.mkdirSync(dir, {recursive: true});
  for (const name of fs.readdirSync(dir)) {
    if (name.endsWith(".part")) fs.rmSync(path.join(dir, name));
  }

  // One request to factorio.com. Redirects are followed inside factorio.com only.
  async function ask(url, {method = "GET", headers = {}, follow = true} = {}) {
    for (let redirects = 0; redirects < 5; redirects++) {
      if (!/(^|\.)factorio\.com$/.test(url.hostname)) throw new Error(`redirected to ${url.hostname}`);
      const target = rewrite(url);
      const request = (target.protocol === "http:" ? http : https).request(target, {method, lookup, headers});
      request.on("error", () => {});   // Also emitted once an answer has begun; its reader reports it
      request.setTimeout(60e3, () => request.destroy(new Error("no answer for 60 seconds")));
      request.end();
      const [response] = await once(request, "response");
      if (!follow || response.statusCode < 300 || response.statusCode > 399 || !response.headers.location) {
        return response;
      }
      response.resume();
      url = new URL(response.headers.location, url);
    }
    throw new Error("too many redirects");
  }

  async function readBody(response, limit = 1e6) {
    const chunks = [];
    let size = 0;
    for await (const chunk of response) {
      size += chunk.length;
      if (size > limit) { response.destroy(); break; }
      chunks.push(chunk);
    }
    return Buffer.concat(chunks);
  }

  // The headers of a refusal that a client needs.
  function keep(response) {
    const headers = {};
    for (const name of ["content-type", "retry-after"]) {
      if (response.headers[name]) headers[name] = response.headers[name];
    }
    return headers;
  }

  async function latestReleases() {
    if (releases && Date.now() - releases.time < RELEASES_MAX_AGE) return releases.data;
    releasesLookup ??= fetchReleases().finally(() => { releasesLookup = null; });   // Shared by all who ask meanwhile
    return releasesLookup;
  }

  async function fetchReleases() {
    try {
      const response = await ask(new URL(RELEASES_URL));
      const body = await readBody(response);
      if (response.statusCode !== 200) {
        const refusal = new Error(`version list: HTTP ${response.statusCode}`);
        if (response.statusCode >= 400) refusal.answer = {status: response.statusCode, headers: keep(response), body};
        throw refusal;
      }
      releases = {time: Date.now(), data: JSON.parse(body)};
    } catch (error) {
      if (!releases) throw error;
      log(`version list not refreshed (${error.message}), using the previous one`);
    }
    return releases.data;
  }

  // "stable" and "latest" name a different version over time: files are kept by exact version.
  async function exactVersion(version, build) {
    if (EXACT_VERSION.test(version)) return version;
    const channel = {stable: "stable", latest: "experimental", experimental: "experimental"}[version];
    return channel && (await latestReleases())[channel]?.[build];
  }

  // Fetches one file. `started` resolves once the size is known and "progress" is emitted as it
  // is written, so requests are answered while it is still arriving.
  class Download extends EventEmitter {
    constructor(name, url) {
      super();
      this.setMaxListeners(0);
      this.name = name;
      this.login = url.search;
      this.part = path.join(dir, `${name}.part`);
      this.written = 0;
      this.size = null;
      this.users = 1;   // This download and everyone reading from it; the last one closes the file
      this.started = this.run(url);
      this.started.catch(() => {});
    }

    // Resolves to null when the file is on its way, or to the answer that is not the file.
    async run(url) {
      const response = await ask(url);
      const type = response.headers["content-type"] || "";
      const size = Number(response.headers["content-length"]);
      if (response.statusCode !== 200 || type.startsWith("text/html") || !(size > 0)) {
        // A 200 without a size cannot be checked for completeness, and is not an archive.
        const status = response.statusCode === 200 && !type.startsWith("text/html") ? 502 : response.statusCode;
        return {status, headers: keep(response), body: await readBody(response)};
      }
      this.size = size;
      this.file = await openFile(this.part, "w+");
      this.finished = this.save(url, response);
      this.finished.catch(() => {});
      return null;
    }

    async save(url, response) {
      try {
        for (let resumes = 0; ;) {
          let reason = "connection closed early";
          try {
            for await (const chunk of response) {
              for (let offset = 0; offset < chunk.length;) {
                const {bytesWritten} = await this.file.write(chunk, offset, chunk.length - offset, this.written + offset);
                offset += bytesWritten;
              }
              this.written += chunk.length;
              this.emit("progress");
            }
          } catch (error) {
            if (error.code === "ENOSPC") throw error;
            reason = error.message;
          }
          if (this.written === this.size) break;
          if (this.written > this.size) throw new Error("got more than the announced size");
          // The connection may stay down for a while: wait 2, 4, 8, 16 and 32 seconds.
          for (response = null; !response; resumes++) {
            if (resumes >= RESUMES) throw new Error(`${reason}, gave up after ${RESUMES} resumes`);
            log(`${this.name}: ${reason} at ${this.written} of ${this.size} bytes, resuming`);
            await timers.setTimeout(2000 * 2 ** resumes);
            try {
              response = await ask(url, {headers: {Range: `bytes=${this.written}-`}});
            } catch (error) {
              reason = error.message;
              continue;
            }
            if (response.headers["content-range"] === `bytes ${this.written}-${this.size - 1}/${this.size}`) continue;
            response.destroy();
            reason = `HTTP ${response.statusCode}`;
            if (response.statusCode < 500) throw new Error(`could not resume (${reason})`);
            response = null;
          }
        }
        // On disk before it gets its name, or a crash could leave a damaged file that is trusted.
        await this.file.sync();
        await fs.promises.rename(this.part, path.join(dir, this.name));
        log(`${this.name}: saved, ${this.size} bytes`);
      } catch (error) {
        log(`${this.name}: failed, ${error.message}`);
        await fs.promises.rm(this.part, {force: true});
        this.error = error;
        throw error;
      } finally {
        this.done = true;
        active.delete(this.name);
        this.emit("progress");
        await this.release();
      }
    }

    async release() {
      if (--this.users === 0) await this.file.close();
    }

    async *read(start, end) {
      try {
        const buffer = Buffer.alloc(1 << 18);
        for (let at = start; at < end;) {
          while (this.written <= at && !this.done) await once(this, "progress");
          if (this.error) throw this.error;
          const {bytesRead} = await this.file.read(buffer, 0, Math.min(buffer.length, Math.min(end, this.written) - at), at);
          at += bytesRead;
          yield Buffer.from(buffer.subarray(0, bytesRead));
        }
      } finally {
        await this.release();
      }
    }
  }

  // Sends `size` bytes of a file, or the part a Range header asks for.
  async function send(request, response, size, open) {
    let start = 0;
    let end = size;
    const headers = {"Content-Type": "application/octet-stream", "Accept-Ranges": "bytes"};
    const range = /^bytes=(\d+)-(\d*)$/.exec(request.headers.range || "");
    if (range) {
      start = Number(range[1]);
      if (range[2]) end = Math.min(size, Number(range[2]) + 1);
      if (start >= size || start >= end) {
        response.writeHead(416, {"Content-Range": `bytes */${size}`}).end();
        return;
      }
      headers["Content-Range"] = `bytes ${start}-${end - 1}/${size}`;
    }
    headers["Content-Length"] = end - start;
    response.writeHead(range ? 206 : 200, headers);
    if (request.method === "HEAD") { response.end(); return; }
    if (failure?.drop !== undefined && takeFailure()) end = Math.min(end, start + failure.drop);
    const complete = end - start === headers["Content-Length"];
    await pipeline(open(start, end), response, {end: complete});
    if (!complete) response.destroy();
  }

  // Failures for tests, set with POST /__cache/fail
  function takeFailure() {
    if (!failure?.times) return false;
    failure.times--;
    return true;
  }

  async function download(request, response, url, version, build, distro) {
    if (failure?.status && takeFailure()) {
      log(`${version} ${build} ${distro}: answered ${failure.status} as told to`);
      response.writeHead(failure.status, failure.retryAfter ? {"Retry-After": failure.retryAfter} : {}).end();
      return;
    }
    const exact = await exactVersion(version, build);
    if (!exact || !EXACT_VERSION.test(exact)) { await passOn(request, response, url); return; }
    const name = `${exact}_${build}_${distro}`;
    const file = path.join(dir, name);
    for (;;) {
      let job = active.get(name);
      if (!job && fs.existsSync(file)) {
        log(`${name}: from the cache`);
        await send(request, response, fs.statSync(file).size,
          (start, end) => fs.createReadStream(file, {start, end: end - 1}));
        return;
      }
      if (!job) {
        log(`${name}: asking factorio.com`);
        job = new Download(name, new URL(`/get-download/${exact}/${build}/${distro}${url.search}`, "https://www.factorio.com"));
        active.set(name, job);
      }
      let refused;
      try {
        refused = await job.started;
      } catch (error) {
        if (active.get(name) === job) active.delete(name);
        throw error;
      }
      if (!refused) {
        await send(request, response, job.size, (start, end) => { job.users++; return job.read(start, end); });
        return;
      }
      if (active.get(name) === job) {
        active.delete(name);
        log(`${name}: factorio.com answered HTTP ${refused.status}${refused.status === 200 ? " with a web page" : ""}, not kept`);
      }
      // Another client's login was refused, this client's may be right.
      if ([200, 401, 403].includes(refused.status) && job.login !== url.search) continue;
      response.writeHead(refused.status, refused.headers).end(refused.body);
      return;
    }
  }

  async function passOn(request, response, url) {
    const answer = await ask(url, {method: request.method, follow: false});
    const headers = {};
    for (const name of ["content-type", "content-length", "location", "retry-after"]) {
      if (answer.headers[name]) headers[name] = answer.headers[name];
    }
    response.writeHead(answer.statusCode, headers);
    await pipeline(answer, response);
  }

  async function handle(request, response) {
    const url = new URL(request.url, "https://www.factorio.com");
    if (url.pathname === "/__cache/status") {
      const files = fs.readdirSync(dir).filter(name => !name.endsWith(".part"))
        .map(name => ({name, bytes: fs.statSync(path.join(dir, name)).size}));
      const downloading = [...active.values()].map(({name, written, size}) => ({name, written, size}));
      response.writeHead(200, {"Content-Type": "application/json"})
        .end(`${JSON.stringify({files, downloading, failure: failure?.times ? failure : null}, null, 2)}\n`);
      return;
    }
    if (url.pathname === "/__cache/fail" && request.method === "POST") {
      const number = name => (url.searchParams.has(name) ? Number(url.searchParams.get(name)) : undefined);
      failure = {status: number("status"), drop: number("drop"), times: number("times") ?? 1,
        retryAfter: url.searchParams.get("retry-after") || undefined};
      const valid = Number.isInteger(failure.times) && failure.times >= 0
        && (failure.drop === undefined ? failure.status >= 400 && failure.status <= 599 : failure.drop > 0);
      if (!valid) failure = null;
      response.writeHead(valid ? 200 : 400).end(valid ? "ok\n" : "use status=400..599 or drop=<bytes>, and times=<count>\n");
      return;
    }
    if (request.method !== "GET" && request.method !== "HEAD") { response.writeHead(405).end(); return; }
    if (url.pathname === "/api/latest-releases") {
      const list = JSON.stringify(await latestReleases());
      response.writeHead(200, {"Content-Type": "application/json"}).end(list);
      return;
    }
    const match = DOWNLOAD.exec(url.pathname);
    if (match) await download(request, response, url, ...match.slice(1));
    else await passOn(request, response, url);
  }

  return (request, response) => {
    handle(request, response).catch(error => {
      if (response.headersSent) { response.destroy(); return; }
      log(`${request.url.split("?")[0]}: ${error.message}`);
      if (error.answer) { response.writeHead(error.answer.status, error.answer.headers).end(error.answer.body); return; }
      response.writeHead(502, {"Content-Type": "text/plain"}).end(`factorio-cache: ${error.message}\n`);
    });
  };
}

// The certificate names factorio.com only and cannot sign others, so a container that trusts
// it trusts this cache for factorio.com and for nothing else.
function certificate(keyDir, publicDir) {
  const key = path.join(keyDir, "key.pem");
  const cert = path.join(publicDir, "cert.pem");
  if (!fs.existsSync(key) || !fs.existsSync(cert)) {
    fs.mkdirSync(keyDir, {recursive: true});
    const config = path.join(keyDir, "openssl.cnf");
    fs.writeFileSync(config, `[req]
distinguished_name = name
x509_extensions = extensions
prompt = no
[name]
CN = factorio-cache (local development)
[extensions]
basicConstraints = critical, CA:FALSE
subjectAltName = DNS:factorio.com, DNS:www.factorio.com
`);
    execFileSync("openssl", ["req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes",
      "-days", "3650", "-config", config, "-keyout", key, "-out", cert], {stdio: "pipe"});
    fs.chmodSync(key, 0o600);
  }
  // curl replaces its list of authorities with CURL_CA_BUNDLE, so that file has the public ones too.
  const own = fs.readFileSync(cert, "utf8");
  fs.writeFileSync(path.join(publicDir, "bundle.pem"), [own.trim(), ...tls.rootCertificates, ""].join("\n"));
  for (const name of ["cert.pem", "bundle.pem"]) fs.chmodSync(path.join(publicDir, name), 0o644);
  return {key: fs.readFileSync(key), cert: own};
}

// Docker's own DNS answers "factorio.com" with this container, so ask another server.
function outsideLookup(servers) {
  const resolver = new dns.promises.Resolver();
  resolver.setServers(servers);
  return (hostname, options, callback) => {
    resolver.resolve4(hostname).then(addresses => {
      if (options.all) callback(null, addresses.map(address => ({address, family: 4})));
      else callback(null, addresses[0], 4);
    }, callback);
  };
}

if (require.main === module) {
  const data = process.env.FACTORIO_CACHE_DIR || "/cache";
  const servers = (process.env.FACTORIO_CACHE_DNS || "1.1.1.1,8.8.8.8").split(",").map(server => server.trim());
  const handler = createCache({dir: path.join(data, "files"), lookup: outsideLookup(servers)});
  const server = https.createServer(certificate(path.join(data, "key"), process.env.FACTORIO_CACHE_CERT_DIR || "/cache-cert"), handler);
  server.listen(443, () => console.log("factorio-cache is ready"));
  for (const signal of ["SIGTERM", "SIGINT"]) process.on(signal, () => process.exit(0));
}

module.exports = {createCache, certificate};
