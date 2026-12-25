/// RepoDrive Virtual FS Daemon (`repodrive-vfsd`).
/// Serves local Git history/branches/worktrees virtual trees over OS-native IPC
/// (Named Pipe on Windows, Unix Domain Socket on POSIX) with automatic exit when
/// all subscribed client PIDs terminate, and optional ProjFS/WinFsp/FUSE3 mounting.
module repodrive.vfs_daemon;

import core.atomic : atomicLoad, atomicStore;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : dur, MonoTime;
import std.base64 : Base64;
import std.conv : to;
import std.datetime.systime : Clock;
import std.digest.sha : sha256Of, toHexString;
import std.file : exists, mkdirRecurse, read, remove, write;
import std.json;
import std.path : absolutePath, buildNormalizedPath, buildPath, dirName;
import std.process : Config, execute, environment, thisProcessID;
import std.string : indexOf, replace, strip, stripLeft, toLower;
import repodrive.local_git;
import repodrive.schema : defaultSchema, loadSchema, MountSchema;
import repodrive.vtree;

version (Windows) {
	import core.sys.windows.windows;
	import std.utf : toUTF16z;

	private enum DWORD PIPE_ACCESS_DUPLEX_ = 0x00000003;
	private enum DWORD PIPE_TYPE_BYTE_ = 0x00000000;
	private enum DWORD PIPE_WAIT_ = 0x00000000;
	private enum DWORD PIPE_UNLIMITED_INSTANCES_ = 255;
	private enum DWORD SYNCHRONIZE_ = 0x00100000;
	private enum DWORD WAIT_TIMEOUT_ = 0x00000102;
} else {
	import core.sys.posix.signal : kill;
	import core.sys.posix.sys.socket;
	import core.sys.posix.sys.un;
	import core.sys.posix.unistd : close, read, unlink, write;
	import core.stdc.string : strncpy;
}

/// Deterministic IPC endpoint name for a given repo root path.
string defaultEndpointForRepo(string repoPath) @trusted {
	auto norm = buildNormalizedPath(absolutePath(repoPath));
	version (Windows) norm = norm.toLower;
	auto hash = toHexString(sha256Of(norm))[0 .. 12].idup.toLower;
	version (Windows) {
		return `\\.\pipe\repodrive-vfs-` ~ hash;
	} else {
		auto rt = environment.get("XDG_RUNTIME_DIR", "");
		if (!rt.length) rt = "/tmp";
		return buildPath(rt, "repodrive-vfs-" ~ hash ~ ".sock");
	}
}

/// Cross-platform check whether a process ID is still alive.
bool isPidAlive(uint pid) @trusted nothrow @nogc {
	if (pid == 0) return false;
	version (Windows) {
		auto h = OpenProcess(SYNCHRONIZE_, FALSE, pid);
		if (h is null) return false;
		const alive = WaitForSingleObject(h, 0) == WAIT_TIMEOUT_;
		CloseHandle(h);
		return alive;
	} else {
		return kill(cast(int) pid, 0) == 0;
	}
}

struct VfsDaemonOptions {
	string[] repos;
	string mountPoint;
	string expose = "none"; /// none | projfs | winfsp | fuse3 | auto
	uint[] watchPids;
	uint graceMs = 2000;
	bool persistent = false;
	string endpoint;
	bool registerInRegistry = true;
}

final class VfsDaemonServer {
	VfsDaemonOptions opts;
	LocalGitMount[] mounts;
	string activeBackend = "none";
	string activeMountPoint;
	private uint[string] _subscribers; // clientId -> pid
	private Mutex _mu;
	private shared bool _stopping = false;
	private shared bool _hadSubscriber = false;
	private MonoTime _emptySince;
	private bool _emptyTimerArmed = false;

	this(VfsDaemonOptions o) @trusted {
		opts = o;
		_mu = new Mutex();
		MountSchema schema;
		try schema = loadSchema(); catch (Exception) { schema = defaultSchema(); }
		foreach (rp; opts.repos) {
			mounts ~= new LocalGitMount(rp, schema);
		}
		if (!opts.endpoint.length && opts.repos.length)
			opts.endpoint = defaultEndpointForRepo(opts.repos[0]);
		else if (!opts.endpoint.length)
			opts.endpoint = defaultEndpointForRepo("default");

		foreach (i, pid; opts.watchPids) {
			_subscribers["watch-" ~ to!string(i) ~ "-" ~ to!string(pid)] = pid;
			atomicStore(_hadSubscriber, true);
		}
	}

