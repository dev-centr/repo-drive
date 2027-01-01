module app_cli;

import std.stdio;
import std.getopt;
import std.string;
import std.conv;
import std.file;
import std.path;
import std.process;
import std.json;
import prohelp.config : InterceptConfig;
import prohelp.intercept : intercept;
import forgeauth;
import repodrive.paths;
import repodrive.schema;
import repodrive.cache;
import repodrive.local_git;
import repodrive.vtree;
import repodrive.catalog;
import repodrive.vfs_client;
import repodrive.vfs_daemon;
import repodrive.open_issues_browser;
import repodrive.github_api;
import repodrive.self_test;
import tgc.gcobj;
import dui.cli_launch : CliLaunchSpec;
import dui.window.cli_launch_window : runCliWithLaunchWindow;

enum string embeddedHelpKdl = import("help.kdl");
enum string appVersion = strip(import("VERSION"));

int main(string[] args) {
	CliLaunchSpec spec;
	spec.toolName = "RepoDrive";
	spec.designatedGuiTitle = "RepoDrive";
	return runCliWithLaunchWindow(spec, () => runRepoDriveCli(args));
}

int runRepoDriveCli(string[] args) {
	// Single-source FreeCLI progressive help (CO-n / CH-n / CD-n)
	foreach (a; args[1 .. $]) {
		if (a == "--version" || a == "-V") {
			writeln(appVersion);
			return 0;
		}
	}
	if (args.length <= 1 || args[1] == "?" || args[1] == "help" || args[1] == "-h" || args[1] == "-help" || args[1] == "--help") {
		auto cfg = InterceptConfig.fromContent(embeddedHelpKdl).withVersion(appVersion);
		string[] fakeArgs = [args[0], args.length > 1 ? args[1] : "--help"];
		if (args.length > 2) fakeArgs ~= args[2 .. $];
		if (intercept(fakeArgs, cfg))
			return 0;
		writeln("RepoDrive ", appVersion);
		return 0;
	}

	string rootOpt;
	string mountPoint;
	string setPath;
	string facetName;
	string addRepo;
	string openArg;
	string loginHost;
	string storePatHost;
	string repoOpt;
	string exposeOpt = "none";
	string watchPidStr;
	bool persistent;
	bool facetEnable;
	bool facetDisable;
	bool schemaInit;
	bool schemaShow;
	bool listCatalog;

	auto cmd = args[1];
	getopt(args,
		std.getopt.config.passThrough,
		"root", &rootOpt,
		"repo", &repoOpt,
		"mount", &mountPoint,
		"expose", &exposeOpt,
		"watch-pid", &watchPidStr,
		"persistent", &persistent,
		"schema-init", &schemaInit,
		"schema-show", &schemaShow,
		"set-path", &setPath,
		"facet-enable", &facetName,
		"enable", &facetEnable,
		"facet-disable", &facetDisable,
		"add-repo", &addRepo,
		"list-repos", &listCatalog,
		"open-issues", &openArg,
		"login", &loginHost,
		"store-pat", &storePatHost,
	);

	ensureDirs(rootOpt);
	auto schema = loadSchema(rootOpt);

	if (schemaInit || (cmd == "schema" && args.length > 2 && args[2] == "init")) {
		initSchemaFromExample(rootOpt);
		writeln("Schema at ", schemaPath(rootOpt));
		return 0;
	}
	if (schemaShow || (cmd == "schema" && args.length > 2 && args[2] == "show")) {
		schema = loadSchema(rootOpt);
		writeln("name: ", schema.name, " (v", schema.schemaVersion, ")");
		writeln("path: ", schema.pathPattern);
		writeln("local-path: ", schema.localPathPattern);
		writeln("history-limit: ", schema.historyLimit);
		writeln("branch-flatten: ", schema.branchFlatten);
		foreach (f; schema.facets)
			writeln("facet ", f.name, " enabled=", f.enabled);
		return 0;
	}
	if (setPath.length || (cmd == "schema" && args.length > 3 && args[2] == "set-path")) {
		if (setPath.length == 0) setPath = args[3];
		schema.setPathPattern(setPath, rootOpt);
		writeln("path pattern => ", setPath);
		return 0;
	}
	if (facetName.length) {
		auto en = facetEnable || !facetDisable;
		schema.setFacetEnabled(facetName, en, rootOpt);
		writeln("facet ", facetName, " => ", en);
		return 0;
	}

	if (cmd == "daemon") {
		auto rp = repoOpt.length ? repoOpt : ".";
		VfsDaemonOptions dopts;
		dopts.repos = [rp];
		dopts.mountPoint = mountPoint;
		dopts.expose = exposeOpt;
		dopts.persistent = persistent;
		if (watchPidStr.length) {
			try dopts.watchPids ~= to!uint(watchPidStr); catch (Exception) {}
		}
		auto srv = new VfsDaemonServer(dopts);
		writeln("repodrive-vfsd listening on ", srv.opts.endpoint);
		stdout.flush();
		srv.run();
		return 0;
	}

	if (cmd == "gui") {
		auto guiBin = "repodrive-gui";
		version (Windows) guiBin ~= ".exe";
		auto exeDir = dirName(thisExePath());
		auto cand = buildPath(exeDir, guiBin);
		auto target = exists(cand) ? cand : guiBin;
		try {
			spawnProcess([target], null, Config.suppressConsole | Config.detached);
			return 0;
		} catch (Exception e) {
			stderr.writeln("Failed to launch ", target, ": ", e.msg);
			return 1;
		}
	}

	if (cmd == "self-test") {
		auto rp = repoOpt.length ? repoOpt : (args.length > 2 ? args[2] : "");
		auto items = runInstallationSelfTest(rootOpt, rp);
		write(formatSelfTestReport(items));
		bool hasFail = false;
		foreach (ref it; items) {
			if (it.severity == CheckSeverity.fail)
				hasFail = true;
		}
		return hasFail ? 1 : 0;
	}

	if (cmd == "status") {
		auto rp = repoOpt.length ? repoOpt : (args.length > 2 ? args[2] : ".");
		auto lm = new LocalGitMount(rp, schema);
		writeln(lm.metaJson("manifest.json"));
		auto client = new VfsDaemonClient(lm.repoRoot);
		if (client.ping()) {
			writeln("daemon: running (", client.endpoint, ")");
		} else {
			writeln("daemon: stopped (", client.endpoint, ")");
		}
		return 0;
	}

	if (addRepo.length || (cmd == "add-repo" && args.length > 2)) {
		if (addRepo.length == 0) addRepo = args[2];
		RepoRef r;
		if (!resolveRepoArg(addRepo, schema, r)) {
			stderr.writeln("Invalid repo: ", addRepo);
			return 1;
		}
		auto cat = loadCatalog(rootOpt);
		cat.add(r);
		saveCatalog(cat, rootOpt);
		writeln("Added ", r.host, "/", r.owner, "/", r.name);
		return 0;
	}
	if (listCatalog || cmd == "list-repos") {
		foreach (r; loadCatalog(rootOpt).repos)
			writeln(r.host, "/", r.owner, "/", r.name);
		return 0;
	}

	if (openArg.length || (cmd == "open-issues" && args.length > 2)) {
		if (openArg.length == 0) openArg = args[2];
		RepoRef r;
		if (!resolveRepoArg(openArg, schema, r)) {
			stderr.writeln("Could not resolve: ", openArg);
			return 1;
		}
		if (openInIssuesBrowser(r))
			writeln("Opened ", r.owner, "/", r.name, " in issues-browser");
		return 0;
	}

	if (loginHost.length || (cmd == "login" && args.length > 2)) {
		if (loginHost.length == 0) loginHost = args[2];
		try {
			auto tok = loginInstance(loginHost);
			writeln("Logged in to ", loginHost, " (token length ", tok.length, ")");
		} catch (Exception e) {
			stderr.writeln(e.msg);
			return 1;
		}
		return 0;
	}
	if (storePatHost.length && args.length > 2) {
		storePat(storePatHost, args[2]);
		writeln("Stored PAT for ", storePatHost);
		return 0;
	}

	if (mountPoint.length || cmd == "mount") {
		if (mountPoint.length == 0)
			mountPoint = args.length > 2 ? args[2] : defaultMountPoint();
		auto mountBin = "repodrive-mount";
		version (Windows) mountBin ~= ".exe";
		try {
			auto pid = spawnProcess([mountBin, mountPoint, "--root", repodrive.paths.configRoot(rootOpt)],
				stdin, stdout, stderr, null, Config.suppressConsole);
			writeln("Mounting at ", mountPoint, " (pid ", pid.processID, ")");
		} catch (Exception e) {
			stderr.writeln("Failed to spawn ", mountBin, ": ", e.msg);
			return 1;
		}
		return 0;
	}

	if (cmd == "ls") {
		if (args.length >= 4 && exists(args[2]) && findGitRoot(args[2]).length) {
			auto lm = new LocalGitMount(args[2], schema);
			foreach (n; lm.readdir(args[3]))
				writeln(n.kind == LocalVNodeKind.dir ? "d " : "f ", n.name);
			return 0;
		}
		auto vpath = args.length > 2 ? args[2] : "";
		if (repoOpt.length) {
			auto lm = new LocalGitMount(repoOpt, schema);
			foreach (n; lm.readdir(vpath))
				writeln(n.kind == LocalVNodeKind.dir ? "d " : "f ", n.name);
			return 0;
		}
		auto tree = makeTree(rootOpt);
		foreach (n; tree.readdir(vpath))
			writeln(n.kind == VNodeKind.dir ? "d " : "f ", n.name);
		return 0;
	}

	stderr.writeln("Unknown command: ", cmd, ". Run `repodrive --help`.");
	return 2;
}

VirtualTree makeTree(string rootOpt) {
	auto schema = loadSchema(rootOpt);
	auto cache = SparseCache.create(rootOpt);
	auto tree = VirtualTree(schema, cache);
	tree.catalog = loadCatalog(rootOpt);
	return tree;
}
