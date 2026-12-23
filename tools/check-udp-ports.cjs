// Compare mapped UDP ports from a single socket. Uses public STUN services.
// Only ports are reported. No credentials, IP addresses or game traffic are read.
const {randomBytes} = require("node:crypto");
const {createSocket} = require("node:dgram");

const servers = [
	["stun.l.google.com", 19302],
	["stun1.l.google.com", 19302],
	["stun.cloudflare.com", 3478],
];
const port = Number(process.argv[2] ?? 0);
if (!Number.isInteger(port) || port < 0 || port > 65535) {
	console.error("Specify a free local UDP port between 1 and 65535 or 0 for automatic selection.");
	process.exit(2);
}

const socket = createSocket("udp4");
const pending = new Map();
const ports = new Set();
const cookie = 0x2112a442;
let done = false;
const deadline = setTimeout(finish, 6000);

function finish() {
	if (done) return;
	done = true;
	clearTimeout(deadline);
	socket.close();
	for (const host of pending.values()) console.error(host, "no response");
	if (ports.size > 1) {
		console.log("Conflicting mapped UDP ports detected.");
		process.exitCode = 1;
	} else if (pending.size || !ports.size) {
		console.log("Incomplete check.");
		process.exitCode = 2;
	} else {
		console.log("Stable mapped UDP port across all three servers.");
	}
}

socket.on("error", error => {
	console.error(error.code);
	finish();
});
socket.on("message", data => {
	if (done || data.length < 20 || data.readUInt16BE(0) !== 0x0101 || data.readUInt32BE(4) !== cookie) return;
	const key = data.subarray(8, 20).toString("hex");
	if (!pending.has(key)) return;
	const end = 20 + data.readUInt16BE(2);
	if (end > data.length) return;
	for (let i = 20; i + 4 <= end;) {
		const type = data.readUInt16BE(i);
		const size = data.readUInt16BE(i + 2);
		if (i + 4 + size > end) return;
		// IPv4 XOR-MAPPED-ADDRESS or MAPPED-ADDRESS.
		if ((type === 0x20 || type === 1) && size === 8 && data[i + 5] === 1) {
			const mapped = data.readUInt16BE(i + 6) ^ (type === 0x20 ? cookie >>> 16 : 0);
			console.log(pending.get(key), mapped);
			ports.add(mapped);
			pending.delete(key);
			if (!pending.size) finish();
			return;
		}
		i += 4 + Math.ceil(size / 4) * 4;
	}
});
socket.bind(port, () => {
	console.log("Local UDP port", socket.address().port);
	for (const [host, remote] of servers) {
		const request = Buffer.alloc(20);
		request.writeUInt16BE(1);
		request.writeUInt32BE(cookie, 4);
		const id = randomBytes(12);
		id.copy(request, 8);
		pending.set(id.toString("hex"), host);
		socket.send(request, remote, host, error => {
			if (error) console.error(host, error.code);
		});
	}
});
