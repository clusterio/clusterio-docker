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

// Insert the read at the start of the loop. Keep the native route's
// manifest checks, response shape and dev-plugin precedence intact.
const FROM = [
	"function getPlugins(req, res) {",
	"    let plugins = [];",
	"    for (let pluginInfo of req.app.locals.controller.pluginInfos) {",
].join("\n");

const TO = String.raw`async ${FROM} ${MARKER}
        try {
            let manifestTarget;
            if (pluginInfo.webStaticPath) {
                manifestTarget = path.join(pluginInfo.webStaticPath, "..", "manifest.json");
            } else if (path.isAbsolute(pluginInfo.requirePath)) {
                manifestTarget = path.join(pluginInfo.requirePath, "dist", "web", "manifest.json");
            } else {
                manifestTarget = new URL(import.meta.resolve(pluginInfo.requirePath.replace(/\/+$/, "") + "/dist/web/manifest.json"));
            }
            pluginInfo.manifest = JSON.parse(await fs.readFile(manifestTarget, "utf8"));
        } catch {
            // Keep the last valid manifest while a watch build is mid-write.
        }`;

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
		if (normalized.includes("\n" + FROM) || normalized.startsWith(FROM)) {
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
