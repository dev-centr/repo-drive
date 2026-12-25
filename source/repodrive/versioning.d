/// Generic, VCS-agnostic versioning port & adapters.
/// Editors talk strictly to `IVersionProvider` so Git plumbing stays outside the UI,
/// with an optional handoff to a dedicated Git client (RepoLab, GitKraken, Fork, etc.)
/// and a zero-Git `LocalSnapshotAdapter` fallback for plain folders.
module repodrive.versioning;

import std.algorithm : sort;
import std.conv : to;
import std.datetime.systime : Clock;
import std.digest.sha : sha256Of, toHexString;
import std.file : dirEntries, exists, isDir, isFile, mkdirRecurse, read, readText, SpanMode, write;
import std.json;
import std.path : absolutePath, baseName, buildNormalizedPath, buildPath, dirName;
import std.process : Config, execute, spawnProcess;
import std.string : indexOf, replace, split, strip, stripLeft, toLower;
import repodrive.local_git : findGitRoot, GitBranchInfo, GitRevisionInfo, GitWorktreeInfo, LocalGitMount;
import repodrive.vfs_client : VfsDaemonClient;

struct RevisionEntry {
	string id;        // commit sha or snapshot id
	string shortId;
	string timestamp;
	string author;
	string label;
	string folder;    // virtual path segment under history/by-index/
}

struct BranchEntry {
	string name;
	string remote;
	string targetId;
	bool current;
}

struct WorktreeEntry {
	string slug;
	string path;
	string branch;
}

interface IVersionProvider {
	string providerKind(); /// "git" | "local-snapshot"
	bool isAvailable();
	string rootPath();
	RevisionEntry[] listRevisions(int limit = 100);
	BranchEntry[] listBranches();
	WorktreeEntry[] listWorktrees();
	ubyte[] readFileAt(string revId, string relPath);
	string[] listDirAt(string revId, string relDir);
	string diffAgainstWorking(string revId, string relPath);
	bool createCheckpoint(string label, out string newId, out string errorMsg);
	bool restorePath(string revId, string relPath, out string backupPath, out string errorMsg);
	string externalClientName();
	bool openInExternalClient(string repoPath);
}

/// Git adapter backed by `LocalGitMount` directly or via `repodrive-vfsd` IPC.
final class GitVersionAdapter : IVersionProvider {
	string repoRoot;
	string externalClientCmd;
	string externalClientLabel;
	private LocalGitMount _local;
	private VfsDaemonClient _daemon;

	this(string dir, string extClientCmd = "", string extClientName = "External Git Client", bool useDaemon = true) @trusted {
		auto found = findGitRoot(dir);
		repoRoot = found.length ? found : buildNormalizedPath(absolutePath(dir));
		externalClientCmd = extClientCmd;
		externalClientLabel = extClientName.length ? extClientName : "External Git Client";
		_local = new LocalGitMount(repoRoot);
		if (useDaemon) {
			_daemon = new VfsDaemonClient(repoRoot);
		}
	}

	string providerKind() { return "git"; }
	bool isAvailable() { return _local.isGitRepo(); }
	string rootPath() { return repoRoot; }

	RevisionEntry[] listRevisions(int limit = 100) @trusted {
		RevisionEntry[] outList;
		foreach (rv; _local.listRevisions(limit)) {
			outList ~= RevisionEntry(rv.sha, rv.shortSha, rv.timestampIso, rv.author, rv.subject, rv.indexFolderName());
		}
		return outList;
	}

	BranchEntry[] listBranches() @trusted {
		BranchEntry[] outList;
		foreach (b; _local.listBranches())
			outList ~= BranchEntry(b.name, b.remote, b.sha, b.isCurrent);
		return outList;
	}

	WorktreeEntry[] listWorktrees() @trusted {
		WorktreeEntry[] outList;
		foreach (w; _local.listWorktrees())
			outList ~= WorktreeEntry(w.slug, w.path, w.branch);
		return outList;
	}

	ubyte[] readFileAt(string revId, string relPath) @trusted {
		auto clean = relPath.replace("\\", "/").stripLeft("/");
		if (_daemon !is null && _daemon.ping()) {
			auto d = _daemon.readFileBytes("history/by-sha/" ~ revId ~ "/" ~ clean);
			if (d !is null) return d;
		}
		ubyte[] data;
		if (_local.readFile("history/by-sha/" ~ revId ~ "/" ~ clean, data))
			return data;
		return null;
	}

	string[] listDirAt(string revId, string relDir) @trusted {
		auto clean = relDir.replace("\\", "/").strip("/");
		auto vp = clean.length ? ("history/by-sha/" ~ revId ~ "/" ~ clean) : ("history/by-sha/" ~ revId);
		string[] names;
		foreach (n; _local.readdir(vp))
			names ~= n.name;
		return names;
	}

