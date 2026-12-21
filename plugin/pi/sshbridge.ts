/**
 * sshbridge for pi: the user's paired machines as context, footer status,
 * tools to run commands and copy files there, a guard for commands that need
 * a human, and remote mode (`/peer NAME`, `--peer NAME`) that sends pi's
 * read, write, edit, bash, ls, find and grep tools to a peer. A tool another
 * extension already provides is left to it and blocked in remote mode, as it
 * would act on this machine.
 *
 * Everything goes through the `sshbridge` binary, so paths in the local home
 * become the peer's home and connections are the daemon's persistent ones.
 */

import { spawn } from "node:child_process";
import { homedir } from "node:os";
import { posix } from "node:path";
import { fileURLToPath } from "node:url";
import { Type } from "typebox";
import {
	type BashOperations,
	createBashToolDefinition,
	createEditToolDefinition,
	createFindToolDefinition,
	createGrepToolDefinition,
	createLsToolDefinition,
	createReadToolDefinition,
	createWriteToolDefinition,
	DEFAULT_MAX_BYTES,
	DEFAULT_MAX_LINES,
	type EditOperations,
	type ExtensionAPI,
	type ExtensionContext,
	type FindOperations,
	formatSize,
	isToolCallEventType,
	type LsOperations,
	type ReadOperations,
	truncateLine,
	truncateTail,
	type WriteOperations,
} from "@earendil-works/pi-coding-agent";
import { guard } from "../shared/guard.ts";

const BINARY = "sshbridge";
// Context and footer are refreshed at most this often.
const REFRESH_MS = 30_000;
// Exit status `sshbridge run` reports when ssh itself failed.
const SSH_FAILED = 255;
const IMAGE_TYPES = ["image/jpeg", "image/png", "image/gif", "image/webp"];
const GREP_LIMIT = 100;
const FIND_LIMIT = 1000;

interface PeerStatus {
	name: string;
	route?: string | null;
	online?: boolean;
}

interface Result {
	code: number;
	stdout: Buffer;
	stderr: string;
}

interface RunOptions {
	input?: string | Buffer;
	signal?: AbortSignal;
	onData?: (data: Buffer) => void;
}

// Runs `sshbridge ARGS...`; resolves with its exit status and output.
function sshbridge(args: string[], options: RunOptions = {}): Promise<Result> {
	return new Promise((resolve, reject) => {
		const child = spawn(BINARY, args, { stdio: [options.input === undefined ? "ignore" : "pipe", "pipe", "pipe"] });
		const out: Buffer[] = [];
		let err = "";
		const onAbort = () => child.kill();
		options.signal?.addEventListener("abort", onAbort, { once: true });
		child.stdout.on("data", (data: Buffer) => {
			out.push(data);
			options.onData?.(data);
		});
		child.stderr.on("data", (data: Buffer) => {
			err += data.toString();
			options.onData?.(data);
		});
		child.on("error", (error: NodeJS.ErrnoException) => {
			options.signal?.removeEventListener("abort", onAbort);
			reject(error.code === "ENOENT" ? new Error("sshbridge is not installed on this machine") : error);
		});
		child.on("close", (code, signal) => {
			options.signal?.removeEventListener("abort", onAbort);
			if (options.signal?.aborted) return reject(new Error("aborted"));
			resolve({ code: code ?? (signal ? 128 + 15 : 1), stdout: Buffer.concat(out), stderr: err });
		});
		if (options.input !== undefined) child.stdin?.end(options.input);
	});
}

// Runs bash *script* on *peer* with positional *args* ($1...). Arguments that
// are paths in the local home reach the peer as paths in its home.
function onPeer(peer: string, script: string, args: string[], options: RunOptions = {}): Promise<Result> {
	return sshbridge(["run", peer, "bash", "-c", script, "sshbridge", ...args], options);
}

// Like `onPeer`, but throws with the peer's error message unless the script succeeds.
async function check(peer: string, script: string, args: string[], options: RunOptions = {}): Promise<Buffer> {
	const result = await onPeer(peer, script, args, options);
	if (result.code === 0) return result.stdout;
	const message = result.stderr.replace(/^sshbridge: /, "").trim();
	if (result.code === SSH_FAILED) throw new Error(`cannot reach ${peer}: ${message || "ssh failed"}`);
	throw new Error(message || `${peer}: exit ${result.code}`);
}

