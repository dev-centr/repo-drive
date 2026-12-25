module repodrive.vtree;

import std.string;
import std.algorithm;
import std.array;
import std.conv;
import std.json;
import repodrive.schema;
import repodrive.cache;
import repodrive.local_git;
import repodrive.github_api;
import repodrive.facets.tree;
import repodrive.facets.issues;
import repodrive.facets.pulls;
import repodrive.facets.discussions;
import repodrive.facets.meta;
import repodrive.facets.docs;

enum VNodeKind {
	dir,
	file
}

struct VNode {
	string name;
	VNodeKind kind;
	ulong size;
	string content; /// for small synthetic files
}

/// Catalog of repos visible in the mount (populated by CLI/login sync).
struct RepoCatalog {
	RepoRef[] repos;

	void add(RepoRef r) {
		foreach (x; repos)
			if (x.host == r.host && x.owner == r.owner && x.name == r.name)
				return;
		repos ~= r;
	}
}

/// Unified virtual tree supporting both local Git repositories (`latest/`, `head/`,
/// `history/`, `branches/`, `tags/`, `worktrees/`, `.repodrive/`) and remote forge catalogs.
struct VirtualTree {
	MountSchema schema;
	SparseCache cache;
	RepoCatalog catalog;
	LocalGitMount[] localMounts;
	string refName = "HEAD";

	this(MountSchema s, SparseCache c) {
		schema = s;
		cache = c;
	}

	void addLocalMount(LocalGitMount m) {
		if (m is null) return;
		foreach (x; localMounts) {
			if (x.name == m.name && x.repoRoot == m.repoRoot)
				return;
		}
		localMounts ~= m;
	}

	private LocalGitMount findLocalMount(string topName) {
		foreach (m; localMounts) {
			if (m.name == topName)
				return m;
		}
		return null;
	}

	/// List directory at virtual path ("" = root).
	VNode[] readdir(string vpath) {
		auto p = vpath.replace("\\", "/").strip("/");
		// Single local repo shortcut when no remote catalog entries are registered
		if (localMounts.length == 1 && catalog.repos.length == 0) {
			auto m = localMounts[0];
			auto nodes = m.readdir(p);
			if (nodes !is null)
				return toVNodes(nodes);
		}

		if (p.length == 0)
			return listRoot();

		auto slash = p.indexOf("/");
		auto first = slash < 0 ? p : p[0 .. slash];
		auto afterFirst = slash < 0 ? "" : p[slash + 1 .. $];
		if (auto lm = findLocalMount(first)) {
			return toVNodes(lm.readdir(afterFirst));
		}

		RepoRef repo;
		string rest;
		if (!parseVirtualPath(schema, p, repo, rest)) {
			return listPartial(p);
		}
		if (rest.length == 0) {
			VNode[] nodes;
			foreach (f; enabledFacetNames(schema))
				nodes ~= VNode(f, VNodeKind.dir);
			return nodes;
		}
		auto rslash = rest.indexOf("/");
		string facet = rslash < 0 ? rest : rest[0 .. rslash];
		string sub = rslash < 0 ? "" : rest[rslash + 1 .. $];
		switch (facet) {
		case "tree":
			return listTreeFacet(repo, sub, refName, cache);
		case "issues":
			return listIssuesFacet(repo, sub);
		case "pull-requests":
		case "merge-requests":
			return listPullsFacet(repo, sub);
		case "discussions":
			return listDiscussionsFacet(repo, sub);
		case "meta":
			return listMetaFacet(repo, sub);
		case "docs":
			return listDocsFacet(repo, sub);
		default:
			return null;
		}
	}

	/// Read file contents at virtual path.
	ubyte[] readFile(string vpath) {
		auto p = vpath.replace("\\", "/").strip("/");
		if (localMounts.length == 1 && catalog.repos.length == 0) {
			ubyte[] ldata;
			if (localMounts[0].readFile(p, ldata))
				return ldata;
		}

		auto slash = p.indexOf("/");
		if (slash >= 0) {
			auto first = p[0 .. slash];
			auto afterFirst = p[slash + 1 .. $];
			if (auto lm = findLocalMount(first)) {
				ubyte[] ldata;
				if (lm.readFile(afterFirst, ldata))
					return ldata;
				return null;
			}
		}

		RepoRef repo;
		string rest;
		if (!parseVirtualPath(schema, p, repo, rest))
			return null;
		auto rslash = rest.indexOf("/");
		if (rslash < 0) return null;
		auto facet = rest[0 .. rslash];
		auto sub = rest[rslash + 1 .. $];
		switch (facet) {
		case "tree":
			return readTreeFile(repo, sub, refName, cache);
		case "issues":
			return readIssuesFile(repo, sub);
		case "pull-requests":
		case "merge-requests":
			return readPullsFile(repo, sub);
		case "discussions":
			return readDiscussionsFile(repo, sub);
		case "meta":
			return readMetaFile(repo, sub);
		case "docs":
			return readDocsFile(repo, sub);
		default:
			return null;
		}
	}

