/// Installation & environment self-test suite for RepoDrive (CLI + GUI).
module repodrive.self_test;

import core.thread : Thread;
import core.time : dur;
import std.conv : to;
import std.file : exists, isDir, mkdirRecurse, remove, rmdirRecurse, tempDir, thisExePath, write;
import std.path : buildPath, dirName;
import std.process : Config, environment, execute, thisProcessID;
import std.string : indexOf, splitLines, strip, toLower;
import std.uuid : randomUUID;
import repodrive.catalog : catalogPath, loadCatalog;
import repodrive.paths : cacheRoot, configRoot, ensureDirs, schemaPath;
import repodrive.schema : loadSchema;
import repodrive.vfs_client : VfsDaemonClient;
import repodrive.vfs_daemon : VfsDaemonOptions, VfsDaemonServer;

enum CheckSeverity : ubyte {
	pass,
	warn,
	fail,
	info,
}

struct SelfTestItem {
	string id;
	string title;
	CheckSeverity severity;
	string summary;
	string detail;
	string fixActionId; /// optional action id understood by GUI/CLI (e.g. "init-schema")
	string fixLabel;
}

string severityLabel(CheckSeverity s) @safe pure nothrow {
	final switch (s) {
	case CheckSeverity.pass: return "PASS";
	case CheckSeverity.warn: return "WARN";
	case CheckSeverity.fail: return "FAIL";
	case CheckSeverity.info: return "INFO";
	}
}

/// Run all RepoDrive installation and environment health checks.
SelfTestItem[] runInstallationSelfTest(string rootOpt = null, string probeRepo = null) @trusted {
	SelfTestItem[] items;
	items ~= checkBinaries();
	items ~= checkShimAndPath();
	items ~= checkGit();
	items ~= checkOsBackend();
	items ~= checkConfigAndSchema(rootOpt);
	items ~= checkIpcLoopback(probeRepo);
	items ~= checkForgeAuth();
	return items;
}

private SelfTestItem checkBinaries() @trusted {
	SelfTestItem it;
	it.id = "binaries";
	it.title = "Companion Binaries";
	string exeDir = ".";
	try exeDir = dirName(thisExePath()); catch (Exception) {}

	version (Windows)
		string[] bins = ["repodrive.exe", "repodrive-vfsd.exe", "repodrive-gui.exe"];
	else
		string[] bins = ["repodrive", "repodrive-vfsd"];

	string[] found;
	string[] missing;
	foreach (b; bins) {
		auto p = buildPath(exeDir, b);
		if (exists(p))
			found ~= b;
		else
			missing ~= b;
	}
	if (!missing.length) {
		it.severity = CheckSeverity.pass;
		it.summary = "All " ~ to!string(found.length) ~ " binaries present";
		it.detail = "Directory: " ~ exeDir;
	} else if (found.length) {
		it.severity = CheckSeverity.warn;
		it.summary = "Some companion binaries missing next to executable";
		it.detail = "Dir: " ~ exeDir ~ " | Found: " ~ joinComma(found) ~ " | Missing: " ~ joinComma(missing);
	} else {
		it.severity = CheckSeverity.info;
		it.summary = "Running outside an installed RepoDrive bundle";
		it.detail = "Dir: " ~ exeDir ~ " (expected " ~ joinComma(bins) ~ ")";
	}
	return it;
}

private SelfTestItem checkShimAndPath() @trusted {
	SelfTestItem it;
	it.id = "shim-path";
	it.title = "PATH & FreeCLI Shim";
	try {
		version (Windows) {
			auto r = execute(["where", "repodrive"], null, Config.suppressConsole);
			if (r.status == 0 && r.output.strip.length) {
				auto first = r.output.splitLines()[0].strip;
				it.severity = CheckSeverity.pass;
				it.summary = "repodrive resolves on PATH";
				it.detail = first;
				return it;
			}
			auto up = environment.get("USERPROFILE", "");
			auto shim = up.length ? buildPath(up, ".local", "bin", "repodrive.exe") : "";
			if (shim.length && exists(shim)) {
				it.severity = CheckSeverity.warn;
				it.summary = "Shim exists but ~/.local/bin is not on current PATH";
				it.detail = shim;
				return it;
			}
		} else {
			auto r = execute(["which", "repodrive"], null, Config.suppressConsole);
			if (r.status == 0 && r.output.strip.length) {
				it.severity = CheckSeverity.pass;
				it.summary = "repodrive resolves on PATH";
				it.detail = r.output.strip;
				return it;
			}
		}
	} catch (Exception) {}
	it.severity = CheckSeverity.warn;
	it.summary = "repodrive not found on PATH";
	it.detail = "Install via RepoDrive Setup (Ibex NSIS) or Homebrew so the FreeCLI canonical shim is registered.";
	return it;
}

