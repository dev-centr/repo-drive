/// Pure local Git repository virtualizer (read-only object store access).
/// Exposes:
///   latest/                         -> live working tree (excluding .git)
///   head/                           -> committed HEAD tree
///   history/by-index/<NNNN>_<sha>_<slug>/ -> chronological first-parent snapshots
///   history/by-date/<YYYY>/<MM>/<DD>/<HHMM>_<sha>_<slug>/ -> calendar browsing
///   history/by-sha/<sha-or-ref>/    -> lazy O(1) direct lookup by any valid rev/sha
///   branches/local/<branch>/        -> local branch trees
///   branches/remote/<remote>/<br>/  -> remote-tracking branch trees
///   tags/<tag>/                     -> tag trees
///   worktrees/<slug>/               -> linked worktrees via `git worktree list --porcelain`
///   .repodrive/{manifest,revisions,branches,tags,worktrees}.json
///
/// Never runs `git checkout` or mutates the working tree. All subprocesses
/// run silently with `Config.suppressConsole`.
module repodrive.local_git;

import std.algorithm : canFind, endsWith, map, min, startsWith;
import std.array : array, join, split;
import std.conv : to;
import std.file : dirEntries, exists, isDir, isFile, readFileBytes = read, SpanMode;
import std.format : format;
import std.json;
import std.path : absolutePath, baseName, buildNormalizedPath, buildPath, dirName;
import std.process : Config, execute;
import std.string : chomp, indexOf, lastIndexOf, replace, strip, stripLeft, stripRight, toLower;
import repodrive.schema : enabledLocalFacetNames, facetEnabled, MountSchema;

enum LocalVNodeKind : ubyte {
	dir,
	file
}

struct LocalVNode {
	string name;
	LocalVNodeKind kind;
	ulong size;
}

struct GitRevisionInfo {
	size_t index;
	string sha;
	string shortSha;
	string timestampIso; // e.g. 2026-12-25T13:10:00-06:00
	string dateYmd;      // YYYY-MM-DD
	string timeHhmm;     // HHMM
	string author;
	string subject;
	string slug;
	string[] parents;

	string indexFolderName() const pure @safe {
		auto prefix = index == 0 ? "0000-HEAD" : format("%04d", index);
		return slug.length ? (prefix ~ "_" ~ shortSha ~ "_" ~ slug) : (prefix ~ "_" ~ shortSha);
	}

	string dateFolderName() const pure @safe {
		return slug.length ? (timeHhmm ~ "_" ~ shortSha ~ "_" ~ slug) : (timeHhmm ~ "_" ~ shortSha);
	}
}

struct GitBranchInfo {
	string name;
	string remote; // empty for local branches
	string sha;
	bool isCurrent;
}

struct GitTagInfo {
	string name;
	string sha;
}

struct GitWorktreeInfo {
	string slug;
	string path;
	string head;
	string branch;
	bool bare;
	bool locked;
	bool detached;
}

/// Sanitize a commit subject or ref segment into a safe path slug (`@nogc`-friendly logic).
string sanitizeSlug(string raw, size_t maxLen = 40) @safe pure {
	char[] outBuf;
	bool prevDash = false;
	foreach (char c; raw) {
		if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) {
			outBuf ~= c;
			prevDash = false;
		} else if (c >= 'A' && c <= 'Z') {
			outBuf ~= cast(char)(c + 32);
			prevDash = false;
		} else if (!prevDash && outBuf.length > 0) {
			outBuf ~= '-';
			prevDash = true;
		}
		if (outBuf.length >= maxLen)
			break;
	}
	while (outBuf.length > 0 && outBuf[$ - 1] == '-')
		outBuf.length--;
	return outBuf.idup;
}

/// Run a git command silently inside `workDir`.
private auto runGit(string workDir, string[] args) @trusted {
	string[] cmd = ["git", "-C", workDir] ~ args;
	return execute(cmd, null, Config.suppressConsole);
}

/// Discover the enclosing Git repository root, or "" if not inside a Git repo.
string findGitRoot(string path) @trusted {
	if (!path.length || !exists(path))
		return "";
	auto dir = isDir(path) ? path : dirName(path);
	auto r = runGit(dir, ["rev-parse", "--show-toplevel"]);
	if (r.status != 0)
		return "";
	return buildNormalizedPath(r.output.strip);
}

