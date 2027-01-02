// Native container acceptance. All resources belong to this run; no live cluster access.
import {requireSupportedVersion} from "../scripts/clusterio-packages.cjs";
import {caseCoverage} from "./smoke-coverage.cjs";
import assert from "node:assert/strict";
import {execFileSync, spawnSync} from "node:child_process";
import {mkdirSync, writeFileSync, cpSync, readFileSync, renameSync, rmSync} from "node:fs";
import {resolve, join} from "node:path";
import {randomUUID, createHash} from "node:crypto";

// An isolated host can be replaced, but its shared cluster must have started.
export function dependentCase(name,previous) {
  if(previous?.status==="failed" && (!previous.ready || !previous.isolatedHost))
    return {name,status:"unverified",reason:"Shared cluster failed in "+previous.name};
}

const cases=["lifecycle","first-setup","shutdown","stale-lock","rotation","overrides","saved-identity","hook-identity","zero-id","host-wipe","scale-out","controller-wipe","seeded-hosts-later","failures","default-mod-pack","refused-mod","npm-plugins","upgrade","cluster-upgrade"];
const options = {plugins:"none", case:"all"};
const run="cd-smoke-"+randomUUID().slice(0,12), label="clusterio-docker.smoke";
const directory=resolve("ci-artifacts",run);
const report={schemaVersion:2,run,startedAt:new Date().toISOString(),checks:[],cases:[],coverageComplete:false,cleanup:false,
  options};
const volumes=[], containers=[];
let network=false;
const redact=value=>String(value).replace(/\beyJ[A-Za-z0-9_-]*\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b/g,"[REDACTED]");
const docker=(...args)=>dockerWith({},...args);
// `secrets` reach the docker client through its environment (`-e NAME` without a value), so
// a real token is never an argument of a process on this machine.
function dockerWith(secrets,...args) {
  try { return execFileSync("docker",args,{encoding:"utf8",timeout:180000,maxBuffer:2097152,stdio:["pipe","pipe","pipe"],env:{...process.env,...secrets}}).trim(); }
  catch(error) {
    // exec errors contain argv (including temporary tokens); never retain that object.
    throw Error("docker "+args[0]+" failed ("+(error.status??error.code)+"): "+redact(error.stderr||"").slice(-4000));
  }
}
const check=name=>{report.checks.push(name);console.log("PASS: "+name);};
class TerminalContainerError extends Error {}
async function until(read,description) {
  const end=Date.now()+150000;let last;
  while(Date.now()<end) {
    try {if(read())return;} catch(error) {
      if(error instanceof TerminalContainerError) throw error;
      last=error.message;
    }
    await new Promise(r=>setTimeout(r,1000));
  }
  throw Error(description+" timed out"+(last?": "+last:""));
}
function owned(kind,name) {
  assert.ok(name.startsWith(run));
  const info=JSON.parse(docker(kind,"inspect",name))[0];
  assert.equal((kind==="container"?info.Config.Labels:info.Labels)?.[label],run);
}
function create(name,image,args=[]) {
  dockerWith(args.secrets??{},"create","--name",name,"--label",label+"="+run,...(network?["--network",run]:[]),...args,image);
  containers.push(name);
}
// Container arguments that give it a host token without putting the token in argv.
const withHostToken=(args,jwt)=>Object.assign([...args,"-e","CLUSTERIO_HOST_TOKEN"],{secrets:{CLUSTERIO_HOST_TOKEN:jwt}});
function remove(name) {
  owned("container",name);docker("rm","-f",name);containers.splice(containers.indexOf(name),1);
}
function local(name,role,...args) {
  return docker("exec","--user","clusterio",name,"/clusterio/node_modules/.bin/clusterio"+role,
    "--log-level","error","--config","/clusterio/data/config-"+role+".json",...args);
}
const ctl=run+"-controller",host=run+"-host";
const ctlArgs=(hostCount=2)=>["--network-alias","controller","--network-alias","alternate","-p","127.0.0.1::8080",
  "-e","INIT_CLUSTERIO_ADMIN=smoke","-e","HOST_COUNT="+hostCount,"-e","EXPORT_HOST=0",
  ...["data","logs","mods","static","tokens"].flatMap(s=>["-v",run+"-controller-"+s+":/clusterio/"+s])];