private SelfTestItem checkGit() @trusted {
	SelfTestItem it;
	it.id = "git";
	it.title = "Git CLI";
	try {
		auto r = execute(["git", "--version"], null, Config.suppressConsole);
		if (r.status == 0) {
			it.severity = CheckSeverity.pass;
			it.summary = r.output.strip;
			it.detail = "Required for local Git history, branches, tags, and worktree virtualization.";
			return it;
		}
	} catch (Exception e) {
		it.severity = CheckSeverity.fail;
		it.summary = "Git executable not found";
		it.detail = e.msg;
		return it;
	}
	it.severity = CheckSeverity.fail;
	it.summary = "git --version failed";
	it.detail = "Install Git and ensure it is available on PATH.";
	return it;
}

private SelfTestItem checkOsBackend() @trusted {
	SelfTestItem it;
	it.id = "os-backend";
	it.title = "OS Drive Mount Backend";
	version (Windows) {
		import repodrive.projfs_win : projFsAvailable;
		bool projfs = projFsAvailable();
		bool winfsp = exists(`C:\Program Files (x86)\WinFsp\bin\winfsp-x64.dll`)
			|| exists(`C:\Program Files\WinFsp\bin\winfsp-x64.dll`);
		if (projfs && winfsp) {
			it.severity = CheckSeverity.pass;
			it.summary = "Windows ProjFS and WinFsp are both available";
			it.detail = "Recommended: --expose=auto (uses ProjFS for Explorer-native virtual folders).";
		} else if (projfs) {
			it.severity = CheckSeverity.pass;
			it.summary = "Windows ProjFS is enabled";
			it.detail = "ProjectedFSLib.dll loaded cleanly. Explorer-native mounting (--expose=projfs) is ready.";
		} else if (winfsp) {
			it.severity = CheckSeverity.pass;
			it.summary = "WinFsp is installed";
			it.detail = "Mount drives with repodrive mount G:\\RepoDrive or enable ProjFS for native folders.";
		} else {
			it.severity = CheckSeverity.warn;
			it.summary = "IPC-only mode (no OS mount driver enabled)";
			it.detail = "Editors and this GUI work immediately via Named Pipe IPC. To browse in Explorer, run as Administrator: Enable-WindowsOptionalFeature -Online -FeatureName Client-ProjFS -NoRestart";
			it.fixActionId = "copy-projfs-cmd";
			it.fixLabel = "Copy ProjFS Command";
		}
	} else version (linux) {
		bool hasFuse = false;
		try {
			auto r = execute(["which", "fusermount3"], null, Config.suppressConsole);
			hasFuse = (r.status == 0);
		} catch (Exception) {}
		if (hasFuse) {
			it.severity = CheckSeverity.pass;
			it.summary = "FUSE3 (fusermount3) is available";
			it.detail = "Use repodrive-mount or --expose=fuse3 to mount virtual drives.";
		} else {
			it.severity = CheckSeverity.warn;
			it.summary = "IPC-only mode (fusermount3 not found)";
			it.detail = "Install fuse3 to enable OS filesystem mounts.";
		}
	} else {
		bool hasMacFuse = exists("/Library/Filesystems/macfuse.fs");
		if (hasMacFuse) {
			it.severity = CheckSeverity.pass;
			it.summary = "macFUSE is installed";
			it.detail = "Use repodrive-mount to expose repositories as macOS volumes.";
		} else {
			it.severity = CheckSeverity.warn;
			it.summary = "IPC-only mode (macFUSE not detected)";
			it.detail = "Install macFUSE to enable Finder mounts; IPC mode works with zero setup.";
		}
	}
	return it;
}