	bool isDir(string vpath) {
		auto p = vpath.replace("\\", "/").strip("/");
		if (p.length == 0) return true;
		if (localMounts.length == 1 && catalog.repos.length == 0) {
			return localMounts[0].isDirPath(p);
		}
		auto slash = p.indexOf("/");
		auto first = slash < 0 ? p : p[0 .. slash];
		auto afterFirst = slash < 0 ? "" : p[slash + 1 .. $];
		if (auto lm = findLocalMount(first)) {
			return lm.isDirPath(afterFirst);
		}

		RepoRef repo;
		string rest;
		if (!parseVirtualPath(schema, p, repo, rest)) {
			auto partial = listPartial(p);
			return partial.length > 0 || isPrefixOfAnyRepo(p);
		}
		if (rest.length == 0) return true;
		auto parent = dirNameVirt(p);
		auto base = baseNameVirt(p);
		foreach (n; readdir(parent))
			if (n.name == base) return n.kind == VNodeKind.dir;
		return readdir(p).length > 0;
	}

private:
	static VNode[] toVNodes(LocalVNode[] list) {
		VNode[] outList;
		foreach (n; list)
			outList ~= VNode(n.name, n.kind == LocalVNodeKind.dir ? VNodeKind.dir : VNodeKind.file, n.size);
		return outList;
	}

	VNode[] listRoot() {
		VNode[] nodes;
		foreach (m; localMounts)
			nodes ~= VNode(m.name, VNodeKind.dir);
		auto segs = patternSegments(schema.pathPattern);
		if (segs.length == 0 || catalog.repos.length == 0)
			return nodes;
		if (segs[0] == "{host}") {
			string[] hosts;
			foreach (r; catalog.repos)
				if (!hosts.canFind(r.host)) hosts ~= r.host;
			foreach (h; hosts) nodes ~= VNode(h, VNodeKind.dir);
			return nodes;
		}
		if (segs[0] == "{owner}") {
			string[] owners;
			foreach (r; catalog.repos) {
				auto o = r.owner.replace("/", "_");
				if (!owners.canFind(o)) owners ~= o;
			}
			foreach (o; owners) nodes ~= VNode(o, VNodeKind.dir);
			return nodes;
		}
		foreach (r; catalog.repos)
			nodes ~= VNode(repoVirtualPath(schema, r, true).split("/")[0], VNodeKind.dir);
		return nodes;
	}

	VNode[] listPartial(string p) {
		auto segs = patternSegments(schema.pathPattern);
		auto parts = p.split("/");
		if (parts.length >= segs.length) return null;
		string[] next;
		foreach (r; catalog.repos) {
			auto full = repoVirtualPath(schema, r).strip("/").split("/");
			if (full.length <= parts.length) continue;
			bool match = true;
			foreach (i, part; parts)
				if (full[i] != part) { match = false; break; }
			if (match && !next.canFind(full[parts.length]))
				next ~= full[parts.length];
		}
		return next.map!(n => VNode(n, VNodeKind.dir)).array;
	}

	bool isPrefixOfAnyRepo(string p) {
		foreach (r; catalog.repos) {
			auto full = repoVirtualPath(schema, r);
			if (full == p || full.startsWith(p ~ "/")) return true;
		}
		return false;
	}
}

string dirNameVirt(string p) {
	auto s = p.strip("/");
	auto i = s.lastIndexOf("/");
	if (i < 0) return "";
	return s[0 .. i];
}

string baseNameVirt(string p) {
	auto s = p.strip("/");
	auto i = s.lastIndexOf("/");
	if (i < 0) return s;
	return s[i + 1 .. $];
}
