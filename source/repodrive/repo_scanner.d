/// Repository discovery, VCS detection, project SVG icon detection, and
/// technology stack recognition (powered by `freecli/project-map` and borrowing
/// DevCentr Projects' zero-subprocess `.git/HEAD` & `config` hive scanner).
module repodrive.repo_scanner;

import std.algorithm : canFind, endsWith, sort, startsWith;
import std.file : DirEntry, SpanMode, dirEntries, exists, getSize, isDir, isFile, readText;
import std.path : absolutePath, baseName, buildNormalizedPath, buildPath, dirName, extension, isAbsolute;
import std.process : environment;
import std.string : indexOf, lineSplitter, strip, toLower;
import project_map.recognizer : ProjectRecognizer;
import project_map.types : RecognitionRule, ViewOptions;
import repodrive.mount_registry : ActiveDaemonEntry, RecentMountEntry;

enum VcsKind : ubyte {
	none,
	git,
	jujutsu,
	mercurial,
	subversion,
	fossil,
	pijul,
}

string vcsDisplayName(VcsKind k) @safe pure nothrow {
	final switch (k) {
	case VcsKind.none: return "Folder";
	case VcsKind.git: return "Git";
	case VcsKind.jujutsu: return "Jujutsu";
	case VcsKind.mercurial: return "Mercurial";
	case VcsKind.subversion: return "Subversion";
	case VcsKind.fossil: return "Fossil";
	case VcsKind.pijul: return "Pijul";
	}
}

struct DiscoveredRepo {
	string name;
	string path;
	string host;
	string owner;
	VcsKind vcs = VcsKind.none;
	bool isWorktree;
	string branch;
	string remoteUrl;
	string[] stacks;
	string iconSvgPath;
	bool isActive;
	string activeEndpoint;
	string activeBackend;
	string activeMountPoint;
	string lastMountedAt;
}

/// Default code root: `CODE_ROOT` -> `code` -> `~/code`.
string defaultCodeRoot(string overrideRoot = null) @trusted {
	if (overrideRoot.length)
		return overrideRoot;
	auto env = environment.get("CODE_ROOT", "");
	if (env.length) return env;
	auto envLower = environment.get("code", "");
	if (envLower.length) return envLower;
	auto home = environment.get("USERPROFILE", environment.get("HOME", ""));
	if (home.length)
		return buildPath(home, "code");
	return ".";
}

/// Detect VCS type for a repository directory without spawning subprocesses.
VcsKind detectVcsKind(string dir, out bool isWorktree) @trusted {
	isWorktree = false;
	if (!dir.length || !exists(dir) || !isDir(dir))
		return VcsKind.none;
	auto jj = buildPath(dir, ".jj");
	if (exists(jj) && isDir(jj))
		return VcsKind.jujutsu;
	auto git = buildPath(dir, ".git");
	if (exists(git)) {
		isWorktree = isFile(git);
		return VcsKind.git;
	}
	if (exists(buildPath(dir, ".hg")))
		return VcsKind.mercurial;
	if (exists(buildPath(dir, ".svn")))
		return VcsKind.subversion;
	if (exists(buildPath(dir, ".fslckout")) || exists(buildPath(dir, "_FOSSIL_")))
		return VcsKind.fossil;
	if (exists(buildPath(dir, ".pijul")))
		return VcsKind.pijul;
	return VcsKind.none;
}

private bool isSafeIconSvg(string p) @trusted {
	try {
		if (!exists(p) || !isFile(p)) return false;
		const sz = getSize(p);
		return sz > 20 && sz <= 131_072; // <= 128 KB
	} catch (Exception) {
		return false;
	}
}

private string findSvgInDir(string dir, string[] preferredSuffixes) @trusted {
	if (!exists(dir) || !isDir(dir)) return "";
	string[] svgs;
	try {
		foreach (DirEntry e; dirEntries(dir, SpanMode.shallow, false)) {
			if (!e.isFile) continue;
			if (extension(e.name).toLower == ".svg" && isSafeIconSvg(e.name))
				svgs ~= e.name;
		}
	} catch (Exception) {
		return "";
	}
	if (!svgs.length) return "";
	svgs.sort!((a, b) => baseName(a).toLower < baseName(b).toLower);
	foreach (suf; preferredSuffixes) {
		foreach (cand; svgs) {
			if (baseName(cand).toLower.endsWith(suf))
				return cand;
		}
	}
	return "";
}

