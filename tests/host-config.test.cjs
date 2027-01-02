const {test} = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const http = require("node:http");
const {once} = require("node:events");
const {controllerClient} = require("../scripts/provision-hosts.cjs");
const {hostNumber, plan, checkToken} = require("../scripts/configure-host.cjs");
// A host token as the controller issues it; only the payload's claims matter here.
const jwt = (id, claim="host") => "x." + Buffer.from(JSON.stringify({aud:"host",[claim]:id})).toString("base64url") + ".y";
function inputs() {
  return {fresh:false, hostName:"clusterio-host-2", factorioDirectory:"/opt/factorio",
    configPath:"/data/host.json", env:{}};
}
const stored = {"host.id":7, "host.name":"operator", "host.controller_token":jwt(7),
  "host.controller_url":"http://saved:8080/", "host.factorio_port_range":"35100-35199",
  "host.factorio_directory":"/opt/factorio", "host.instances_directory":"/data/custom"};
test("unchanged restart preserves identity, custom directories, ports and endpoint", () => {
  assert.deepEqual([...plan(stored, inputs())], []);
});
test("the id follows a changed token from the environment or the file", () => {
  const options=inputs(); options.tokenFileContents="  "+jwt(9)+"\n";
  options.env.CLUSTERIO_HOST_TOKEN=jwt(933475968);
  assert.deepEqual([...plan(stored,options)], [["host.controller_token",jwt(933475968)],["host.id",933475968]]);
  delete options.env.CLUSTERIO_HOST_TOKEN;
  assert.deepEqual([...plan(stored,options)], [["host.controller_token",jwt(9)],["host.id",9]]);
});
test("only a missing file permits fallback to saved credentials", () => {
  const options = inputs();
  options.env.CLUSTERIO_HOST_TOKEN = "";
  assert.deepEqual([...plan(stored, options)], []);
  for (const tokenFileContents of ["", " \n", "bad"]) {
    assert.throws(() => plan(stored, {...options, tokenFileContents}), /No usable host token/);
  }
});

test("a fresh host gets defaults and a changed installation replaces only its directory on restart", () => {
  const options = {...inputs(), fresh:true, tokenFileContents:jwt(0)};
  assert.deepEqual([...plan({}, options)], [
    ["host.name","clusterio-host-2"], ["host.instances_directory",path.join("/data","instances")],
    ["host.controller_url","http://clusterio-controller:8080/"], ["host.factorio_port_range","34200-34299"],
    ["host.controller_token",jwt(0)], ["host.id",0], ["host.factorio_directory","/opt/factorio"],
  ]);
  assert.deepEqual([...plan(stored, {...inputs(), factorioDirectory:"/client"})], [["host.factorio_directory","/client"]]);
  assert.throws(() => plan({}, {...options, hostName:"host-316"}), /requires an explicit FACTORIO_PORT_RANGE/);
});