/// Read raw stdout bytes from `git -C repoDir show <rev>:<relPath>` cleanly without mangling binary bytes.
private bool gitShowBytes(string repoDir, string spec, out ubyte[] data) @trusted {
	import std.process : pipeProcess, Redirect, wait;
	data = null;
	try {
		auto p = pipeProcess(["git", "-C", repoDir, "show", spec],
			Redirect.stdout | Redirect.stderr, null, Config.suppressConsole);
		ubyte[] buf;
		ubyte[16384] chunk;
		while (!p.stdout.eof) {
			auto got = p.stdout.rawRead(chunk);
			if (got.length == 0) break;
			buf ~= got;
		}
		auto rc = wait(p.pid);
		if (rc != 0)
			return false;
		data = buf;
		return true;
	} catch (Exception) {
		return false;
	}
}

final class LocalGitMount {
	string repoRoot;
	string name;
	MountSchema schema;
	int historyLimit = 200;

	this(string repoPath, MountSchema s = MountSchema.init, string mountName = "") @trusted {
		auto detected = findGitRoot(repoPath);
		repoRoot = detected.length ? detected : buildNormalizedPath(absolutePath(repoPath));
		schema = s.facets.length ? s : defaultSchema();
		historyLimit = schema.historyLimit > 0 ? schema.historyLimit : 200;
		name = mountName.length ? mountName : baseName(repoRoot);
	}

	private static MountSchema defaultSchema() @trusted {
		import repodrive.schema : ds = defaultSchema;
		return ds();
	}

	bool isGitRepo() const @trusted {
		return findGitRoot(repoRoot).length > 0;
	}

	string headSha() const @trusted {
		auto r = runGit(repoRoot, ["rev-parse", "HEAD"]);
		return r.status == 0 ? r.output.strip : "";
	}

	string currentBranch() const @trusted {
		auto r = runGit(repoRoot, ["rev-parse", "--abbrev-ref", "HEAD"]);
		return r.status == 0 ? r.output.strip : "";
	}

	GitRevisionInfo[] listRevisions(int limit = 0) const @trusted {
		auto cap = limit > 0 ? limit : historyLimit;
		// Unit-separator delimited format avoids subject escaping issues.
		enum fmt = "%H%x1f%h%x1f%aI%x1f%an%x1f%s%x1f%P";
		auto r = runGit(repoRoot, [
			"log", "--first-parent", "-n", to!string(cap), "--pretty=format:" ~ fmt
		]);
		if (r.status != 0)
			return null;
		GitRevisionInfo[] outList;
		size_t idx = 0;
		foreach (rawLine; r.output.split("\n")) {
			auto line = rawLine.stripRight("\r");
			if (!line.length) continue;
			auto parts = line.split("\x1f");
			if (parts.length < 5) continue;
			GitRevisionInfo info;
			info.index = idx++;
			info.sha = parts[0];
			info.shortSha = parts[1];
			info.timestampIso = parts[2];
			if (info.timestampIso.length >= 16) {
				info.dateYmd = info.timestampIso[0 .. 10];
				info.timeHhmm = info.timestampIso[11 .. 13] ~ info.timestampIso[14 .. 16];
			}
			info.author = parts[3];
			info.subject = parts[4];
			info.slug = sanitizeSlug(parts[4]);
			if (parts.length >= 6 && parts[5].strip.length)
				info.parents = parts[5].strip.split(" ");
			outList ~= info;
		}
		return outList;
	}

	GitBranchInfo[] listBranches() const @trusted {
		auto cur = currentBranch();
		auto r = runGit(repoRoot, [
			"for-each-ref",
			"--format=%(refname)%09%(objectname)",
			"refs/heads", "refs/remotes"
		]);
		if (r.status != 0) return null;
		GitBranchInfo[] outList;
		foreach (rawLine; r.output.split("\n")) {
			auto line = rawLine.stripRight("\r");
			if (!line.length) continue;
			auto parts = line.split("\t");
			if (parts.length < 2) continue;
			auto refName = parts[0];
			auto sha = parts[1];
			if (refName.startsWith("refs/heads/")) {
				auto b = refName["refs/heads/".length .. $];
				outList ~= GitBranchInfo(b, "", sha, b == cur);
			} else if (refName.startsWith("refs/remotes/")) {
				auto rest = refName["refs/remotes/".length .. $];
				if (rest.endsWith("/HEAD")) continue;
				auto slash = rest.indexOf("/");
				if (slash > 0)
					outList ~= GitBranchInfo(rest[slash + 1 .. $], rest[0 .. slash], sha, false);
			}
		}
		return outList;
	}

