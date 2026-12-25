/// Client library for connecting to (or silently spawning) `repodrive-vfsd`.
/// Subscribes with the caller's PID so the daemon auto-closes cleanly when all
/// subscribed editors exit.
module repodrive.vfs_client;

import core.thread : Thread;
import core.time : dur;
import std.base64 : Base64;
import std.conv : to;
import std.file : exists, thisExePath;
import std.json;
import std.path : buildPath, dirName;
import std.process : Config, spawnProcess, thisProcessID;
import std.stdio : stderr, stdin, stdout;
import std.string : indexOf, strip;
import repodrive.vfs_daemon : defaultEndpointForRepo;

version (Windows) {
	import core.sys.windows.windows;
	import std.utf : toUTF16z;
} else {
	import core.sys.posix.sys.socket;
	import core.sys.posix.sys.un;
	import core.sys.posix.unistd : close, read, write;
	import core.stdc.string : strncpy;
}

final class VfsDaemonClient {
	string repoRoot;
	string endpoint;
	string clientId;
	private ulong _nextId = 1;

	this(string repoRoot, string endpoint = "") @trusted {
		this.repoRoot = repoRoot;
		this.endpoint = endpoint.length ? endpoint : defaultEndpointForRepo(repoRoot);
		this.clientId = "client-" ~ to!string(thisProcessID());
	}

	static string findDaemonExe() @trusted {
		version (Windows)
			enum name = "repodrive-vfsd.exe";
		else
			enum name = "repodrive-vfsd";
		try {
			auto d = dirName(thisExePath());
			auto cand = buildPath(d, name);
			if (exists(cand)) return cand;
		} catch (Exception) {}
		return name;
	}

	/// Connect to an existing daemon for `repoRoot`, or spawn one silently with `--watch-pid <self>`.
	bool ensureRunning(bool autoSpawn = true, string daemonExe = "") @trusted {
		if (ping()) {
			subscribe();
			return true;
		}
		if (!autoSpawn) return false;
		auto exe = daemonExe.length ? daemonExe : findDaemonExe();
		try {
			spawnProcess(
				[exe, "--repo", repoRoot, "--endpoint", endpoint, "--watch-pid", to!string(thisProcessID())],
				stdin, stdout, stderr,
				null,
				Config.suppressConsole,
			);
		} catch (Exception) {
			return false;
		}
		foreach (_; 0 .. 25) {
			Thread.sleep(dur!"msecs"(80));
			if (ping()) {
				subscribe();
				return true;
			}
		}
		return false;
	}

	JSONValue request(string cmd, JSONValue params = JSONValue(cast(string[string]) null)) @trusted {
		JSONValue req = JSONValue([
			"id": JSONValue(_nextId++),
			"cmd": JSONValue(cmd),
			"params": params,
		]);
		auto payload = req.toString() ~ "\n";
		auto rawReply = exchangeLine(payload);
		if (!rawReply.length)
			return JSONValue(["ok": JSONValue(false), "error": JSONValue("daemon unreachable")]);
		try {
			return parseJSON(rawReply);
		} catch (Exception e) {
			return JSONValue(["ok": JSONValue(false), "error": JSONValue("bad reply: " ~ e.msg)]);
		}
	}

	bool ping() @trusted {
		auto r = request("ping");
		return ("ok" in r) && r["ok"].boolean;
	}

	void subscribe() @trusted {
		request("subscribe", JSONValue([
			"pid": JSONValue(thisProcessID()),
			"clientId": JSONValue(clientId),
		]));
	}

	void unsubscribe() @trusted {
		request("unsubscribe", JSONValue(["clientId": JSONValue(clientId)]));
	}

	void shutdown() @trusted {
		request("shutdown");
	}

	ubyte[] readFileBytes(string vpath) @trusted {
		auto r = request("read_file", JSONValue(["path": JSONValue(vpath)]));
		if (!("ok" in r) || !r["ok"].boolean || !("dataBase64" in r))
			return null;
		return Base64.decode(r["dataBase64"].str);
	}

	private string exchangeLine(string payload) @trusted {
		version (Windows) {
			auto h = CreateFileW(
				endpoint.toUTF16z,
				GENERIC_READ | GENERIC_WRITE,
				0, null, OPEN_EXISTING, 0, null
			);
			if (h == INVALID_HANDLE_VALUE)
				return "";
			scope (exit) CloseHandle(h);
			DWORD written = 0;
			if (!WriteFile(h, payload.ptr, cast(DWORD) payload.length, &written, null))
				return "";
			string acc;
			ubyte[8192] buf;
			while (true) {
				DWORD got = 0;
				if (!ReadFile(h, buf.ptr, cast(DWORD) buf.length, &got, null) || got == 0)
					break;
				acc ~= cast(string) buf[0 .. got];
				auto nl = acc.indexOf('\n');
				if (nl >= 0)
					return acc[0 .. nl].strip;
			}
			return acc.strip;
		} else {
			auto fd = socket(AF_UNIX, SOCK_STREAM, 0);
			if (fd < 0) return "";
			scope (exit) close(fd);
			sockaddr_un addr;
			addr.sun_family = AF_UNIX;
			static if (__traits(hasMember, sockaddr_un, "sun_len"))
				addr.sun_len = cast(ubyte) sockaddr_un.sizeof;
			const len = endpoint.length < addr.sun_path.length - 1 ? endpoint.length : addr.sun_path.length - 1;
			addr.sun_path[0 .. len] = cast(typeof(addr.sun_path[0])[]) endpoint[0 .. len];
			addr.sun_path[len] = 0;
			if (connect(fd, cast(sockaddr*) &addr, addr.sizeof) != 0)
				return "";
			if (write(fd, payload.ptr, payload.length) < 0)
				return "";
			string acc;
			char[8192] buf;
			while (true) {
				auto got = read(fd, buf.ptr, buf.length);
				if (got <= 0) break;
				acc ~= cast(string) buf[0 .. got];
				auto nl = acc.indexOf('\n');
				if (nl >= 0)
					return acc[0 .. nl].strip;
			}
			return acc.strip;
		}
	}
}
