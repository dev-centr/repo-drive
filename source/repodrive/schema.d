module repodrive.schema;

import std.file;
import std.path;
import std.string;
import std.algorithm;
import std.array;
import std.stdio;
import std.conv;
import kdl;
import repodrive.paths;

/// A repo identity resolved from a virtual path.
struct RepoRef {
	string host = "github.com";
	string owner;
	string name;
}

struct FacetConfig {
	string name;
	bool enabled = true;
}

struct MountSchema {
	string name = "default";
	int schemaVersion = 2;
	string pathPattern = "{owner}/{repo}"; /// tokens: {host} {owner} {repo}
	string localPathPattern = "{repo}";
	int historyLimit = 200;
	bool branchFlatten = false;
	FacetConfig[] facets;
}

MountSchema defaultSchema() {
	MountSchema s;
	s.schemaVersion = 2;
	s.localPathPattern = "{repo}";
	s.historyLimit = 200;
	s.branchFlatten = false;
	s.facets = [
		FacetConfig("latest"),
		FacetConfig("head"),
		FacetConfig("history"),
		FacetConfig("branches"),
		FacetConfig("tags"),
		FacetConfig("worktrees"),
		FacetConfig(".repodrive"),
		FacetConfig("tree"),
		FacetConfig("issues"),
		FacetConfig("pull-requests"),
		FacetConfig("discussions"),
		FacetConfig("meta"),
		FacetConfig("docs"),
	];
	return s;
}

MountSchema loadSchema(string root = null) {
	auto path = schemaPath(root);
	if (!exists(path))
		return defaultSchema();
	try {
		KdlDocument doc = parseKdl(readText(path));
		MountSchema s = defaultSchema();
		foreach (node; doc.nodes) {
			if (node.name != "schema") continue;
			if (node.arguments.length)
				s.name = node.arguments[0].asString;
			foreach (prop; node.properties) {
				if (prop.name == "version") {
					try s.schemaVersion = to!int(prop.value.asString); catch (Exception) {}
				}
			}
			FacetConfig[] facets;
			foreach (child; node.children) {
				if (child.name == "path" && child.arguments.length)
					s.pathPattern = child.arguments[0].asString;
				else if (child.name == "local-path" && child.arguments.length)
					s.localPathPattern = child.arguments[0].asString;
				else if (child.name == "history-limit" && child.arguments.length) {
					try s.historyLimit = to!int(child.arguments[0].asInt); catch (Exception) {}
				} else if (child.name == "branch-flatten" && child.arguments.length)
					s.branchFlatten = child.arguments[0].asBool;
				else if (child.name == "facet") {
					FacetConfig f;
					if (child.arguments.length)
						f.name = child.arguments[0].asString;
					foreach (gc; child.children) {
						if (gc.name == "enabled" && gc.arguments.length)
							f.enabled = gc.arguments[0].asBool;
					}
					facets ~= f;
				}
			}
			if (facets.length)
				s.facets = facets;
			return s;
		}
	} catch (Exception e) {
		stderr.writeln("repodrive: schema parse error: ", e.msg);
	}
	return defaultSchema();
}

void saveSchema(MountSchema s, string root = null) {
	ensureDirs(root);
	string outText = "// RepoDrive mount schema v2\n";
	outText ~= "schema \"" ~ escapeKdl(s.name) ~ "\" version=\"" ~ to!string(s.schemaVersion) ~ "\" {\n";
	outText ~= "    path \"" ~ escapeKdl(s.pathPattern) ~ "\"\n";
	outText ~= "    local-path \"" ~ escapeKdl(s.localPathPattern) ~ "\"\n";
	outText ~= "    history-limit " ~ to!string(s.historyLimit) ~ "\n";
	outText ~= "    branch-flatten " ~ (s.branchFlatten ? "#true" : "#false") ~ "\n\n";
	foreach (f; s.facets) {
		outText ~= "    facet \"" ~ escapeKdl(f.name) ~ "\" {\n";
		outText ~= "        enabled " ~ (f.enabled ? "#true" : "#false") ~ "\n";
		outText ~= "    }\n";
	}
	outText ~= "}\n";
	std.file.write(schemaPath(root), outText);
}