	GitTagInfo[] listTags() const @trusted {
		auto r = runGit(repoRoot, [
			"for-each-ref", "--sort=-creatordate",
			"--format=%(refname:short)%09%(objectname)",
			"refs/tags"
		]);
		if (r.status != 0) return null;
		GitTagInfo[] outList;
		foreach (rawLine; r.output.split("\n")) {
			auto line = rawLine.stripRight("\r");
			if (!line.length) continue;
			auto parts = line.split("\t");
			if (parts.length >= 2)
				outList ~= GitTagInfo(parts[0], parts[1]);
		}
		return outList;
	}

	GitWorktreeInfo[] listWorktrees() const @trusted {
		auto r = runGit(repoRoot, ["worktree", "list", "--porcelain"]);
		if (r.status != 0) return null;
		GitWorktreeInfo[] outList;
		GitWorktreeInfo cur;
		bool active = false;
		void flush() {
			if (!active || !cur.path.length) return;
			auto b = baseName(cur.path);
			cur.slug = sanitizeSlug(b);
			if (!cur.slug.length) cur.slug = "worktree";
			outList ~= cur;
			cur = GitWorktreeInfo.init;
			active = false;
		}
		foreach (rawLine; r.output.split("\n")) {
			auto line = rawLine.stripRight("\r");
			if (!line.length) { flush(); continue; }
			if (line.startsWith("worktree ")) {
				flush();
				active = true;
				cur.path = line["worktree ".length .. $].strip;
			} else if (line.startsWith("HEAD ")) {
				cur.head = line["HEAD ".length .. $].strip;
			} else if (line.startsWith("branch ")) {
				auto br = line["branch ".length .. $].strip;
				cur.branch = br.startsWith("refs/heads/") ? br["refs/heads/".length .. $] : br;
			} else if (line == "bare") {
				cur.bare = true;
			} else if (line == "locked" || line.startsWith("locked ")) {
				cur.locked = true;
			} else if (line == "detached") {
				cur.detached = true;
			}
		}
		flush();
		return outList;
	}

	private LocalVNode[] listDiskDir(string baseDir, string subPath) const @trusted {
		auto cleanSub = subPath.replace("\\", "/").strip("/");
		auto target = cleanSub.length ? buildPath(baseDir, cleanSub) : baseDir;
		if (!exists(target) || !isDir(target))
			return null;
		LocalVNode[] nodes;
		foreach (entry; dirEntries(target, SpanMode.shallow)) {
			auto nm = baseName(entry.name);
			if (nm == ".git") continue;
			if (entry.isDir)
				nodes ~= LocalVNode(nm, LocalVNodeKind.dir, 0);
			else
				nodes ~= LocalVNode(nm, LocalVNodeKind.file, entry.size);
		}
		return nodes;
	}

	private LocalVNode[] listGitTree(string rev, string subPath) const @trusted {
		auto cleanSub = subPath.replace("\\", "/").strip("/");
		auto spec = cleanSub.length ? (rev ~ ":" ~ cleanSub) : rev;
		auto r = runGit(repoRoot, ["ls-tree", "-l", spec]);
		if (r.status != 0) return null;
		LocalVNode[] nodes;
		foreach (rawLine; r.output.split("\n")) {
			auto line = rawLine.stripRight("\r");
			if (!line.length) continue;
			auto tab = line.indexOf("\t");
			if (tab < 0) continue;
			auto meta = line[0 .. tab].split(" ");
			auto nm = line[tab + 1 .. $];
			if (meta.length < 4) continue;
			auto kind = meta[1] == "tree" ? LocalVNodeKind.dir : LocalVNodeKind.file;
			ulong sz = 0;
			auto szStr = meta[3].strip;
			if (szStr != "-" && kind == LocalVNodeKind.file) {
				try sz = to!ulong(szStr); catch (Exception) {}
			}
			nodes ~= LocalVNode(nm, kind, sz);
		}
		return nodes;
	}

