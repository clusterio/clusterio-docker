// Preloaded only in the smoke CLI child. Simulate the two overrides restarts
// and optionally interrupt the run as Docker removes the last host.
const childProcess = require("node:child_process");
const {syncBuiltinESMExports} = require("node:module");

let run, lastHost = false, terminalState = process.env.SMOKE_TERMINAL_STATE;
let logFailure = process.env.SMOKE_LOG_FAILURE;
childProcess.execFileSync = (command, args) => {
  if (command !== "docker") throw Error("Unexpected command " + command);
  const [action, sub] = args;
  if (args.includes("--label")) run = args[args.indexOf("--label") + 1].split("=")[1];
  if (action === "image") return args[2];
  if (action === "run" && args.includes("cat")) return '{"clusterioTarget":"release"}';
  if (action === "start" && sub === "-a") return '{"plugins":[]}';
  if (action === "inspect") {
    if (lastHost && sub === run + "-host" && terminalState) {
      // A retry would see a healthy replacement and hide the original exit.
      const Status = terminalState;
      terminalState = undefined;
      return JSON.stringify([{State:{Status, ExitCode:17}}]);
    }
    return '[{"State":{"ExitCode":0,"Health":{"Status":"healthy"}}}]';
  }
  if (sub === "inspect") {
    if (lastHost && args[2] === run + "-host" && logFailure === "ownership") {
      logFailure = undefined;
      throw Object.assign(Error("inspect failed"), {status:1, stderr:"inspect denied eyJfixture.payload.signature"});
    }
    const Labels = {"clusterio-docker.smoke":run};
    return JSON.stringify([{Labels, Config:{Labels}}]);
  }
  if (action === "create" && args.includes(run + "-host")) {
    lastHost = !args.some(arg => arg.startsWith("CONTROLLER_URL="));
  }
  if (action === "exec" && args.at(-1) === "host.controller_url") {
    return lastHost && process.env.LOSE_OVERRIDE ? "http://controller:8080/" : "http://alternate:8080/";
  }
  if (action === "exec" && args.at(-1) === "host.factorio_port_range") return "35100-35199";
  if (action === "rm" && args.at(-1) === run + "-host" && lastHost && process.env.INTERRUPT_CLEANUP) {
    process.exit(86);
  }
  return "";
};
childProcess.spawnSync = (command, args) => {
  if (command !== "docker" || args[0] !== "logs") throw Error("Unexpected log command");
  if (!args.includes("--tail")) return {stdout:"Started host", stderr:"", status:0};
  if (args.at(-1) === run + "-host" && logFailure) {
    const failure = logFailure;
    logFailure = undefined;
    if (failure === "throw") throw Error("capture failed eyJfixture.payload.signature");
    if (failure === "error") return {error:Error("spawn failed eyJfixture.payload.signature"), status:null};
    if (failure === "signal") return {signal:"SIGTERM", status:null};
    if (failure === "exit") return {status:23};
  }
  const prefix = args.at(-1) === run + "-host" ? "x".repeat(140000) : "";
  return {stdout:prefix + "tail " + args[2], stderr:"diagnostic eyJfixture.payload.signature", status:0};
};
syncBuiltinESMExports();