	private LocalGitMount findMount(string repoArg) @trusted {
		if (!mounts.length) return null;
		if (!repoArg.length) return mounts[0];
		auto norm = buildNormalizedPath(absolutePath(repoArg));
		foreach (m; mounts) {
			if (m.name == repoArg || m.repoRoot == norm)
				return m;
		}
		return mounts[0];
	}

	private size_t pruneDeadSubscribersLocked() @trusted {
		string[] dead;
		foreach (cid, pid; _subscribers) {
			if (pid != 0 && !isPidAlive(pid))
				dead ~= cid;
		}
		foreach (cid; dead)
			_subscribers.remove(cid);
		return _subscribers.length;
	}

	size_t activeSubscriberCount() @trusted {
		synchronized (_mu) {
			return pruneDeadSubscribersLocked();
		}
	}

	void wakeAcceptLoop() @trusted nothrow {
		version (Windows) {
			try {
				auto h = CreateFileW(opts.endpoint.toUTF16z, GENERIC_READ | GENERIC_WRITE, 0, null, OPEN_EXISTING, 0, null);
				if (h != INVALID_HANDLE_VALUE)
					CloseHandle(h);
			} catch (Throwable) {}
		} else {
			try {
				auto fd = socket(AF_UNIX, SOCK_STREAM, 0);
				if (fd >= 0) {
					sockaddr_un addr;
					addr.sun_family = AF_UNIX;
					static if (__traits(hasMember, sockaddr_un, "sun_len"))
						addr.sun_len = cast(ubyte) sockaddr_un.sizeof;
					const len = opts.endpoint.length < addr.sun_path.length - 1 ? opts.endpoint.length : addr.sun_path.length - 1;
					addr.sun_path[0 .. len] = cast(typeof(addr.sun_path[0])[]) opts.endpoint[0 .. len];
					addr.sun_path[len] = 0;
					connect(fd, cast(sockaddr*) &addr, addr.sizeof);
					close(fd);
				}
			} catch (Throwable) {}
		}
	}

	void requestStop() @trusted nothrow {
		atomicStore(_stopping, true);
		wakeAcceptLoop();
	}

	bool isStopping() const @trusted nothrow @nogc {
		return atomicLoad(_stopping);
	}

	string handleRequestLine(string rawLine) @trusted {
		JSONValue req;
		try {
			req = parseJSON(rawLine);
		} catch (Exception e) {
			return JSONValue(["id": JSONValue(0), "ok": JSONValue(false), "error": JSONValue("invalid json: " ~ e.msg)]).toString();
		}
		ulong id = 0;
		if (auto p = "id" in req) {
			if (p.type == JSONType.uinteger) id = p.uinteger;
			else if (p.type == JSONType.integer) id = cast(ulong) p.integer;
		}
		string cmd = ("cmd" in req) ? req["cmd"].str : "";
		JSONValue params = ("params" in req) ? req["params"] : JSONValue(cast(string[string]) null);

		try {
			auto resp = dispatch(cmd, params);
			resp["id"] = JSONValue(id);
			return resp.toString();
		} catch (Throwable e) {
			return JSONValue(["id": JSONValue(id), "ok": JSONValue(false), "error": JSONValue(e.msg)]).toString();
		}
	}

