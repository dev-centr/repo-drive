/// Tracks currently active `repodrive-vfsd` daemons and recently mounted repositories.
/// Persists KDL files under `cacheRoot()/active-daemons.kdl` and `configRoot()/recent.kdl`.
module repodrive.mount_registry;

import std.algorithm : sort;
import std.conv : to;
import std.datetime.systime : Clock;
import std.file : exists, readText, write;
import std.path : absolutePath, buildNormalizedPath, buildPath;
import std.string : replace, strip, toLower;
import kdl;
import repodrive.paths : cacheRoot, configRoot, ensureDirs;
import repodrive.vfs_daemon : isPidAlive;

struct ActiveDaemonEntry {
	string repoRoot;
	string name;
	string endpoint;
	uint pid;
	string backend = "ipc-only";
	string mountPoint;
	string startedAt;
}

struct RecentMountEntry {
	string repoRoot;
	string name;
	string lastMountedAt;
	string lastBackend = "ipc-only";
	string lastMountPoint;
}

string activeDaemonsPath(string root = null) @trusted {
	return buildPath(cacheRoot(root), "active-daemons.kdl");
}

string recentMountsPath(string root = null) @trusted {
	return buildPath(configRoot(root), "recent.kdl");
}

private string normKey(string p) @safe {
	if (!p.length) return "";
	auto n = buildNormalizedPath(absolutePath(p));
	version (Windows) return n.toLower;
	else return n;
}

