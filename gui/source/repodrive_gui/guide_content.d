/// In-depth Developer Guide & interactive tutorial content for RepoDrive.
/// Rendered as Card 1 on the Home page to tutor developers on how RepoDrive works.
module repodrive_gui.guide_content;

struct GuideRecipe {
	string label;
	string command;
	string note;
}

struct GuideChapter {
	string id;
	string navTitle;
	string badge;
	string title;
	string intro;
	string[] keyPoints;
	string diagramTitle;
	string diagramText;
	GuideRecipe[] recipes;
	string ctaLabel;
	string ctaTarget; /// "selftest" | "repos" | "tree" | "schema" | "forge"
}

static immutable GuideChapter[] developerGuideChapters = [
	GuideChapter(
		"mental-model",
		"1. Mental Model",
		"Start here",
		"Why RepoDrive Exists (Zero-Checkout Time Travel)",
		"RepoDrive turns your Git repository's entire history, branches, tags, and linked worktrees into ordinary read-only virtual folders. Instead of running git checkout, stashing dirty edits, or cloning duplicate folders just to read an older file, you simply open the historical path.",
		[
			"Never mutates your working tree: RepoDrive reads Git's object database via read-only commands and never runs git checkout, reset, or stash.",
			"Side-by-side comparison: Open yesterday's file from history/by-date/ right next to your unsaved edit in latest/ inside any editor or diff tool.",
			"Safe for AI coding agents & tools: Tools can browse historical implementations, tags, or other branches concurrently without fighting over a single HEAD.",
			"Two ways to consume it: Lightweight IPC (repodrive-vfsd Named Pipe / Unix Socket) for instant editor access, or OS drive mounting (ProjFS / WinFsp / FUSE3) for Explorer and Finder.",
		],
		"How developers typically use RepoDrive",
		"Your Working Copy (untouched)         RepoDrive Virtual Tree (read-only)\n" ~
		"  Z:\\code\\my-app\\src\\main.d   <-->     latest/src/main.d   (live dirty tree)\n" ~
		"  (unstaged edits stay safe!)           head/src/main.d     (clean HEAD commit)\n" ~
		"                                        history/by-index/0003_a1b2c3d_refactor/\n" ~
		"                                        branches/local/feat/new-ui/",
		[
			GuideRecipe("Initialize Schema v2", "repodrive schema init", "Creates %APPDATA%\\RepoDrive\\schema.kdl with all local and forge facets enabled."),
			GuideRecipe("Verify your install", "repodrive self-test", "Checks binaries, PATH shim, Git, ProjFS/WinFsp, schema validity, and live IPC loopback."),
		],
		"Run Self-Test",
		"selftest",
	),
	GuideChapter(
		"schema-v2",
		"2. Virtual Tree",
		"Schema v2",
		"Anatomy of the Schema v2 Virtual Directory Tree",
		"When RepoDrive serves a local Git repository, it projects seven top-level virtual facets. You can toggle individual facets, cap commit history depth, or flatten nested branch slashes (feat/ui -> feat__ui) inside schema.kdl or the Schema & Facets screen.",
		[
			"latest/ — Read-only mirror of your live working tree on disk (includes unstaged edits, excludes .git).",
			"head/ — Clean committed HEAD tree so you can compare against the last commit without git show.",
			"history/by-index/<NNNN>_<sha7>_<slug>/ — First-parent chronological snapshots starting at 0000-HEAD.",
			"history/by-date/<YYYY>/<MM>/<DD>/<HHMM>_<sha7>_<slug>/ — Calendar time-travel layout for finding what changed last Tuesday.",
			"history/by-sha/<sha-or-ref>/ — O(1) lazy direct lookup for any valid commit SHA, tag, or ref expression.",
			"branches/local/ & branches/remote/ — Every local and remote-tracking branch exposed as a browsable folder.",
			"tags/ & worktrees/ — Tagged releases and linked git worktrees resolved via git worktree list --porcelain.",
			".repodrive/ — Machine-readable JSON metadata (manifest.json, revisions.json, branches.json, tags.json, worktrees.json).",
		],
		"Virtual directory layout",
		"<repo>/\n" ~
		"├── latest/                                  # Live working tree (unstaged OK)\n" ~
		"├── head/                                    # Committed HEAD snapshot\n" ~
		"├── history/\n" ~
		"│   ├── by-index/0000-HEAD_<sha7>_<slug>/    # First-parent chronological\n" ~
		"│   ├── by-date/2026/12/25/1430_<sha7>/      # Calendar browsing\n" ~
		"│   └── by-sha/<any-sha-or-ref>/             # O(1) direct lookup\n" ~
		"├── branches/\n" ~
		"│   ├── local/<branch>/                      # Local branches\n" ~
		"│   └── remote/<remote>/<branch>/            # Remote-tracking branches\n" ~
		"├── tags/<tag>/                              # Release tags\n" ~
		"├── worktrees/<slug>/                        # Linked git worktrees\n" ~
		"└── .repodrive/*.json                        # Structured metadata feeds",
		[
			GuideRecipe("List virtual facets", "repodrive ls . \"\"", "Inspect all enabled top-level facets for the current Git repo."),
			GuideRecipe("Browse commit history", "repodrive ls . history/by-index", "Print chronological snapshot folders without touching HEAD."),
		],
		"Open Virtual Tree",
		"tree",
	),
	GuideChapter(
		"daemon-ipc",
		"3. VFS Daemon",
		"Zero-orphan",
		"How repodrive-vfsd Manages Lifecycle & IPC",
		"repodrive-vfsd is a tiny background daemon that serves virtual trees over OS-native local IPC — a Named Pipe on Windows (\\\\.\\pipe\\repodrive-vfs-<hash>) and a Unix Domain Socket on POSIX. It never leaves orphaned background processes behind.",
		[
			"Deterministic endpoints: Each repo path hashes to a unique endpoint, so multiple editors opening the same repo share one daemon automatically.",
			"Subscriber PID-death auto-close: Clients pass --watch-pid <pid> (or send subscribe RPC). When the last subscribed process exits, a grace timer (--grace-ms, default 2000ms) shuts the daemon down cleanly.",
			"Persistent mode (--persistent): Keep a daemon running across editor restarts, such as when mounted directly in Windows Explorer.",
			"Active daemon registry: Running daemons register themselves in active-daemons.kdl (with automatic dead-PID pruning) and record into recent.kdl so this GUI's Home page shows live pulsing LEDs.",
			"JSON-line RPC protocol: Supports ping, status, subscribe, unsubscribe, readdir, stat, read_file, list_revisions, list_branches, list_tags, list_worktrees, diff_revisions, create_checkpoint, and restore_file.",
		],
		"Daemon auto-close lifecycle",
		"Editor / GUI opens repo\n" ~
		"   └─> connects to \\\\.\\pipe\\repodrive-vfs-<hash12>\n" ~
		"       (spawns repodrive-vfsd --watch-pid <pid> silently if stopped)\n" ~
		"   └─> registers in active-daemons.kdl -> Home card LED pulses green\n" ~
		"Editor closes (or crashes)\n" ~
		"   └─> watchdog sees 0 live subscriber PIDs -> waits graceMs (2s)\n" ~
		"   └─> unmounts ProjFS/WinFsp + removes registry entry -> exits 0",
		[
			GuideRecipe("Start daemon (IPC-only)", "repodrive daemon --repo . --expose=none", "Starts repodrive-vfsd for the current repo with zero OS driver setup."),
			GuideRecipe("Check daemon status", "repodrive status --repo .", "Prints repo manifest.json and whether repodrive-vfsd is running."),
		],
		"View Active Repos",
		"repos",
	),
	GuideChapter(
		"backends",
		"4. Mount Backends",
		"OS drivers",
		"Choosing an Exposure Backend (IPC, ProjFS, WinFsp, FUSE3)",
		"RepoDrive separates its Git virtualization engine from how folders are exposed to your OS. Start with IPC-only for instant zero-setup tooling, or enable a native OS mount driver whenever you want to browse history in Explorer, Finder, or a shell.",
		[
			"IPC-only (--expose=none): Default, zero setup, works everywhere. Used by DevCentr editors, Meditation, and this GUI's Virtual Tree explorer.",
			"Windows ProjFS (--expose=projfs): Pure-D runtime-dynamic loader for ProjectedFSLib.dll. Zero link-time dependency — projects virtual folders natively into Explorer once the optional Windows feature 'Client-ProjFS' is enabled.",
			"WinFsp / FUSE3 (repodrive mount): Drive-letter mounting (e.g. G:\\RepoDrive) on Windows via WinFsp, or POSIX mounts via FUSE3/macFUSE.",
			"Auto (--expose=auto): Picks ProjFS when available on Windows and gracefully falls back to IPC-only if no OS driver is installed.",
		],
		"Backend capability matrix",
		"Backend           OS Setup Needed?   Explorer / Finder   IDE / GUI   Best For\n" ~
		"───────────────────────────────────────────────────────────────────────────────\n" ~
		"IPC (--expose=none)  None             No                  Yes         Fastest default\n" ~
		"ProjFS (Windows)     Client-ProjFS    Yes (folder)        Yes         Native Win browsing\n" ~
		"WinFsp (Windows)     WinFsp DLL       Yes (G:\\ drive)     Yes         Drive-letter mounts\n" ~
		"FUSE3 / macFUSE      fuse3 / macFUSE  Yes (/mnt/...)      Yes         Linux & macOS",
		[
			GuideRecipe("Enable Windows ProjFS (Admin)", "Enable-WindowsOptionalFeature -Online -FeatureName Client-ProjFS -NoRestart", "One-time Windows optional feature that activates ProjectedFSLib.dll."),
			GuideRecipe("Mount via WinFsp / FUSE3", "repodrive mount G:\\RepoDrive", "Spawns repodrive-mount targeting your configured mount point."),
		],
		"Configure Schema",
		"schema",
	),
	GuideChapter(
		"forge-facets",
		"5. Forge Catalog",
		"Remote repos",
		"Mounting Remote Forge Repos & Issues",
		"Beyond local Git repos on disk, RepoDrive can catalog remote repositories (GitHub and compatible hosts) via forge-auth and project their metadata as virtual facets — tree/, issues/, pull-requests/, discussions/, meta/, and docs/.",
		[
			"catalog.kdl stores remote repos as lightweight host/owner/name entries without cloning gigabytes of history.",
			"forge-auth handles authentication securely using existing host credentials (such as gh auth or stored tokens).",
			"open-issues opens any cataloged repository directly in DevCentr's offline Issues Browser.",
			"Sparse blob caching keeps remote reads fast and bounded under your RepoDrive cache folder.",
		],
		"Remote forge virtual layout",
		"G:\\RepoDrive\\<owner>\\<repo>\\\n" ~
		"├── tree/             # Remote repository files (hydrated lazily)\n" ~
		"├── issues/           # Issue list and markdown bodies\n" ~
		"├── pull-requests/    # PR summaries and discussions\n" ~
		"├── discussions/      # Community discussions\n" ~
		"├── meta/             # Repo metadata handles\n" ~
		"└── docs/             # Rendered documentation shortcuts",
		[
			GuideRecipe("Sign in to GitHub", "repodrive login github.com", "Authenticates via forge-auth for private or rate-limit-free remote facets."),
			GuideRecipe("Add a remote repo", "repodrive add-repo dev-centr/repo-drive", "Registers the repository inside catalog.kdl."),
			GuideRecipe("List cataloged repos", "repodrive list-repos", "Prints all registered remote repositories."),
		],
		"Open Forge Catalog",
		"forge",
	),
	GuideChapter(
		"editor-integration",
		"6. Editor Integration",
		"For toolmakers",
		"Decoupling Editors with IVersionProvider",
		"Apps like Meditation or Visual App Editor shouldn't hard-code Git CLI plumbing. RepoDrive ships a clean D interface — repodrive.versioning.IVersionProvider — with two interchangeable adapters so every folder gets timeline checkpoints.",
		[
			"GitVersionAdapter: Talks to repodrive-vfsd over IPC for Git repositories, providing revision lists, file reads at any SHA, diffs, checkpoints, and safe restores (creating .repodrive-backups/).",
			"LocalSnapshotAdapter: Automatic fallback for non-Git folders — stores lightweight snapshots without requiring the user to run git init.",
			"Safe restore contract: Restoring an older file from RepoDrive always saves a timestamped backup of the current file under .repodrive-backups/ before overwriting.",
			"Use `repodrive-gui` alongside your editor to inspect active daemons, verify installation health, or browse a repository's Virtual Tree visually.",
		],
		"Adapter architecture",
		"Editor / App (Meditation, DevHome, Agents)\n" ~
		"         │\n" ~
		"         ▼  IVersionProvider (repodrive.versioning)\n" ~
		"   ┌──────────────────────┬───────────────────────┐\n" ~
		"   │ GitVersionAdapter    │ LocalSnapshotAdapter  │\n" ~
		"   │ (via repodrive-vfsd) │ (plain folder backup) │\n" ~
		"   └──────────────────────┴───────────────────────┘",
		[
			GuideRecipe("Launch desktop GUI", "repodrive gui", "Opens repodrive-gui detached with zero console window."),
			GuideRecipe("Inspect schema config", "repodrive schema show", "Displays active schema version, path pattern, history limit, and facets."),
		],
		"Back to Repositories",
		"repos",
	),
];