	private JSONValue dispatch(string cmd, JSONValue p) @trusted {
		switch (cmd) {
		case "ping":
			return JSONValue(["ok": JSONValue(true), "version": JSONValue(strip(import("VERSION")))]);

		case "status": {
			size_t subs;
			synchronized (_mu) subs = pruneDeadSubscribersLocked();
			JSONValue[] repoList;
			foreach (m; mounts)
				repoList ~= JSONValue(["name": JSONValue(m.name), "root": JSONValue(m.repoRoot), "head": JSONValue(m.headSha())]);
			return JSONValue([
				"ok": JSONValue(true),
				"endpoint": JSONValue(opts.endpoint),
				"backend": JSONValue(activeBackend),
				"mountPoint": JSONValue(activeMountPoint),
				"subscribers": JSONValue(subs),
				"persistent": JSONValue(opts.persistent),
				"repos": JSONValue(repoList),
			]);
		}

		case "subscribe": {
			uint pid = ("pid" in p) ? cast(uint) p["pid"].integer : 0;
			string cid = ("clientId" in p) ? p["clientId"].str : ("cli-" ~ to!string(pid));
			synchronized (_mu) {
				_subscribers[cid] = pid;
				_emptyTimerArmed = false;
				atomicStore(_hadSubscriber, true);
			}
			return JSONValue(["ok": JSONValue(true), "clientId": JSONValue(cid), "subscribers": JSONValue(activeSubscriberCount())]);
		}

		case "unsubscribe": {
			string cid = ("clientId" in p) ? p["clientId"].str : "";
			size_t left;
			synchronized (_mu) {
				if (cid.length) _subscribers.remove(cid);
				left = pruneDeadSubscribersLocked();
			}
			return JSONValue(["ok": JSONValue(true), "subscribers": JSONValue(left)]);
		}

		case "shutdown":
			requestStop();
			return JSONValue(["ok": JSONValue(true)]);

		case "readdir": {
			auto m = findMount(("repo" in p) ? p["repo"].str : "");
			if (m is null) return err("no repo mounted");
			auto vpath = ("path" in p) ? p["path"].str : "";
			JSONValue[] entries;
			foreach (n; m.readdir(vpath)) {
				entries ~= JSONValue([
					"name": JSONValue(n.name),
					"isDir": JSONValue(n.kind == LocalVNodeKind.dir),
					"size": JSONValue(n.size),
				]);
			}
			return JSONValue(["ok": JSONValue(true), "entries": JSONValue(entries)]);
		}

		case "stat": {
			auto m = findMount(("repo" in p) ? p["repo"].str : "");
			if (m is null) return err("no repo mounted");
			auto vpath = ("path" in p) ? p["path"].str : "";
			if (m.isDirPath(vpath)) {
				return JSONValue(["ok": JSONValue(true), "exists": JSONValue(true), "isDir": JSONValue(true), "size": JSONValue(0)]);
			}
			ubyte[] data;
			if (m.readFile(vpath, data)) {
				return JSONValue(["ok": JSONValue(true), "exists": JSONValue(true), "isDir": JSONValue(false), "size": JSONValue(data.length)]);
			}
			return JSONValue(["ok": JSONValue(true), "exists": JSONValue(false)]);
		}

		case "read_file": {
			auto m = findMount(("repo" in p) ? p["repo"].str : "");
			if (m is null) return err("no repo mounted");
			auto vpath = ("path" in p) ? p["path"].str : "";
			ubyte[] data;
			if (!m.readFile(vpath, data))
				return err("file not found: " ~ vpath);
			return JSONValue([
				"ok": JSONValue(true),
				"size": JSONValue(data.length),
				"dataBase64": JSONValue(Base64.encode(data)),
			]);
		}

		case "list_revisions": {
			auto m = findMount(("repo" in p) ? p["repo"].str : "");
			if (m is null) return err("no repo mounted");
			int limit = ("limit" in p) ? cast(int) p["limit"].integer : 100;
			JSONValue[] arr;
			foreach (rv; m.listRevisions(limit)) {
				JSONValue[] parents;
				foreach (pr; rv.parents) parents ~= JSONValue(pr);
				arr ~= JSONValue([
					"index": JSONValue(rv.index),
					"sha": JSONValue(rv.sha),
					"shortSha": JSONValue(rv.shortSha),
					"timestamp": JSONValue(rv.timestampIso),
					"author": JSONValue(rv.author),
					"subject": JSONValue(rv.subject),
					"folder": JSONValue(rv.indexFolderName()),
					"parents": JSONValue(parents),
				]);
			}
			return JSONValue(["ok": JSONValue(true), "revisions": JSONValue(arr)]);
		}

		case "list_branches": {
			auto m = findMount(("repo" in p) ? p["repo"].str : "");
			if (m is null) return err("no repo mounted");
			JSONValue[] arr;
			foreach (b; m.listBranches()) {
				arr ~= JSONValue([
					"name": JSONValue(b.name),
					"remote": JSONValue(b.remote),
					"sha": JSONValue(b.sha),
					"current": JSONValue(b.isCurrent),
				]);
			}
			return JSONValue(["ok": JSONValue(true), "branches": JSONValue(arr)]);
		}

		case "list_tags": {
			auto m = findMount(("repo" in p) ? p["repo"].str : "");
			if (m is null) return err("no repo mounted");
			JSONValue[] arr;
			foreach (t; m.listTags())
				arr ~= JSONValue(["name": JSONValue(t.name), "sha": JSONValue(t.sha)]);
			return JSONValue(["ok": JSONValue(true), "tags": JSONValue(arr)]);
		}

		case "list_worktrees": {
			auto m = findMount(("repo" in p) ? p["repo"].str : "");
			if (m is null) return err("no repo mounted");
			JSONValue[] arr;
			foreach (w; m.listWorktrees()) {
				arr ~= JSONValue([
					"slug": JSONValue(w.slug),
					"path": JSONValue(w.path),
					"head": JSONValue(w.head),
					"branch": JSONValue(w.branch),
					"bare": JSONValue(w.bare),
					"locked": JSONValue(w.locked),
					"detached": JSONValue(w.detached),
				]);
			}
			return JSONValue(["ok": JSONValue(true), "worktrees": JSONValue(arr)]);
		}

		case "diff_revisions": {
			auto m = findMount(("repo" in p) ? p["repo"].str : "");
			if (m is null) return err("no repo mounted");
			auto revA = ("revA" in p) ? p["revA"].str : "";
			auto revB = ("revB" in p) ? p["revB"].str : "";
			auto rel = ("relPath" in p) ? p["relPath"].str : "";
			return JSONValue(["ok": JSONValue(true), "diff": JSONValue(m.diffRevisions(revA, revB, rel))]);
		}

		case "create_checkpoint": {
			auto m = findMount(("repo" in p) ? p["repo"].str : "");
			if (m is null) return err("no repo mounted");
			auto msg = ("message" in p) ? p["message"].str : "Checkpoint";
			auto addRes = execute(["git", "-C", m.repoRoot, "add", "-A"], null, Config.suppressConsole);
			if (addRes.status != 0)
				return err("git add failed: " ~ addRes.output);
			auto cRes = execute(["git", "-C", m.repoRoot, "commit", "-m", msg], null, Config.suppressConsole);
			if (cRes.status != 0) {
				if (cRes.output.indexOf("nothing to commit") >= 0)
					return JSONValue(["ok": JSONValue(true), "created": JSONValue(false), "sha": JSONValue(m.headSha()), "message": JSONValue("Nothing to commit")]);
				return err("git commit failed: " ~ cRes.output);
			}
			return JSONValue(["ok": JSONValue(true), "created": JSONValue(true), "sha": JSONValue(m.headSha())]);
		}

		case "restore_file": {
			auto m = findMount(("repo" in p) ? p["repo"].str : "");
			if (m is null) return err("no repo mounted");
			auto rev = ("rev" in p) ? p["rev"].str : "HEAD";
			auto rel = ("relPath" in p) ? p["relPath"].str.replace("\\", "/").stripLeft("/") : "";
			if (!rel.length) return err("relPath required");
			ubyte[] content;
			if (!m.readFile("history/by-sha/" ~ rev ~ "/" ~ rel, content))
				return err("revision file not found: " ~ rev ~ ":" ~ rel);
			auto target = buildPath(m.repoRoot, rel);
			string backupPath = "";
			if (exists(target)) {
				auto backupDir = buildPath(m.repoRoot, ".repodrive-backups");
				mkdirRecurse(backupDir);
				backupPath = buildPath(backupDir, to!string(Clock.currTime.toUnixTime) ~ "_" ~ rel.replace("/", "_"));
				write(backupPath, read(target));
			}
			mkdirRecurse(dirName(target));
			write(target, content);
			return JSONValue(["ok": JSONValue(true), "restored": JSONValue(target), "backup": JSONValue(backupPath)]);
		}

		case "expose_mount": {
			auto backend = ("backend" in p) ? p["backend"].str : "auto";
			auto mnt = ("mountPoint" in p) ? p["mountPoint"].str : opts.mountPoint;
			auto res = exposeMount(backend, mnt);
			updateRegistryEntries();
			return res;
		}

		case "unexpose_mount":
			unexposeMount();
			updateRegistryEntries();
			return JSONValue(["ok": JSONValue(true), "backend": JSONValue("none")]);

		default:
			return err("unknown command: " ~ cmd);
		}
	}