// Runs `test FLAGS... PATH` on the peer.
async function test(peer: string, path: string, ...flags: string[]): Promise<boolean> {
	const script = `${flags.map((flag) => `test ${flag} "$1"`).join(" && ")}`;
	const result = await onPeer(peer, script, [path]);
	if (result.code === SSH_FAILED) throw new Error(`cannot reach ${peer}: ${result.stderr.trim()}`);
	return result.code === 0;
}

function readOps(peer: string): ReadOperations {
	return {
		readFile: (path) => check(peer, 'cat -- "$1"', [path]),
		access: async (path) => {
			if (!(await test(peer, path, "-r"))) throw new Error(`${peer}: cannot read ${path}`);
		},
		detectImageMimeType: async (path) => {
			const type = (await check(peer, 'file --mime-type -b -- "$1"', [path]).catch(() => Buffer.alloc(0))).toString().trim();
			return IMAGE_TYPES.includes(type) ? type : null;
		},
	};
}

function writeOps(peer: string): WriteOperations {
	return {
		writeFile: async (path, content) => {
			await check(peer, 'cat > "$1"', [path], { input: content });
		},
		mkdir: async (dir) => {
			await check(peer, 'mkdir -p -- "$1"', [dir]);
		},
	};
}

function editOps(peer: string): EditOperations {
	const read = readOps(peer);
	return {
		readFile: read.readFile,
		writeFile: writeOps(peer).writeFile,
		access: async (path) => {
			if (!(await test(peer, path, "-r", "-w"))) throw new Error(`${peer}: cannot edit ${path}`);
		},
	};
}

// Runs commands in the peer's copy of the directory, or its home when the
// peer has none (with a note on stderr).
function bashOps(peer: string): BashOperations {
	const script = 'cd -- "$1" 2>/dev/null || { echo "sshbridge: $1 does not exist on $(hostname); running in ~" >&2; cd; }; eval "$2"';
	return {
		exec: (command, cwd, { onData, signal, timeout }) => {
			const controller = new AbortController();
			const onAbort = () => controller.abort();
			signal?.addEventListener("abort", onAbort, { once: true });
			let timedOut = false;
			const timer = timeout
				? setTimeout(() => {
						timedOut = true;
						controller.abort();
					}, timeout * 1000)
				: undefined;
			return onPeer(peer, script, [cwd, command], { onData, signal: controller.signal })
				.then((result) => ({ exitCode: result.code }))
				.catch((error) => {
					throw timedOut ? new Error(`timeout:${timeout}`) : error;
				})
				.finally(() => {
					clearTimeout(timer);
					signal?.removeEventListener("abort", onAbort);
				});
		},
	};
}

// Lists a directory with one remote call and answers `stat` for its entries
// from that listing.
function lsOps(peer: string): LsOperations {
	const directories = new Map<string, boolean>();
	const stat = async (path: string) => {
		let isDirectory = directories.get(path);
		if (isDirectory === undefined) {
			if (!(await test(peer, path, "-e"))) throw new Error(`Path not found: ${path}`);
			isDirectory = await test(peer, path, "-d");
			directories.set(path, isDirectory);
		}
		return { isDirectory: () => isDirectory };
	};
	return {
		exists: async (path) => directories.has(path) || (await test(peer, path, "-e")),
		stat,
		readdir: async (path) => {
			const listing = (await check(peer, 'find "$1" -mindepth 1 -maxdepth 1 -printf "%y %f\\0"', [path])).toString();
			return listing
				.split("\0")
				.filter(Boolean)
				.map((entry) => {
					const name = entry.slice(2);
					directories.set(posix.join(path, name), entry[0] === "d");
					return name;
				});
		},
	};
}