/// Detect a project's SVG brand icon / app mark using priority paths.
/// Returns `""` if no suitable SVG icon is found (caller falls back to VCS icon).
string detectProjectIconPath(string repoDir) @trusted {
	if (!repoDir.length || !exists(repoDir) || !isDir(repoDir))
		return "";

	// 1. assets/icons/*-mark.svg, *-app.svg, *-glyph.svg, or any icon SVG
	auto iconsDir = buildPath(repoDir, "assets", "icons");
	if (auto p = findSvgInDir(iconsDir, ["-mark.svg", "-app.svg", "-icon.svg", "-glyph.svg", ".svg"]))
		return p;

	// 2. app/assets/icons/ (monorepo layout like devhome/vibrato)
	auto appIconsDir = buildPath(repoDir, "app", "assets", "icons");
	if (auto p = findSvgInDir(appIconsDir, ["-mark.svg", "-app.svg", "-icon.svg", "-glyph.svg", ".svg"]))
		return p;

	// 3. Well-known single SVG files
	static immutable string[] directCandidates = [
		"public/favicon.svg",
		"public/logo.svg",
		"assets/logo.svg",
		"assets/icon.svg",
		"logo.svg",
		"icon.svg",
		"favicon.svg",
		"app/public/favicon.svg",
		"web/public/favicon.svg",
	];
	foreach (rel; directCandidates) {
		auto cand = buildPath(repoDir, rel);
		if (isSafeIconSvg(cand))
			return cand;
	}

	// 4. assets/*-mark.svg or *-logo.svg
	if (auto p = findSvgInDir(buildPath(repoDir, "assets"), ["-mark.svg", "-logo.svg", "logo.svg", "icon.svg"]))
		return p;

	return "";
}

private RecognitionRule[] builtinStackRules() @safe {
	RecognitionRule mk(string name, string desc, string[] anyFiles) {
		RecognitionRule r;
		r.name = name;
		r.description = desc;
		r.anyOfFiles = anyFiles;
		return r;
	}
	return [
		mk("D (dub)", "D language package", ["dub.sdl", "dub.json"]),
		mk("Node.js", "JavaScript / TypeScript package", ["package.json"]),
		mk("pnpm", "pnpm workspace/package", ["pnpm-lock.yaml", "pnpm-workspace.yaml"]),
		mk("Rust", "Cargo crate/workspace", ["Cargo.toml"]),
		mk("Go", "Go module", ["go.mod"]),
		mk("Python", "Python project", ["pyproject.toml", "requirements.txt"]),
		mk("Dart / Flutter", "Dart or Flutter project", ["pubspec.yaml"]),
		mk("C / C++ (CMake)", "CMake project", ["CMakeLists.txt"]),
		mk("Antora", "Antora documentation", ["antora-playbook.yml", "antora.yml"]),
		mk(".NET", ".NET solution or project", ["*.csproj", "*.sln"]),
		mk("Docker", "Containerized project", ["Dockerfile", "docker-compose.yml", "compose.yml"]),
		mk("GitHub Actions", "GitHub Actions CI/CD", [".github/workflows/*.yml", ".github/workflows/*.yaml"]),
	];
}

/// Detect technology stacks using `freecli/project-map`'s `ProjectRecognizer`
/// with built-in rules (zero external profile files needed at runtime).
string[] detectProjectStacks(string repoDir) @trusted {
	if (!repoDir.length || !exists(repoDir) || !isDir(repoDir))
		return null;
	try {
		ViewOptions opts;
		opts.includeStacks = true;
		opts.includeRoles = false;
		opts.includeEli5Hints = false;
		auto rec = new ProjectRecognizer(builtinStackRules(), opts);
		auto scan = rec.recognize(repoDir, false);
		string[] stacks;
		foreach (ref m; scan.techStacks) {
			if (!stacks.canFind(m.name))
				stacks ~= m.name;
		}
		stacks.sort();
		return stacks;
	} catch (Exception) {
		return null;
	}
}

private string readSmall(string path) @trusted {
	try return readText(path); catch (Exception) return "";
}

private string resolveGitDir(string projectPath) @trusted {
	const g = buildPath(projectPath, ".git");
	if (!exists(g)) return "";
	if (isDir(g)) return g;
	const t = strip(readSmall(g));
	enum prefix = "gitdir:";
	if (t.startsWith(prefix)) {
		auto p = strip(t[prefix.length .. $]);
		if (!isAbsolute(p))
			p = buildNormalizedPath(projectPath, p);
		return p;
	}
	return "";
}

private string branchFromHead(string headText) @safe {
	const t = strip(headText);
	enum refPrefix = "ref:";
	if (t.startsWith(refPrefix)) {
		auto r = strip(t[refPrefix.length .. $]);
		enum heads = "refs/heads/";
		if (r.startsWith(heads))
			return r[heads.length .. $];
		return r;
	}
	return t.length > 7 ? t[0 .. 7] : t;
}