void initSchemaFromExample(string root = null) {
	ensureDirs(root);
	auto dest = schemaPath(root);
	if (exists(dest)) return;
	auto example = buildPath(thisExeDir(), "schema.example.kdl");
	if (!exists(example))
		example = "schema.example.kdl";
	if (exists(example))
		copy(example, dest);
	else
		saveSchema(defaultSchema(), root);
}

/// Compile pattern segments, e.g. ["{owner}","{repo}"]
string[] patternSegments(string pattern) {
	return pattern.strip("/").split("/").filter!(p => p.length > 0).array;
}

bool facetEnabled(const ref MountSchema s, string name) {
	foreach (f; s.facets)
		if (f.name == name) return f.enabled;
	return false;
}

string[] enabledFacetNames(const ref MountSchema s) {
	string[] names;
	foreach (f; s.facets)
		if (f.enabled) names ~= f.name;
	return names;
}

string[] enabledLocalFacetNames(const ref MountSchema s) {
	static immutable string[] localSet = ["latest", "head", "history", "branches", "tags", "worktrees", ".repodrive"];
	string[] names;
	foreach (lf; localSet) {
		if (facetEnabled(s, lf))
			names ~= lf;
	}
	return names;
}

string repoVirtualPath(const ref MountSchema s, RepoRef r, bool disambiguate = false) {
	auto segs = patternSegments(s.pathPattern);
	string[] outSegs;
	foreach (seg; segs) {
		if (seg == "{host}") outSegs ~= r.host;
		else if (seg == "{owner}") outSegs ~= r.owner.replace("/", "_");
		else if (seg == "{repo}") {
			if (disambiguate && !segs.canFind("{owner}"))
				outSegs ~= r.owner.replace("/", "_") ~ "__" ~ r.name;
			else
				outSegs ~= r.name;
		} else
			outSegs ~= seg;
	}
	return outSegs.join("/");
}

bool parseVirtualPath(const ref MountSchema s, string vpath, out RepoRef repo, out string rest) {
	auto parts = vpath.strip("/").split("/").filter!(p => p.length > 0).array;
	auto segs = patternSegments(s.pathPattern);
	if (parts.length < segs.length)
		return false;
	foreach (i, seg; segs) {
		auto val = parts[i];
		if (seg == "{host}") repo.host = val;
		else if (seg == "{owner}") repo.owner = val.replace("_", "/");
		else if (seg == "{repo}") {
			if (val.canFind("__") && !segs.canFind("{owner}")) {
				auto u = val.indexOf("__");
				repo.owner = val[0 .. u].replace("_", "/");
				repo.name = val[u + 2 .. $];
			} else
				repo.name = val;
		} else if (seg != val)
			return false;
	}
	if (repo.host.length == 0) repo.host = "github.com";
	rest = parts[segs.length .. $].join("/");
	return repo.owner.length > 0 && repo.name.length > 0;
}

void setPathPattern(ref MountSchema s, string pattern, string root = null) {
	s.pathPattern = pattern;
	saveSchema(s, root);
}

void setFacetEnabled(ref MountSchema s, string name, bool enabled, string root = null) {
	foreach (ref f; s.facets) {
		if (f.name == name) {
			f.enabled = enabled;
			saveSchema(s, root);
			return;
		}
	}
	s.facets ~= FacetConfig(name, enabled);
	saveSchema(s, root);
}

private string escapeKdl(string s) {
	return s.replace(`\`, `\\`).replace(`"`, `\"`);
}

private string thisExeDir() {
	try {
		import std.file : thisExePath;
		return dirName(thisExePath());
	} catch (Exception) {
		return ".";
	}
}