test("a saved id that does not match the saved token is corrected", () => {
  assert.deepEqual([...plan({...stored,"host.id":2},inputs())], [["host.id",7]]);
});
test("explicit connection settings override saved values; absence preserves them", () => {
  const options=inputs(); options.env.CONTROLLER_URL="http://other:8090/";
  options.env.FACTORIO_PORT_RANGE="36100-36199";
  assert.deepEqual([...plan(stored,options)], [
    ["host.controller_url","http://other:8090/"],["host.factorio_port_range","36100-36199"]]);
});
test("fresh config: id from the token, port range from the name's number including 08", () => {
  const options=inputs(); options.fresh=true; options.hostName="clusterio-host-08";
  options.env.CLUSTERIO_HOST_TOKEN=jwt(933475968);
  const writes=plan(stored,options);
  assert.equal(writes.get("host.id"),933475968);
  assert.equal(writes.get("host.factorio_port_range"),"34800-34899");
  options.hostName="clusterio-host-2"; options.env.CLUSTERIO_HOST_TOKEN=jwt(8);
  assert.equal(plan(stored,options).get("host.id"),8);
  assert.equal(plan(stored,options).get("host.factorio_port_range"),"34200-34299");
  assert.equal(hostNumber("clusterio-host-01"),1);
  assert.throws(()=>hostNumber("host-99999999999999999999"), /valid host number/);
});
test("a token without the host claim cannot replace the saved identity", () => {
  const options=inputs(); options.env.CLUSTERIO_HOST_TOKEN=jwt(5,"slave");
  assert.throws(()=>plan(stored,options), /host id.*Configuration was retained/);
});
test("log retention: digits are written, empty writes nothing, anything else throws", () => {
  const options=inputs();
  options.env.CLUSTERIO_LOG_RETENTION_DAYS="14";
  assert.deepEqual([...plan(stored,options)], [["host.log_retention_days",14]]);
  options.env.CLUSTERIO_LOG_RETENTION_DAYS="0";
  assert.deepEqual([...plan(stored,options)], [["host.log_retention_days",0]]);
  assert.deepEqual([...plan({...stored,"host.log_retention_days":0},options)], []);
  options.env.CLUSTERIO_LOG_RETENTION_DAYS="";
  assert.deepEqual([...plan(stored,options)], []);
  for (const value of ["abc","-1","1.5"]) {
    options.env.CLUSTERIO_LOG_RETENTION_DAYS=value;
    assert.throws(()=>plan(stored,options), /CLUSTERIO_LOG_RETENTION_DAYS/);
  }
});
test("invalid explicit input never silently falls back to saved credentials", () => {
  for(const [key,value] of [["CLUSTERIO_HOST_TOKEN","bad"],["CLUSTERIO_HOST_TOKEN","a..c"],["CLUSTERIO_HOST_TOKEN","a.b. c"]]) {
    const options=inputs(); options.env[key]=value;
    assert.throws(()=>plan(stored,options));
  }
});
test("a token that does not name a host id is refused", () => {
  const options=inputs(); options.env.CLUSTERIO_HOST_TOKEN="a.b.c";
  assert.throws(()=>plan(stored,options), /host id.*Configuration was retained/);
});

test("empty optional environment values retain the existing fallback behavior", () => {
  const options=inputs();
  options.env={CLUSTERIO_HOST_TOKEN:"",CONTROLLER_URL:"",FACTORIO_PORT_RANGE:"",CLUSTERIO_LOG_RETENTION_DAYS:""};
  assert.deepEqual([...plan(stored,options)],[]);
});

test("a proxy redirect to a successful login page never accepts a host or forwards pairing requests", async t => {
  const paths = [];
  const server = http.createServer((req, res) => {
    paths.push(req.url);
    if (req.url === "/login") res.writeHead(200).end("Login");
    else res.writeHead(302, {Location: "/login"}).end();
  });
  server.listen(0, "127.0.0.1");
  t.after(() => server.close());
  await once(server, "listening");
  const url = `http://127.0.0.1:${server.address().port}/`;
  await assert.rejects(checkToken({...stored, "host.controller_url":url}), /HTTP 302/);
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "controller-client-"));
  t.after(() => fs.rmSync(dir, {recursive:true, force:true}));
  const file = path.join(dir, "control.json");
  fs.writeFileSync(file, JSON.stringify({"ctl.controller_url":url, "ctl.controller_token":"fixture"}));
  const client = controllerClient(file);
  await assert.rejects(client.check(jwt(7)), /status 302/);
  await assert.rejects(client.pair("clusterio-host-1"), /status 302/);
  assert.deepEqual(paths, ["/api/host-pairing/check", "/api/host-pairing/check", "/api/host-pairing"]);
});

test("the token check maps the controller's answer and never waits on a URL that cannot work", async () => {
  const values = {"host.id":7, "host.controller_url":"http://controller:8080/", "host.controller_token":jwt(7)};
  const calls = [];
  const answering = status => async (url, options) => { calls.push([String(url), options.headers.Authorization]); return {status}; };
  assert.equal(await checkToken(values, answering(200)), "accepted");
  assert.deepEqual(calls[0], ["http://controller:8080/api/host-pairing/check", "Bearer " + jwt(7)]);
  assert.equal(await checkToken(values, answering(401)), "rejected");
  // A proxy in front of a controller that is down is not the controller's answer.
  for (const status of [500, 502, 503, 429]) assert.equal(await checkToken(values, answering(status)), "unreachable");
  assert.equal(await checkToken(values, async () => { throw new TypeError("fetch failed"); }), "unreachable");
  for (const status of [404, 403, 302]) {
    await assert.rejects(checkToken(values, answering(status)), new RegExp("HTTP " + status));
  }
  for (const url of ["clusterio-controller:8080/", "ftp://controller/", "http://bad host/", "", undefined]) {
    await assert.rejects(checkToken({...values, "host.controller_url":url}, answering(200)), /Invalid effective host.controller_url/, String(url));
  }
});