	private bool readGitFile(string rev, string relPath, out ubyte[] data) const @trusted {
		auto clean = relPath.replace("\\", "/").strip("/");
		if (!clean.length) return false;
		return gitShowBytes(repoRoot, rev ~ ":" ~ clean, data);
	}

	private bool resolveRevPath(string subPath, out string rev, out string innerPath) const @trusted {
		auto parts = subPath.replace("\\", "/").strip("/").split("/");
		if (parts.length == 0 || !parts[0].length) return false;
		// Matches a folder under history/by-index/, history/by-date/, branches/, tags/.
		rev = parts[0];
		innerPath = parts.length > 1 ? parts[1 .. $].join("/") : "";
		return true;
	}

	/// List directory contents at a repo-relative virtual path (`""` = repo facet root).
	LocalVNode[] readdir(string relVirtualPath) const @trusted {
		auto p = relVirtualPath.replace("\\", "/").strip("/");
		if (!p.length) {
			LocalVNode[] nodes;
			foreach (f; enabledLocalFacetNames(schema))
				nodes ~= LocalVNode(f, LocalVNodeKind.dir, 0);
			return nodes;
		}
		auto slash = p.indexOf("/");
		auto facet = slash < 0 ? p : p[0 .. slash];
		auto sub = slash < 0 ? "" : p[slash + 1 .. $];

		if (!facetEnabled(schema, facet))
			return null;

		switch (facet) {
		case "latest":
			return listDiskDir(repoRoot, sub);

		case "head":
			return listGitTree("HEAD", sub);

		case "history": {
			if (!sub.length) {
				return [
					LocalVNode("by-index", LocalVNodeKind.dir, 0),
					LocalVNode("by-date", LocalVNodeKind.dir, 0),
					LocalVNode("by-sha", LocalVNodeKind.dir, 0),
				];
			}
			auto s2 = sub.indexOf("/");
			auto mode = s2 < 0 ? sub : sub[0 .. s2];
			auto rest = s2 < 0 ? "" : sub[s2 + 1 .. $];
			if (mode == "by-index") {
				if (!rest.length) {
					return listRevisions().map!(rv => LocalVNode(rv.indexFolderName(), LocalVNodeKind.dir, 0)).array;
				}
				auto rslash = rest.indexOf("/");
				auto folder = rslash < 0 ? rest : rest[0 .. rslash];
				auto inner = rslash < 0 ? "" : rest[rslash + 1 .. $];
				foreach (rv; listRevisions()) {
					if (rv.indexFolderName() == folder)
						return listGitTree(rv.sha, inner);
				}
				return null;
			}
			if (mode == "by-date") {
				auto revs = listRevisions();
				if (!rest.length) {
					string[] years;
					foreach (rv; revs) {
						if (rv.dateYmd.length >= 4 && !years.canFind(rv.dateYmd[0 .. 4]))
							years ~= rv.dateYmd[0 .. 4];
					}
					return years.map!(y => LocalVNode(y, LocalVNodeKind.dir, 0)).array;
				}
				auto dp = rest.split("/");
				if (dp.length == 1) {
					string[] months;
					foreach (rv; revs) {
						if (rv.dateYmd.length >= 7 && rv.dateYmd[0 .. 4] == dp[0]) {
							auto m = rv.dateYmd[5 .. 7];
							if (!months.canFind(m)) months ~= m;
						}
					}
					return months.map!(m => LocalVNode(m, LocalVNodeKind.dir, 0)).array;
				}
				if (dp.length == 2) {
					string[] days;
					foreach (rv; revs) {
						if (rv.dateYmd.length >= 10 && rv.dateYmd[0 .. 4] == dp[0] && rv.dateYmd[5 .. 7] == dp[1]) {
							auto d = rv.dateYmd[8 .. 10];
							if (!days.canFind(d)) days ~= d;
						}
					}
					return days.map!(d => LocalVNode(d, LocalVNodeKind.dir, 0)).array;
				}
				if (dp.length == 3) {
					LocalVNode[] items;
					foreach (rv; revs) {
						if (rv.dateYmd == dp[0] ~ "-" ~ dp[1] ~ "-" ~ dp[2])
							items ~= LocalVNode(rv.dateFolderName(), LocalVNodeKind.dir, 0);
					}
					return items;
				}
				// dp.length >= 4: YYYY/MM/DD/<entry>/<inner...>
				auto targetYmd = dp[0] ~ "-" ~ dp[1] ~ "-" ~ dp[2];
				auto entryName = dp[3];
				auto inner = dp.length > 4 ? dp[4 .. $].join("/") : "";
				foreach (rv; revs) {
					if (rv.dateYmd == targetYmd && rv.dateFolderName() == entryName)
						return listGitTree(rv.sha, inner);
				}
				return null;
			}
			if (mode == "by-sha") {
				if (!rest.length) {
					return listRevisions(min(historyLimit, 64))
						.map!(rv => LocalVNode(rv.sha, LocalVNodeKind.dir, 0)).array;
				}
				string rev, inner;
				if (!resolveRevPath(rest, rev, inner)) return null;
				return listGitTree(rev, inner);
			}
			return null;
		}

		case "branches": {
			if (!sub.length)
				return [LocalVNode("local", LocalVNodeKind.dir, 0), LocalVNode("remote", LocalVNodeKind.dir, 0)];
			auto s2 = sub.indexOf("/");
			auto kind = s2 < 0 ? sub : sub[0 .. s2];
			auto rest = s2 < 0 ? "" : sub[s2 + 1 .. $];
			auto branches = listBranches();
			if (kind == "local") {
				return listRefNamespace(branches, "", rest, schema.branchFlatten);
			}
			if (kind == "remote") {
				if (!rest.length) {
					string[] remotes;
					foreach (b; branches)
						if (b.remote.length && !remotes.canFind(b.remote))
							remotes ~= b.remote;
					return remotes.map!(rem => LocalVNode(rem, LocalVNodeKind.dir, 0)).array;
				}
				auto rs = rest.indexOf("/");
				auto remName = rs < 0 ? rest : rest[0 .. rs];
				auto remRest = rs < 0 ? "" : rest[rs + 1 .. $];
				return listRefNamespace(branches, remName, remRest, schema.branchFlatten);
			}
			return null;
		}

		case "tags": {
			auto tags = listTags();
			if (!sub.length)
				return tags.map!(t => LocalVNode(schema.branchFlatten ? t.name.replace("/", "__") : t.name, LocalVNodeKind.dir, 0)).array;
			foreach (t; tags) {
				auto displayName = schema.branchFlatten ? t.name.replace("/", "__") : t.name;
				if (sub == displayName)
					return listGitTree(t.sha, "");
				if (sub.startsWith(displayName ~ "/"))
					return listGitTree(t.sha, sub[displayName.length + 1 .. $]);
			}
			return null;
		}

		case "worktrees": {
			auto wts = listWorktrees();
			if (!sub.length)
				return wts.map!(w => LocalVNode(w.slug, LocalVNodeKind.dir, 0)).array;
			auto ws = sub.indexOf("/");
			auto slug = ws < 0 ? sub : sub[0 .. ws];
			auto inner = ws < 0 ? "" : sub[ws + 1 .. $];
			foreach (w; wts) {
				if (w.slug == slug)
					return listDiskDir(w.path, inner);
			}
			return null;
		}

		case ".repodrive":
			if (!sub.length) {
				return [
					LocalVNode("manifest.json", LocalVNodeKind.file, cast(ulong) metaJson("manifest.json").length),
					LocalVNode("revisions.json", LocalVNodeKind.file, cast(ulong) metaJson("revisions.json").length),
					LocalVNode("branches.json", LocalVNodeKind.file, cast(ulong) metaJson("branches.json").length),
					LocalVNode("tags.json", LocalVNodeKind.file, cast(ulong) metaJson("tags.json").length),
					LocalVNode("worktrees.json", LocalVNodeKind.file, cast(ulong) metaJson("worktrees.json").length),
				];
			}
			return null;

		default:
			return null;
		}
	}