	private JSONValue exposeMount(string backend, string mnt) @trusted {
		if (!mnt.length)
			return err("mountPoint required");
		version (Windows) {
			if (backend == "projfs" || backend == "auto") {
				import repodrive.projfs_win : projFsAvailable, projFsStart;
				if (projFsAvailable()) {
					auto rc = projFsStart(mounts.length ? mounts[0] : null, mnt);
					if (rc == 0) {
						activeBackend = "projfs";
						activeMountPoint = mnt;
						return JSONValue(["ok": JSONValue(true), "backend": JSONValue("projfs"), "mountPoint": JSONValue(mnt)]);
					}
					if (backend == "projfs")
						return err("ProjFS start failed with code " ~ to!string(rc));
				} else if (backend == "projfs") {
					return err("PROJFS_NOT_ENABLED: Enable Windows Optional Feature 'Client-ProjFS' or pass --expose=winfsp");
				}
			}
			activeBackend = "ipc-only";
			activeMountPoint = "";
			return JSONValue(["ok": JSONValue(false), "backend": JSONValue("ipc-only"), "error": JSONValue("No OS mount backend enabled (enable Client-ProjFS or install WinFsp)")]);
		} else {
			activeBackend = "ipc-only";
			return JSONValue(["ok": JSONValue(false), "backend": JSONValue("ipc-only"), "error": JSONValue("Use repodrive-mount for FUSE3 OS mounting")]);
		}
	}

