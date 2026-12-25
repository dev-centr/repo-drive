/// Unit and integration tests for local Git virtualizer, LocalSnapshotAdapter, and ProjFS fallback.
module repodrive.tests;

unittest {
	import std.algorithm : canFind;
	import std.conv : to;
	import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.path : buildPath;
	import std.process : Config, execute;
	import std.string : indexOf, strip;
	import std.uuid : randomUUID;
	import repodrive.local_git;
	import repodrive.schema;
	import repodrive.versioning;

	void tryRm(string p) {
		try { if (exists(p)) rmdirRecurse(p); } catch (Exception) {}
	}

	auto base = buildPath(tempDir(), "repodrive-test-" ~ randomUUID().toString());
	mkdirRecurse(base);
	scope (exit) tryRm(base);

	auto repo = buildPath(base, "repo");
	auto wt = buildPath(base, "repo-wt");
	mkdirRecurse(repo);

	void git(string[] args) {
		auto r = execute(["git", "-C", repo] ~ args, null, Config.suppressConsole);
		assert(r.status == 0, "git failed: " ~ args.to!string ~ " => " ~ r.output);
	}

	git(["init", "-b", "main"]);
	git(["config", "user.email", "test@devcentr.org"]);
	git(["config", "user.name", "Test User"]);

	write(buildPath(repo, "doc.typ"), "= V1\nHello\n");
	git(["add", "doc.typ"]);
	git(["commit", "-m", "Initial commit"]);
	auto sha1 = execute(["git", "-C", repo, "rev-parse", "HEAD"], null, Config.suppressConsole).output.strip;
	git(["tag", "v0.1.0"]);

	git(["checkout", "-b", "feat/math"]);
	write(buildPath(repo, "doc.typ"), "= V2 Math\n$E=mc^2$\n");
	git(["add", "doc.typ"]);
	git(["commit", "-m", "Add math section"]);
	git(["checkout", "main"]);

	write(buildPath(repo, "doc.typ"), "= V1 Working Dirty\nUncommitted!\n");
	git(["worktree", "add", wt, "feat/math"]);
	scope (exit) {
		execute(["git", "-C", repo, "worktree", "remove", "--force", wt], null, Config.suppressConsole);
	}

	auto mount = new LocalGitMount(repo, defaultSchema());
	assert(mount.isGitRepo());

	// Root facets include schema v2 dirs
	auto root = mount.readdir("");
	string[] rootNames;
	foreach (n; root) rootNames ~= n.name;
	foreach (expected; ["latest", "head", "history", "branches", "tags", "worktrees", ".repodrive"])
		assert(rootNames.canFind(expected), "missing facet: " ~ expected);

	// latest/ sees uncommitted working tree; head/ sees clean commit
	ubyte[] latestBytes, headBytes, sha1Bytes, brBytes, tagBytes, wtBytes;
	assert(mount.readFile("latest/doc.typ", latestBytes));
	assert((cast(string) latestBytes).indexOf("Uncommitted!") >= 0);

	assert(mount.readFile("head/doc.typ", headBytes));
	assert((cast(string) headBytes).indexOf("= V1") >= 0);
	assert((cast(string) headBytes).indexOf("Uncommitted!") < 0);

	// history/by-sha/<sha1>/ works lazily without touching disk
	assert(mount.readFile("history/by-sha/" ~ sha1 ~ "/doc.typ", sha1Bytes));
	assert((cast(string) sha1Bytes).indexOf("Hello") >= 0);

	// branches/local/feat/math/ works
	assert(mount.readFile("branches/local/feat/math/doc.typ", brBytes));
	assert((cast(string) brBytes).indexOf("V2 Math") >= 0);

	// tags/v0.1.0/ works
	assert(mount.readFile("tags/v0.1.0/doc.typ", tagBytes));
	assert((cast(string) tagBytes).indexOf("= V1") >= 0);

	// worktrees/repo-wt/ works
	assert(mount.readFile("worktrees/repo-wt/doc.typ", wtBytes));
	assert((cast(string) wtBytes).indexOf("V2 Math") >= 0);

	// .repodrive/manifest.json valid
	ubyte[] mf;
	assert(mount.readFile(".repodrive/manifest.json", mf));
	assert((cast(string) mf).indexOf("schemaVersion") >= 0);

	// LocalSnapshotAdapter works on non-git folder
	auto plain = buildPath(base, "plain");
	mkdirRecurse(plain);
	write(buildPath(plain, "note.typ"), "Draft 1");
	auto snap = new LocalSnapshotAdapter(plain);
	assert(snap.providerKind() == "local-snapshot");
	string snapId, snapErr;
	assert(snap.createCheckpoint("First draft", snapId, snapErr), snapErr);
	write(buildPath(plain, "note.typ"), "Draft 2");
	auto oldData = snap.readFileAt(snapId, "note.typ");
	assert(cast(string) oldData == "Draft 1");
	assert(snap.diffAgainstWorking(snapId, "note.typ").length > 0);
}