	private LocalVNode[] listRefNamespace(GitBranchInfo[] all, string remoteFilter, string rest, bool flatten) const @trusted {
		GitBranchInfo[] filtered;
		foreach (b; all) {
			if (b.remote == remoteFilter)
				filtered ~= b;
		}
		if (!rest.length) {
			string[] top;
			foreach (b; filtered) {
				auto display = flatten ? b.name.replace("/", "__") : b.name;
				auto sl = display.indexOf("/");
				auto seg = sl < 0 ? display : display[0 .. sl];
				if (!top.canFind(seg)) top ~= seg;
			}
			return top.map!(s => LocalVNode(s, LocalVNodeKind.dir, 0)).array;
		}
		// Exact branch match or nested branch prefix or inner tree path
		foreach (b; filtered) {
			auto display = flatten ? b.name.replace("/", "__") : b.name;
			if (rest == display)
				return listGitTree(b.sha, "");
			if (rest.startsWith(display ~ "/"))
				return listGitTree(b.sha, rest[display.length + 1 .. $]);
		}
		// Prefix directory for nested branch names like `feat/`
		string[] nextSegs;
		auto prefix = rest ~ "/";
		foreach (b; filtered) {
			auto display = flatten ? b.name.replace("/", "__") : b.name;
			if (display.startsWith(prefix)) {
				auto tail = display[prefix.length .. $];
				auto sl = tail.indexOf("/");
				auto seg = sl < 0 ? tail : tail[0 .. sl];
				if (!nextSegs.canFind(seg)) nextSegs ~= seg;
			}
		}
		return nextSegs.map!(s => LocalVNode(s, LocalVNodeKind.dir, 0)).array;
	}

