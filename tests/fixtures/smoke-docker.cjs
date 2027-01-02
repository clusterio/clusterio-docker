// Preloaded only in the smoke CLI child. Simulate the two overrides restarts
// and optionally interrupt the run as Docker removes the last host.
const childProcess = require("node:child_process");
const {syncBuiltinESMExports} = require("node:module");

let run, lastHost = false;
childProcess.execFileSync = (command, args) => {
  if (command !== "docker") throw Error("Unexpected command " + command);
  const [action, sub] = args;
  if (args.includes("--label")) run = args[args.indexOf("--label") + 1].split("=")[1];
  if (action === "image") return args[2];
  if (action === "run" && args.includes("cat")) return '{"clusterioTarget":"release"}';
  if (action === "start" && sub === "-a") return '{"plugins":[]}';
  if (action === "inspect") return '[{"State":{"ExitCode":0,"Health":{"Status":"healthy"}}}]';
  if (sub === "inspect") {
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
  const prefix = args.at(-1) === run + "-host" ? "x".repeat(140000) : "";
  return {stdout:prefix + "tail " + args[2], stderr:"diagnostic eyJfixture.payload.signature", status:0};
};
syncBuiltinESMExports();