// Globs with fd (or fdfind) on the peer, else with find matching the name.
function findOps(peer: string): FindOperations {
	const script = `
		dir=$1 pattern=$2 limit=$3; shift 3
		cd -- "$dir" || exit 1
		fd=$(command -v fd || command -v fdfind)
		if [ -n "$fd" ]; then
			set -- "$@" --color=never --hidden --glob --max-results "$limit"
			case $pattern in */*) set -- "$@" --full-path; pattern="**/$pattern" ;; esac
			exec "$fd" "$@" -- "$pattern" .
		fi
		case $pattern in */*) test=-path; pattern="./$pattern" ;; *) test=-name ;; esac
		find . \\( -name .git -o -name node_modules \\) -prune -o $test "$pattern" -print | head -n "$limit" | sed "s|^\\./||"`;
	return {
		exists: (path) => test(peer, path, "-e"),
		glob: async (pattern, cwd, { ignore, limit }) => {
			const excludes = ignore.flatMap((glob) => ["--exclude", glob.replace(/^\*\*\//, "").replace(/\/\*\*$/, "")]);
			const output = (await check(peer, script, [cwd, pattern, String(limit), ...excludes])).toString();
			return output.split("\n").filter(Boolean);
		},
	};
}

interface GrepParams {
	pattern: string;
	path?: string;
	glob?: string;
	ignoreCase?: boolean;
	literal?: boolean;
	context?: number;
	limit?: number;
}

// Searches with rg on the peer; output matches pi's grep tool.
async function grepOnPeer(peer: string, cwd: string, params: GrepParams, signal?: AbortSignal): Promise<string> {
	const limit = Math.max(1, Math.floor(params.limit ?? GREP_LIMIT));
	const args = ["--no-config", "--json", "--line-number", "--color=never", "--hidden"];
	if (params.ignoreCase) args.push("--ignore-case");
	if (params.literal) args.push("--fixed-strings");
	if (params.glob) args.push("--glob", params.glob.replace(/^(!?)(?:\.\/)+/, "$1"));
	if (params.context && params.context > 0) args.push("--context", String(Math.floor(params.context)));
	const target = params.path ? posix.resolve(cwd, params.path) : cwd;
	const script = `
		command -v rg >/dev/null || { echo "rg is not installed on $(hostname); use bash with grep -rn" >&2; exit 2; }
		target=$1 pattern=$2; shift 2
		if [ -d "$target" ]; then cd -- "$target" && exec rg "$@" -- "$pattern" .; fi
		test -e "$target" || { echo "Path not found: $target" >&2; exit 2; }
		exec rg "$@" -- "$pattern" "$target"`;
	const result = await onPeer(peer, script, [target, params.pattern, ...args], { signal });
	if (result.code === SSH_FAILED) throw new Error(`cannot reach ${peer}: ${result.stderr.trim()}`);
	if (result.code > 1) throw new Error(result.stderr.trim() || `rg failed on ${peer}`);

	const lines: string[] = [];
	let matches = 0;
	let bytes = 0;
	let truncatedLines = false;
	let limited = false;
	let lastFile: string | undefined;
	for (const raw of result.stdout.toString().split("\n")) {
		if (!raw) continue;
		const event = JSON.parse(raw);
		if (event.type !== "match" && event.type !== "context") continue;
		if (event.type === "match" && ++matches > limit) {
			limited = true;
			break;
		}
		const file = (event.data.path.text as string).replace(/^\.\//, "");
		if (lastFile !== undefined && file !== lastFile && params.context) lines.push("--");
		lastFile = file;
		const { text, wasTruncated } = truncateLine((event.data.lines.text ?? "").replace(/\r?\n$/, ""));
		truncatedLines ||= wasTruncated;
		const separator = event.type === "match" ? ":" : "-";
		const line = `${file}${separator}${event.data.line_number}${separator} ${text}`;
		bytes += line.length + 1;
		if (bytes > DEFAULT_MAX_BYTES) break;
		lines.push(line);
	}
	if (lines.length === 0) return "No matches found";
	const notices: string[] = [];
	if (limited) notices.push(`${limit} matches limit reached. Use limit=${limit * 2} for more, or refine pattern`);
	if (bytes > DEFAULT_MAX_BYTES) notices.push(`${formatSize(DEFAULT_MAX_BYTES)} limit reached`);
	if (truncatedLines) notices.push("Some lines truncated. Use read tool to see full lines");
	return lines.join("\n") + (notices.length ? `\n\n[${notices.join(". ")}]` : "");
}

// Drops terminal control sequences from sshbridge's job progress lines.
function plain(text: string): string {
	return text.replace(/\x1b\[[0-9;]*[A-Za-z]/g, "").replace(/\r/g, "\n").replace(/\n{2,}/g, "\n");
}

function tail(text: string): string {
	const truncation = truncateTail(text, { maxLines: DEFAULT_MAX_LINES, maxBytes: DEFAULT_MAX_BYTES });
	if (!truncation.truncated) return truncation.content;
	return `[Showing the last ${truncation.outputLines} of ${truncation.totalLines} lines]\n${truncation.content}`;
}

export default function (pi: ExtensionAPI) {
	const cwd = process.cwd();
	let peer: string | undefined;
	let peers: PeerStatus[] = [];
	let context = "";
	let refreshedAt = 0;
	let timer: ReturnType<typeof setInterval> | undefined;
	let ui: ExtensionContext["ui"] | undefined;

	pi.registerFlag("peer", { description: "Run pi's file and shell tools on this paired sshbridge peer", type: "string" });

	async function refresh(force = false): Promise<void> {
		if (!force && Date.now() - refreshedAt < REFRESH_MS) return;
		refreshedAt = Date.now();
		const [text, status] = await Promise.all([
			sshbridge(["context"]).catch(() => undefined),
			sshbridge(["status", "--json"]).catch(() => undefined),
		]);
		context = text?.code === 0 ? text.stdout.toString().trim() : "";
		if (status?.code === 0) {
			peers = (JSON.parse(status.stdout.toString()).peers ?? []) as PeerStatus[];
		} else {
			const paired = await sshbridge(["status", "--paired", "--json"]).catch(() => undefined);
			peers = paired?.code === 0 ? (JSON.parse(paired.stdout.toString()) as PeerStatus[]).map(({ name }) => ({ name })) : [];
		}
		showStatus(status !== undefined && status.code !== 0);
	}

	function showStatus(down = false): void {
		if (!ui) return;
		if (peers.length === 0 && !peer) return ui.setStatus("sshbridge", undefined);
		const routes = peers.map((p) => `${p.name} ${p.route ?? (p.online ? "online" : "offline")}`).join(" · ");
		const parts = [peer ? ui.theme.fg("accent", `on ${peer}`) : undefined, down ? "sshbridge daemon down" : routes];
		ui.setStatus("sshbridge", `⇄ ${parts.filter(Boolean).join(" · ")}`);
	}

	function paired(name: string): boolean {
		return peers.some((p) => p.name === name);
	}

	async function usePeer(name: string | undefined, ctx: ExtensionContext): Promise<void> {
		if (name && name !== "local") {
			await refresh(true);
			if (!paired(name)) throw new Error(`'${name}' is not a paired peer; paired: ${peers.map((p) => p.name).join(", ") || "none"}`);
			peer = name;
			const { reach, blocked } = remoteTools();
			const note = blocked.length > 0 ? `; ${blocked.join(", ")} belong to other extensions and are blocked` : "";
			ctx.ui.notify(`pi's ${reach.join(", ")} now run on ${name}${note}`, blocked.length > 0 ? "warning" : "info");
		} else {
			peer = undefined;
			ctx.ui.notify("pi's tools run on this machine again", "info");
		}
		showStatus();
	}

	// pi's file and shell tools, sent to the peer in remote mode.
	const local = {
		read: createReadToolDefinition(cwd),
		write: createWriteToolDefinition(cwd),
		edit: createEditToolDefinition(cwd),
		bash: createBashToolDefinition(cwd),
		ls: createLsToolDefinition(cwd),
		find: createFindToolDefinition(cwd),
		grep: createGrepToolDefinition(cwd),
	};
	const remote = {
		read: (name: string) => createReadToolDefinition(cwd, { operations: readOps(name) }),
		write: (name: string) => createWriteToolDefinition(cwd, { operations: writeOps(name) }),
		edit: (name: string) => createEditToolDefinition(cwd, { operations: editOps(name) }),
		bash: (name: string) => createBashToolDefinition(cwd, { operations: bashOps(name) }),
		ls: (name: string) => createLsToolDefinition(cwd, { operations: lsOps(name) }),
		find: (name: string) => createFindToolDefinition(cwd, { operations: findOps(name) }),
	};
	// Overrides, registered at session start for the names no other extension
	// provides; pi reports two extensions registering one name at load.
	const overrides = {
		...Object.fromEntries(
			(Object.entries(remote) as [keyof typeof remote, (peer: string) => any][]).map(([name, make]) => {
				const tool = local[name] as any;
				return [
					name,
					{
						...tool,
						execute: (id: string, params: any, signal: AbortSignal | undefined, onUpdate: any, ctx: ExtensionContext) =>
							(peer ? make(peer) : tool).execute(id, params, signal, onUpdate, ctx),
					},
				];
			}),
		),
		grep: {
			...local.grep,
			async execute(id: string, params: any, signal: AbortSignal | undefined, onUpdate: any, ctx: ExtensionContext) {
				if (!peer) return local.grep.execute(id, params, signal, onUpdate, ctx);
				return { content: [{ type: "text", text: await grepOnPeer(peer, cwd, params, signal) }], details: undefined };
			},
		},
	} as Record<string, any>;
	const self = fileURLToPath(import.meta.url);
	// Override names another extension provides, with that extension's path.
	const taken = new Map<string, string>();

	function claimTools(): void {
		const owners = new Map(pi.getAllTools().map((tool) => [tool.name, tool.sourceInfo.path]));
		for (const [name, tool] of Object.entries(overrides)) {
			const owner = owners.get(name);
			if (owner && !owner.startsWith("builtin:") && owner !== self) {
				taken.set(name, owner);
				continue;
			}
			taken.delete(name);
			if (owner !== self) pi.registerTool(tool);
		}
	}

	// The override names that reach the peer, and those left to other extensions.
	function remoteTools(): { reach: string[]; blocked: string[] } {
		const names = Object.keys(overrides);
		return { reach: names.filter((name) => !taken.has(name)), blocked: names.filter((name) => taken.has(name)) };
	}

	pi.registerTool({
		name: "sshbridge_run",
		label: "sshbridge run",
		description:
			"Run a shell command line on one of the user's paired machines (sshbridge peers) and return its output. " +
			"The peer's login shell runs it (may be fish); paths in this machine's home mean the peer's home. " +
			`Output is truncated to the last ${DEFAULT_MAX_LINES} lines or ${formatSize(DEFAULT_MAX_BYTES)}.`,
		promptSnippet: "Run a command on a paired sshbridge peer",
		promptGuidelines: [
			"Use sshbridge_run for one-off commands on a paired sshbridge peer; for longer work there, suggest /peer NAME so all tools act on the peer.",
		],
		parameters: Type.Object({
			peer: Type.String({ description: "Paired peer name, as listed in the sshbridge context" }),
			command: Type.String({ description: "Command line for the peer's login shell; wrap bash syntax in bash -c '...'" }),
			timeout: Type.Optional(Type.Number({ description: "Seconds before the command is stopped (default: none)" })),
		}),
		async execute(_id, params, signal, onUpdate) {
			let output = "";
			const controller = new AbortController();
			signal?.addEventListener("abort", () => controller.abort(), { once: true });
			const timer = params.timeout ? setTimeout(() => controller.abort(), params.timeout * 1000) : undefined;
			try {
				const result = await sshbridge(["run", params.peer, params.command], {
					signal: controller.signal,
					onData: (data) => {
						output += data.toString();
						onUpdate?.({ content: [{ type: "text", text: tail(output) }], details: undefined });
					},
				});
				const text = tail(output) || "(no output)";
				if (result.code !== 0) throw new Error(`${text}\n\nCommand exited with code ${result.code}${result.code === SSH_FAILED ? " (ssh failed)" : ""}`);
				return { content: [{ type: "text", text }], details: undefined };
			} catch (error) {
				if (controller.signal.aborted && !signal?.aborted) throw new Error(`${tail(output)}\n\nCommand timed out after ${params.timeout} seconds`);
				throw error;
			} finally {
				clearTimeout(timer);
			}
		},
	});

	pi.registerTool({
		name: "sshbridge_copy",
		label: "sshbridge cp",
		description:
			"Copy files or directories between this machine and a paired sshbridge peer, scp style, and wait until done. " +
			"PEER:PATH marks the remote side, relative to the peer's home; PEER: alone is its inbox (~/Downloads). " +
			"One source and a destination without trailing / names the copy; a directory source ending in / copies its contents. " +
			".git and files git ignores are skipped unless all is true.",
		promptSnippet: "Copy files to or from a paired sshbridge peer",
		promptGuidelines: [
			"Use sshbridge_copy instead of scp or rsync to move files between this machine and a sshbridge peer.",
			"Set delete in sshbridge_copy only after the user agreed; it moves destination files the source lacks to .sshbridge-trash/.",
		],
		parameters: Type.Object({
			sources: Type.Array(Type.String(), { description: "Local paths, or PEER:PATH on one peer", minItems: 1 }),
			destination: Type.String({ description: "PEER:PATH or PEER: (inbox) when sources are local, else a local path" }),
			delete: Type.Optional(Type.Boolean({ description: "Delete destination files the source lacks (default: false)" })),
			all: Type.Optional(Type.Boolean({ description: "Include .git and files git ignores (default: false)" })),
		}),
		async execute(_id, params, signal) {
			const flags = ["--wait", ...(params.all ? ["--all"] : []), ...(params.delete ? ["--delete"] : [])];
			const result = await sshbridge(["cp", ...flags, "--", ...params.sources, params.destination], { signal });
			const text = plain(result.stdout.toString() + result.stderr).trim();
			if (result.code !== 0) throw new Error(text || `sshbridge cp exited with code ${result.code}`);
			return { content: [{ type: "text", text }], details: undefined };
		},
	});

	pi.registerCommand("peer", {
		description: "Run pi's file and shell tools on a paired sshbridge peer (local: this machine)",
		getArgumentCompletions: (prefix) => {
			const items = [...peers.map((p) => p.name), "local"]
				.filter((name) => name.startsWith(prefix))
				.map((name) => ({ value: name, label: name }));
			return items.length > 0 ? items : null;
		},
		handler: async (args, ctx) => {
			let name = args.trim() || undefined;
			if (!name) {
				await refresh(true);
				name = await ctx.ui.select("Run pi's tools on", [...peers.map((p) => p.name), "local"]);
				if (!name) return;
			}
			try {
				await usePeer(name, ctx);
			} catch (error) {
				ctx.ui.notify((error as Error).message, "error");
			}
		},
	});

	pi.registerCommand("peers", {
		description: "Show the paired sshbridge peers and their routes",
		handler: async (_args, ctx) => {
			await refresh(true);
			ctx.ui.notify(context || "No sshbridge peers are paired", "info");
		},
	});

	pi.on("session_start", async (_event, ctx) => {
		ui = ctx.hasUI ? ctx.ui : undefined;
		claimTools();
		await refresh(true);
		const flag = pi.getFlag("peer") as string | undefined;
		if (flag) await usePeer(flag, ctx).catch((error) => ctx.ui.notify((error as Error).message, "error"));
		clearInterval(timer);
		if (ui) {
			timer = setInterval(() => void refresh(), REFRESH_MS);
			timer.unref?.();
		}
	});

	pi.on("session_shutdown", () => {
		clearInterval(timer);
		timer = undefined;
	});

	pi.on("before_agent_start", async (event) => {
		await refresh();
		const lines = context ? [context] : [];
		if (peer) {
			const { reach, blocked } = remoteTools();
			lines.push(
				`Remote mode: ${reach.join(", ")} act on the peer ${peer}, not on this machine. ` +
					`Paths below ${homedir()} mean the same place below ${peer}'s home; bash runs in ${peer}'s copy of the working directory. ` +
					(blocked.length > 0
						? `${blocked.join(", ")} come from other extensions, would act on this machine and are blocked; use bash or sshbridge_copy for them. `
						: "") +
					"The user leaves remote mode with /peer local.",
			);
		}
		const sections = event.systemPromptOptions.sections;
		if (lines.length > 0) sections.sshbridge = lines.join("\n\n");
		else delete sections.sshbridge;
	});

	pi.on("user_bash", () => (peer ? { operations: bashOps(peer) } : undefined));

	pi.on("tool_call", async (event, ctx) => {
		const owner = peer ? taken.get(event.toolName) : undefined;
		if (owner) {
			return {
				block: true,
				reason: `${event.toolName} belongs to ${owner} and acts on this machine, not on ${peer}; on ${peer} use bash (it runs there) or sshbridge_copy`,
			};
		}
		if (!isToolCallEventType("bash", event)) return;
		const verdict = guard(event.input.command, peers.map((p) => p.name));
		if (!verdict || verdict.decision === "allow") return;
		if (verdict.decision === "deny") return { block: true, reason: `Blocked: ${verdict.reason}` };
		if (!ctx.hasUI) return { block: true, reason: `Blocked, as no user is here to allow it: ${verdict.reason}` };
		const ok = await ctx.ui.confirm("sshbridge", `Allow ${event.input.command}?\n${verdict.reason}`);
		if (!ok) return { block: true, reason: "The user declined it" };
	});
}
