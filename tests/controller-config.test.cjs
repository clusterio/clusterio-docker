const { test } = require("node:test");
const assert = require("node:assert/strict");
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { collectSettings, parse } = require("../scripts/controller-config.cjs");

test("collectSettings merges config.json and sorted plugins/*.json, skips examples and protected fields", t => {
	const dir = fs.mkdtempSync(path.join(os.tmpdir(), "controller-config-"));
	t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
	fs.mkdirSync(path.join(dir, "plugins"), { recursive: true });

	fs.writeFileSync(path.join(dir, "config.json"), JSON.stringify({
		_comment: "ignored",
		"controller.auth_secret": "must-never-apply",
		"controller.http_port": 9999,
		"controller.name": "Dev Cluster",
		"chat_relay.load_plugin": false,
	}));
	fs.writeFileSync(path.join(dir, "plugins", "a-asset-library.json"), JSON.stringify({
		"asset_library.run_library": true,
		"asset_library.optional_url": null,
	}));
	fs.writeFileSync(path.join(dir, "plugins", "b-chat-relay.json"), JSON.stringify({
		"chat_relay.load_plugin": true,
		"chat_relay.discord_token": "${TEST_BOT_TOKEN}",
		"chat_relay.channel_routing": { main: "12345", note: "cost $$5" },
	}));
	fs.writeFileSync(path.join(dir, "plugins", "ignored.example.json"), JSON.stringify({
		"should_not.apply": true,
	}));

	const entries = collectSettings(dir, { TEST_BOT_TOKEN: "secret-xyz" });
	assert.deepEqual(entries, [
		["controller.name", "Dev Cluster"],
		["chat_relay.load_plugin", "true"],
		["asset_library.run_library", "true"],
		["asset_library.optional_url", ""],
		["chat_relay.discord_token", "secret-xyz"],
		["chat_relay.channel_routing", JSON.stringify({ main: "12345", note: "cost $5" })],
	]);
});

test("collectSettings fails loudly on unset env placeholder, invalid field name, or bad JSON", t => {
	const dir = fs.mkdtempSync(path.join(os.tmpdir(), "controller-config-err-"));
	t.after(() => fs.rmSync(dir, { recursive: true, force: true }));

	fs.writeFileSync(path.join(dir, "config.json"), JSON.stringify({
		"chat_relay.discord_token": "${MISSING_TOKEN}",
	}));
	assert.throws(() => collectSettings(dir, {}), /MISSING_TOKEN/);

	fs.writeFileSync(path.join(dir, "config.json"), JSON.stringify({
		"not_a_dotted_field": true,
	}));
	assert.throws(() => collectSettings(dir, {}), /expected '<group>\.<field>'/);

	fs.writeFileSync(path.join(dir, "config.json"), "[1, 2, 3]");
	assert.throws(() => collectSettings(dir, {}), /expected a JSON object/);
});

test("parse handles UTF-8 BOM and UTF-16LE (PowerShell 5.1 output)", () => {
	const bom = Buffer.concat([Buffer.from([0xef, 0xbb, 0xbf]), Buffer.from('{"a.b":1}', "utf8")]);
	assert.deepEqual(parse(bom), { "a.b": 1 });

	const utf16 = Buffer.concat([Buffer.from([0xff, 0xfe]), Buffer.from('{"a.b":true}', "utf16le")]);
	assert.deepEqual(parse(utf16), { "a.b": true });
});

test("CLI prints NUL-delimited pairs for shell consumption", t => {
	const dir = fs.mkdtempSync(path.join(os.tmpdir(), "controller-config-cli-"));
	t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
	fs.writeFileSync(path.join(dir, "config.json"), JSON.stringify({ "a.b": "hello world" }));

	const out = execFileSync(process.execPath, [
		path.join(__dirname, "..", "scripts", "controller-config.cjs"),
		"settings",
		dir,
	], { encoding: "utf8" });
	assert.equal(out, "a.b\0hello world\0");
});