	void unexposeMount() @trusted {
		version (Windows) {
			if (activeBackend == "projfs") {
				import repodrive.projfs_win : projFsStop;
				projFsStop();
			}
		}
		activeBackend = "none";
		activeMountPoint = "";
	}

	private static JSONValue err(string msg) @safe {
		return JSONValue(["ok": JSONValue(false), "error": JSONValue(msg)]);
	}

	private void updateRegistryEntries() @trusted nothrow {
		if (!opts.registerInRegistry) return;
		try {
			import repodrive.mount_registry : ActiveDaemonEntry, registerActiveDaemon;
			const pid = thisProcessID();
			const be = activeBackend.length && activeBackend != "none" ? activeBackend : "ipc-only";
			foreach (m; mounts) {
				registerActiveDaemon(ActiveDaemonEntry(
					m.repoRoot,
					m.name,
					opts.endpoint,
					pid,
					be,
					activeMountPoint,
					""
				));
			}
		} catch (Throwable) {}
	}

	private void removeRegistryEntries() @trusted nothrow {
		if (!opts.registerInRegistry) return;
		try {
			import repodrive.mount_registry : unregisterActiveDaemon;
			unregisterActiveDaemon(opts.endpoint, thisProcessID());
		} catch (Throwable) {}
	}

	/// Start PID watchdog thread and serve IPC until stopped or all subscribers die.
	void run() @trusted {
		if (opts.expose != "none" && opts.mountPoint.length) {
			exposeMount(opts.expose, opts.mountPoint);
		}
		updateRegistryEntries();
		scope (exit) {
			removeRegistryEntries();
			unexposeMount();
		}

		// Watchdog thread: exits daemon cleanly when subscriber count hits 0 past graceMs.
		auto watchdog = new Thread(() @trusted {
			while (!isStopping()) {
				if (!opts.persistent && atomicLoad(_hadSubscriber)) {
					size_t count;
					synchronized (_mu) {
						count = pruneDeadSubscribersLocked();
						if (count == 0) {
							if (!_emptyTimerArmed) {
								_emptySince = MonoTime.currTime;
								_emptyTimerArmed = true;
							} else if ((MonoTime.currTime - _emptySince) >= dur!"msecs"(opts.graceMs)) {
								requestStop();
								break;
							}
						} else {
							_emptyTimerArmed = false;
						}
					}
				}
				Thread.sleep(dur!"msecs"(200));
			}
		});
		watchdog.isDaemon = true;
		watchdog.start();

		version (Windows) {
			serveNamedPipe();
		} else {
			serveUnixSocket();
		}
	}