private SelfTestItem checkConfigAndSchema(string rootOpt) @trusted {
	SelfTestItem it;
	it.id = "config-schema";
	it.title = "Config, Schema v2 & Cache";
	try {
		ensureDirs(rootOpt);
		auto sp = schemaPath(rootOpt);
		auto cp = catalogPath(rootOpt);
		auto cr = cacheRoot(rootOpt);

		// Verify cache writability
		auto probeFile = buildPath(cr, ".write-probe-" ~ to!string(thisProcessID()));
		write(probeFile, "ok");
		remove(probeFile);

		bool hasSchema = exists(sp);
		auto schema = loadSchema(rootOpt);
		auto cat = loadCatalog(rootOpt);

		if (hasSchema) {
			it.severity = CheckSeverity.pass;
			it.summary = "schema.kdl v" ~ to!string(schema.schemaVersion) ~ " valid, cache writable";
			it.detail = "Config: " ~ configRoot(rootOpt) ~ " | Cache: " ~ cr ~ " | Forge repos: " ~ to!string(cat.repos.length);
		} else {
			it.severity = CheckSeverity.warn;
			it.summary = "schema.kdl not initialized yet (using built-in v2 defaults)";
			it.detail = "Expected at: " ~ sp ~ " | Catalog: " ~ cp ~ " | Cache writable: yes";
			it.fixActionId = "init-schema";
			it.fixLabel = "Initialize Schema";
		}
	} catch (Exception e) {
		it.severity = CheckSeverity.fail;
		it.summary = "Config or cache directory check failed";
		it.detail = e.msg;
	}
	return it;
}

private SelfTestItem checkIpcLoopback(string probeRepo) @trusted {
	SelfTestItem it;
	it.id = "ipc-loopback";
	it.title = "VFS Daemon IPC Loopback";

	string tmpRepo;
	string repo = probeRepo;
	bool createdTmp = false;
	static void tryRm(string p) @trusted { try rmdirRecurse(p); catch (Exception) {} }
	scope (exit) {
		if (createdTmp && tmpRepo.length)
			tryRm(tmpRepo);
	}

	if (!repo.length || !exists(repo) || !isDir(repo)) {
		tmpRepo = buildPath(tempDir(), "repodrive-selftest-" ~ randomUUID().toString());
		mkdirRecurse(tmpRepo);
		createdTmp = true;
		auto initR = execute(["git", "-C", tmpRepo, "-c", "core.hooksPath=", "init", "-q"], null, Config.suppressConsole);
		if (initR.status != 0) {
			it.severity = CheckSeverity.warn;
			it.summary = "Skipped loopback test (could not create temp git repo)";
			it.detail = initR.output.strip;
			return it;
		}
		write(buildPath(tmpRepo, "README.txt"), "selftest\n");
		execute(["git", "-C", tmpRepo, "config", "user.email", "selftest@devcentr.local"], null, Config.suppressConsole);
		execute(["git", "-C", tmpRepo, "config", "user.name", "RepoDrive Self-Test"], null, Config.suppressConsole);
		execute(["git", "-C", tmpRepo, "config", "core.hooksPath", ""], null, Config.suppressConsole);
		execute(["git", "-C", tmpRepo, "config", "commit.gpgsign", "false"], null, Config.suppressConsole);
		execute(["git", "-C", tmpRepo, "-c", "core.hooksPath=", "add", "."], null, Config.suppressConsole);
		execute(["git", "-C", tmpRepo, "-c", "core.hooksPath=", "-c", "commit.gpgsign=false", "commit", "--no-verify", "-q", "-m", "init"], null, Config.suppressConsole);
		repo = tmpRepo;
	}

	auto tag = randomUUID().toString()[0 .. 8];
	version (Windows)
		string ep = `\\.\pipe\repodrive-selftest-` ~ tag;
	else
		string ep = buildPath(tempDir(), "repodrive-selftest-" ~ tag ~ ".sock");

	try {
		VfsDaemonOptions opts;
		opts.repos = [repo];
		opts.expose = "none";
		opts.persistent = true;
		opts.endpoint = ep;
		opts.registerInRegistry = false;

		auto srv = new VfsDaemonServer(opts);
		auto t = new Thread(() @trusted { srv.run(); });
		t.isDaemon = true;
		t.start();

		auto client = new VfsDaemonClient(repo, ep);
		bool pingOk = false;
		foreach (_; 0 .. 25) {
			if (client.ping()) {
				pingOk = true;
				break;
			}
			Thread.sleep(dur!"msecs"(40));
		}
		if (!pingOk) {
			srv.requestStop();
			foreach (_; 0 .. 15) {
				if (!t.isRunning) break;
				srv.wakeAcceptLoop();
				Thread.sleep(dur!"msecs"(25));
			}
			if (!t.isRunning) { try t.join(); catch (Exception) {} }
			it.severity = CheckSeverity.fail;
			it.summary = "Loopback IPC ping timed out";
			it.detail = "Endpoint: " ~ ep;
			return it;
		}
		auto ls = client.request("readdir");
		bool lsOk = ("ok" in ls) && ls["ok"].boolean;
		// Stop daemon cleanly without blocking indefinitely on a synchronous pipe accept race.
		srv.requestStop();
		foreach (_; 0 .. 20) {
			if (!t.isRunning) break;
			srv.wakeAcceptLoop();
			Thread.sleep(dur!"msecs"(25));
		}
		if (!t.isRunning) {
			try t.join(); catch (Exception) {}
		}

		if (lsOk) {
			it.severity = CheckSeverity.pass;
			it.summary = "Named Pipe / Unix Socket round-trip OK";
			it.detail = "Endpoint: " ~ ep ~ " (ping + readdir + shutdown succeeded)";
		} else {
			it.severity = CheckSeverity.fail;
			it.summary = "IPC ping succeeded but readdir failed";
			it.detail = ls.toString();
		}
	} catch (Exception e) {
		it.severity = CheckSeverity.fail;
		it.summary = "Loopback IPC error";
		it.detail = e.msg;
	}
	return it;
}