	string diffAgainstWorking(string revId, string relPath) @trusted {
		return _local.diffRevisions(revId, "", relPath);
	}

	bool createCheckpoint(string label, out string newId, out string errorMsg) @trusted {
		newId = "";
		errorMsg = "";
		auto addR = execute(["git", "-C", repoRoot, "add", "-A"], null, Config.suppressConsole);
		if (addR.status != 0) {
			errorMsg = addR.output;
			return false;
		}
		auto msg = label.length ? label : "Checkpoint";
		auto cR = execute(["git", "-C", repoRoot, "commit", "-m", msg], null, Config.suppressConsole);
		if (cR.status != 0) {
			if (cR.output.indexOf("nothing to commit") >= 0) {
				newId = _local.headSha();
				return true;
			}
			errorMsg = cR.output;
			return false;
		}
		newId = _local.headSha();
		return true;
	}

	bool restorePath(string revId, string relPath, out string backupPath, out string errorMsg) @trusted {
		backupPath = "";
		errorMsg = "";
		auto data = readFileAt(revId, relPath);
		if (data is null) {
			errorMsg = "file not found at revision " ~ revId;
			return false;
		}
		auto target = buildPath(repoRoot, relPath);
		if (exists(target)) {
			auto bdir = buildPath(repoRoot, ".repodrive-backups");
			mkdirRecurse(bdir);
			backupPath = buildPath(bdir, to!string(Clock.currTime.toUnixTime) ~ "_" ~ relPath.replace("/", "_"));
			write(backupPath, read(target));
		}
		mkdirRecurse(dirName(target));
		write(target, data);
		return true;
	}

	string externalClientName() { return externalClientLabel; }

	bool openInExternalClient(string path) @trusted {
		auto target = path.length ? path : repoRoot;
		if (externalClientCmd.length) {
			try {
				spawnProcess([externalClientCmd, target], null, Config.suppressConsole);
				return true;
			} catch (Exception) {
				return false;
			}
		}
		// Try common installed dedicated Git clients, then fall back to OS folder open.
		foreach (cand; ["repolab", "fork", "gitkraken", "github"]) {
			try {
				spawnProcess([cand, target], null, Config.suppressConsole);
				return true;
			} catch (Exception) {}
		}
		version (Windows) {
			try { spawnProcess(["explorer.exe", target], null, Config.suppressConsole); return true; } catch (Exception) {}
		} else version (OSX) {
			try { spawnProcess(["open", target], null, Config.suppressConsole); return true; } catch (Exception) {}
		} else {
			try { spawnProcess(["xdg-open", target], null, Config.suppressConsole); return true; } catch (Exception) {}
		}
		return false;
	}
}

/// Zero-Git fallback adapter storing content-addressed snapshots under `<dir>/.history-snapshots/`.
final class LocalSnapshotAdapter : IVersionProvider {
	string dir;
	string storeDir;

	this(string projectDir) @trusted {
		dir = buildNormalizedPath(absolutePath(projectDir));
		storeDir = buildPath(dir, ".history-snapshots");
	}

	string providerKind() { return "local-snapshot"; }
	bool isAvailable() { return exists(dir) && isDir(dir); }
	string rootPath() { return dir; }

	private string manifestPath() const @safe { return buildPath(storeDir, "manifest.json"); }
	private string blobPath(string sha) const @safe { return buildPath(storeDir, "blobs", sha); }

	RevisionEntry[] listRevisions(int limit = 100) @trusted {
		if (!exists(manifestPath())) return null;
		RevisionEntry[] list;
		try {
			auto j = parseJSON(readText(manifestPath()));
			if (j.type == JSONType.array) {
				foreach (el; j.array) {
					list ~= RevisionEntry(
						el["id"].str,
						el["id"].str.length > 8 ? el["id"].str[0 .. 8] : el["id"].str,
						el["timestamp"].str,
						"local",
						el["label"].str,
						el["id"].str
					);
				}
			}
		} catch (Exception) {}
		if (limit > 0 && list.length > cast(size_t) limit)
			list = list[0 .. limit];
		return list;
	}

	BranchEntry[] listBranches() {
		return [BranchEntry("local", "", "latest", true)];
	}

	WorktreeEntry[] listWorktrees() {
		return [WorktreeEntry(baseName(dir), dir, "local")];
	}

	ubyte[] readFileAt(string revId, string relPath) @trusted {
		auto clean = relPath.replace("\\", "/").stripLeft("/");
		if (!exists(manifestPath())) return null;
		try {
			auto j = parseJSON(readText(manifestPath()));
			foreach (el; j.array) {
				if (el["id"].str == revId || el["id"].str.indexOf(revId) == 0) {
					if (auto files = "files" in el) {
						if (auto sha = clean in files.object) {
							auto bp = blobPath(sha.str);
							if (exists(bp)) return cast(ubyte[]) read(bp);
						}
					}
					break;
				}
			}
		} catch (Exception) {}
		return null;
	}