private string originUrlFromConfig(string configText) @safe {
	bool inOrigin;
	foreach (raw; configText.lineSplitter) {
		const line = strip(raw);
		if (line.startsWith("[")) {
			inOrigin = line == "[remote \"origin\"]";
			continue;
		}
		if (inOrigin && line.startsWith("url")) {
			const eq = line.indexOf('=');
			if (eq > 0)
				return strip(line[eq + 1 .. $]);
		}
	}
	return "";
}

private bool looksLikeHost(string folderName) @safe pure nothrow @nogc {
	if (folderName.length <= 1 || folderName[0] == '.')
		return false;
	foreach (c; folderName)
		if (c == '.')
			return true;
	return false;
}

private string[] subDirs(string dir) @trusted {
	string[] names;
	try {
		foreach (DirEntry e; dirEntries(dir, SpanMode.shallow, false)) {
			if (e.isDir)
				names ~= baseName(e.name);
		}
	} catch (Exception) {}
	names.sort!((a, b) => toLower(a) < toLower(b));
	return names;
}

private string normKey(string p) @safe {
	if (!p.length) return "";
	auto n = buildNormalizedPath(absolutePath(p));
	version (Windows) return n.toLower;
	else return n;
}

/// Inspect a single repository folder cheaply (zero subprocesses).
DiscoveredRepo inspectSingleRepo(string repoPath, string host = "", string owner = "", bool scanStacks = false) @trusted {
	DiscoveredRepo r;
	r.path = buildNormalizedPath(absolutePath(repoPath));
	r.name = baseName(r.path);
	r.host = host;
	r.owner = owner;
	r.vcs = detectVcsKind(r.path, r.isWorktree);
	if (r.vcs == VcsKind.git) {
		auto gd = resolveGitDir(r.path);
		if (gd.length) {
			r.branch = branchFromHead(readSmall(buildPath(gd, "HEAD")));
			string common = gd;
			const cd = buildPath(gd, "commondir");
			if (exists(cd)) {
				auto rel = strip(readSmall(cd));
				if (rel.length)
					common = isAbsolute(rel) ? rel : buildNormalizedPath(gd, rel);
			}
			r.remoteUrl = originUrlFromConfig(readSmall(buildPath(common, "config")));
		}
	}
	r.iconSvgPath = detectProjectIconPath(r.path);
	if (scanStacks)
		r.stacks = detectProjectStacks(r.path);
	return r;
}

/// Scan DevCentr hive layout `<codeRoot>/<host>/<owner>/<repo>` and `<owner>/.worktrees/*`.
DiscoveredRepo[] scanCodeRootRepos(string codeRoot, size_t maxRepos = 250) @trusted {
	DiscoveredRepo[] outList;
	if (!codeRoot.length || !exists(codeRoot) || !isDir(codeRoot))
		return outList;

	string[] hostNames;
	string hostBase = codeRoot;
	const bn = baseName(buildNormalizedPath(codeRoot));
	if (looksLikeHost(bn)) {
		hostBase = dirName(buildNormalizedPath(codeRoot));
		hostNames = [bn];
	} else {
		foreach (n; subDirs(codeRoot))
			if (looksLikeHost(n))
				hostNames ~= n;
	}

	foreach (hn; hostNames) {
		if (outList.length >= maxRepos) break;
		auto hPath = buildPath(hostBase, hn);
		foreach (on; subDirs(hPath)) {
			if (outList.length >= maxRepos) break;
			if (on.length && on[0] == '.') continue;
			auto oPath = buildPath(hPath, on);
			foreach (rn; subDirs(oPath)) {
				if (outList.length >= maxRepos) break;
				if (rn == ".worktrees") {
					foreach (wn; subDirs(buildPath(oPath, rn))) {
						if (outList.length >= maxRepos) break;
						auto wp = buildPath(oPath, rn, wn);
						bool wt;
						if (detectVcsKind(wp, wt) != VcsKind.none)
							outList ~= inspectSingleRepo(wp, hn, on, false);
					}
					continue;
				}
				if (rn.length && rn[0] == '.') continue;
				auto rp = buildPath(oPath, rn);
				bool wt;
				if (detectVcsKind(rp, wt) != VcsKind.none)
					outList ~= inspectSingleRepo(rp, hn, on, false);
			}
		}
	}
	return outList;
}