	bool readFile(string relVirtualPath, out ubyte[] data) const @trusted {
		data = null;
		auto p = relVirtualPath.replace("\\", "/").strip("/");
		auto slash = p.indexOf("/");
		if (slash < 0) return false;
		auto facet = p[0 .. slash];
		auto sub = p[slash + 1 .. $];
		if (!facetEnabled(schema, facet)) return false;

		switch (facet) {
		case "latest": {
			auto diskPath = buildPath(repoRoot, sub);
			if (!exists(diskPath) || !isFile(diskPath)) return false;
			data = cast(ubyte[]) readFileBytes(diskPath);
			return true;
		}
		case "head":
			return readGitFile("HEAD", sub, data);
		case "history": {
			auto s2 = sub.indexOf("/");
			if (s2 < 0) return false;
			auto mode = sub[0 .. s2];
			auto rest = sub[s2 + 1 .. $];
			if (mode == "by-index") {
				auto rslash = rest.indexOf("/");
				if (rslash < 0) return false;
				auto folder = rest[0 .. rslash];
				auto inner = rest[rslash + 1 .. $];
				foreach (rv; listRevisions()) {
					if (rv.indexFolderName() == folder)
						return readGitFile(rv.sha, inner, data);
				}
				return false;
			}
			if (mode == "by-date") {
				auto dp = rest.split("/");
				if (dp.length < 5) return false;
				auto targetYmd = dp[0] ~ "-" ~ dp[1] ~ "-" ~ dp[2];
				auto entryName = dp[3];
				auto inner = dp[4 .. $].join("/");
				foreach (rv; listRevisions()) {
					if (rv.dateYmd == targetYmd && rv.dateFolderName() == entryName)
						return readGitFile(rv.sha, inner, data);
				}
				return false;
			}
			if (mode == "by-sha") {
				string rev, inner;
				if (!resolveRevPath(rest, rev, inner) || !inner.length) return false;
				return readGitFile(rev, inner, data);
			}
			return false;
		}
		case "branches": {
			auto s2 = sub.indexOf("/");
			if (s2 < 0) return false;
			auto kind = sub[0 .. s2];
			auto rest = sub[s2 + 1 .. $];
			auto branches = listBranches();
			string remFilter = "";
			string brRest = rest;
			if (kind == "remote") {
				auto rs = rest.indexOf("/");
				if (rs < 0) return false;
				remFilter = rest[0 .. rs];
				brRest = rest[rs + 1 .. $];
			} else if (kind != "local")
				return false;
			foreach (b; branches) {
				if (b.remote != remFilter) continue;
				auto display = schema.branchFlatten ? b.name.replace("/", "__") : b.name;
				if (brRest.startsWith(display ~ "/"))
					return readGitFile(b.sha, brRest[display.length + 1 .. $], data);
			}
			return false;
		}
		case "tags":
			foreach (t; listTags()) {
				auto display = schema.branchFlatten ? t.name.replace("/", "__") : t.name;
				if (sub.startsWith(display ~ "/"))
					return readGitFile(t.sha, sub[display.length + 1 .. $], data);
			}
			return false;
		case "worktrees": {
			auto ws = sub.indexOf("/");
			if (ws < 0) return false;
			auto slug = sub[0 .. ws];
			auto inner = sub[ws + 1 .. $];
			foreach (w; listWorktrees()) {
				if (w.slug == slug) {
					auto diskPath = buildPath(w.path, inner);
					if (!exists(diskPath) || !isFile(diskPath)) return false;
					data = cast(ubyte[]) readFileBytes(diskPath);
					return true;
				}
			}
			return false;
		}
		case ".repodrive": {
			auto s = metaJson(sub);
			if (!s.length) return false;
			data = cast(ubyte[]) s.dup;
			return true;
		}
		default:
			return false;
		}
	}