const hostArgs=({CLUSTERIO_HOST_TOKEN:explicit,...env}={},dataVolume=run+"-host-data")=>{
  const args=[
    ...Object.entries({HOST_NAME:"clusterio-host-1",CONTROLLER_URL:"http://controller:8080/",...env})
      .filter(([,v])=>v!==null).flatMap(([k,v])=>["-e",k+"="+v]),
    "-v",dataVolume+":/clusterio/data","-v",run+"-host-logs:/clusterio/logs",
    "-v",run+"-controller-tokens:/clusterio/tokens:ro"];
  // An empty value is a setting under test, not a secret.
  return explicit?withHostToken(args,explicit):explicit===""?[...args,"-e","CLUSTERIO_HOST_TOKEN="]:args;
};
const hook=join(directory,"10-config.sh");
function copyHook(name){docker("cp",hook,name+":/etc/clusterio/pre-start.d/10-config.sh");}
const health=name=>until(()=>{
  const {State}=JSON.parse(docker("inspect",name))[0];
  if(State.Status==="exited" || State.Status==="dead")
    throw new TerminalContainerError(name+" "+State.Status+" before becoming healthy (exit code "+State.ExitCode+")");
  return State.Health?.Status==="healthy";
},name+" health");
const token=(id,controller=ctl)=>docker("exec",controller,"cat","/clusterio/tokens/clusterio-host-"+id+".token");
const controlOn=(controller,...args)=>docker("exec","--user","clusterio",controller,"/clusterio/node_modules/.bin/clusterioctl","--log-level","error","--config","/clusterio/tokens/config-control.json",...args);
const control=(...args)=>controlOn(ctl,...args);
// Clusterio 2.1: the controller assigns host ids, and a token names the id it was issued for.
const hostIdOf=jwt=>JSON.parse(Buffer.from(jwt.split(".")[1],"base64url")).host;
const unsignedToken=id=>"x."+Buffer.from(JSON.stringify({aud:"host",host:id})).toString("base64url")+".y";
const hosts=(controller=ctl)=>JSON.parse(controlOn(controller,"host","list","--output","json"));
// Speaks the host pairing endpoints from outside, as the admin user. Tokens stay out of argv.
async function controllerApi(route,{bearer,body,controller=ctl}={}) {
  const admin=()=>JSON.parse(docker("exec",controller,"cat","/clusterio/tokens/config-control.json"))["ctl.controller_token"];
  const response=await fetch("http://"+docker("port",controller,"8080/tcp").split("\n")[0]+"/"+route,{method:body?"POST":"GET",
    headers:{Authorization:"Bearer "+(bearer??admin()),...(body?{"Content-Type":"application/json"}:{})},
    body:body&&JSON.stringify(body),signal:AbortSignal.timeout(15000)});
  return {status:response.status,json:await response.json().catch(()=>null)};
}
const accepted=async(jwt,controller)=>(await controllerApi("api/host-pairing/check",{bearer:jwt,controller})).status===200;
// Waits for a container to stop by itself and returns its exit code.
async function exitCodeOf(name,description) {
  await until(()=>JSON.parse(docker("inspect",name))[0].State.Status==="exited",description);
  return JSON.parse(docker("inspect",name))[0].State.ExitCode;
}
const logsOf=name=>{
  const output=spawnSync("docker",["logs",name],{encoding:"utf8",timeout:15000,maxBuffer:8388608});
  return String(output.stdout)+String(output.stderr);
};
function incompleteDiagnostic(key,reason) {
  const message=redact(reason).replace(/\s+/g," ").trim().slice(0,500);
  (report.incompleteDiagnostics??=[]).push(key+": "+message);
}
function captureLog(name,caseName) {
  const key=caseName ? caseName+"-"+name : name;
  const output=spawnSync("docker",["logs","--tail","100",name],{encoding:"utf8",timeout:15000,maxBuffer:1048576});
  if(output.error) incompleteDiagnostic(key,output.error.message);
  else if(output.signal) incompleteDiagnostic(key,"docker logs terminated by "+output.signal);
  else if(output.status!==0) incompleteDiagnostic(key,"docker logs exited with status "+output.status);
  writeFileSync(join(directory,key+".log"),redact(String(output.stdout||"")+"\n"+String(output.stderr||"")).slice(-131072));
}
function writeReport() {
  // Keep the previous checkpoint readable if the runner is killed mid-write.
  const file=join(directory,"result.json");
  writeFileSync(file+".tmp",JSON.stringify(report,null,2)+"\n");
  renameSync(file+".tmp",file);
}
// Healthy means the controller reports the host connected, and a killed container's session
// can keep that flag up for a minute. The host's own log line is what proves this container
// connected.
async function hostReady(name) {
  await health(name);
  assert.match(logsOf(name),/Started host/,name+" is reported healthy but never logged that it started");
}
function stopHost() {
  // Stopped before it is removed, so the controller sees the old session close.
  if(containers.includes(host)) {docker("stop","-t","60",host);remove(host);}
}
async function restartHost(env={},extraHook,dataVolume) {
  stopHost();
  create(host,report.images.host,hostArgs(env,dataVolume));copyHook(host);
  if(extraHook)docker("cp",extraHook,host+":/etc/clusterio/pre-start.d/20-case.sh");
  docker("start",host);await hostReady(host);
}
function previousImage(role) {
  const image=docker("image","inspect",options["previous-"+role],"--format","{{.Id}}");
  const info=JSON.parse(docker("run","--rm","--network","none","--entrypoint","cat",image,"/clusterio/BUILD_INFO"));
  requireSupportedVersion(info.clusterioVersion);
  if (role==="controller") report.clusterUpgradeFrom=info.clusterioVersion;
  return image;
}
async function scenario(name,fn) {
  if(options.case!=="all" && options.case!==name) return;
  const entry={name,status:"running",startedAt:new Date().toISOString()};report.cases.push(entry);
  try {
    await fn();
    entry.status="passed";check(name);
  } catch(error) {
    entry.status="failed";
    entry.error=redact(error.stack);
    console.error("FAIL: "+name+"\n"+entry.error);
    // The next case can remove and recreate the host under the same name.
    for(const container of containers) {
      try {
        owned("container",container);
        captureLog(container,name);
      } catch(error) {
        incompleteDiagnostic(name+"-"+container,error.message);
      }
    }
  } finally {
    entry.finishedAt=new Date().toISOString();
    writeReport();
  }
  return entry;
}
async function runCases(controllerImage,hostImage) {
  const expected=options.plugins==="none"?[]:options.plugins.split(",").sort();
  report.images=Object.fromEntries([["controller",controllerImage],["host",hostImage]].map(([role,image])=>
    [role,docker("image","inspect",image,"--format","{{.Id}}")]));
  for(const [role,image] of Object.entries(report.images)) {
    const name=run+"-cli-"+role;
    docker("create","--name",name,"--label",label+"="+run,"--network","none","--user","clusterio",
      "--entrypoint","node",image,"/scripts/verify-cli.cjs",role,JSON.stringify(expected));containers.push(name);
    const output=docker("start","-a",name);
    assert.equal(JSON.parse(docker("inspect",name))[0].State.ExitCode,0,"Native CLI failed");
    (report.nativeCli??={})[role]=JSON.parse(output);
    assert.deepEqual(report.nativeCli[role].plugins,expected);check(role+" native CLI and explicit plugin selection");
    report[role+"BuildInfo"]=JSON.parse(docker("run","--rm","--network","none","--entrypoint","cat",image,"/clusterio/BUILD_INFO"));
  }
  if(options.case==="all") {
    const name=run+"-native-config";
    docker("create","--name",name,"--label",label+"="+run,"--network","none","--user","clusterio",
      "--entrypoint","node",report.images.host,"/tmp/native-host-config.cjs");containers.push(name);
    docker("cp","tests/native-host-config.cjs",name+":/tmp/native-host-config.cjs");
    docker("start","-a",name);
    assert.equal(JSON.parse(docker("inspect",name))[0].State.ExitCode,0,"Native configuration contract failed");
    check("native configuration rejection and preservation");
  }
  let consumer=report.images.controller;
  if(!options.skipPackage) {
    const context=join(directory,"consumer");mkdirSync(context);
    cpSync("seed-data/external_plugins/ci_fixture",join(context,"fixture"),{recursive:true,filter:p=>!p.includes("node_modules")});
    const baseTag=run+"-base";docker("tag",consumer,baseTag);
    const pack='const cp=require("child_process"); const result=JSON.parse(cp.execFileSync("npm",["pack","--json","--pack-destination","/tmp"],{cwd:"/tmp/fixture",encoding:"utf8"})); cp.execFileSync("npm",["install","--omit=dev","--no-audit","--no-fund","/tmp/"+result[0].filename],{cwd:"/clusterio",stdio:"inherit"});';
    writeFileSync(join(context,"install.cjs"),pack);
    writeFileSync(join(context,"Dockerfile"),"FROM "+baseTag+"\nUSER root\nCOPY fixture /tmp/fixture\nCOPY install.cjs /tmp/install.cjs\nRUN node /tmp/install.cjs\nUSER clusterio\nRUN node /scripts/verify-cli.cjs controller '"+JSON.stringify([...expected,"ci_fixture"].sort())+"'\nUSER root\n");
    const derived=run+"-consumer";docker("build","-t",derived,context);
    consumer=docker("image","inspect",derived,"--format","{{.Id}}");
    check("packaged plugin discovery and shared dependency resolution");
  } else report.packageCheck="skipped: base-image acceptance; packaged plugin tested separately";
  report.consumerImage=consumer;
  docker("network","create","--label",label+"="+run,run);network=true;
  async function startController(hostCount) {create(ctl,consumer,ctlArgs(hostCount));copyHook(ctl);docker("start",ctl);await health(ctl);}

  // Only cases that reuse this cluster depend on its health. Standalone cases
  // have their own containers and volumes and can still run after a failure.
  let previousClusterCase;
  async function clusterScenario(name,fn,{isolatedHost=false}={}) {
    if(options.case!=="all" && options.case!==name) return;
    const blocked=dependentCase(name,previousClusterCase);
    if(blocked) {
      report.cases.push(blocked);
      return;
    }
    let ready=false;
    const entry=await scenario(name,async()=>{
      if(!containers.includes(ctl)) {
        for(const suffix of ["controller-data","controller-logs","controller-mods","controller-static","controller-tokens","host-data","host-logs"]) {
          const volume=run+"-"+suffix;
          docker("volume","create","--label",label+"="+run,volume);volumes.push(volume);
        }
        await startController();await restartHost();
      }
      ready=true;
      await fn();
    });
    previousClusterCase={name,status:entry.status,ready,isolatedHost};
  }

  // Copy only the stopped host's saved settings and hook marker. The baseline
  // stays read-only and its credentials never pass through the Docker client.
  async function hostConfigScenario(name,fn) {
    await clusterScenario(name,async()=>{
      stopHost();
      const volume=run+"-"+name+"-data";
      docker("volume","create","--label",label+"="+run,volume);volumes.push(volume);
      docker("run","--rm","--label",label+"="+run,"--network","none",
        "-v",run+"-host-data:/baseline:ro","-v",volume+":/case","--entrypoint","cp",report.images.host,
        "-p","/baseline/config-host.json","/baseline/hook-calls","/case/");
      await fn((env,hook)=>restartHost(env,hook,volume));
    },{isolatedHost:true});
  }
  await clusterScenario("lifecycle",async()=>{
    assert.equal(local(host,"host","config","show","host.name"),"persisted-operator-name");
    assert.equal(local(host,"host","config","show","host.allow_remote_updates"),"false");
    for(const dir of ["data","mods","static","logs"])
      docker("exec","--user","clusterio",ctl,"sh","-c","printf retained > /clusterio/"+dir+"/keep");
    // Model a restore that changed the owner of an existing log even though
    // its parent is still writable. Also cover a whole root-owned directory.
    for(const [name,role] of [[ctl,"controller"],[host,"host"]]) {
      docker("exec",name,"sh","-ec",`mkdir -p logs/${role}
        printf retained > logs/${role}/restore.log
        chmod 644 logs/${role}/restore.log
        ! gosu clusterio test -w logs/${role}/restore.log`);
    }
    docker("exec",ctl,"mkdir","-m","700","mods/unrelated");
    docker("exec",ctl,"chown","0:0","mods","static");
    docker("exec",host,"chown","0:0","logs");
    remove(host);remove(ctl);await startController();await restartHost();
    // Both were killed, the controller possibly before it saved the hosts it had just
    // created (it autosaves every 60s). Whether it kept them or issued new tokens, the host
    // must be running as the host its token file names.
    assert.equal(local(host,"host","config","show","host.id"),String(hostIdOf(token(1))));
    for(const [name,role] of [[ctl,"controller"],[host,"host"]]) {
      assert.equal(local(name,role,"config","show",role+".allow_remote_updates"),"false");
      assert.equal(docker("exec",name,"cat","/clusterio/data/hook-calls"),"hook\nhook");
      assert.equal(docker("exec","--user","clusterio",name,"sh","-ec",
        `printf + >> logs/${role}/restore.log; cat logs/${role}/restore.log`),"retained+");
    }
    docker("exec","--user","clusterio",ctl,"sh","-ec","touch mods/write-test static/write-test");
    assert.equal(docker("exec",ctl,"stat","-c","%u:%g %a","mods/unrelated"),"0:0 700");
    for(const dir of ["data","mods","static","logs"])
      assert.equal(docker("exec",ctl,"cat","/clusterio/"+dir+"/keep"),"retained");
    const port=docker("port",ctl,"8080/tcp");assert.match(port,/^127\.0\.0\.1:\d+$/);
    const response=await fetch("http://"+port+"/static/keep",{signal:AbortSignal.timeout(10000)});
    assert.equal(response.status,200);assert.equal(await response.text(),"retained");
    const blocked=run+"-readonly";
    create(blocked,report.images.host,["-v",run+"-host-logs:/clusterio/logs:ro"]);
    docker("start",blocked);
    assert.equal(await exitCodeOf(blocked,"read-only logs refused"),1);
    assert.match(logsOf(blocked),/ERROR: Clusterio cannot write to \/clusterio\/logs.*read-write/);
    remove(blocked);
  });
  await scenario("first-setup",async()=>{
    // A first setup that did not finish is done again by the next start, whatever stopped it.
    const setup=run+"-first-setup", boot=(volumeSet,env=["-e","INIT_CLUSTERIO_ADMIN=smoke"])=>{
      if(containers.includes(setup)) remove(setup);
      create(setup,report.images.controller,[...env,"-v",volumeSet+"-data:/clusterio/data","-v",volumeSet+"-tokens:/clusterio/tokens"]);
      docker("start",setup);
    };
    const volumesFor=kind=>{
      for(const suffix of ["data","tokens"]) {
        const name=setup+"-"+kind+"-"+suffix;docker("volume","create","--label",label+"="+run,name);volumes.push(name);
      }
      return setup+"-"+kind;
    };
    // Healthy, set up once, and the admin login it wrote works.
    const complete=async first=>{
      await health(setup);
      assert.match(logsOf(setup),first);
      assert.ok(controlOn(setup,"user","list").includes("smoke"),"the admin login does not work");
      docker("restart","-t","60",setup);await health(setup);
      assert.equal(logsOf(setup).match(/First run detected|was not finished/g).length,1,"a finished setup was done again");
    };
    // The admin's name was forgotten: nothing is written, and adding it is enough.
    const forgotten=volumesFor("forgotten");
    boot(forgotten,[]);
    assert.equal(await exitCodeOf(setup,"controller without an admin name"),1);
    assert.match(logsOf(setup),/ERROR: INIT_CLUSTERIO_ADMIN is not set/);
    boot(forgotten);await complete(/First run detected/);
    // Killed in the last step, which this npx holds up.
    const killed=volumesFor("killed"), held=join(directory,"held-npx");
    writeFileSync(held,'#!/bin/sh\ncase "$*" in *"config set ctl.controller_url"*) echo "held in the last step"; exec sleep 600;; esac\nexec /usr/local/bin/npx "$@"\n',{mode:0o755});
    const killInLastStep=async volumeSet=>{
      boot(volumeSet,["-e","INIT_CLUSTERIO_ADMIN=smoke","-v",held+":/usr/local/sbin/npx:ro"]);
      await until(()=>/held in the last step/.test(logsOf(setup)),"last step of the setup");
      docker("kill",setup);
    };
    await killInLastStep(killed);
    boot(killed);await complete(/First run detected/);
    // A mistake in a seeded database file: correcting the file is enough.
    const typo=volumesFor("typo"), seeds=join(directory,"first-setup-seeds"), users=join(seeds,"controller","database","users.json");
    mkdirSync(join(seeds,"controller","database"),{recursive:true});
    const withSeeds=["-e","INIT_CLUSTERIO_ADMIN=smoke","-v",seeds+":/clusterio/seed-data:ro"];
    writeFileSync(users,"[,]");boot(typo,withSeeds);
    assert.notEqual(await exitCodeOf(setup,"controller with a broken users.json"),0);
    writeFileSync(users,"[]");boot(typo,withSeeds);await complete(/First run detected/);
    // What images up to 2.1.2.r6 left behind when the name was missing: a config file and no
    // users. A setting made there survives the repair.
    const stuck=volumesFor("stuck"), cli='/clusterio/node_modules/.bin/clusteriocontroller --log-level error --config /clusterio/data/config-controller.json config ';
    const prepare=run+"-stuck-volume";
    docker("create","--name",prepare,"--label",label+"="+run,"--network","none","-v",stuck+"-data:/clusterio/data","--entrypoint","sh",report.images.controller,
      "-c","chown clusterio:clusterio /clusterio/data && gosu clusterio "+cli+"create && gosu clusterio "+cli+"set controller.name kept-name");containers.push(prepare);
    docker("start","-a",prepare);
    assert.equal(JSON.parse(docker("inspect",prepare))[0].State.ExitCode,0,"could not prepare the stuck volume");
    // The repair can be stopped too.
    await killInLastStep(stuck);
    boot(stuck);await complete(/The first setup of this controller was not finished/);
    assert.equal(local(setup,"controller","config","show","controller.name"),"kept-name");
    remove(setup);
  });
  await clusterScenario("shutdown",async()=>{
    // Changed well inside the 60s autosave interval, so only a graceful stop can persist it.
    const name="graceful-"+run;
    control("controller","config","set","controller.name",name);
    const stop=target=>{
      const started=Date.now();docker("stop","-t","60",target);
      const logs=spawnSync("docker",["logs","--tail","200",target],{encoding:"utf8",timeout:15000,maxBuffer:1048576});
      return {target,ms:Date.now()-started,exitCode:JSON.parse(docker("inspect",target))[0].State.ExitCode,
        text:String(logs.stdout)+String(logs.stderr)};
    };
    for(const target of [ctl,host]) {
      const result=stop(target);
      assert.match(result.text,/Caught termination, shutting down/,result.target+" did not receive SIGTERM");
      assert.equal(result.exitCode,0,result.target+" exited "+result.exitCode+" after "+result.ms+"ms instead of shutting down cleanly");
    }
    docker("start",ctl);await health(ctl);
    assert.equal(local(ctl,"controller","config","show","controller.name"),name);
    // A failure during shutdown must reach the container exit code.
    const fault=run+"-fault-host", preload=join(directory,"fail-shutdown.mjs");
    writeFileSync(preload,'import Host from "/clusterio/node_modules/@clusterio/host/dist/node/src/Host.js";\nHost.prototype.shutdown=async()=>{throw new Error("injected shutdown failure");};\n');
    create(fault,report.images.host,[...hostArgs(),"-e","NODE_OPTIONS=--import /tmp/fail-shutdown.mjs"]);
    copyHook(fault);docker("cp",preload,fault+":/tmp/fail-shutdown.mjs");docker("start",fault);await health(fault);
    const failed=stop(fault);remove(fault);
    assert.match(failed.text,/Error during shutdown/,"the shutdown fault was not injected");
    assert.match(failed.text,/Caught termination, shutting down/);
    assert.equal(failed.exitCode,1,"a failed shutdown must not pass as graceful");
    docker("start",host);await health(host);
  });
  await clusterScenario("stale-lock",async()=>{
    // A killed host leaves its lock naming PID 1, which is the restarted host itself. Before
    // Clusterio 2.1 that lock never counted as stale; 2.1 compares the process start time
    // too. The entrypoint removes it either way, and says so.
    // Recreate without the fixture hook: its CLI write would clear the lock first (EPERM on
    // root's PID 1 counts as stale), while an unchanged configuration writes nothing.
    docker("kill",host);
    const lock=join(directory,"config-host.json.lock");
    docker("cp",host+":/clusterio/data/config-host.json.lock",lock);
    // Clusterio 2.1 writes the process start time after the pid.
    assert.equal(readFileSync(lock,"utf8").trim().split(/\s+/)[0],"1","the killed host did not leave a lock naming PID 1");
    remove(host);create(host,report.images.host,hostArgs());docker("start",host);await hostReady(host);
    assert.match(logsOf(host),/Removing stale host lock file\(s\) from a previous run/,"the entrypoint did not remove the lock");
  });
  await hostConfigScenario("rotation",async restart=>{
    // Clusterio 2.1 cannot issue a second token for a host, so the explicit token belongs to
    // another host: one approved with the admin token, as a remote host's would be.
    const old=token(1), paired=await controllerApi("api/host-pairing",{body:{name:"explicit-token-host"}});
    assert.equal(paired.status,200,"the admin token could not create a host");
    const next=paired.json.token;
    assert.notEqual(hostIdOf(next),hostIdOf(old),"an explicit token must name another host");
    await restart({CLUSTERIO_HOST_TOKEN:next});
    assert.equal(local(host,"host","config","show","host.controller_token"),next);
    assert.equal(local(host,"host","config","show","host.id"),String(hostIdOf(next)),"the host id must follow the explicit token");
    assert.equal(local(host,"host","config","show","host.name"),"persisted-operator-name");
    // The stale file still exists: explicit environment credentials must win.
    assert.equal(token(1),old);
    await restart({CLUSTERIO_HOST_TOKEN:"",CONTROLLER_URL:"",FACTORIO_PORT_RANGE:""}); // Empty optional values also fall back.
    assert.equal(local(host,"host","config","show","host.controller_token"),old);
    assert.equal(local(host,"host","config","show","host.id"),String(hostIdOf(old)),"the host id must follow the token file");
    control("host","revoke",String(hostIdOf(next)));
    assert.equal(await accepted(next),false,"a revoked host's token must be rejected");
  });
  await hostConfigScenario("overrides",async restart=>{
    await restart({CONTROLLER_URL:"http://alternate:8080/",FACTORIO_PORT_RANGE:"35100-35199"});
    assert.equal(local(host,"host","config","show","host.controller_url"),"http://alternate:8080/");
    assert.equal(local(host,"host","config","show","host.factorio_port_range"),"35100-35199");
    await restart({CONTROLLER_URL:null});
    assert.equal(local(host,"host","config","show","host.controller_url"),"http://alternate:8080/");
    assert.equal(local(host,"host","config","show","host.factorio_port_range"),"35100-35199");
  });
  await hostConfigScenario("saved-identity",async restart=>{
    await restart({HOST_NAME:"clusterio-host-99",CONTROLLER_URL:null});
    assert.equal(local(host,"host","config","show","host.id"),String(hostIdOf(token(1))));
    assert.equal(local(host,"host","config","show","host.name"),"persisted-operator-name");
  });
  await hostConfigScenario("hook-identity",async restart=>{
    const file=join(directory,"identity.sh");
    // The hook takes over another host's identity: its token, and the id that token names.
    writeFileSync(file,'set -eu\ncli=/clusterio/node_modules/.bin/clusteriohost\ntoken=/clusterio/tokens/clusterio-host-2.token\n"$cli" --log-level error --config "$CLUSTERIO_CONFIG_PATH" config set host.id "$(node /scripts/host-token.cjs id "$token")"\n"$cli" --log-level error --config "$CLUSTERIO_CONFIG_PATH" config set host.controller_token --stdin < "$token"\n"$cli" --log-level error --config "$CLUSTERIO_CONFIG_PATH" config set host.controller_url http://alternate:8080/\n');
    await restart({},file);
    assert.notEqual(hostIdOf(token(2)),hostIdOf(token(1)));
    assert.equal(local(host,"host","config","show","host.id"),String(hostIdOf(token(2))));
    assert.equal(local(host,"host","config","show","host.controller_url"),"http://alternate:8080/");
    // Restore both identity and its credential together on the same volume.
    writeFileSync(file,readFileSync(file,"utf8").replace("host-2.token","host-1.token"));
    await restart({},file);
    assert.equal(local(host,"host","config","show","host.id"),String(hostIdOf(token(1))));
  });
  await clusterScenario("zero-id",async()=>{
    stopHost();
    const name=run+"-zero-id";
    create(name,report.images.host,withHostToken(["-e","HOST_NAME=clusterio-host-01","-e","CONTROLLER_URL=http://controller:8080/",
      "-v",run+"-controller-tokens:/clusterio/tokens:ro"],token(1)));
    docker("start",name);await hostReady(name);
    // The id comes from the token; the name's number only picks the port range.
    assert.equal(local(name,"host","config","show","host.id"),String(hostIdOf(token(1))));
    assert.equal(local(name,"host","config","show","host.factorio_port_range"),"34100-34199");
    remove(name);await restartHost();
  });
  await clusterScenario("host-wipe",async()=>{
    // A host that loses its data volume comes back as the same host, from its token file.
    const before=local(host,"host","config","show","host.id"), known=hosts().map(entry=>entry.id).sort();
    control("instance","create","wipe-"+run);control("instance","assign","wipe-"+run,before);
    docker("stop","-t","60",host);remove(host);owned("volume",run+"-host-data");docker("volume","rm",run+"-host-data");
    docker("volume","create","--label",label+"="+run,run+"-host-data");
    await restartHost();
    assert.equal(local(host,"host","config","show","host.id"),before);
    assert.deepEqual(hosts().map(entry=>entry.id).sort(),known,"the wiped host must not be registered as a new host");
    assert.equal(hosts().find(entry=>String(entry.id)===before).connected,true);
    const instance=JSON.parse(control("instance","list","--output","json")).find(entry=>entry.name==="wipe-"+run);
    assert.equal(String(instance.assignedHost),before,"the instance must still be assigned to the host");
  });
  await clusterScenario("scale-out",async()=>{
    // Raising HOST_COUNT issues the new host's token on the next controller start, and
    // leaves the tokens it already issued alone.
    // Stopped, not killed, as `docker compose up -d` does: hosts the controller created
    // since its last autosave (60s) exist only in memory until it shuts down.
    const recreate=async count=>{docker("stop","-t","60",ctl);remove(ctl);await startController(count);};
    const before=[token(1),token(2)];
    assert.throws(()=>token(3),"host 3 must not have a token yet");
    await recreate(3);
    assert.deepEqual([token(1),token(2)],before);
    assert.equal(await accepted(token(3)),true,"the new host's token must be accepted");
    assert.equal(hosts().filter(entry=>entry.name==="clusterio-host-3").length,1);
    await recreate(3);
    assert.equal(hosts().filter(entry=>entry.name==="clusterio-host-3").length,1,"a restart must not register the host twice");
    await until(()=>hosts().some(entry=>entry.connected),"host reconnecting after the controller restarts");
  });
  await clusterScenario("controller-wipe",async()=>{
    // A wiped controller volume invalidates every host token. The host is started first,
    // as compose does after a controller restart: it has to wait for its token to be
    // issued again and take the new identity without anyone restarting it.
    const old=token(1);
    remove(host);remove(ctl);owned("volume",run+"-controller-data");docker("volume","rm",run+"-controller-data");
    docker("volume","create","--label",label+"="+run,run+"-controller-data");
    create(host,report.images.host,hostArgs());copyHook(host);docker("start",host);
    await until(()=>/Waiting for the controller to answer/.test(logsOf(host)),"host waiting for the controller");
    await startController();
    assert.notEqual(token(1),old,"the controller must issue a new token");
    await hostReady(host);
    assert.equal(local(host,"host","config","show","host.controller_token"),token(1));
    assert.equal(local(host,"host","config","show","host.id"),String(hostIdOf(token(1))));
    assert.equal(local(host,"host","config","show","host.name"),"persisted-operator-name");
    assert.match(logsOf(host),/configuring the host again/,"the host did not take the re-issued token file");
  });
  await scenario("seeded-hosts-later",async()=>{
    // The layout of docs/consumer-integration.md: the host starts once the image's own health
    // check says that the controller is ready, and seeding needs that host.
    const name=run+"-seeded", seeds=join(directory,"seed-data");
    mkdirSync(join(seeds,"hosts","clusterio-host-1","Seeded"),{recursive:true});
    writeFileSync(join(seeds,"hosts","clusterio-host-1","Seeded","instance.json"),'{\n\t"instance.auto_start": false\n}\n');
    for(const suffix of ["data","tokens","host-data"]) {docker("volume","create","--label",label+"="+run,name+"-"+suffix);volumes.push(name+"-"+suffix);}
    create(name,report.images.controller,["--network-alias","seeded-controller","-e","INIT_CLUSTERIO_ADMIN=smoke","-e","HOST_COUNT=1","-e","EXPORT_HOST=0","-e","HOST_WAIT_SECONDS=300",
      "-v",seeds+":/clusterio/seed-data:ro","-v",name+"-data:/clusterio/data","-v",name+"-tokens:/clusterio/tokens"]);
    docker("start",name);await health(name);
    assert.doesNotMatch(logsOf(name),/connected after waiting/,"the controller became healthy only after it had given up on its host");
    create(name+"-host",report.images.host,["-e","HOST_NAME=clusterio-host-1","-e","CONTROLLER_URL=http://seeded-controller:8080/",
      "-v",name+"-host-data:/clusterio/data","-v",name+"-tokens:/clusterio/tokens:ro"]);
    docker("start",name+"-host");
    await until(()=>docker("exec",name,"sh","-c","[ -e /clusterio/data/.seed-complete ] && echo yes || echo no")==="yes","seeding with the host that was started later");
    const [instance]=JSON.parse(controlOn(name,"instance","list","--output","json"));
    assert.equal(instance.name,"Seeded");assert.equal(instance.assignedHost,hostIdOf(token(1,name)));
    assert.match(logsOf(name),/All hosts connected/);
    assert.doesNotMatch(logsOf(name),/Seeding continues in the background/,"the first pass did not wait long enough for the host");
    remove(name+"-host");remove(name);
  });
  await scenario("failures",async()=>{
    const name=run+"-bad-hook";
    create(name,report.images.host,["-e","CLUSTERIO_HOST_TOKEN="+unsignedToken(7),"-e","HOST_NAME=clusterio-host-1"]);
    const bad=join(directory,"fail.sh");writeFileSync(bad,"exit 17\n");
    docker("cp",bad,name+":/etc/clusterio/pre-start.d/10-fail.sh");docker("start",name);
    assert.equal(await exitCodeOf(name,"failing hook"),17);
    // A controller that stops before it answers HTTP takes its container with it. The hook
    // leaves it a config it cannot read; a plugin that throws while loading ends the same way.
    const dead=run+"-dead-controller", corrupt=join(directory,"corrupt.sh");
    create(dead,report.images.controller,["-e","INIT_CLUSTERIO_ADMIN=smoke"]);
    writeFileSync(corrupt,'printf "{" > "$CLUSTERIO_CONFIG_PATH"\n');
    docker("cp",corrupt,dead+":/etc/clusterio/pre-start.d/10-corrupt.sh");docker("start",dead);
    assert.notEqual(await exitCodeOf(dead,"controller that cannot start"),0);
    assert.match(logsOf(dead),/ERROR: the controller stopped before it answered HTTP/);
    remove(dead);
  });
  await scenario("default-mod-pack",async()=>{
    // A default mod pack that can't be created leaves the setup open: correcting the value and
    // recreating the controller is enough. "Own Pack" exists in no Clusterio release.
    const name=run+"-mod-pack";
    for(const suffix of ["data","tokens"]) {docker("volume","create","--label",label+"="+run,name+"-"+suffix);volumes.push(name+"-"+suffix);}
    const boot=async version=>{
      if(containers.includes(name)) {docker("stop","-t","60",name);remove(name);}
      create(name,report.images.controller,["-e","INIT_CLUSTERIO_ADMIN=smoke","-e","DEFAULT_MOD_PACK=Own Pack","-e","DEFAULT_FACTORIO_VERSION="+version,
        "-v",name+"-data:/clusterio/data","-v",name+"-tokens:/clusterio/tokens"]);
      docker("start",name);await health(name);
    };
    const packs=()=>JSON.parse(controlOn(name,"mod-pack","list","--output","json")).filter(pack=>pack.name==="Own Pack");
    const seeded=()=>docker("exec",name,"sh","-c","[ -e /clusterio/data/.seed-complete ] && echo yes || echo no");
    await boot("v2.1");
    assert.match(logsOf(name),/ERROR: could not create mod pack 'Own Pack' for Factorio 'v2\.1'.*must match the format/);
    assert.match(logsOf(name),/ERROR: the default mod pack is not ready/);
    assert.equal(packs().length,0);assert.equal(seeded(),"no","a setup without its mod pack was marked as complete");
    await boot("2.1");
    assert.equal(packs().length,1,"the corrected value did not create the mod pack");
    assert.equal(JSON.parse(controlOn(name,"controller","config","list","--output","json"))["controller.default_mod_pack_id"],packs()[0].id);
    await until(()=>seeded()==="yes","end of the setup with the corrected value");
    await boot("2.1");
    assert.equal(packs().length,1,"a later start created a second mod pack");
    remove(name);
  });
  await scenario("refused-mod",async()=>{
    // A damaged seed mod holds the setup open and stays out of the mod pack; removing it is enough.
    const name=run+"-refused-mod", seeds=join(directory,"refused-mod-seeds");
    mkdirSync(join(seeds,"mods"),{recursive:true});writeFileSync(join(seeds,"mods","broken-probe_1.0.0.zip"),"not a zip");
    for(const suffix of ["data","tokens"]) {docker("volume","create","--label",label+"="+run,name+"-"+suffix);volumes.push(name+"-"+suffix);}
    create(name,report.images.controller,["-e","INIT_CLUSTERIO_ADMIN=smoke","-v",seeds+":/clusterio/seed-data:ro","-v",name+"-data:/clusterio/data","-v",name+"-tokens:/clusterio/tokens"]);
    const seeded=()=>docker("exec",name,"sh","-c","[ -e /clusterio/data/.seed-complete ] && echo yes || echo no");
    docker("start",name);await health(name);
    await until(()=>/no instances are created in this start/.test(logsOf(name)),"the refused mod being reported");
    assert.match(logsOf(name),/ERROR: could not upload broken-probe_1\.0\.0\.zip: \S/);
    assert.equal(seeded(),"no","a setup without one of its mods was marked as complete");
    assert.ok(!controlOn(name,"mod-pack","show","Base Game 2.1").includes("broken-probe"),"a refused mod is in the mod pack");
    rmSync(join(seeds,"mods","broken-probe_1.0.0.zip"));
    docker("restart","-t","60",name);await health(name);
    await until(()=>seeded()==="yes","end of the setup without the mod");
    remove(name);
  });
  // CLUSTERIO_NPM_PLUGINS, from a registry this run owns (tests/npm-registry.cjs serving
  // tests/npm-fixture). Release images only: a custom build refuses it.
  if(report.hostBuildInfo.clusterioTarget==="release") await clusterScenario("npm-plugins",async()=>{
    const registry=run+"-npm-registry", spec="ci_npm_fixture@0.1.0";
    docker("create","--name",registry,"--label",label+"="+run,"--network",run,"--network-alias","npm-registry",
      "--user","clusterio","--entrypoint","node",report.images.host,"/tmp/npm-registry.cjs","/tmp/packages","/clusterio");containers.push(registry);
    docker("cp","tests/npm-registry.cjs",registry+":/tmp/npm-registry.cjs");
    docker("cp","tests/npm-fixture/.",registry+":/tmp/packages");
    docker("start",registry);
    // Ready, or exited: a registry that could not start is reported with its own output.
    const ready=/^registry ready: ci_npm_fixture, ci_npm_fixture_dep$/m;
    await until(()=>ready.test(logsOf(registry)) || JSON.parse(docker("inspect",registry))[0].State.Status==="exited","fixture registry");
    assert.match(logsOf(registry),ready,"the fixture registry did not start:\n"+logsOf(registry).slice(-2000));
    // A legacy dependency mount blocks npm. Recreate with the same data and no mount to recover.
    const env={CLUSTERIO_NPM_PLUGINS:spec,NPM_CONFIG_REGISTRY:"http://npm-registry:4873/"};
    const target="/clusterio/node_modules/ci_npm_fixture_dep";
    stopHost();
    create(host,report.images.host,[...hostArgs(env),"--tmpfs",target]);docker("start",host);
    assert.equal(await exitCodeOf(host,"mounted dependency"),1);
    const log=logsOf(host);
    assert.ok(log.includes("ERROR: CLUSTERIO_NPM_PLUGINS: npm cannot rename mounted dependencies (EBUSY): "+target));
    assert.ok(log.includes("/clusterio/external_plugins"));
    assert.ok(!log.includes("Installing npm plugins:"),"npm ran despite a mounted dependency");
    remove(host);
    await restartHost(env);
    assert.ok(logsOf(host).includes("Installed "+spec));
    assert.match(local(host,"host","plugin","list"),/ - ci_npm_fixture$/m);
    // npm asked this registry for nothing it does not hold: the plugin, its dependency, and
    // what the image's own @clusterio packages are (it downloads none of those; the registry
    // answers a request for one of their tarballs with 404).
    const requests=logsOf(registry).split("\n").filter(line=>/^[A-Z]+ \//.test(line));
    report.npmRegistryRequests=requests;
    assert.deepEqual(requests.filter(line=>!line.endsWith(" 200")),[],"npm asked the fixture registry for something it does not hold");
    for(const name of ["ci_npm_fixture","ci_npm_fixture_dep"])
      assert.ok(requests.some(line=>line.startsWith("GET /"+name+"/-/")),name+" was not downloaded from the fixture registry");
    // Installed and listed does not mean it loads: @hornwitser/server_select@2.0.1 is both, and its
    // entrypoints do not resolve on Clusterio 2.x. Import the one this host's instances load, by
    // path, as Clusterio's plugin loader does. The fixture's entrypoint imports its dependency.
    docker("exec","--user","clusterio","-w","/clusterio",host,"node","--input-type=module","-e",
      'const {plugin}=await import("ci_npm_fixture");await import("/clusterio/node_modules/ci_npm_fixture/"+plugin.instanceEntrypoint)');
    // Installing a plugin leaves every core package where the image put it.
    const core=docker("exec",host,"sh","-c","cat /clusterio/node_modules/@clusterio/*/package.json | grep '\"version\"' | sort -u");
    assert.equal(core,'"version": "'+report.hostBuildInfo.clusterioVersion+'",');
    // A restart reuses the install; only a recreated container goes back to the registry,
    // which is gone by now.
    remove(registry);
    docker("restart","-t","60",host);await hostReady(host);
    assert.ok(logsOf(host).includes("npm plugins already installed: "+spec));
    // A refused value stops the container before the host goes on. Which values are refused is unit-tested.
    const name=run+"-bad-plugin";
    create(name,report.images.host,["-e","CLUSTERIO_NPM_PLUGINS=../plugin","-e","HOST_NAME=clusterio-host-1"]);docker("start",name);
    assert.equal(await exitCodeOf(name,"refused plugin"),1);
    assert.ok(logsOf(name).includes("ERROR: CLUSTERIO_NPM_PLUGINS: Invalid plugin"));
    assert.ok(!logsOf(name).includes("Waiting for"),"the host went on after a refused plugin");
    remove(name);
    await restartHost();
  }); else if(options.case==="all" || options.case==="npm-plugins") {
    report.cases.push({name:"npm-plugins",status:"unverified",reason:"Needs release-target images"});
    if(options.case==="npm-plugins")throw Error("--case npm-plugins requires release-target images");
  }
  if(options["previous-host"]) await clusterScenario("upgrade",async()=>{
    stopHost();
    const previous=previousImage("host");
    report.previousHostImage=previous;
    const name=run+"-previous-config";
    const dataVolume=run+"-upgrade-data";
    docker("volume","create","--label",label+"="+run,dataVolume);volumes.push(dataVolume);
    // Use the previous host CLI to persist operator settings on a fresh volume.
    const script=`
      const cp=require("node:child_process"), fs=require("node:fs");
      const config="/clusterio/data/config-host.json";
      const cli=["clusterio","/clusterio/node_modules/.bin/clusteriohost","--log-level","error","--config",config,"config"];
      cp.execFileSync("chown",["clusterio:clusterio","/clusterio/data"]);
      cp.execFileSync("gosu",[...cli,"create"],{stdio:"pipe"});
      const token=fs.readFileSync("/clusterio/tokens/clusterio-host-1.token","utf8").trim();
      const id=JSON.parse(Buffer.from(token.split(".")[1],"base64url")).host;
      // Simulate a stale saved ID after token rotation. The candidate must take the token's ID.
      const settings={"host.id":id===1 ? 2 : 1,"host.controller_url":"http://controller:8080/","host.controller_token":token,
        "host.name":"previous-image-operator","host.instances_directory":"/clusterio/data/operator-instances"};
      for(const [key,value] of Object.entries(settings))
        cp.execFileSync("gosu",[...cli,"set",key,"--stdin"],{input:String(value),stdio:"pipe"});
      const saved=JSON.parse(fs.readFileSync(config,"utf8"));
      for(const [key,value] of Object.entries(settings))
        if(saved[key]!==value) throw Error("Previous CLI did not persist "+key);
      fs.mkdirSync("/clusterio/data/operator-instances",{recursive:true});
      fs.writeFileSync("/clusterio/data/operator-instances/keep","retained");
    `;
    docker("create","--name",name,"--label",label+"="+run,"--network","none","--user","root",
      "-v",dataVolume+":/clusterio/data","-v",run+"-controller-tokens:/clusterio/tokens:ro","--entrypoint","node",previous,"-e",script);containers.push(name);
    docker("start","-a",name);assert.equal(JSON.parse(docker("inspect",name))[0].State.ExitCode,0);
    // This case preserves prior-image configuration without the display-name fixture hook.
    create(host,report.images.host,hostArgs({},dataVolume));docker("start",host);await hostReady(host);
    assert.equal(local(host,"host","config","show","host.name"),"previous-image-operator");
    assert.equal(local(host,"host","config","show","host.instances_directory"),"/clusterio/data/operator-instances");
    assert.equal(docker("exec",host,"cat","/clusterio/data/operator-instances/keep"),"retained");
    assert.equal(local(host,"host","config","show","host.id"),String(hostIdOf(token(1))));
    report.upgradeBoundary="Configuration written by previous native CLI, then candidate startup; no game or database migration";
  }); else if(options.case==="all" || options.case==="upgrade") {
    report.cases.push({name:"upgrade",status:"unverified",reason:"No --previous-host supplied"});
    if(options.case==="upgrade")throw Error("--case upgrade requires --previous-host");
  }
  if(options["previous-host"] && options["previous-controller"]) await scenario("cluster-upgrade",async()=>{
    // A cluster created and used by the previous images, then restarted on the candidates.
    const previous={controller:previousImage("controller"),host:previousImage("host")};
    report.previousClusterImages=previous;
    const up=run+"-up", upCtl=up+"-controller", upHost=up+"-host";
    for(const suffix of ["controller-data","controller-tokens","controller-logs","host-data","host-logs"]) {
      docker("volume","create","--label",label+"="+run,up+"-"+suffix);volumes.push(up+"-"+suffix);
    }
    const upCtlArgs=["--network-alias","upgrade-controller","-p","127.0.0.1::8080","-e","INIT_CLUSTERIO_ADMIN=smoke",
      "-e","HOST_COUNT=2","-e","EXPORT_HOST=0",...["data","tokens","logs"].flatMap(s=>["-v",up+"-controller-"+s+":/clusterio/"+s])];
    const upHostArgs=["-e","HOST_NAME=clusterio-host-1","-e","CONTROLLER_URL=http://upgrade-controller:8080/",
      "-v",up+"-host-data:/clusterio/data","-v",up+"-host-logs:/clusterio/logs","-v",up+"-controller-tokens:/clusterio/tokens:ro"];
    create(upCtl,previous.controller,upCtlArgs);docker("start",upCtl);await health(upCtl);
    create(upHost,previous.host,upHostArgs);docker("start",upHost);await health(upHost);
    const before=[token(1,upCtl),token(2,upCtl)];
    const hostId=hostIdOf(before[0]);
    controlOn(upCtl,"instance","create","kept");controlOn(upCtl,"instance","assign","kept",String(hostId));
    for(const name of [upHost,upCtl]) {docker("stop","-t","60",name);remove(name);}
    create(upCtl,report.images.controller,upCtlArgs);docker("start",upCtl);await health(upCtl);
    // The controller registers both hosts during provisioning, before either connects.
    assert.equal(token(1,upCtl),before[0],"a host that had connected must keep its token");
    assert.equal(token(2,upCtl),before[1],"a host that never connected must keep its token");
    assert.equal(await accepted(token(2,upCtl),upCtl),true);
    create(upHost,report.images.host,upHostArgs);docker("start",upHost);await hostReady(upHost);
    assert.equal(local(upHost,"host","config","show","host.id"),String(hostId));
    assert.deepEqual(hosts(upCtl).filter(entry=>entry.connected).map(entry=>entry.id),[hostId]);
    assert.equal(hosts(upCtl).length,2,"the upgrade must not register a host twice");
    assert.equal(JSON.parse(controlOn(upCtl,"instance","list","--output","json")).find(entry=>entry.name==="kept").assignedHost,hostId);
    report.clusterUpgradeBoundary="Controller database, tokens and host configuration written by the previous images, then candidate startup; no instance was started";
  }); else if(options.case==="all" || options.case==="cluster-upgrade") {
    report.cases.push({name:"cluster-upgrade",status:"unverified",reason:"Needs --previous-host and --previous-controller"});
    if(options.case==="cluster-upgrade")throw Error("--case cluster-upgrade requires --previous-host and --previous-controller");
  }
  const {complete, missing}=caseCoverage(cases,report.cases);
  report.coverageComplete=complete;
  const failed=report.cases.filter(entry=>entry.status==="failed");
  if(failed.length) throw Error("Failed acceptance cases: "+failed.map(entry=>entry.name).join(", "));
  if(options.requireComplete && !report.coverageComplete)
    throw Error("--require-complete: cases that did not run: "+[
      ...report.cases.filter(entry=>entry.status!=="passed").map(entry=>entry.name+" ("+entry.reason+")"),
      ...missing.map(name=>name+" (no entry in the report)")].join(", "));
  report.verdict="PASS";
}

if(import.meta.main) {
  const [controllerImage, hostImage, ...flags] = process.argv.slice(2);
  assert.ok(controllerImage && hostImage, "consumer-smoke.mjs CONTROLLER HOST [--plugins names|none] [--case name] [--skip-package] [--require-complete] [--previous-host IMAGE] [--previous-controller IMAGE]");
  for(let i=0;i<flags.length;i++) {
    const key=flags[i];
    if(key==="--skip-package") options.skipPackage=true;
    else if(key==="--require-complete") options.requireComplete=true;
    else if(["--plugins","--case","--previous-host","--previous-controller"].includes(key)) {
      assert.ok(flags[i+1] && !flags[i+1].startsWith("--"), "Missing value for "+key);
      options[key.slice(2)]=flags[++i];
    } else throw Error("Unknown option "+key);
  }
  assert.ok(options.case==="all" || cases.includes(options.case), "Unknown acceptance case");
  assert.ok(!options.requireComplete || options.case==="all", "--require-complete needs every case: drop --case");
  mkdirSync(directory,{recursive:true});
  report.harnessSha256=createHash("sha256")
    .update(readFileSync(new URL(import.meta.url)))
    .update(readFileSync(new URL("./smoke-coverage.cjs",import.meta.url))).digest("hex");
  writeFileSync(hook,'set -eu\n[ "$(id -u)" -ne 0 ]\n/clusterio/node_modules/.bin/clusterio"$CLUSTERIO_ROLE" --log-level error --config "$CLUSTERIO_CONFIG_PATH" config set "$CLUSTERIO_ROLE.allow_remote_updates" false\nif [ "$CLUSTERIO_ROLE" = host ] && [ ! -e /clusterio/data/hook-calls ]; then\n  /clusterio/node_modules/.bin/clusteriohost --log-level error --config "$CLUSTERIO_CONFIG_PATH" config set host.name persisted-operator-name\nfi\nprintf "hook\\n" >> /clusterio/data/hook-calls\n');
  try {await runCases(controllerImage,hostImage);} catch(error) {report.verdict="FAIL";report.error=redact(error.stack);process.exitCode=1;}
  finally {
    const errors=[];
    for(const name of [...containers].reverse()) {
      try {
        owned("container",name);
        captureLog(name);
        docker("rm","-f",name);
      } catch(error){errors.push(error.message);}
    }
    for(const name of volumes) {try{owned("volume",name);docker("volume","rm",name);}catch(error){errors.push(error.message);}}
    if(network) {try{owned("network",run);docker("network","rm",run);}catch(error){errors.push(error.message);}}
    for(const kind of ["container","volume","network"]) {
      try {assert.equal(docker(...(kind==="container"?["ps","-aq"]:[kind,"ls","-q"]),"--filter","label="+label+"="+run),"");}
      catch(error){errors.push(error.message);}
    }
    report.cleanup=errors.length===0;report.cleanupErrors=errors.map(redact);report.finishedAt=new Date().toISOString();
    if(!report.cleanup){report.verdict="FAIL";process.exitCode=1;}
    writeReport();
    console.log(JSON.stringify({verdict:report.verdict,cases:report.cases,cleanup:report.cleanup,error:report.error,report:join(directory,"result.json")},null,2));
  }
}