/// Merge active daemon records, recent mount timestamps, and discovered hive repos
/// by normalized path. Active repos are guaranteed to appear even if outside `codeRoot`.
DiscoveredRepo[] mergeRepoViews(
	const(ActiveDaemonEntry)[] active,
	const(RecentMountEntry)[] recent,
	const(DiscoveredRepo)[] scanned
) @trusted {
	DiscoveredRepo[] merged;
	size_t[string] idxByKey;

	foreach (ref s; scanned) {
		auto k = normKey(s.path);
		if (!k.length || (k in idxByKey) !is null) continue;
		idxByKey[k] = merged.length;
		DiscoveredRepo copy;
		copy.name = s.name;
		copy.path = s.path;
		copy.host = s.host;
		copy.owner = s.owner;
		copy.vcs = s.vcs;
		copy.isWorktree = s.isWorktree;
		copy.branch = s.branch;
		copy.remoteUrl = s.remoteUrl;
		copy.stacks = s.stacks.dup;
		copy.iconSvgPath = s.iconSvgPath;
		copy.isActive = s.isActive;
		copy.activeEndpoint = s.activeEndpoint;
		copy.activeBackend = s.activeBackend;
		copy.activeMountPoint = s.activeMountPoint;
		copy.lastMountedAt = s.lastMountedAt;
		merged ~= copy;
	}

	foreach (ref rec; recent) {
		auto k = normKey(rec.repoRoot);
		if (!k.length) continue;
		if (auto ip = k in idxByKey) {
			if (!merged[*ip].lastMountedAt.length)
				merged[*ip].lastMountedAt = rec.lastMountedAt;
		} else {
			DiscoveredRepo d;
			if (exists(rec.repoRoot) && isDir(rec.repoRoot))
				d = inspectSingleRepo(rec.repoRoot);
			else {
				d.path = rec.repoRoot;
				d.name = rec.name.length ? rec.name : baseName(rec.repoRoot);
			}
			d.lastMountedAt = rec.lastMountedAt;
			idxByKey[k] = merged.length;
			merged ~= d;
		}
	}

	foreach (ref act; active) {
		auto k = normKey(act.repoRoot);
		if (!k.length) continue;
		if (auto ip = k in idxByKey) {
			merged[*ip].isActive = true;
			merged[*ip].activeEndpoint = act.endpoint;
			merged[*ip].activeBackend = act.backend;
			merged[*ip].activeMountPoint = act.mountPoint;
			if (!merged[*ip].lastMountedAt.length)
				merged[*ip].lastMountedAt = act.startedAt;
		} else {
			DiscoveredRepo d;
			if (exists(act.repoRoot) && isDir(act.repoRoot))
				d = inspectSingleRepo(act.repoRoot);
			else {
				d.path = act.repoRoot;
				d.name = act.name.length ? act.name : baseName(act.repoRoot);
			}
			d.isActive = true;
			d.activeEndpoint = act.endpoint;
			d.activeBackend = act.backend;
			d.activeMountPoint = act.mountPoint;
			d.lastMountedAt = act.startedAt;
			idxByKey[k] = merged.length;
			merged ~= d;
		}
	}
	return merged;
}

unittest {
	import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.uuid : randomUUID;

	auto tmp = buildPath(tempDir(), "repodrive-scan-test-" ~ randomUUID().toString());
	mkdirRecurse(tmp);
	static void tryRm(string p) @trusted { try rmdirRecurse(p); catch (Exception) {} }
	scope (exit) tryRm(tmp);

	auto repo1 = buildPath(tmp, "github.com", "dev-centr", "alpha");
	mkdirRecurse(buildPath(repo1, ".git"));
	mkdirRecurse(buildPath(repo1, "assets", "icons"));
	write(buildPath(repo1, ".git", "HEAD"), "ref: refs/heads/main\n");
	write(buildPath(repo1, ".git", "config"), "[remote \"origin\"]\n\turl = https://github.com/dev-centr/alpha.git\n");
	write(buildPath(repo1, "assets", "icons", "alpha-mark.svg"), `<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="8"/></svg>`);
	write(buildPath(repo1, "dub.json"), `{"name": "alpha"}`);

	auto repo2 = buildPath(tmp, "github.com", "dev-centr", "beta");
	mkdirRecurse(buildPath(repo2, ".jj"));

	auto found = scanCodeRootRepos(tmp);
	assert(found.length == 2);
	assert(found[0].name == "alpha");
	assert(found[0].vcs == VcsKind.git);
	assert(found[0].branch == "main");
	assert(found[0].iconSvgPath.endsWith("alpha-mark.svg"));
	assert(found[1].name == "beta");
	assert(found[1].vcs == VcsKind.jujutsu);
	assert(found[1].iconSvgPath.length == 0);

	auto stacks = detectProjectStacks(repo1);
	assert(stacks.canFind("D (dub)"));

	auto act = [ActiveDaemonEntry(repo1, "alpha", "pipe://a", 123, "ipc-only", "", "2026-12-25T12:00:00Z")];
	auto rec = [RecentMountEntry(repo2, "beta", "2026-12-25T11:00:00Z", "none", "")];
	auto merged = mergeRepoViews(act, rec, found);
	assert(merged.length == 2);
	assert(merged[0].isActive);
	assert(merged[1].lastMountedAt == "2026-12-25T11:00:00Z");
}
