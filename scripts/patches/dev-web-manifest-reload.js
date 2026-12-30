// Dev web-manifest reload patch (opt-in via CLUSTERIO_DEV_WEB_RELOAD=true).
//
// Clusterio loads each plugin's `dist/web/manifest.json` once at controller startup
// (Controller.ts) and serves that cached manifest from `/api/plugins` (routes.ts).
// Express already serves each plugin's `dist/web/static/` directory directly from disk,
// so refreshing `manifest.json` on `/api/plugins` lets plugin Web UI rebuilds (e.g.
// `vite build --watch` on a bind-mounted plugin) take effect on browser refresh with
// zero controller restart.
//
// Applied at controller startup ONLY when CLUSTERIO_DEV_WEB_RELOAD=true (idempotent,
// re-applies after image pulls). Safe no-op with a log line if the upstream pattern
// changes (e.g. once native dev web-manifest reload lands in Clusterio core).
"use strict";
const fs = require("fs");

const DEFAULT_CANDIDATES = [
	// release target: npm-installed package
	"/clusterio/node_modules/@clusterio/controller/dist/node/src/routes.js",
	// custom target: vendored monorepo layout
	"/clusterio/packages/controller/dist/node/src/routes.js",
];

const MARKER = "/* dev-web-manifest-reload */";

const FROM = [
	"function getPlugins(req, res) {",
	"    let plugins = [];",
	"    for (let pluginInfo of req.app.locals.controller.pluginInfos) {",
	"        let name = pluginInfo.name;",
	"        const loaded = req.app.locals.controller.loadedPlugins.has(pluginInfo);",
	"        const enabled = loaded && req.app.locals.controller.config.get(`${pluginInfo.name}.load_plugin`);",
	"        let web = { main: undefined, error: undefined };",
	"        let devPlugins = req.app.locals.devPlugins;",
	"        if (devPlugins && devPlugins.has(name)) {",
	"            web.main = devPlugins.get(name);",
	"        }",
	"        else if (pluginInfo.manifest) {",
	"            web.main = pluginInfo.manifest.main;",
	"            if (!web.main) {",
	"                web.error = \"Incompatible dist/web/manifest.json, the plugin must be rebuilt with Vite\";",
	"            }",
	"        }",
	"        else if (lib.pluginNeedsWebBuild(pluginInfo)) {",
	"            web.error = \"Missing dist/web/manifest.json\";",
	"        }",
	"        if (web.main) {",
	"            web.main = stripStaticPrefix(web.main);",
	"        }",
	"        plugins.push({ name, version: pluginInfo.version, enabled, loaded, web, npmPackage: pluginInfo.npmPackage });",
	"    }",
	"    res.send(plugins);",
	"}",
].join("\n");

const TO = [
	`async function getPlugins(req, res, next) { ${MARKER}`,
	"    try {",
	"        let plugins = [];",
	"        for (let pluginInfo of req.app.locals.controller.pluginInfos) {",
	"            let name = pluginInfo.name;",
	"            const loaded = req.app.locals.controller.loadedPlugins.has(pluginInfo);",
	"            const enabled = loaded && req.app.locals.controller.config.get(`${pluginInfo.name}.load_plugin`);",
	"            let web = { main: undefined, error: undefined };",
	"            let devPlugins = req.app.locals.devPlugins;",
	"            if (devPlugins && devPlugins.has(name)) {",
	"                web.main = devPlugins.get(name);",
	"            }",
	"            else {",
	"                try {",
	"                    let manifestTarget;",
	"                    if (pluginInfo.webStaticPath) {",
	"                        manifestTarget = path.join(pluginInfo.webStaticPath, \"..\", \"manifest.json\");",
	"                    }",
	"                    else if (path.isAbsolute(pluginInfo.requirePath)) {",
	"                        manifestTarget = path.join(pluginInfo.requirePath, \"dist\", \"web\", \"manifest.json\");",
	"                    }",
	"                    else {",
	"                        const manifestUrl = import.meta.resolve(pluginInfo.requirePath.replace(/\\/+$/, \"\") + \"/dist/web/manifest.json\");",
	"                        manifestTarget = manifestUrl.startsWith(\"file://\") ? new URL(manifestUrl) : manifestUrl;",
	"                    }",
	"                    pluginInfo.manifest = JSON.parse(await fs.readFile(manifestTarget, \"utf8\"));",
	"                }",
	"                catch {",
	"                    // Keep the last valid manifest if a watch build is mid-write, or leave undefined if never built.",
	"                }",
	"                if (pluginInfo.manifest) {",
	"                    web.main = pluginInfo.manifest.main;",
	"                    if (!web.main) {",
	"                        web.error = \"Incompatible dist/web/manifest.json, the plugin must be rebuilt with Vite\";",
	"                    }",
	"                }",
	"                else if (lib.pluginNeedsWebBuild(pluginInfo)) {",
	"                    web.error = \"Missing dist/web/manifest.json\";",
	"                }",
	"            }",
	"            if (web.main) {",
	"                web.main = stripStaticPrefix(web.main);",
	"            }",
	"            plugins.push({ name, version: pluginInfo.version, enabled, loaded, web, npmPackage: pluginInfo.npmPackage });",
	"        }",
	"        res.send(plugins);",
	"    }",
	"    catch (err) {",
	"        next(err);",
	"    }",
	"}",
].join("\n");

function applyPatch(candidates = DEFAULT_CANDIDATES, log = console.log) {
	for (const target of candidates) {
		let src;
		try {
			src = fs.readFileSync(target, "utf8");
		} catch {
			continue;
		}
		const normalized = src.replace(/\r\n/g, "\n");
		if (normalized.includes(MARKER)) {
			log(`[dev-web-manifest-reload] already applied (${target})`);
			return { status: "already-applied", target };
		}
		if (normalized.includes(FROM)) {
			const updated = normalized.replace(FROM, TO);
			fs.writeFileSync(target, updated);
			log(`[dev-web-manifest-reload] applied (${target}) — /api/plugins now refreshes dist/web/manifest.json`);
			return { status: "applied", target };
		}
		log(`[dev-web-manifest-reload] pattern not found in ${target} (core changed/fixed upstream?) — skipping, controller starts normally`);
		return { status: "skipped", target };
	}
	log("[dev-web-manifest-reload] routes.js not found in known layouts — skipping");
	return { status: "not-found", target: null };
}

if (require.main === module) {
	try {
		applyPatch();
	} catch (err) {
		console.log("[dev-web-manifest-reload] non-fatal:", err && err.message);
	}
}

module.exports = { applyPatch, MARKER };