private string escapeKdl(string s) @safe pure {
	return s.replace(`\`, `\\`).replace(`"`, `\"`).replace("\r", "").replace("\n", " ");
}

private string nowIso() @trusted {
	return Clock.currTime().toISOExtString();
}

/// Load active daemon entries, optionally pruning entries whose PID is no longer alive.
ActiveDaemonEntry[] loadActiveDaemons(bool pruneDead = true, string root = null) @trusted {
	auto p = activeDaemonsPath(root);
	if (!exists(p))
		return null;
	ActiveDaemonEntry[] entries;
	bool pruned = false;
	try {
		auto doc = parseKdl(readText(p));
		foreach (node; doc.nodes) {
			if (node.name != "daemon") continue;
			ActiveDaemonEntry e;
			if (node.arguments.length)
				e.repoRoot = node.arguments[0].asString;
			foreach (ch; node.children) {
				if (!ch.arguments.length) continue;
				switch (ch.name) {
				case "repo": e.repoRoot = ch.arguments[0].asString; break;
				case "name": e.name = ch.arguments[0].asString; break;
				case "endpoint": e.endpoint = ch.arguments[0].asString; break;
				case "pid":
					try e.pid = cast(uint) ch.arguments[0].asInt; catch (Exception) {}
					break;
				case "backend": e.backend = ch.arguments[0].asString; break;
				case "mount-point": e.mountPoint = ch.arguments[0].asString; break;
				case "started-at": e.startedAt = ch.arguments[0].asString; break;
				default: break;
				}
			}
			if (!e.repoRoot.length) continue;
			if (pruneDead && e.pid != 0 && !isPidAlive(e.pid)) {
				pruned = true;
				continue;
			}
			entries ~= e;
		}
	} catch (Exception) {
		return null;
	}
	if (pruned)
		saveActiveDaemons(entries, root);
	return entries;
}

void saveActiveDaemons(const(ActiveDaemonEntry)[] entries, string root = null) @trusted {
	ensureDirs(root);
	string s = "// RepoDrive active VFS daemon registry\n";
	foreach (ref e; entries) {
		s ~= "daemon \"" ~ escapeKdl(e.repoRoot) ~ "\" {\n";
		s ~= "    name \"" ~ escapeKdl(e.name) ~ "\"\n";
		s ~= "    endpoint \"" ~ escapeKdl(e.endpoint) ~ "\"\n";
		s ~= "    pid " ~ to!string(e.pid) ~ "\n";
		s ~= "    backend \"" ~ escapeKdl(e.backend) ~ "\"\n";
		if (e.mountPoint.length)
			s ~= "    mount-point \"" ~ escapeKdl(e.mountPoint) ~ "\"\n";
		if (e.startedAt.length)
			s ~= "    started-at \"" ~ escapeKdl(e.startedAt) ~ "\"\n";
		s ~= "}\n";
	}
	write(activeDaemonsPath(root), s);
}

/// Register (or update) an active daemon and record it in recent mounts.
void registerActiveDaemon(ActiveDaemonEntry e, string root = null) @trusted {
	if (!e.startedAt.length)
		e.startedAt = nowIso();
	auto existing = loadActiveDaemons(true, root);
	const key = normKey(e.repoRoot);
	bool updated = false;
	foreach (ref cur; existing) {
		if ((e.endpoint.length && cur.endpoint == e.endpoint && cur.pid == e.pid)
			|| (key.length && normKey(cur.repoRoot) == key && cur.endpoint == e.endpoint)) {
			cur = e;
			updated = true;
			break;
		}
	}
	if (!updated)
		existing ~= e;
	saveActiveDaemons(existing, root);

	recordRecentMount(RecentMountEntry(
		e.repoRoot,
		e.name,
		e.startedAt,
		e.backend,
		e.mountPoint,
	), root);
}

/// Remove a daemon entry matching `endpoint` and `pid`.
void unregisterActiveDaemon(string endpoint, uint pid, string root = null) @trusted {
	auto p = activeDaemonsPath(root);
	if (!exists(p)) return;
	auto existing = loadActiveDaemons(false, root);
	ActiveDaemonEntry[] kept;
	foreach (ref e; existing) {
		if (e.endpoint == endpoint && (pid == 0 || e.pid == pid))
			continue;
		kept ~= e;
	}
	saveActiveDaemons(kept, root);
}

/// Load recently mounted repositories, most recent first.
RecentMountEntry[] loadRecentMounts(string root = null) @trusted {
	auto p = recentMountsPath(root);
	if (!exists(p))
		return null;
	RecentMountEntry[] entries;
	try {
		auto doc = parseKdl(readText(p));
		foreach (node; doc.nodes) {
			if (node.name != "recent") continue;
			RecentMountEntry e;
			if (node.arguments.length)
				e.repoRoot = node.arguments[0].asString;
			foreach (ch; node.children) {
				if (!ch.arguments.length) continue;
				switch (ch.name) {
				case "name": e.name = ch.arguments[0].asString; break;
				case "last-mounted-at": e.lastMountedAt = ch.arguments[0].asString; break;
				case "last-backend": e.lastBackend = ch.arguments[0].asString; break;
				case "last-mount-point": e.lastMountPoint = ch.arguments[0].asString; break;
				default: break;
				}
			}
			if (e.repoRoot.length)
				entries ~= e;
		}
	} catch (Exception) {
		return null;
	}
	return entries;
}

void saveRecentMounts(const(RecentMountEntry)[] entries, string root = null) @trusted {
	ensureDirs(root);
	string s = "// RepoDrive recently mounted repositories\n";
	foreach (ref e; entries) {
		s ~= "recent \"" ~ escapeKdl(e.repoRoot) ~ "\" {\n";
		s ~= "    name \"" ~ escapeKdl(e.name) ~ "\"\n";
		if (e.lastMountedAt.length)
			s ~= "    last-mounted-at \"" ~ escapeKdl(e.lastMountedAt) ~ "\"\n";
		if (e.lastBackend.length)
			s ~= "    last-backend \"" ~ escapeKdl(e.lastBackend) ~ "\"\n";
		if (e.lastMountPoint.length)
			s ~= "    last-mount-point \"" ~ escapeKdl(e.lastMountPoint) ~ "\"\n";
		s ~= "}\n";
	}
	write(recentMountsPath(root), s);
}

/// Upsert a recent mount entry at the front of `recent.kdl` (capped at 32 entries).
void recordRecentMount(RecentMountEntry e, string root = null) @trusted {
	if (!e.repoRoot.length) return;
	if (!e.lastMountedAt.length)
		e.lastMountedAt = nowIso();
	auto existing = loadRecentMounts(root);
	const key = normKey(e.repoRoot);
	RecentMountEntry[] next = [e];
	foreach (ref cur; existing) {
		if (normKey(cur.repoRoot) == key)
			continue;
		next ~= cur;
		if (next.length >= 32)
			break;
	}
	saveRecentMounts(next, root);
}

unittest {
	import std.file : mkdirRecurse, rmdirRecurse, tempDir;
	import std.process : thisProcessID;
	import std.uuid : randomUUID;

	auto tmp = buildPath(tempDir(), "repodrive-reg-test-" ~ randomUUID().toString());
	mkdirRecurse(tmp);
	static void tryRm(string p) @trusted { try rmdirRecurse(p); catch (Exception) {} }
	scope (exit) tryRm(tmp);

	// Note: activeDaemonsPath uses cacheRoot (REPODRIVE_CACHE env or LOCALAPPDATA), so test via save/load + recent.
	import std.process : environment;
	auto prevCache = environment.get("REPODRIVE_CACHE", "");
	environment["REPODRIVE_CACHE"] = buildPath(tmp, "cache");
	scope (exit) {
		if (prevCache.length) environment["REPODRIVE_CACHE"] = prevCache;
		else environment.remove("REPODRIVE_CACHE");
	}

	auto selfPid = thisProcessID();
	registerActiveDaemon(ActiveDaemonEntry(
		buildPath(tmp, "repo-a"), "repo-a", "pipe://test-a", selfPid, "projfs", `G:\RepoA`, "2026-12-25T12:00:00Z"
	), tmp);
	registerActiveDaemon(ActiveDaemonEntry(
		buildPath(tmp, "repo-dead"), "repo-dead", "pipe://test-dead", 999_999_999, "ipc-only", "", "2026-12-25T11:00:00Z"
	), tmp);

	auto active = loadActiveDaemons(true, tmp);
	assert(active.length == 1);
	assert(active[0].name == "repo-a");
	assert(active[0].backend == "projfs");

	auto recents = loadRecentMounts(tmp);
	assert(recents.length == 2);
	assert(recents[0].name == "repo-dead"); // most recently registered
	assert(recents[1].name == "repo-a");

	unregisterActiveDaemon("pipe://test-a", selfPid, tmp);
	assert(loadActiveDaemons(false, tmp).length == 0);
}
