const { test } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { pathToFileURL } = require("node:url");
const { applyPatch, MARKER } = require("../scripts/patches/dev-web-manifest-reload.js");

const ROUTES_FIXTURE = `import fs from "node:fs/promises";
import path from "path";

const lib = { pluginNeedsWebBuild: info => Boolean(info.webEntrypoint) };
export function stripStaticPrefix(bundlePath) {
    return bundlePath.replace(/^static\\//, "");
}

function getPlugins(req, res) {
    let plugins = [];
    for (let pluginInfo of req.app.locals.controller.pluginInfos) {
        let name = pluginInfo.name;
        const loaded = req.app.locals.controller.loadedPlugins.has(pluginInfo);
        const enabled = loaded && req.app.locals.controller.config.get(\`\${pluginInfo.name}.load_plugin\`);
        // Clusterio 2.1.2 emits a multi-line TypeScript comment here.
        // Comments must not disable the patch.
        let web = { main: undefined, error: undefined };
        let devPlugins = req.app.locals.devPlugins;
        if (devPlugins && devPlugins.has(name)) {
            web.main = devPlugins.get(name);
        }
        else if (pluginInfo.manifest) {
            web.main = pluginInfo.manifest.main;
            if (!web.main) {
                web.error = "Incompatible dist/web/manifest.json, the plugin must be rebuilt with Vite";
            }
        }
        else if (lib.pluginNeedsWebBuild(pluginInfo)) {
            web.error = "Missing dist/web/manifest.json";
        }
        if (web.main) {
            web.main = stripStaticPrefix(web.main);
        }
        plugins.push({ name, version: pluginInfo.version, enabled, loaded, web, npmPackage: pluginInfo.npmPackage });
    }
    res.send(plugins);
}

export { getPlugins };
`;

test("dev-web-manifest-reload applies cleanly, is idempotent, and refreshes manifest.json live", async t => {
	const dir = fs.mkdtempSync(path.join(os.tmpdir(), "dev-web-reload-"));
	t.after(() => fs.rmSync(dir, { recursive: true, force: true }));

	const routesFile = path.join(dir, "routes.mjs");
	fs.writeFileSync(routesFile, ROUTES_FIXTURE);

	const logs = [];
	const first = applyPatch([routesFile], msg => logs.push(msg));
	assert.equal(first.status, "applied");
	assert.ok(fs.readFileSync(routesFile, "utf8").includes(MARKER));

	const second = applyPatch([routesFile], msg => logs.push(msg));
	assert.equal(second.status, "already-applied");

	// Create a fake plugin directory with dist/web/manifest.json
	const pluginDir = path.join(dir, "my_plugin");
	const manifestFile = path.join(pluginDir, "dist", "web", "manifest.json");
	fs.mkdirSync(path.dirname(manifestFile), { recursive: true });
	fs.writeFileSync(manifestFile, JSON.stringify({ main: "static/bundle-v1.js" }));

	const { getPlugins } = await import(pathToFileURL(routesFile).href);
	const pluginInfo = {
		name: "my_plugin",
		version: "1.0.0",
		npmPackage: "@example/my-plugin",
		requirePath: "./my_plugin",
		webEntrypoint: "./web/index.tsx",
		manifest: { main: "static/bundle-v1.js" },
	};
	const req = {
		app: {
			locals: {
				controller: {
					pluginInfos: [pluginInfo],
					loadedPlugins: new Set([pluginInfo]),
					config: { get: () => true },
				},
			},
		},
	};

	const call = async () => {
		let sent;
		let nextErr;
		await getPlugins(req, { send: payload => { sent = payload; } }, err => { nextErr = err; });
		assert.equal(nextErr, undefined);
		return sent;
	};

	const v1 = await call();
	assert.equal(v1[0].web.main, "bundle-v1.js");

	// Simulate a Vite rebuild writing a new hashed bundle filename
	fs.writeFileSync(manifestFile, JSON.stringify({ main: "static/bundle-v2.js" }));
	const v2 = await call();
	assert.equal(v2[0].web.main, "bundle-v2.js");

	// Simulate a transient mid-write partial JSON: keeps the last valid manifest without throwing
	fs.writeFileSync(manifestFile, "{ \"main\": ");
	const midWrite = await call();
	assert.equal(midWrite[0].web.main, "bundle-v2.js");
});

test("dev-web-manifest-reload degrades safely when upstream pattern changes or file is missing", t => {
	const dir = fs.mkdtempSync(path.join(os.tmpdir(), "dev-web-reload-noop-"));
	t.after(() => fs.rmSync(dir, { recursive: true, force: true }));

	const routesFile = path.join(dir, "routes.js");
	fs.writeFileSync(routesFile, "export function getPlugins() { /* upstream changed */ }\n");

	const logs = [];
	const skipped = applyPatch([routesFile], msg => logs.push(msg));
	assert.equal(skipped.status, "skipped");
	assert.match(logs[0], /pattern not found/);

	const missing = applyPatch([path.join(dir, "nope.js")], () => {});
	assert.equal(missing.status, "not-found");
});