	version (Windows) {
		private void spawnPipeWorker(HANDLE clientPipe) @trusted {
			auto t = new Thread(() @trusted {
				scope (exit) {
					DisconnectNamedPipe(clientPipe);
					CloseHandle(clientPipe);
				}
				try {
					string pending;
					ubyte[8192] buf;
					while (!isStopping()) {
						DWORD readBytes = 0;
						auto ok = ReadFile(clientPipe, buf.ptr, cast(DWORD) buf.length, &readBytes, null);
						if (!ok || readBytes == 0)
							break;
						pending ~= cast(string) buf[0 .. readBytes];
						while (true) {
							auto nl = pending.indexOf('\n');
							if (nl < 0) break;
							auto line = pending[0 .. nl].strip;
							pending = pending[nl + 1 .. $];
							if (!line.length) continue;
							auto reply = handleRequestLine(line) ~ "\n";
							DWORD written = 0;
							WriteFile(clientPipe, reply.ptr, cast(DWORD) reply.length, &written, null);
						}
					}
				} catch (Throwable) {}
			});
			t.isDaemon = true;
			t.start();
		}

		private void serveNamedPipe() @trusted {
			auto pipeW = opts.endpoint.toUTF16z;
			while (!isStopping()) {
				auto hPipe = CreateNamedPipeW(
					pipeW,
					PIPE_ACCESS_DUPLEX_,
					PIPE_TYPE_BYTE_ | PIPE_WAIT_,
					PIPE_UNLIMITED_INSTANCES_,
					65536, 65536,
					200,
					null
				);
				if (hPipe == INVALID_HANDLE_VALUE) {
					Thread.sleep(dur!"msecs"(50));
					continue;
				}
				BOOL connected = ConnectNamedPipe(hPipe, null);
				if (!connected && GetLastError() == ERROR_PIPE_CONNECTED)
					connected = TRUE;
				if (!connected || isStopping()) {
					CloseHandle(hPipe);
					continue;
				}
				spawnPipeWorker(hPipe);
			}
		}
	} else {
		private void spawnUnixWorker(int connFd) @trusted {
			auto t = new Thread(() @trusted {
				scope (exit) close(connFd);
				try {
					string pending;
					char[8192] buf;
					while (!isStopping()) {
						auto got = read(connFd, buf.ptr, buf.length);
						if (got <= 0) break;
						pending ~= cast(string) buf[0 .. got];
						while (true) {
							auto nl = pending.indexOf('\n');
							if (nl < 0) break;
							auto line = pending[0 .. nl].strip;
							pending = pending[nl + 1 .. $];
							if (!line.length) continue;
							auto reply = handleRequestLine(line) ~ "\n";
							write(connFd, reply.ptr, reply.length);
						}
					}
				} catch (Throwable) {}
			});
			t.isDaemon = true;
			t.start();
		}

		private void serveUnixSocket() @trusted {
			static void tryRemoveFile(string p) @trusted nothrow {
				try { if (exists(p)) remove(p); } catch (Exception) {}
			}
			auto sockPath = opts.endpoint;
			tryRemoveFile(sockPath);
			auto fd = socket(AF_UNIX, SOCK_STREAM, 0);
			if (fd < 0) return;
			scope (exit) {
				close(fd);
				tryRemoveFile(sockPath);
			}
			sockaddr_un addr;
			addr.sun_family = AF_UNIX;
			static if (__traits(hasMember, sockaddr_un, "sun_len"))
				addr.sun_len = cast(ubyte) sockaddr_un.sizeof;
			const len = sockPath.length < addr.sun_path.length - 1 ? sockPath.length : addr.sun_path.length - 1;
			addr.sun_path[0 .. len] = cast(typeof(addr.sun_path[0])[]) sockPath[0 .. len];
			addr.sun_path[len] = 0;
			if (bind(fd, cast(sockaddr*) &addr, addr.sizeof) != 0)
				return;
			listen(fd, 16);
			while (!isStopping()) {
				auto clientFd = accept(fd, null, null);
				if (clientFd < 0) {
					Thread.sleep(dur!"msecs"(50));
					continue;
				}
				spawnUnixWorker(clientFd);
			}
		}
	}
}


