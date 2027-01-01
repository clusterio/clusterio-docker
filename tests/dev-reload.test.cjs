const { test } = require("node:test");
const assert = require("node:assert/strict");
const { spawn, spawnSync } = require("node:child_process");
const fs = require("node:fs");
const http = require("node:http");
const os = require("node:os");
const path = require("node:path");

const SCRIPT = path.resolve(__dirname, "../tools/dev-reload.ps1");
const IS_WIN = process.platform === "win32";

function findPowerShell() {
	for (const cmd of IS_WIN ? ["pwsh.exe", "powershell.exe"] : ["pwsh"]) {
		const probe = spawnSync(cmd, ["-NoProfile", "-Command", "$PSVersionTable.PSVersion.Major"], { encoding: "utf8" });
		if (probe.status === 0) return cmd;
	}
	return null;
}

const PS = findPowerShell();

function makeStubEnv(t, { dockerEnv = "", failIfCalled = false } = {}) {
	const dir = fs.mkdtempSync(path.join(os.tmpdir(), "dev-reload-test-"));
	t.after(() => fs.rmSync(dir, { recursive: true, force: true }));

	const pluginDir = path.join(dir, "demo");
	fs.mkdirSync(pluginDir, { recursive: true });
	fs.writeFileSync(path.join(pluginDir, "package.json"), JSON.stringify({ name: "@example/demo", version: "1.0.0" }));

	const binDir = path.join(dir, "bin");
	fs.mkdirSync(binDir, { recursive: true });
	const logFile = path.join(dir, "docker.log");

	if (IS_WIN) {
		const stub = path.join(binDir, "docker.cmd");
		fs.writeFileSync(
			stub,
			[
				"@echo off",
				`echo %*>> "${logFile}"`,
				failIfCalled ? "exit /b 99" : "",
				'if "%1"=="inspect" (',
				'  if "%2"=="--format" (',
				'    if defined STUB_DOCKER_ENV echo %STUB_DOCKER_ENV%',
				"    exit /b 0",
				"  )",
				"  exit /b 0",
				")",
				"exit /b 0",
				"",
			].filter(Boolean).join("\r\n"),
		);
	} else {
		const stub = path.join(binDir, "docker");
		fs.writeFileSync(
			stub,
			[
				"#!/bin/sh",
				`printf '%s\\n' "$*" >> "${logFile}"`,
				failIfCalled ? "exit 99" : "",
				'if [ "$1" = "inspect" ] && [ "$2" = "--format" ]; then',
				'  [ -n "${STUB_DOCKER_ENV:-}" ] && printf "%s\\n" "$STUB_DOCKER_ENV"',
				"  exit 0",
				"fi",
				"exit 0",
				"",
			].filter(Boolean).join("\n"),
		);
		fs.chmodSync(stub, 0o755);
	}

	const env = {
		...process.env,
		PATH: `${binDir}${path.delimiter}${process.env.PATH || ""}`,
		STUB_DOCKER_ENV: dockerEnv,
	};
	if (IS_WIN && !String(env.PATHEXT || "").toUpperCase().includes(".CMD")) {
		env.PATHEXT = `.CMD;${env.PATHEXT || ".EXE"}`;
	}

	function readCalls() {
		if (!fs.existsSync(logFile)) return [];
		return fs.readFileSync(logFile, "utf8").split(/\r?\n/).map(line => line.trim()).filter(Boolean);
	}

	return { pluginDir, env, readCalls };
}

function runDevReload(args, env) {
	return new Promise((resolve, reject) => {
		const child = spawn(PS, ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", SCRIPT, ...args], {
			env,
			stdio: ["ignore", "pipe", "pipe"],
		});
		let stdout = "";
		let stderr = "";
		child.stdout.setEncoding("utf8");
		child.stderr.setEncoding("utf8");
		child.stdout.on("data", chunk => { stdout += chunk; });
		child.stderr.on("data", chunk => { stderr += chunk; });
		child.on("error", reject);
		child.on("close", status => resolve({ status, stdout, stderr }));
	});
}

async function startPluginServer(t) {
	const server = http.createServer((req, res) => {
		if (req.url === "/api/plugins") {
			res.writeHead(200, { "Content-Type": "application/json" });
			res.end(JSON.stringify([
				{ name: "demo", npmPackage: "@example/demo", version: "1.0.0", loaded: true, enabled: true, web: { main: "demo.js" } },
			]));
			return;
		}
		res.writeHead(404).end();
	});
	await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
	t.after(() => server.close());
	return `http://127.0.0.1:${server.address().port}`;
}

test("dev-reload -DryRun stays offline and reports web reload flag as unverified", { skip: !PS }, async t => {
	const { pluginDir, env, readCalls } = makeStubEnv(t, { failIfCalled: true });
	const res = await runDevReload(
		["-PluginPath", pluginDir, "-Layer", "web", "-ControllerContainer", "dry-run-no-controller", "-NoBuild", "-DryRun"],
		env,
	);
	assert.equal(res.status, 0, res.stderr || res.stdout);
	assert.deepEqual(readCalls(), []);
	assert.doesNotMatch(res.stdout, /CLUSTERIO_DEV_WEB_RELOAD=true detected/);
	assert.match(res.stdout, /unverified/i);
	assert.match(res.stdout, /skip controller restart/i);
	assert.match(res.stdout, /docker restart dry-run-no-controller/i);
});

test("dev-reload web skips controller restart when CLUSTERIO_DEV_WEB_RELOAD=true", { skip: !PS }, async t => {
	const url = await startPluginServer(t);
	const { pluginDir, env, readCalls } = makeStubEnv(t, { dockerEnv: "CLUSTERIO_DEV_WEB_RELOAD=true" });
	const res = await runDevReload(
		["-PluginPath", pluginDir, "-Layer", "web", "-ControllerContainer", "fake-ctl", "-NoBuild", "-ControllerUrl", url],
		env,
	);
	assert.equal(res.status, 0, res.stderr || res.stdout);
	const calls = readCalls();
	assert.equal(calls.some(c => c.startsWith("restart ")), false, `Unexpected restart call: ${calls.join("; ")}`);
	assert.match(res.stdout, /skipping controller restart/i);
});

test("dev-reload web restarts only controller when CLUSTERIO_DEV_WEB_RELOAD is absent", { skip: !PS }, async t => {
	const url = await startPluginServer(t);
	const { pluginDir, env, readCalls } = makeStubEnv(t, { dockerEnv: "" });
	const res = await runDevReload(
		["-PluginPath", pluginDir, "-Layer", "web", "-ControllerContainer", "fake-ctl", "-HostContainers", "fake-host", "-NoBuild", "-ControllerUrl", url],
		env,
	);
	assert.equal(res.status, 0, res.stderr || res.stdout);
	const restarts = readCalls().filter(c => c.startsWith("restart "));
	assert.deepEqual(restarts, ["restart fake-ctl"]);
});