private SelfTestItem checkForgeAuth() @trusted {
	SelfTestItem it;
	it.id = "forge-auth";
	it.title = "Forge CLI Authentication";
	try {
		auto r = execute(["gh", "auth", "status"], null, Config.suppressConsole);
		if (r.status == 0) {
			it.severity = CheckSeverity.pass;
			it.summary = "GitHub CLI (gh) authenticated";
			it.detail = "Ready for remote forge facets and issues-browser integration.";
			return it;
		}
		it.severity = CheckSeverity.info;
		it.summary = "GitHub CLI not signed in (optional for local Git repos)";
		it.detail = "Run `gh auth login` or `repodrive login github.com` to mount remote forge facets.";
	} catch (Exception) {
		it.severity = CheckSeverity.info;
		it.summary = "gh CLI not found (optional for local Git repos)";
		it.detail = "Local Git virtualization works without forge auth.";
	}
	return it;
}

private string joinComma(string[] arr) @safe pure {
	string outStr;
	foreach (i, s; arr) {
		if (i > 0) outStr ~= ", ";
		outStr ~= s;
	}
	return outStr;
}

string formatSelfTestReport(const(SelfTestItem)[] items) @safe {
	string s = "RepoDrive Installation Self-Test Report\n";
	s ~= "=======================================\n";
	foreach (ref it; items) {
		s ~= "[" ~ severityLabel(it.severity) ~ "] " ~ it.title ~ ": " ~ it.summary ~ "\n";
		if (it.detail.length)
			s ~= "       " ~ it.detail ~ "\n";
	}
	return s;
}

unittest {
	import std.process : environment;
	auto tmp = buildPath(tempDir(), "repodrive-st-unit-" ~ randomUUID().toString());
	mkdirRecurse(tmp);
	static void tryRm(string p) @trusted { try rmdirRecurse(p); catch (Exception) {} }
	scope (exit) tryRm(tmp);

	auto prevCache = environment.get("REPODRIVE_CACHE", "");
	environment["REPODRIVE_CACHE"] = buildPath(tmp, "cache");
	scope (exit) {
		if (prevCache.length) environment["REPODRIVE_CACHE"] = prevCache;
		else environment.remove("REPODRIVE_CACHE");
	}

	auto items = runInstallationSelfTest(tmp);
	assert(items.length >= 6);
	foreach (ref it; items) {
		if (it.id == "ipc-loopback")
			assert(it.severity == CheckSeverity.pass, it.summary ~ ": " ~ it.detail);
	}
	auto rep = formatSelfTestReport(items);
	assert(rep.indexOf("VFS Daemon IPC Loopback") >= 0);
}