	bool isDirPath(string relVirtualPath) const @trusted {
		auto p = relVirtualPath.replace("\\", "/").strip("/");
		if (!p.length) return true;
		auto slash = p.lastIndexOf("/");
		auto parent = slash < 0 ? "" : p[0 .. slash];
		auto base = slash < 0 ? p : p[slash + 1 .. $];
		// Direct lookup shortcut for arbitrary sha under history/by-sha/<sha>
		if (parent == "history/by-sha") {
			auto r = runGit(repoRoot, ["cat-file", "-t", base ~ "^{tree}"]);
			if (r.status == 0) return true;
		}
		foreach (n; readdir(parent)) {
			if (n.name == base)
				return n.kind == LocalVNodeKind.dir;
		}
		return false;
	}

	string diffRevisions(string revA, string revB, string relPath = "") const @trusted {
		string[] args = ["diff"];
		if (revA.length) args ~= revA;
		if (revB.length) args ~= revB;
		if (relPath.length) {
			args ~= "--";
			args ~= relPath.replace("\\", "/").stripLeft("/");
		}
		auto r = runGit(repoRoot, args);
		return r.status == 0 ? r.output : "";
	}

	string metaJson(string fileName) const @trusted {
		switch (fileName) {
		case "manifest.json": {
			JSONValue j = JSONValue([
				"schemaVersion": JSONValue(schema.schemaVersion),
				"repoRoot": JSONValue(repoRoot),
				"name": JSONValue(name),
				"headSha": JSONValue(headSha()),
				"branch": JSONValue(currentBranch()),
				"historyLimit": JSONValue(historyLimit),
				"branchFlatten": JSONValue(schema.branchFlatten),
			]);
			return j.toPrettyString() ~ "\n";
		}
		case "revisions.json": {
			JSONValue[] arr;
			foreach (rv; listRevisions()) {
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
			return JSONValue(arr).toPrettyString() ~ "\n";
		}
		case "branches.json": {
			JSONValue[] arr;
			foreach (b; listBranches()) {
				arr ~= JSONValue([
					"name": JSONValue(b.name),
					"remote": JSONValue(b.remote),
					"sha": JSONValue(b.sha),
					"current": JSONValue(b.isCurrent),
				]);
			}
			return JSONValue(arr).toPrettyString() ~ "\n";
		}
		case "tags.json": {
			JSONValue[] arr;
			foreach (t; listTags()) {
				arr ~= JSONValue(["name": JSONValue(t.name), "sha": JSONValue(t.sha)]);
			}
			return JSONValue(arr).toPrettyString() ~ "\n";
		}
		case "worktrees.json": {
			JSONValue[] arr;
			foreach (w; listWorktrees()) {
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
			return JSONValue(arr).toPrettyString() ~ "\n";
		}
		default:
			return "";
		}
	}
}