	string[] listDirAt(string revId, string relDir) @trusted {
		auto clean = relDir.replace("\\", "/").strip("/");
		string[] outNames;
		if (!exists(manifestPath())) return null;
		try {
			auto j = parseJSON(readText(manifestPath()));
			foreach (el; j.array) {
				if (el["id"].str == revId) {
					foreach (k, _; el["files"].object) {
						if (!clean.length || k.indexOf(clean ~ "/") == 0) {
							auto tail = clean.length ? k[clean.length + 1 .. $] : k;
							auto sl = tail.indexOf("/");
							auto seg = sl < 0 ? tail : tail[0 .. sl];
							bool seen = false;
							foreach (ex; outNames) if (ex == seg) { seen = true; break; }
							if (!seen) outNames ~= seg;
						}
					}
					break;
				}
			}
		} catch (Exception) {}
		return outNames;
	}

	string diffAgainstWorking(string revId, string relPath) @trusted {
		auto oldBytes = readFileAt(revId, relPath);
		auto curPath = buildPath(dir, relPath);
		auto newBytes = exists(curPath) && isFile(curPath) ? cast(ubyte[]) read(curPath) : null;
		if (oldBytes == newBytes) return "";
		return "--- " ~ revId ~ "/" ~ relPath ~ "\n+++ working/" ~ relPath ~ "\n@@ changed @@\n";
	}

	bool createCheckpoint(string label, out string newId, out string errorMsg) @trusted {
		newId = "";
		errorMsg = "";
		try {
			mkdirRecurse(buildPath(storeDir, "blobs"));
			JSONValue[string] fileMap;
			foreach (entry; dirEntries(dir, SpanMode.depth)) {
				if (!entry.isFile) continue;
				auto rel = entry.name[dir.length .. $].replace("\\", "/").stripLeft("/");
				if (rel.indexOf(".history-snapshots/") == 0 || rel.indexOf(".git/") == 0)
					continue;
				auto bytes = cast(ubyte[]) read(entry.name);
				auto sha = toHexString(sha256Of(bytes)).idup.toLower;
				auto bp = blobPath(sha);
				if (!exists(bp)) write(bp, bytes);
				fileMap[rel] = JSONValue(sha);
			}
			auto ts = Clock.currTime.toISOExtString();
			newId = to!string(Clock.currTime.toUnixTime) ~ "-" ~ toHexString(sha256Of(ts ~ label))[0 .. 6].idup.toLower;
			JSONValue snap = JSONValue([
				"id": JSONValue(newId),
				"timestamp": JSONValue(ts),
				"label": JSONValue(label.length ? label : "Snapshot"),
				"files": JSONValue(fileMap),
			]);
			JSONValue[] all = [snap];
			if (exists(manifestPath())) {
				auto prev = parseJSON(readText(manifestPath()));
				if (prev.type == JSONType.array)
					all ~= prev.array;
			}
			write(manifestPath(), JSONValue(all).toPrettyString());
			return true;
		} catch (Exception e) {
			errorMsg = e.msg;
			return false;
		}
	}

	bool restorePath(string revId, string relPath, out string backupPath, out string errorMsg) @trusted {
		backupPath = "";
		errorMsg = "";
		auto data = readFileAt(revId, relPath);
		if (data is null) {
			errorMsg = "snapshot file not found";
			return false;
		}
		auto target = buildPath(dir, relPath);
		if (exists(target)) {
			auto bdir = buildPath(storeDir, "restore-backups");
			mkdirRecurse(bdir);
			backupPath = buildPath(bdir, to!string(Clock.currTime.toUnixTime) ~ "_" ~ relPath.replace("/", "_"));
			write(backupPath, read(target));
		}
		mkdirRecurse(dirName(target));
		write(target, data);
		return true;
	}

	string externalClientName() { return "Open folder"; }

	bool openInExternalClient(string path) @trusted {
		auto target = path.length ? path : dir;
		version (Windows) {
			try { spawnProcess(["explorer.exe", target], null, Config.suppressConsole); return true; } catch (Exception) {}
		} else version (OSX) {
			try { spawnProcess(["open", target], null, Config.suppressConsole); return true; } catch (Exception) {}
		} else {
			try { spawnProcess(["xdg-open", target], null, Config.suppressConsole); return true; } catch (Exception) {}
		}
		return false;
	}
}

/// Returns `GitVersionAdapter` when `dir` is inside a Git repository, else `LocalSnapshotAdapter`.
IVersionProvider autoDetectVersionProvider(string dir, string externalClientCmd = "", string externalClientName = "External Git Client") @trusted {
	auto gitRoot = findGitRoot(dir);
	if (gitRoot.length)
		return new GitVersionAdapter(gitRoot, externalClientCmd, externalClientName);
	return new LocalSnapshotAdapter(dir);
}
