/// Native D / DUI / Dew / TGC desktop GUI + headless `--self-test` for RepoDrive.
module repodrive_gui.gui;

import std.algorithm : canFind, clamp, max, min, sort, startsWith;
import std.conv : to;
import std.file : exists, isDir, mkdirRecurse, write;
import std.path : baseName, buildNormalizedPath, buildPath;
import std.process : browse, Config, spawnProcess;
import std.stdio : stderr, stdout, writefln;
import std.string : indexOf, lastIndexOf, strip, toLower;

import app_essentials;
import dew;
import dew.inspect : auditLayout, LayoutIssueKind;
import devcentr.ui : AppThemeOverride, defaultDarkThemeId, defaultLightThemeId, DevCentrSidebar,
	DevCentrSidebarFooter, resolvePresetTokens, signalAppReadyFromArgs, ThemeSelectorCard,
	ThemeSelectorOptions, ThemeSyncClient, ThemeSyncMode;
import dui;
import dui.clipboard : copyText;
import dui.icons_lucide;
import dui.layout.stack : Card, SectionHeader, Separator;
import dui.navigation.deep_link : DeepLinkController, settingAnchor;
import dui.render_settings : RenderingSettingsCard;
import dui.settings_shell : handleSettingsHotkeys, SettingsCategorySpec, SettingsChromeActions,
	SettingsShell, SettingsShellState;
import dui.updates_diagnostics;
import dui.whats_new : toWhatsNewReleases, WhatsNewActions, WhatsNewCards;
import dui.window.whats_new_window : showWhatsNewWindow;

import repodrive.catalog : loadCatalog, saveCatalog;
import repodrive.gui_config : GuiConfig, loadGuiConfig, parseChangelogKdl, saveGuiConfig, WhatsNewRelease;
import repodrive.local_git : findGitRoot, LocalGitMount, LocalVNode, LocalVNodeKind;
import repodrive.mount_registry : ActiveDaemonEntry, loadActiveDaemons, loadRecentMounts, RecentMountEntry;
import repodrive.open_issues_browser : openInIssuesBrowser, resolveRepoArg;
import repodrive.paths : cacheRoot, configRoot;
import repodrive.repo_scanner : defaultCodeRoot, detectProjectStacks, DiscoveredRepo,
	inspectSingleRepo, mergeRepoViews, scanCodeRootRepos, vcsDisplayName, VcsKind;
import repodrive.schema : defaultSchema, facetEnabled, initSchemaFromExample, loadSchema,
	MountSchema, RepoRef, saveSchema;
import repodrive.self_test : CheckSeverity, formatSelfTestReport, runInstallationSelfTest,
	SelfTestItem, severityLabel;
import repodrive.vfs_client : VfsDaemonClient;
import repodrive.vtree : RepoCatalog;

import repodrive_gui.guide_content : developerGuideChapters, GuideChapter, GuideRecipe;
import repodrive_gui.icons : appIconRepoDrive, cardIconForge, cardIconGuide, cardIconRepos,
	cardIconSchema, cardIconSelfTest, cardIconVirtualTree, navIconForge, navIconGuide, navIconHome,
	navIconRepos, navIconSchema, navIconSelfTest, navIconSettings, navIconTree, PulsingLed, resolveRepoIcon;
import repodrive_gui.ui_kit : beginKitBuild, fixIntrinsicSizes, LongCol, NavRow, ScrollArea_;
import repodrive_gui.versioninfo : appId, appName, docsUrl, issuesUrl, releasesUrl, repoDriveVersion, repoSlug, wingetId;

/// RepoDrive brand emerald accent (`#10B981`).
enum ColorRgba repoDriveEmerald = ColorRgba.rgb(16, 185, 129);
private immutable string embeddedChangelogKdl = import("changelog.kdl");

enum Screen : ubyte {
	home,
	guide,
	selfTest,
	repos,
	virtualTree,
	schema,
	forge,
	settings,
}

enum SettingsTab : ubyte {
	appearance,
	mount,
	updates,
	whatsNew,
}

enum RepoFilterTab : ubyte {
	all,
	active,
	recent,
}

struct GuiState {
	GuiConfig guiCfg;
	MountSchema schema;
	RepoCatalog catalog;
	WhatsNewRelease[] releases;

	Screen screen = Screen.home;
	SettingsTab settingsTab = SettingsTab.appearance;
	RepoFilterTab repoTab = RepoFilterTab.all;
	size_t guideChapterIdx = 0;

	ActiveDaemonEntry[] activeDaemons;
	RecentMountEntry[] recentMounts;
	DiscoveredRepo[] discoveredRepos;
	DiscoveredRepo[] mergedRepos;
	SelfTestItem[] selfTestItems;

	// Virtual tree browser state
	string treeRepoPath;
	string treeVPath;
	LocalVNode[] treeEntries;
	string treePreviewPath;
	string treePreviewText;
	string treeDiffText;
	string treeStatusMsg;
	bool treeShowDiff = false;
	LocalGitMount treeMount;

	// Bound form states
	State!string repoSearch = State!string("");
	State!string mountPathDraft = State!string("");
	State!string schemaPathDraft = State!string("{owner}/{repo}");
	State!string schemaLocalDraft = State!string("{repo}");
	State!string schemaLimitDraft = State!string("200");
	State!bool schemaFlatten = State!bool(false);
	State!string forgeAddDraft = State!string("");
	State!string defaultMountDraft = State!string("");
	State!string codeRootDraft = State!string("");
	State!bool showWhatsNewOnUpdate = State!bool(true);
	State!bool updAutoCheck = State!bool(true);
	State!bool updVerboseLogs = State!bool(false);
	State!int tick = State!int(0);

	string noticeText = "Ready";
	bool isDark = true;
	bool pendingWhatsNew;
	void* hostHwnd;
	RenderPolicy renderPolicy;
	SettingsShellState settingsShell;
	AppEssentials essentials;
	DeepLinkController deepLink;
	ThemeSyncClient themeSync;
	void delegate() @trusted onHostInvalidate;
	void delegate() @trusted onHostWakePacer;
	void delegate() @trusted onPulseChanged;
}

private ChromaAccent repoDriveEmeraldAccent(bool enabled = true, float strength = 0.85f) @safe @nogc pure nothrow {
	return ChromaAccent(enabled, repoDriveEmerald, ChromaTarget.chromeOutline, strength);
}

private void initThemeSync(ref GuiState st, DuiApp* appPtr = null, void delegate(bool) @trusted onThemeApplied = null) @trusted {
	if (st.themeSync !is null) return;
	AppThemeOverride defOv;
	defOv.appId = "repodrive";
	defOv.followGlobal = true;
	defOv.chroma = repoDriveEmeraldAccent(true);
	auto sp = &st;
	st.themeSync = new ThemeSyncClient("repodrive", defOv,
		(ThemeTokens nextTokens, bool dark, long) @trusted {
			sp.isDark = dark;
			if (appPtr !is null) {
				const float lerpMs = appPtr.anims.reducedMotion ? 0f : sp.themeSync.lerpDurationMs;
				appPtr.theme.setTokens(nextTokens, dark ? ThemeMode.dark : ThemeMode.light, lerpMs);
				appPtr.dew.windowBackground = appPtr.theme.current.colors.windowBackground;
			}
			if (onThemeApplied !is null) onThemeApplied(dark);
			if (appPtr !is null) appPtr.requestRebuild();
			if (sp.onHostWakePacer !is null) sp.onHostWakePacer();
			if (sp.onHostInvalidate !is null) sp.onHostInvalidate();
		});
	if (appPtr !is null) {
		bool dark;
		auto initToks = st.themeSync.resolveCurrentTokens(dark);
		st.isDark = dark;
		appPtr.theme.setTokens(initToks, dark ? ThemeMode.dark : ThemeMode.light, 0f);
		appPtr.dew.windowBackground = initToks.colors.windowBackground;
	}
}

private void initEssentials(ref GuiState st) @trusted {
	if (st.essentials !is null) return;
	auto cfgDir = configRoot();
	auto logDir = buildPath(cacheRoot(), "logs");
	if (!exists(cfgDir)) mkdirRecurse(cfgDir);
	if (!exists(logDir)) mkdirRecurse(logDir);
	BuildInfo binfo;
	binfo.appId = appId;
	binfo.appName = appName;
	binfo.appVersion = repoDriveVersion;
	binfo.toolkit = "D + dui / dew / tgc";
	binfo.repoSlug = repoSlug;
	binfo.feedUrl = "https://github.com/dev-centr/repo-drive/releases/latest/download/latest.json";
	binfo.wingetId = wingetId;
	binfo.issuesUrl = issuesUrl;
	binfo.logsDir = logDir;
	binfo.configDir = cfgDir;
	binfo.dataDir = cacheRoot();
	st.essentials = new AppEssentials(binfo, false);
	auto snap = st.essentials.snapshot();
	st.updAutoCheck = snap.autoCheckEnabled;
	st.updVerboseLogs = snap.verboseLogging;
}

private void syncDrafts(ref GuiState st) @trusted {
	st.schemaPathDraft = st.schema.pathPattern;
	st.schemaLocalDraft = st.schema.localPathPattern;
	st.schemaLimitDraft = to!string(st.schema.historyLimit);
	st.schemaFlatten = st.schema.branchFlatten;
	st.defaultMountDraft = st.guiCfg.defaultMountPoint;
	st.codeRootDraft = st.guiCfg.codeRootOverride;
	st.showWhatsNewOnUpdate = st.guiCfg.showWhatsNewAfterUpdate;
}

private void refreshRepos(ref GuiState st, bool rescanDisk = false) @trusted {
	st.activeDaemons = loadActiveDaemons(true);
	st.recentMounts = loadRecentMounts();
	if (rescanDisk || !st.discoveredRepos.length) {
		auto cr = defaultCodeRoot(st.guiCfg.codeRootOverride);
		st.discoveredRepos = scanCodeRootRepos(cr, 180);
	}
	st.mergedRepos = mergeRepoViews(st.activeDaemons, st.recentMounts, st.discoveredRepos);
	if (st.onPulseChanged !is null) st.onPulseChanged();
}

private void openRepoInTree(ref GuiState st, string repoPath, string vpath = "") @trusted {
	if (!repoPath.length || !exists(repoPath)) {
		st.noticeText = "Repository path does not exist: " ~ repoPath;
		return;
	}
	st.treeRepoPath = buildNormalizedPath(repoPath);
	st.treeVPath = vpath;
	st.treePreviewPath = "";
	st.treePreviewText = "";
	st.treeDiffText = "";
	st.treeShowDiff = false;
	try {
		st.treeMount = new LocalGitMount(st.treeRepoPath, st.schema);
		st.treeEntries = st.treeMount.readdir(vpath);
		st.treeEntries.sort!((a, b) {
			if (a.kind != b.kind) return a.kind == LocalVNodeKind.dir;
			return toLower(a.name) < toLower(b.name);
		});
		st.treeStatusMsg = st.treeMount.isGitRepo()
			? (to!string(st.treeEntries.length) ~ " entries")
			: "Not a Git repository (read-only fallback)";
	} catch (Exception e) {
		st.treeEntries = null;
		st.treeStatusMsg = "Error: " ~ e.msg;
	}
	st.screen = Screen.virtualTree;
	st.tick = st.tick.value + 1;
}

private void mountRepoDaemon(ref GuiState st, string repoPath, string exposeMode = "none") @trusted {
	if (!repoPath.length || !exists(repoPath) || !isDir(repoPath)) {
		st.noticeText = "Enter a valid local Git repository folder.";
		st.tick = st.tick.value + 1;
		return;
	}
	auto root = findGitRoot(repoPath);
	if (!root.length) {
		st.noticeText = "Not a Git repository: " ~ repoPath;
		st.tick = st.tick.value + 1;
		return;
	}
	auto daemonExe = VfsDaemonClient.findDaemonExe();
	string[] argv = [daemonExe, "--repo", root, "--expose=" ~ exposeMode, "--persistent"];
	if (exposeMode != "none" && st.guiCfg.defaultMountPoint.length)
		argv ~= ["--mount", st.guiCfg.defaultMountPoint];
	try {
		spawnProcess(argv, null, Config.suppressConsole | Config.detached);
		st.noticeText = "Starting repodrive-vfsd for " ~ baseName(root) ~ " (" ~ exposeMode ~ ")…";
		import core.thread : Thread;
		import core.time : dur;
		Thread.sleep(dur!"msecs"(250));
		refreshRepos(st, false);
	} catch (Exception e) {
		st.noticeText = "Failed to start daemon: " ~ e.msg;
	}
	st.tick = st.tick.value + 1;
}

private void stopRepoDaemon(ref GuiState st, string repoRoot, string endpoint) @trusted {
	try {
		auto client = new VfsDaemonClient(repoRoot, endpoint);
		client.shutdown();
		st.noticeText = "Stopped daemon for " ~ baseName(repoRoot) ~ ".";
		import core.thread : Thread;
		import core.time : dur;
		Thread.sleep(dur!"msecs"(200));
		refreshRepos(st, false);
	} catch (Exception e) {
		st.noticeText = "Stop failed: " ~ e.msg;
	}
	st.tick = st.tick.value + 1;
}

// ---------------------------------------------------------------------------
// Click handler factories (required outside every foreach loop in D)
// ---------------------------------------------------------------------------
private ClickHandler makeScreenClick(GuiState* sp, Screen s) @trusted {
	return () @trusted {
		sp.screen = s;
		if (s == Screen.selfTest && !sp.selfTestItems.length)
			sp.selfTestItems = runInstallationSelfTest();
		if (s == Screen.repos && !sp.mergedRepos.length)
			refreshRepos(*sp, true);
		if (s == Screen.virtualTree && !sp.treeRepoPath.length) {
			if (sp.activeDaemons.length)
				openRepoInTree(*sp, sp.activeDaemons[0].repoRoot);
			else if (sp.recentMounts.length)
				openRepoInTree(*sp, sp.recentMounts[0].repoRoot);
			else if (sp.mergedRepos.length)
				openRepoInTree(*sp, sp.mergedRepos[0].path);
		}
		if (sp.onPulseChanged !is null) sp.onPulseChanged();
		sp.tick = sp.tick.value + 1;
	};
}

private ClickHandler makeOpenTreeClick(GuiState* sp, string repoPath, string vpath = "") @trusted {
	return () @trusted { openRepoInTree(*sp, repoPath, vpath); };
}

private ClickHandler makeMountClick(GuiState* sp, string repoPath, string exposeMode) @trusted {
	return () @trusted { mountRepoDaemon(*sp, repoPath, exposeMode); };
}

private ClickHandler makeStopClick(GuiState* sp, string repoRoot, string endpoint) @trusted {
	return () @trusted { stopRepoDaemon(*sp, repoRoot, endpoint); };
}

private ClickHandler makeGuideChapterClick(GuiState* sp, size_t idx) @trusted {
	return () @trusted {
		sp.guideChapterIdx = idx;
		sp.tick = sp.tick.value + 1;
	};
}

private ClickHandler makeCopyClick(GuiState* sp, string text, string label) @trusted {
	return () @trusted {
		try { copyText(text); } catch (Exception) {}
		sp.noticeText = "Copied " ~ label ~ " to clipboard.";
		sp.tick = sp.tick.value + 1;
	};
}

private ClickHandler makeSelfTestFixClick(GuiState* sp, string fixId) @trusted {
	return () @trusted {
		if (fixId == "init-schema") {
			initSchemaFromExample();
			sp.schema = loadSchema();
			syncDrafts(*sp);
			sp.selfTestItems = runInstallationSelfTest();
			sp.noticeText = "Initialized schema.kdl and re-ran self-test.";
		} else if (fixId == "copy-projfs-cmd") {
			try {
				copyText("Enable-WindowsOptionalFeature -Online -FeatureName Client-ProjFS -NoRestart");
			} catch (Exception) {}
			sp.noticeText = "Copied ProjFS enable command (run in elevated PowerShell).";
		}
		sp.tick = sp.tick.value + 1;
	};
}

private ClickHandler makeToggleFacetClick(GuiState* sp, string facetName) @trusted {
	return () @trusted {
		bool found = false;
		foreach (ref f; sp.schema.facets) {
			if (f.name == facetName) {
				f.enabled = !f.enabled;
				found = true;
				break;
			}
		}
		if (!found) {
			import repodrive.schema : FacetConfig;
			sp.schema.facets ~= FacetConfig(facetName, true);
		}
		sp.tick = sp.tick.value + 1;
	};
}

private ClickHandler makeRemoveForgeClick(GuiState* sp, string host, string owner, string name) @trusted {
	return () @trusted {
		RepoRef[] next;
		foreach (ref r; sp.catalog.repos) {
			if (r.host == host && r.owner == owner && r.name == name)
				continue;
			next ~= r;
		}
		sp.catalog.repos = next;
		saveCatalog(sp.catalog);
		sp.noticeText = "Removed " ~ owner ~ "/" ~ name ~ " from catalog.";
		sp.tick = sp.tick.value + 1;
	};
}

private ClickHandler makeOpenIssuesClick(GuiState* sp, RepoRef r) @trusted {
	return () @trusted {
		if (openInIssuesBrowser(r))
			sp.noticeText = "Opened " ~ r.owner ~ "/" ~ r.name ~ " in issues-browser.";
		else
			sp.noticeText = "Could not launch issues-browser for " ~ r.owner ~ "/" ~ r.name ~ ".";
		sp.tick = sp.tick.value + 1;
	};
}

private ClickHandler makeTreeEntryClick(GuiState* sp, LocalVNode entry) @trusted {
	return () @trusted {
		auto nextPath = sp.treeVPath.length ? (sp.treeVPath ~ "/" ~ entry.name) : entry.name;
		if (entry.kind == LocalVNodeKind.dir) {
			openRepoInTree(*sp, sp.treeRepoPath, nextPath);
		} else if (sp.treeMount !is null) {
			ubyte[] data;
			if (sp.treeMount.readFile(nextPath, data)) {
				sp.treePreviewPath = nextPath;
				sp.treeShowDiff = false;
				const maxLen = min(data.length, cast(size_t) 16_384);
				sp.treePreviewText = cast(string) data[0 .. maxLen];
				if (data.length > maxLen)
					sp.treePreviewText ~= "\n… (truncated at 16 KB)";
			} else {
				sp.treePreviewPath = nextPath;
				sp.treePreviewText = "(unable to read file)";
			}
			sp.tick = sp.tick.value + 1;
		}
	};
}

private ClickHandler makeJumpSettingClick(GuiState* sp, string target) @trusted {
	return () @trusted { jumpToSetting(*sp, target); };
}

private ClickHandler makeOpenExternalClick(string url) @trusted {
	return () @trusted {
		try { browse(url); } catch (Exception) {}
	};
}

private ClickHandler makeOpenFolderClick(string path) @trusted {
	return () @trusted {
		try { browse(path); } catch (Exception) {}
	};
}

private ClickHandler makeRepoTabClick(GuiState* sp, RepoFilterTab t) @trusted {
	return () @trusted {
		sp.repoTab = t;
		sp.tick = sp.tick.value + 1;
	};
}

private ClickHandler makeDefaultExposeClick(GuiState* sp, string mode) @trusted {
	return () @trusted {
		sp.guiCfg.defaultExpose = mode;
		saveGuiConfig(sp.guiCfg);
		sp.noticeText = "Default backend set to " ~ mode ~ ".";
		sp.tick = sp.tick.value + 1;
	};
}

private void jumpToSetting(ref GuiState st, string targetId) @safe {
	st.deepLink.jumpTo(targetId, () @safe {
		st.screen = Screen.settings;
		if (targetId == "settings.appearance" || targetId == "settings.rendering")
			st.settingsTab = SettingsTab.appearance;
		else if (targetId == "settings.mount")
			st.settingsTab = SettingsTab.mount;
		else if (targetId == "settings.updates" || targetId == "settings.debug" || targetId == "settings.logs")
			st.settingsTab = SettingsTab.updates;
		else
			st.settingsTab = SettingsTab.appearance;
	});
	st.tick = st.tick.value + 1;
}

// ---------------------------------------------------------------------------
// Shared chrome helpers
// ---------------------------------------------------------------------------
private Widget buildTopBar(ref GuiState st) @trusted {
	string subLabel = "";
	final switch (st.screen) {
	case Screen.home: subLabel = "Home"; break;
	case Screen.guide: subLabel = "Developer Guide"; break;
	case Screen.selfTest: subLabel = "Self-Test"; break;
	case Screen.repos: subLabel = "Repositories"; break;
	case Screen.virtualTree: subLabel = "Virtual Tree"; break;
	case Screen.schema: subLabel = "Schema & Facets"; break;
	case Screen.forge: subLabel = "Forge Catalog"; break;
	case Screen.settings: subLabel = "Settings"; break;
	}
	return HStack(
		VectorIcon(&appIconRepoDrive, 22),
		Label(appName, LabelStyle.title3).margin(0),
		Badge(subLabel, BadgeVariant.secondary),
		Spacer(),
		Label(st.noticeText, LabelStyle.caption)
	).spacing(8).paddingXY(14, 8).height(44f).width(Length.percent(100)).alignItems(AlignItems.Center);
}

private Widget buildSidebar(ref GuiState st) @trusted {
	auto sp = &st;
	string activeCount = st.activeDaemons.length ? to!string(st.activeDaemons.length) : null;
	Widget[] navItems = [
		NavRow(&navIconHome, "Home", st.screen == Screen.home, makeScreenClick(sp, Screen.home), "nav:home"),
		NavRow(&navIconGuide, "Developer Guide", st.screen == Screen.guide, makeScreenClick(sp, Screen.guide), "nav:guide"),
		NavRow(&navIconSelfTest, "Self-Test", st.screen == Screen.selfTest, makeScreenClick(sp, Screen.selfTest), "nav:selftest"),
		NavRow(&navIconRepos, "Repositories", st.screen == Screen.repos, makeScreenClick(sp, Screen.repos), "nav:repos", null, activeCount),
		NavRow(&navIconTree, "Virtual Tree", st.screen == Screen.virtualTree, makeScreenClick(sp, Screen.virtualTree), "nav:tree"),
		NavRow(&navIconSchema, "Schema & Facets", st.screen == Screen.schema, makeScreenClick(sp, Screen.schema), "nav:schema"),
		NavRow(&navIconForge, "Forge Catalog", st.screen == Screen.forge, makeScreenClick(sp, Screen.forge), "nav:forge"),
	];
	return DevCentrSidebar(navItems, makeScreenClick(sp, Screen.settings), st.screen == Screen.settings, 212f,
		Widget.init, &navIconSettings);
}

private Widget responsiveGrid(Widget[] items, float availW, float itemW, float itemH, float gap = 12f) @trusted {
	if (!items.length)
		return Container().height(0);
	const size_t cols = max(cast(size_t) 1, cast(size_t)((availW + gap) / (itemW + gap)));
	Widget[] rows;
	for (size_t i = 0; i < items.length; i += cols) {
		Widget[] rowKids;
		for (size_t c = 0; c < cols && (i + c) < items.length; c++) {
			if (itemH > 0)
				rowKids ~= VStack(items[i + c]).width(itemW).height(itemH).alignItems(AlignItems.Stretch);
			else
				rowKids ~= VStack(items[i + c]).width(itemW).alignItems(AlignItems.Stretch);
		}
		rows ~= HStack(rowKids).spacing(gap).alignItems(AlignItems.Start).width(Length.percent(100));
	}
	return VStack(rows).spacing(gap).alignItems(AlignItems.Start).width(Length.percent(100));
}

private string truncateName(string name, size_t maxChars = 14) @safe pure {
	if (name.length <= maxChars) return name;
	return name[0 .. maxChars - 1] ~ "…";
}

// ---------------------------------------------------------------------------
// Screen 1: Home (Active Repos Grid with Icons + Pulsing LEDs, then Feature Cards)
// ---------------------------------------------------------------------------
private Widget buildActiveRepoTile(GuiState* sp, ref const DiscoveredRepo repo, float tileW, float tileH) @trusted {
	auto iconGlyph = resolveRepoIcon(repo.iconSvgPath, repo.vcs);
	auto backendText = repo.activeBackend.length && repo.activeBackend != "ipc-only"
		? repo.activeBackend : "IPC";
	auto inner = VStack(
		VectorIcon(iconGlyph, 42),
		Label(truncateName(repo.name, 14), LabelStyle.headline).margin(0),
		PulsingLed(repoDriveEmerald, true, 8f),
		Label(backendText, LabelStyle.caption).margin(0)
	)
		.spacing(4)
		.paddingXY(8, 10)
		.width(Length.percent(100))
		.height(tileH)
		.alignItems(AlignItems.Center)
		.justifyContent(JustifyContent.Center)
		.focusable()
		.cursor(CursorShape.Pointer)
		.onClick(makeOpenTreeClick(sp, repo.path));
	return hintSurface(inner, SurfaceRole.card, true, 12f);
}

private Widget buildFeatureCard(
	const(IconGlyph)* icon,
	string title,
	string subtitle,
	string badgeText,
	ClickHandler onClick,
	float tileH,
	bool anchorHighlight = false
) @trusted {
	Widget[] kids = [
		VectorIcon(icon, 50),
		Label(title, LabelStyle.headline).margin(0),
		Label(subtitle, LabelStyle.caption).margin(0),
	];
	if (badgeText.length)
		kids ~= HStack(Badge(badgeText, anchorHighlight ? BadgeVariant.accent : BadgeVariant.outline))
			.alignItems(AlignItems.Center).justifyContent(JustifyContent.Center);
	auto inner = VStack(kids)
		.spacing(6)
		.paddingXY(10, 14)
		.width(Length.percent(100))
		.height(tileH)
		.alignItems(AlignItems.Center)
		.justifyContent(JustifyContent.Center)
		.focusable()
		.cursor(CursorShape.Pointer)
		.onClick(onClick);
	return hintSurface(inner, anchorHighlight ? SurfaceRole.alertSuccess : SurfaceRole.card, true, 14f);
}

private Widget buildHomeScreen(ref GuiState st, float bodyW) @trusted {
	auto sp = &st;
	// Active repos strip (smaller cards with pulsing LEDs under repo name under icon)
	DiscoveredRepo[] activeList;
	foreach (ref r; st.mergedRepos) {
		if (r.isActive) activeList ~= r;
	}

	Widget activeSection;
	if (activeList.length) {
		Widget[] activeTiles;
		foreach (ref r; activeList)
			activeTiles ~= buildActiveRepoTile(sp, r, 118f, 128f);
		activeSection = VStack(
			HStack(
				Label("Active Repositories", LabelStyle.title3).margin(0),
				Badge(to!string(activeList.length) ~ " live", BadgeVariant.accent),
				Spacer(),
				StyledButton("Refresh", ButtonVariant.plain, () @trusted {
					refreshRepos(*sp, false);
					sp.tick = sp.tick.value + 1;
				})
			).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center),
			responsiveGrid(activeTiles, bodyW, 118f, 128f, 10f)
		).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Stretch);
	} else {
		Widget[] quickBtns = [
			StyledButton("Browse Repositories", ButtonVariant.accent, makeScreenClick(sp, Screen.repos)),
		];
		foreach (i, ref rec; st.recentMounts) {
			if (i >= 3) break;
			quickBtns ~= StyledButton("Mount " ~ rec.name, ButtonVariant.bordered,
				makeMountClick(sp, rec.repoRoot, st.guiCfg.defaultExpose));
		}
		activeSection = VStack(
			SectionHeader("Active Repositories"),
			Card([
				HStack(
					PulsingLed(repoDriveEmerald, false, 8f),
					Label("No active RepoDrive daemons running right now.", LabelStyle.headline).wrap(true).flexGrow(1)
				).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center),
				Label("Mount a local Git repository to see its project icon (or VCS icon) and a live pulsing status LED here.", LabelStyle.secondary)
					.wrap(true).width(Length.percent(100)),
				HStack(quickBtns).spacing(8).flexWrap(FlexWrap.Wrap).width(Length.percent(100)).alignItems(AlignItems.Center)
			])
		).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Stretch);
	}

	// Core feature cards grid — Card 1 MUST be Developer Guide (slightly anchored visually)
	enum float cardW = 158f;
	enum float cardH = 160f;
	Widget[] featureCards = [
		buildFeatureCard(&cardIconGuide, "Developer Guide", "Tutorial & architecture", "Start here",
			makeScreenClick(sp, Screen.guide), cardH, true),
		buildFeatureCard(&cardIconSelfTest, "Self-Test", "Verify install & IPC", "",
			makeScreenClick(sp, Screen.selfTest), cardH),
		buildFeatureCard(&cardIconRepos, "Repositories", "Active, recent & hive", "",
			makeScreenClick(sp, Screen.repos), cardH),
		buildFeatureCard(&cardIconVirtualTree, "Virtual Tree", "Browse history & diffs", "",
			makeScreenClick(sp, Screen.virtualTree), cardH),
		buildFeatureCard(&cardIconSchema, "Schema & Facets", "Configure schema.kdl", "",
			makeScreenClick(sp, Screen.schema), cardH),
		buildFeatureCard(&cardIconForge, "Forge Catalog", "Remote repos & auth", "",
			makeScreenClick(sp, Screen.forge), cardH),
	];

	auto content = VStack(
		VStack(
			Label("RepoDrive", LabelStyle.title1).margin(0),
			Label("Zero-checkout virtual filesystem for Git history, branches, worktrees, and forge repos.", LabelStyle.secondary)
				.wrap(true).width(Length.percent(100))
		).spacing(4).width(Length.percent(100)).alignItems(AlignItems.Stretch),
		activeSection,
		Separator(false),
		VStack(
			SectionHeader("Workspace"),
			responsiveGrid(featureCards, bodyW, cardW, cardH, 14f)
		).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Stretch)
	).spacing(16).padding(20).width(Length.percent(100)).alignItems(AlignItems.Stretch);

	return ScrollArea_("home-scroll", content);
}

// ---------------------------------------------------------------------------
// Screen 2: Developer Guide (Card 1 — in-depth interactive tutorial)
// ---------------------------------------------------------------------------
private Widget buildGuideScreen(ref GuiState st) @trusted {
	auto sp = &st;
	if (st.guideChapterIdx >= developerGuideChapters.length)
		st.guideChapterIdx = 0;
	auto ch = developerGuideChapters[st.guideChapterIdx];

	Widget[] tabBtns;
	foreach (i, ref c; developerGuideChapters) {
		tabBtns ~= StyledButton(
			c.navTitle,
			i == st.guideChapterIdx ? ButtonVariant.accent : ButtonVariant.bordered,
			makeGuideChapterClick(sp, i)
		);
	}

	Widget[] pointWidgets;
	foreach (pt; ch.keyPoints) {
		pointWidgets ~= Label("• " ~ pt, LabelStyle.body)
			.wrap(true).width(Length.percent(100));
	}

	Widget[] recipeWidgets;
	foreach (ref rec; ch.recipes) {
		recipeWidgets ~= Card([
			HStack(
				Label(rec.label, LabelStyle.headline).wrap(true).flexGrow(1),
				StyledButton("Copy", ButtonVariant.bordered, makeCopyClick(sp, rec.command, rec.label))
			).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center),
			Label(rec.command, LabelStyle.body).wrap(true).width(Length.percent(100)),
			Label(rec.note, LabelStyle.caption).wrap(true).width(Length.percent(100)),
		]);
	}

	Screen targetScr = Screen.repos;
	if (ch.ctaTarget == "selftest") targetScr = Screen.selfTest;
	else if (ch.ctaTarget == "tree") targetScr = Screen.virtualTree;
	else if (ch.ctaTarget == "schema") targetScr = Screen.schema;
	else if (ch.ctaTarget == "forge") targetScr = Screen.forge;

	Widget[] navRow;
	if (st.guideChapterIdx > 0)
		navRow ~= StyledButton("Previous Chapter", ButtonVariant.bordered,
			makeGuideChapterClick(sp, st.guideChapterIdx - 1));
	if (st.guideChapterIdx + 1 < developerGuideChapters.length)
		navRow ~= StyledButton("Next Chapter", ButtonVariant.secondary,
			makeGuideChapterClick(sp, st.guideChapterIdx + 1));
	navRow ~= StyledButton(ch.ctaLabel, ButtonVariant.accent, makeScreenClick(sp, targetScr));
	navRow ~= StyledButton("Docs Hub", ButtonVariant.plain, makeOpenExternalClick(docsUrl));

	auto content = VStack(
		HStack(
			VectorIcon(&cardIconGuide, 34),
			VStack(
				Label("Developer Guide", LabelStyle.title2).margin(0),
				Label("How developers and tools use RepoDrive step by step.", LabelStyle.secondary)
					.wrap(true).width(Length.percent(100))
			).spacing(2).flexGrow(1).alignItems(AlignItems.Stretch)
		).spacing(10).width(Length.percent(100)).alignItems(AlignItems.Center),
		HStack(tabBtns).spacing(6).flexWrap(FlexWrap.Wrap).width(Length.percent(100)).alignItems(AlignItems.Center),
		Card([
			HStack(
				Badge(ch.badge, BadgeVariant.accent),
				Spacer(),
				Label("Chapter " ~ to!string(st.guideChapterIdx + 1) ~ " of " ~ to!string(developerGuideChapters.length), LabelStyle.caption)
			).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center),
			Label(ch.title, LabelStyle.title3).wrap(true).width(Length.percent(100)),
			Label(ch.intro, LabelStyle.body).wrap(true).width(Length.percent(100)),
		]),
		Card([
			SectionHeader("Key Concepts"),
			VStack(pointWidgets).spacing(6).width(Length.percent(100)).alignItems(AlignItems.Stretch),
		]),
		Card([
			SectionHeader(ch.diagramTitle),
			Label(ch.diagramText, LabelStyle.caption).wrap(true).width(Length.percent(100)),
		]),
		SectionHeader("Runnable Recipes"),
		VStack(recipeWidgets).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Stretch),
		HStack(navRow).spacing(8).flexWrap(FlexWrap.Wrap).width(Length.percent(100)).alignItems(AlignItems.Center)
	).spacing(12).padding(20).width(Length.percent(100)).alignItems(AlignItems.Stretch);

	return ScrollArea_("guide-scroll", content);
}

// ---------------------------------------------------------------------------
// Screen 3: Self-Test
// ---------------------------------------------------------------------------
private UiStatus severityToUiStatus(CheckSeverity s) @safe pure nothrow {
	final switch (s) {
	case CheckSeverity.pass: return UiStatus.success;
	case CheckSeverity.warn: return UiStatus.warning;
	case CheckSeverity.fail: return UiStatus.error;
	case CheckSeverity.info: return UiStatus.info;
	}
}

private Widget buildSelfTestScreen(ref GuiState st) @trusted {
	auto sp = &st;
	int passCount, warnCount, failCount;
	foreach (ref it; st.selfTestItems) {
		if (it.severity == CheckSeverity.pass) passCount++;
		else if (it.severity == CheckSeverity.warn) warnCount++;
		else if (it.severity == CheckSeverity.fail) failCount++;
	}

	Widget[] cards;
	foreach (ref it; st.selfTestItems) {
		Widget[] kids = [
			HStack(
				StatusIcon(severityToUiStatus(it.severity), 16),
				Label(it.title, LabelStyle.headline).wrap(true).flexGrow(1),
				Badge(severityLabel(it.severity),
					it.severity == CheckSeverity.pass ? BadgeVariant.accent
					: (it.severity == CheckSeverity.fail ? BadgeVariant.destructive : BadgeVariant.outline))
			).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center),
			Label(it.summary, LabelStyle.body).wrap(true).width(Length.percent(100)),
		];
		if (it.detail.length)
			kids ~= Label(it.detail, LabelStyle.caption).wrap(true).width(Length.percent(100));
		if (it.fixActionId.length) {
			kids ~= HStack(
				StyledButton(it.fixLabel, ButtonVariant.secondary,
					makeSelfTestFixClick(sp, it.fixActionId))
			).alignItems(AlignItems.Center);
		}
		cards ~= Card(kids);
	}

	auto content = VStack(
		HStack(
			VectorIcon(&cardIconSelfTest, 34),
			VStack(
				Label("Installation Self-Test", LabelStyle.title2).margin(0),
				Label("Checks binaries, FreeCLI PATH shim, Git, ProjFS/WinFsp/FUSE3, schema v2, and live IPC loopback.", LabelStyle.secondary)
					.wrap(true).width(Length.percent(100))
			).spacing(2).flexGrow(1).alignItems(AlignItems.Stretch)
		).spacing(10).width(Length.percent(100)).alignItems(AlignItems.Center),
		HStack(
			StyledButton("Run All Checks", ButtonVariant.accent, () @trusted {
				sp.selfTestItems = runInstallationSelfTest();
				sp.noticeText = "Self-test completed.";
				sp.tick = sp.tick.value + 1;
			}),
			StyledButton("Copy Report", ButtonVariant.bordered, () @trusted {
				try { copyText(formatSelfTestReport(sp.selfTestItems)); } catch (Exception) {}
				sp.noticeText = "Copied self-test report to clipboard.";
				sp.tick = sp.tick.value + 1;
			}),
			Spacer(),
			Badge(to!string(passCount) ~ " pass", BadgeVariant.accent),
			Badge(to!string(warnCount) ~ " warn", BadgeVariant.outline),
			failCount > 0 ? Badge(to!string(failCount) ~ " fail", BadgeVariant.destructive) : Container().width(0).height(0)
		).spacing(8).flexWrap(FlexWrap.Wrap).width(Length.percent(100)).alignItems(AlignItems.Center),
		cards.length
			? VStack(cards).spacing(10).width(Length.percent(100)).alignItems(AlignItems.Stretch)
			: Card([Label("Click \"Run All Checks\" to verify this installation.", LabelStyle.secondary)])
	).spacing(12).padding(20).width(Length.percent(100)).alignItems(AlignItems.Stretch);

	return ScrollArea_("selftest-scroll", content);
}

// ---------------------------------------------------------------------------
// Screen 4: Repositories (Active + Recent + Discovered Hive Scanner)
// ---------------------------------------------------------------------------
private Widget buildReposScreen(ref GuiState st) @trusted {
	auto sp = &st;
	auto q = toLower(strip(st.repoSearch.value));

	DiscoveredRepo[] shown;
	foreach (ref r; st.mergedRepos) {
		if (st.repoTab == RepoFilterTab.active && !r.isActive) continue;
		if (st.repoTab == RepoFilterTab.recent && !r.lastMountedAt.length) continue;
		if (q.length && toLower(r.name).indexOf(q) < 0 && toLower(r.path).indexOf(q) < 0 && toLower(r.owner).indexOf(q) < 0)
			continue;
		shown ~= r;
	}

	Widget[] rows;
	if (!shown.length) {
		rows ~= Card([
			Label("No matching repositories", LabelStyle.headline),
			Label("Try clearing the search box, switching tabs, or mounting a repo folder directly above.", LabelStyle.secondary)
				.wrap(true).width(Length.percent(100)),
		]);
	} else {
		const limit = min(shown.length, cast(size_t) 60);
		foreach (i; 0 .. limit) {
			auto r = shown[i];
			auto iconG = resolveRepoIcon(r.iconSvgPath, r.vcs);
			string meta = vcsDisplayName(r.vcs);
			if (r.branch.length) meta ~= " · " ~ r.branch;
			if (r.owner.length) meta ~= " · " ~ r.owner;
			if (r.isWorktree) meta ~= " (worktree)";

			Widget[] btns = [
				StyledButton("Tree", ButtonVariant.secondary, makeOpenTreeClick(sp, r.path)),
			];
			if (r.isActive)
				btns ~= StyledButton("Stop", ButtonVariant.bordered, makeStopClick(sp, r.path, r.activeEndpoint));
			else
				btns ~= StyledButton("Mount IPC", ButtonVariant.accent, makeMountClick(sp, r.path, "none"));
			btns ~= StyledButton("Folder", ButtonVariant.plain, makeOpenFolderClick(r.path));

			rows ~= Card([
				HStack(
					VectorIcon(iconG, 36),
					VStack(
						HStack(
							Label(r.name, LabelStyle.headline).wrap(true).flexGrow(1),
							r.isActive ? PulsingLed(repoDriveEmerald, true, 7f) : Container().width(0).height(0),
							r.isActive ? Badge(r.activeBackend.length ? r.activeBackend : "live", BadgeVariant.accent)
								: (r.lastMountedAt.length ? Badge("recent", BadgeVariant.outline) : Container().width(0).height(0))
						).spacing(6).width(Length.percent(100)).alignItems(AlignItems.Center),
						Label(meta, LabelStyle.caption).wrap(true).width(Length.percent(100)),
						Label(r.path, LabelStyle.caption).wrap(true).width(Length.percent(100))
					).spacing(2).flexGrow(1).alignItems(AlignItems.Stretch)
				).spacing(10).width(Length.percent(100)).alignItems(AlignItems.Center),
				HStack(btns).spacing(6).flexWrap(FlexWrap.Wrap).width(Length.percent(100)).alignItems(AlignItems.Center)
			]);
		}
	}

	auto content = VStack(
		HStack(
			VectorIcon(&cardIconRepos, 34),
			VStack(
				Label("Repositories", LabelStyle.title2).margin(0),
				Label("Active daemons, recently mounted repos, and hive discovery under " ~ defaultCodeRoot(st.guiCfg.codeRootOverride), LabelStyle.secondary)
					.wrap(true).width(Length.percent(100))
			).spacing(2).flexGrow(1).alignItems(AlignItems.Stretch)
		).spacing(10).width(Length.percent(100)).alignItems(AlignItems.Center),
		Card([
			Label("Mount a repository path directly", LabelStyle.headline),
			HStack(
				boundTextField(st.mountPathDraft, "Z:\\code\\github.com\\owner\\repo").flexGrow(1),
				StyledButton("Mount (IPC)", ButtonVariant.accent, () @trusted {
					mountRepoDaemon(*sp, strip(sp.mountPathDraft.value), "none");
				}),
				StyledButton("Mount (Auto)", ButtonVariant.bordered, () @trusted {
					mountRepoDaemon(*sp, strip(sp.mountPathDraft.value), "auto");
				})
			).spacing(8).flexWrap(FlexWrap.Wrap).width(Length.percent(100)).alignItems(AlignItems.Center)
		]),
		HStack(
			StyledButton("All (" ~ to!string(st.mergedRepos.length) ~ ")",
				st.repoTab == RepoFilterTab.all ? ButtonVariant.accent : ButtonVariant.bordered,
				makeRepoTabClick(sp, RepoFilterTab.all)),
			StyledButton("Active (" ~ to!string(st.activeDaemons.length) ~ ")",
				st.repoTab == RepoFilterTab.active ? ButtonVariant.accent : ButtonVariant.bordered,
				makeRepoTabClick(sp, RepoFilterTab.active)),
			StyledButton("Recent (" ~ to!string(st.recentMounts.length) ~ ")",
				st.repoTab == RepoFilterTab.recent ? ButtonVariant.accent : ButtonVariant.bordered,
				makeRepoTabClick(sp, RepoFilterTab.recent)),
			SearchField(st.repoSearch, "Filter repos…").width(180),
			StyledButton("Rescan", ButtonVariant.plain, () @trusted {
				refreshRepos(*sp, true);
				sp.noticeText = "Rescanned " ~ to!string(sp.discoveredRepos.length) ~ " repos.";
				sp.tick = sp.tick.value + 1;
			})
		).spacing(8).flexWrap(FlexWrap.Wrap).width(Length.percent(100)).alignItems(AlignItems.Center),
		LongCol(rows, 8f)
	).spacing(12).padding(20).width(Length.percent(100)).alignItems(AlignItems.Stretch);

	return ScrollArea_("repos-scroll", content);
}

// ---------------------------------------------------------------------------
// Screen 5: Virtual Tree Explorer (Schema v2 live browser)
// ---------------------------------------------------------------------------
private Widget buildVirtualTreeScreen(ref GuiState st) @trusted {
	auto sp = &st;
	Widget[] entryRows;
	if (!st.treeRepoPath.length) {
		entryRows ~= Card([
			Label("No repository selected", LabelStyle.headline),
			Label("Pick an active or discovered repository from the Repositories page to browse its virtual tree.", LabelStyle.secondary)
				.wrap(true).width(Length.percent(100)),
			StyledButton("Open Repositories", ButtonVariant.accent, makeScreenClick(sp, Screen.repos))
		]);
	} else {
		if (st.treeVPath.length) {
			auto sl = st.treeVPath.lastIndexOf('/');
			auto parentV = sl < 0 ? "" : st.treeVPath[0 .. sl];
			entryRows ~= NavRow(lucideChevronLeft(), ".. (up)", false,
				makeOpenTreeClick(sp, st.treeRepoPath, parentV), "tree:up");
		}
		if (!st.treeEntries.length) {
			entryRows ~= Label("Empty directory.", LabelStyle.caption);
		} else {
			const limit = min(st.treeEntries.length, cast(size_t) 120);
			foreach (i; 0 .. limit) {
				auto en = st.treeEntries[i];
				auto ico = en.kind == LocalVNodeKind.dir ? lucideFolder() : lucideFileText();
				auto badgeStr = en.kind == LocalVNodeKind.file ? (to!string(en.size) ~ " B") : null;
				entryRows ~= NavRow(ico, en.name, st.treePreviewPath == (st.treeVPath.length ? st.treeVPath ~ "/" ~ en.name : en.name),
					makeTreeEntryClick(sp, en), null, null, badgeStr);
			}
		}
	}

	Widget previewCard;
	if (st.treePreviewPath.length) {
		previewCard = Card([
			HStack(
				Label(st.treePreviewPath, LabelStyle.headline).wrap(true).flexGrow(1),
				StyledButton("Copy Path", ButtonVariant.bordered, makeCopyClick(sp, st.treePreviewPath, "virtual path"))
			).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center),
			Separator(false),
			Label(st.treePreviewText.length ? st.treePreviewText : "(empty file)", LabelStyle.caption)
				.wrap(true).width(Length.percent(100)),
		]);
	} else {
		previewCard = Card([
			SectionHeader("File Preview"),
			Label("Click any file in the virtual tree (for example .repodrive/manifest.json or head/README.md) to preview its contents read-only without checking it out.", LabelStyle.secondary)
				.wrap(true).width(Length.percent(100)),
		]);
	}

	auto stacks = st.treeRepoPath.length ? detectProjectStacks(st.treeRepoPath) : null;
	string stacksText = "";
	foreach (i, s; stacks) {
		if (i > 0) stacksText ~= ", ";
		stacksText ~= s;
	}

	auto content = VStack(
		HStack(
			VectorIcon(&cardIconVirtualTree, 34),
			VStack(
				Label("Virtual Tree Explorer", LabelStyle.title2).margin(0),
				Label(st.treeRepoPath.length ? (baseName(st.treeRepoPath) ~ " — /" ~ st.treeVPath) : "Select a repository", LabelStyle.secondary)
					.wrap(true).width(Length.percent(100))
			).spacing(2).flexGrow(1).alignItems(AlignItems.Stretch)
		).spacing(10).width(Length.percent(100)).alignItems(AlignItems.Center),
		HStack(
			StyledButton("Root", ButtonVariant.bordered, makeOpenTreeClick(sp, st.treeRepoPath, "")),
			StyledButton("latest/", ButtonVariant.bordered, makeOpenTreeClick(sp, st.treeRepoPath, "latest")),
			StyledButton("head/", ButtonVariant.bordered, makeOpenTreeClick(sp, st.treeRepoPath, "head")),
			StyledButton("history/", ButtonVariant.bordered, makeOpenTreeClick(sp, st.treeRepoPath, "history/by-index")),
			StyledButton("branches/", ButtonVariant.bordered, makeOpenTreeClick(sp, st.treeRepoPath, "branches/local")),
			StyledButton(".repodrive/", ButtonVariant.bordered, makeOpenTreeClick(sp, st.treeRepoPath, ".repodrive")),
			Spacer(),
			stacksText.length ? Badge(stacksText, BadgeVariant.outline) : Container().width(0).height(0)
		).spacing(6).flexWrap(FlexWrap.Wrap).width(Length.percent(100)).alignItems(AlignItems.Center),
		Card([
			SectionHeader("Entries (" ~ st.treeStatusMsg ~ ")"),
			LongCol(entryRows, 2f)
		]),
		previewCard
	).spacing(12).padding(20).width(Length.percent(100)).alignItems(AlignItems.Stretch);

	return ScrollArea_("tree-scroll", content);
}

// ---------------------------------------------------------------------------
// Screen 6: Schema & Facets Editor (`schema.kdl`)
// ---------------------------------------------------------------------------
private Widget buildSchemaScreen(ref GuiState st) @trusted {
	auto sp = &st;
	Widget[] facetBtns;
	foreach (ref f; st.schema.facets) {
		facetBtns ~= StyledButton(
			(f.enabled ? "✓ " : "○ ") ~ f.name,
			f.enabled ? ButtonVariant.accent : ButtonVariant.bordered,
			makeToggleFacetClick(sp, f.name)
		);
	}

	auto content = VStack(
		HStack(
			VectorIcon(&cardIconSchema, 34),
			VStack(
				Label("Schema & Facets", LabelStyle.title2).margin(0),
				Label("Configure the v2 KDL virtual directory layout saved to schema.kdl.", LabelStyle.secondary)
					.wrap(true).width(Length.percent(100))
			).spacing(2).flexGrow(1).alignItems(AlignItems.Stretch)
		).spacing(10).width(Length.percent(100)).alignItems(AlignItems.Center),
		Card([
			SectionHeader("Path Patterns & History"),
			VStack(
				Label("Remote forge path pattern", LabelStyle.headline),
				boundTextField(st.schemaPathDraft, "{owner}/{repo}").width(Length.percent(100))
			).spacing(4).width(Length.percent(100)).alignItems(AlignItems.Stretch),
			VStack(
				Label("Local repository path pattern", LabelStyle.headline),
				boundTextField(st.schemaLocalDraft, "{repo}").width(Length.percent(100))
			).spacing(4).width(Length.percent(100)).alignItems(AlignItems.Stretch),
			HStack(
				Label("History commit limit", LabelStyle.headline).margin(0),
				boundTextField(st.schemaLimitDraft, "200").width(120)
			).spacing(12).width(Length.percent(100)).alignItems(AlignItems.Center),
			SwitchControl(st.schemaFlatten, "Flatten nested branch slashes (feat/ui -> feat__ui)"),
		]),
		Card([
			SectionHeader("Enabled Facets"),
			Label("Click any facet to toggle it on or off for local Git and remote forge mounts.", LabelStyle.secondary)
				.wrap(true).width(Length.percent(100)),
			HStack(facetBtns).spacing(8).flexWrap(FlexWrap.Wrap).width(Length.percent(100)).alignItems(AlignItems.Center),
		]),
		HStack(
			StyledButton("Save schema.kdl", ButtonVariant.accent, () @trusted {
				sp.schema.pathPattern = strip(sp.schemaPathDraft.value);
				sp.schema.localPathPattern = strip(sp.schemaLocalDraft.value);
				try {
					auto lim = to!int(strip(sp.schemaLimitDraft.value));
					if (lim > 0 && lim <= 10_000) sp.schema.historyLimit = lim;
				} catch (Exception) {}
				sp.schema.branchFlatten = sp.schemaFlatten.value;
				saveSchema(sp.schema);
				sp.noticeText = "Saved schema.kdl.";
				sp.tick = sp.tick.value + 1;
			}),
			StyledButton("Reset to Defaults", ButtonVariant.bordered, () @trusted {
				sp.schema = defaultSchema();
				syncDrafts(*sp);
				sp.noticeText = "Reset schema fields to v2 defaults (click Save to write).";
				sp.tick = sp.tick.value + 1;
			})
		).spacing(8).flexWrap(FlexWrap.Wrap).width(Length.percent(100)).alignItems(AlignItems.Center)
	).spacing(12).padding(20).width(Length.percent(100)).alignItems(AlignItems.Stretch);

	return ScrollArea_("schema-scroll", content);
}

// ---------------------------------------------------------------------------
// Screen 7: Forge Catalog (`catalog.kdl`)
// ---------------------------------------------------------------------------
private Widget buildForgeScreen(ref GuiState st) @trusted {
	auto sp = &st;
	Widget[] repoCards;
	if (!st.catalog.repos.length) {
		repoCards ~= Card([
			Label("No remote forge repositories registered yet.", LabelStyle.headline),
			Label("Add any owner/name repository above to expose its tree/, issues/, pull-requests/, discussions/, meta/, and docs/ facets.", LabelStyle.secondary)
				.wrap(true).width(Length.percent(100)),
		]);
	} else {
		foreach (ref r; st.catalog.repos) {
			repoCards ~= Card([
				HStack(
					VStack(
						Label(r.owner ~ "/" ~ r.name, LabelStyle.headline).wrap(true).width(Length.percent(100)),
						Label(r.host, LabelStyle.caption).wrap(true).width(Length.percent(100))
					).spacing(2).flexGrow(1).alignItems(AlignItems.Stretch),
					StyledButton("Issues", ButtonVariant.secondary, makeOpenIssuesClick(sp, r)),
					StyledButton("Remove", ButtonVariant.bordered, makeRemoveForgeClick(sp, r.host, r.owner, r.name))
				).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center)
			]);
		}
	}

	auto content = VStack(
		HStack(
			VectorIcon(&cardIconForge, 34),
			VStack(
				Label("Forge Catalog", LabelStyle.title2).margin(0),
				Label("Manage remote repositories tracked in catalog.kdl for forge facets and issues-browser.", LabelStyle.secondary)
					.wrap(true).width(Length.percent(100))
			).spacing(2).flexGrow(1).alignItems(AlignItems.Stretch)
		).spacing(10).width(Length.percent(100)).alignItems(AlignItems.Center),
		Card([
			SectionHeader("Register Remote Repository"),
			HStack(
				boundTextField(st.forgeAddDraft, "dev-centr/repo-drive").flexGrow(1),
				StyledButton("Add Repo", ButtonVariant.accent, () @trusted {
					RepoRef r;
					if (!resolveRepoArg(strip(sp.forgeAddDraft.value), sp.schema, r)) {
						sp.noticeText = "Enter owner/repo (for example dev-centr/repo-drive).";
					} else {
						sp.catalog.add(r);
						saveCatalog(sp.catalog);
						sp.forgeAddDraft = "";
						sp.noticeText = "Added " ~ r.host ~ "/" ~ r.owner ~ "/" ~ r.name ~ ".";
					}
					sp.tick = sp.tick.value + 1;
				})
			).spacing(8).flexWrap(FlexWrap.Wrap).width(Length.percent(100)).alignItems(AlignItems.Center)
		]),
		VStack(repoCards).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Stretch)
	).spacing(12).padding(20).width(Length.percent(100)).alignItems(AlignItems.Stretch);

	return ScrollArea_("forge-scroll", content);
}

// ---------------------------------------------------------------------------
// Screen 8: Settings (`SettingsShell` — Appearance, Mount & Daemon, Updates, What's new)
// ---------------------------------------------------------------------------
private Widget buildSettingsAppearanceTab(ref GuiState st, float availW) @trusted {
	initThemeSync(st);
	auto sp = &st;
	ThemeSelectorOptions sopts;
	sopts.showFullPaletteByDefault = false;
	sopts.accentLabel = "Accent Color";
	sopts.maxWidth = availW;
	return VStack(
		ThemeSelectorCard(st.themeSync, sopts, () @trusted { sp.tick = sp.tick.value + 1; }),
		RenderingSettingsCard(st.renderPolicy, (RenderPolicy next) @trusted {
			sp.renderPolicy = next;
			sp.tick = sp.tick.value + 1;
		}, &st.deepLink, "settings.rendering", availW)
	).spacing(12).width(Length.percent(100)).alignItems(AlignItems.Stretch);
}

private Widget buildSettingsMountTab(ref GuiState st) @trusted {
	auto sp = &st;
	return settingAnchor(st.deepLink, "settings.mount", Card([
		SectionHeader("Mount & Daemon Defaults"),
		Label("Default exposure backend for newly mounted repositories:", LabelStyle.secondary)
			.wrap(true).width(Length.percent(100)),
		HStack(
			StyledButton("IPC Only (none)", st.guiCfg.defaultExpose == "none" ? ButtonVariant.accent : ButtonVariant.bordered,
				makeDefaultExposeClick(sp, "none")),
			StyledButton("Windows ProjFS", st.guiCfg.defaultExpose == "projfs" ? ButtonVariant.accent : ButtonVariant.bordered,
				makeDefaultExposeClick(sp, "projfs")),
			StyledButton("Auto", st.guiCfg.defaultExpose == "auto" ? ButtonVariant.accent : ButtonVariant.bordered,
				makeDefaultExposeClick(sp, "auto"))
		).spacing(8).flexWrap(FlexWrap.Wrap).width(Length.percent(100)).alignItems(AlignItems.Center),
		VStack(
			Label("Default mount directory / drive", LabelStyle.headline),
			boundTextField(st.defaultMountDraft, "G:\\RepoDrive").width(Length.percent(100))
		).spacing(4).width(Length.percent(100)).alignItems(AlignItems.Stretch),
		VStack(
			Label("CODE_ROOT override (optional)", LabelStyle.headline),
			boundTextField(st.codeRootDraft, defaultCodeRoot()).width(Length.percent(100))
		).spacing(4).width(Length.percent(100)).alignItems(AlignItems.Stretch),
		SwitchControl(st.showWhatsNewOnUpdate, "Show What's new once after updates"),
		StyledButton("Save Mount Settings", ButtonVariant.accent, () @trusted {
			sp.guiCfg.defaultMountPoint = strip(sp.defaultMountDraft.value);
			sp.guiCfg.codeRootOverride = strip(sp.codeRootDraft.value);
			sp.guiCfg.showWhatsNewAfterUpdate = sp.showWhatsNewOnUpdate.value;
			saveGuiConfig(sp.guiCfg);
			refreshRepos(*sp, true);
			sp.noticeText = "Saved gui-config.kdl.";
			sp.tick = sp.tick.value + 1;
		})
	]));
}

private Widget buildSettingsUpdatesTab(ref GuiState st) @trusted {
	initEssentials(st);
	auto snap = st.essentials.snapshot();
	if (snap.autoCheckEnabled != st.updAutoCheck.value)
		st.essentials.setAutoCheck(st.updAutoCheck.value);
	if (snap.verboseLogging != st.updVerboseLogs.value)
		st.essentials.setVerboseLogging(st.updVerboseLogs.value);

	UpdatesDiagnosticsModel m;
	m.appName = snap.appName;
	m.currentVersion = snap.currentVersion;
	m.buildId = snap.buildId;
	m.installChannel = snap.installChannel;
	m.updatePolicy = snap.updatePolicy;
	m.updateStatus = snap.updateStatus;
	m.statusMessage = snap.statusMessage;
	m.latestVersion = snap.latestVersion;
	m.managedCommand = snap.managedCommand;
	m.releaseNotesUrl = snap.releaseNotesUrl;
	m.canApply = snap.canApply;
	m.busy = snap.busy;
	m.osVersion = snap.osVersion;
	m.toolkit = snap.toolkit;
	m.daemonStatus = to!string(st.activeDaemons.length) ~ " active repodrive-vfsd";
	m.configDir = snap.configDir;
	m.dataDir = snap.dataDir;
	m.executablePath = snap.executablePath;
	m.logFilePath = snap.logFilePath;
	m.logsDir = snap.logsDir;

	UpdatesDiagnosticsActions act;
	auto ess = st.essentials;
	auto sp = &st;
	act.onCheckForUpdates = () @trusted { ess.checkForUpdates(); sp.tick = sp.tick.value + 1; };
	act.onCopyDebugInfo = () @trusted { ess.copyDebugInfo(); sp.tick = sp.tick.value + 1; };
	act.onExportDebugDump = () @trusted { ess.exportDebugDumpFile(); sp.tick = sp.tick.value + 1; };
	act.onOpenLogFile = () @trusted { ess.openLogFile(); };
	act.onOpenLogsFolder = () @trusted { ess.openLogsFolder(); };
	act.onOpenReleaseNotes = () @trusted {
		try { browse(releasesUrl ~ "/latest"); } catch (Exception) {}
	};

	return UpdatesDiagnosticsSection(m, act, st.updAutoCheck, st.updVerboseLogs, &st.deepLink);
}

private void presentRepoDriveWhatsNewWindow(ref GuiState st) @trusted {
	st.pendingWhatsNew = false;
	if (!st.releases.length)
		st.releases = parseChangelogKdl(embeddedChangelogKdl);
	auto sp = &st;
	WhatsNewActions acts;
	acts.onOpenUrl = (string url) @safe {
		try { browse(url); } catch (Exception) {}
	};
	acts.onOpenSetting = (string target) @safe { jumpToSetting(*sp, target); };
	showWhatsNewWindow(st.hostHwnd, appName, repoDriveVersion, toWhatsNewReleases(st.releases), acts, st.isDark);
}

private Widget buildSettingsWhatsNewTab(ref GuiState st) @trusted {
	if (!st.releases.length)
		st.releases = parseChangelogKdl(embeddedChangelogKdl);
	auto sp = &st;
	WhatsNewActions acts;
	acts.onOpenUrl = (string url) @safe {
		try { browse(url); } catch (Exception) {}
	};
	acts.onOpenSetting = (string target) @safe { jumpToSetting(*sp, target); };
	Widget[] kids = [
		Card([
			SwitchControl(st.showWhatsNewOnUpdate, "Show What's new after updates")
		]),
		StyledButton("Open What's new window", ButtonVariant.bordered, () @trusted {
			presentRepoDriveWhatsNewWindow(*sp);
		}),
		WhatsNewCards(appName, toWhatsNewReleases(st.releases), acts),
	];
	return VStack(kids).spacing(12).width(Length.percent(100)).alignItems(AlignItems.Stretch);
}

private SettingsTab settingsTabFromId(string id) @safe pure nothrow {
	switch (id) {
	case "appearance": return SettingsTab.appearance;
	case "mount": return SettingsTab.mount;
	case "updates": return SettingsTab.updates;
	case "whatsNew": return SettingsTab.whatsNew;
	default: return SettingsTab.appearance;
	}
}

private string settingsIdFromTab(SettingsTab t) @safe pure nothrow {
	final switch (t) {
	case SettingsTab.appearance: return "appearance";
	case SettingsTab.mount: return "mount";
	case SettingsTab.updates: return "updates";
	case SettingsTab.whatsNew: return "whatsNew";
	}
}

private Widget buildSettingsScreen(ref GuiState st, float viewW, void delegate() @safe onThemeToggle) @trusted {
	static immutable SettingsCategorySpec[4] cats = [
		SettingsCategorySpec("appearance", "Appearance", "Themes, accents, and 2D/font rendering.", null, "Find appearance settings…"),
		SettingsCategorySpec("mount", "Mount & Daemon", "Exposure backend, mount directory, and CODE_ROOT.", null, "Filter mount settings…"),
		SettingsCategorySpec("updates", "Updates & Diagnostics", "Version, updates, debug info, and logs.", null, "Filter updates settings…"),
		SettingsCategorySpec("whatsNew", "What's new", "Release highlights for RepoDrive.", null, "Filter highlights…"),
	];
	st.settingsShell.activeCategoryId = settingsIdFromTab(st.settingsTab);
	const float bodyAvailW = max(320f, viewW - 236f - 64f);

	Widget body;
	final switch (st.settingsTab) {
	case SettingsTab.appearance: body = buildSettingsAppearanceTab(st, bodyAvailW); break;
	case SettingsTab.mount: body = buildSettingsMountTab(st); break;
	case SettingsTab.updates: body = buildSettingsUpdatesTab(st); break;
	case SettingsTab.whatsNew: body = buildSettingsWhatsNewTab(st); break;
	}

	auto sp = &st;
	SettingsChromeActions acts;
	acts.onBack = makeScreenClick(sp, Screen.home);
	acts.backLabel = "Back to Home";
	acts.onOpenUniConfig = () @trusted {
		try { browse(buildPath(configRoot(), "schema.kdl")); } catch (Exception) {}
	};
	acts.onToggleLightDark = onThemeToggle;
	acts.isDark = st.isDark;
	acts.title = "Settings";
	acts.appBadge = appName;

	return SettingsShell(cats[], st.settingsShell, body, acts, (string catId) @safe {
		if (catId.length)
			sp.settingsTab = settingsTabFromId(catId);
		sp.tick = sp.tick.value + 1;
	}, null, 236f, true, true);
}

// ---------------------------------------------------------------------------
// Root layout builder
// ---------------------------------------------------------------------------
private Widget buildRoot(ref GuiState st, float viewW, void delegate() @safe onThemeToggle) @trusted {
	beginKitBuild(viewW);
	auto topBar = buildTopBar(st);
	if (st.screen == Screen.settings) {
		return VStack(topBar, Separator(false), buildSettingsScreen(st, viewW, onThemeToggle))
			.width(Length.percent(100))
			.height(Length.percent(100))
			.alignItems(AlignItems.Stretch);
	}
	const float bodyW = max(320f, viewW - 212f - 40f);
	Widget body;
	final switch (st.screen) {
	case Screen.home: body = buildHomeScreen(st, bodyW); break;
	case Screen.guide: body = buildGuideScreen(st); break;
	case Screen.selfTest: body = buildSelfTestScreen(st); break;
	case Screen.repos: body = buildReposScreen(st); break;
	case Screen.virtualTree: body = buildVirtualTreeScreen(st); break;
	case Screen.schema: body = buildSchemaScreen(st); break;
	case Screen.forge: body = buildForgeScreen(st); break;
	case Screen.settings: body = Container(); break;
	}
	return VStack(
		topBar,
		Separator(false),
		HStack(buildSidebar(st), Separator(true), VStack(body).flexGrow(1).height(Length.percent(100)).alignItems(AlignItems.Stretch))
			.flexGrow(1)
			.width(Length.percent(100))
			.alignItems(AlignItems.Stretch)
	).width(Length.percent(100)).height(Length.percent(100)).alignItems(AlignItems.Stretch);
}

// ---------------------------------------------------------------------------
// Headless Self-Test (`--self-test`) & Visual Screenshot Dumper (`--dump-shots=`)
// ---------------------------------------------------------------------------
private void seedDemoState(ref GuiState st) @trusted {
	st.guiCfg = loadGuiConfig();
	st.schema = defaultSchema();
	st.releases = parseChangelogKdl(embeddedChangelogKdl);
	st.activeDaemons = [
		ActiveDaemonEntry(`Z:\code\github.com\dev-centr\repo-drive`, "repo-drive", `\\.\pipe\repodrive-vfs-demo1`, 1, "projfs", `G:\RepoDrive`, "2026-12-25T14:00:00Z"),
		ActiveDaemonEntry(`Z:\code\github.com\dev-centr\devhome`, "devhome", `\\.\pipe\repodrive-vfs-demo2`, 2, "ipc-only", "", "2026-12-25T13:55:00Z"),
	];
	st.discoveredRepos = [
		DiscoveredRepo("repo-drive", `Z:\code\github.com\dev-centr\repo-drive`, "github.com", "dev-centr", VcsKind.git, false, "main", "", ["D (dub)"], `Z:\code\github.com\dev-centr\repo-drive\assets\icons\repodrive-mark.svg`, true, `\\.\pipe\repodrive-vfs-demo1`, "projfs", `G:\RepoDrive`, "2026-12-25T14:00:00Z"),
		DiscoveredRepo("devhome", `Z:\code\github.com\dev-centr\devhome`, "github.com", "dev-centr", VcsKind.git, false, "main", "", ["D (dub)"], "", true, `\\.\pipe\repodrive-vfs-demo2`, "ipc-only", "", "2026-12-25T13:55:00Z"),
		DiscoveredRepo("jj-demo", `Z:\code\github.com\dev-centr\jj-demo`, "github.com", "dev-centr", VcsKind.jujutsu, false, "", "", null, "", false, "", "", "", "2026-12-24T10:00:00Z"),
	];
	st.mergedRepos = st.discoveredRepos.dup;
	st.selfTestItems = [
		SelfTestItem("binaries", "Companion Binaries", CheckSeverity.pass, "All 3 binaries present", "repodrive.exe, repodrive-vfsd.exe, repodrive-gui.exe"),
		SelfTestItem("os-backend", "OS Drive Mount Backend", CheckSeverity.warn, "IPC-only mode (no OS mount driver enabled)", "Run Enable-WindowsOptionalFeature -Online -FeatureName Client-ProjFS -NoRestart", "copy-projfs-cmd", "Copy ProjFS Command"),
	];
	st.treeRepoPath = `Z:\code\github.com\dev-centr\repo-drive`;
	st.treeEntries = [
		LocalVNode("latest", LocalVNodeKind.dir, 0),
		LocalVNode("head", LocalVNodeKind.dir, 0),
		LocalVNode("history", LocalVNodeKind.dir, 0),
		LocalVNode("branches", LocalVNodeKind.dir, 0),
		LocalVNode(".repodrive", LocalVNodeKind.dir, 0),
	];
	st.treeStatusMsg = "5 entries";
	st.catalog.add(RepoRef("github.com", "dev-centr", "repo-drive"));
	syncDrafts(st);
}

int runSelfTest() @trusted {
	version (Windows) {
		import repodrive_gui.win32_host : installGdiTextMeasure;
		installGdiTextMeasure();
	}

	GuiState st;
	seedDemoState(st);

	DuiApp app;
	auto sp = &st;
	auto ap = &app;
	initThemeSync(st, ap);
	app.init((ref UiBuilder ui) @trusted {
		return buildRoot(*sp, ap.dew.width > 0 ? ap.dew.width : 1280f, () @safe {
			sp.isDark = !sp.isDark;
			ap.theme.setMode(sp.isDark ? ThemeMode.dark : ThemeMode.light);
			sp.tick = sp.tick.value + 1;
		});
	}, null);

	int totalIssues = 0;
	if (!app.theme.current.chroma.enabled || app.theme.current.chroma.chroma != repoDriveEmerald) {
		stderr.writefln("[SELF-TEST launch-tint] FAILED: enabled=%s", app.theme.current.chroma.enabled);
		totalIssues++;
	} else {
		writefln("self-test %-26s ok (rgb=%d,%d,%d)", "launch-tint",
			app.theme.current.chroma.chroma.r,
			app.theme.current.chroma.chroma.g,
			app.theme.current.chroma.chroma.b);
	}

	struct ViewCase {
		string name;
		Screen scr;
		SettingsTab tab;
		bool dark;
		float w;
		float h;
	}
	ViewCase[] cases = [
		ViewCase("home-dark-1280", Screen.home, SettingsTab.appearance, true, 1280f, 820f),
		ViewCase("home-light-760", Screen.home, SettingsTab.appearance, false, 760f, 640f),
		ViewCase("guide-dark-1280", Screen.guide, SettingsTab.appearance, true, 1280f, 820f),
		ViewCase("guide-light-760", Screen.guide, SettingsTab.appearance, false, 760f, 640f),
		ViewCase("selftest-dark-1280", Screen.selfTest, SettingsTab.appearance, true, 1280f, 820f),
		ViewCase("selftest-760", Screen.selfTest, SettingsTab.appearance, true, 760f, 640f),
		ViewCase("repos-dark-1280", Screen.repos, SettingsTab.appearance, true, 1280f, 820f),
		ViewCase("repos-760", Screen.repos, SettingsTab.appearance, true, 760f, 640f),
		ViewCase("tree-dark-1280", Screen.virtualTree, SettingsTab.appearance, true, 1280f, 820f),
		ViewCase("tree-760", Screen.virtualTree, SettingsTab.appearance, true, 760f, 640f),
		ViewCase("schema-dark-1280", Screen.schema, SettingsTab.appearance, true, 1280f, 820f),
		ViewCase("forge-dark-1280", Screen.forge, SettingsTab.appearance, true, 1280f, 820f),
		ViewCase("settings-appear-dark", Screen.settings, SettingsTab.appearance, true, 1280f, 820f),
		ViewCase("settings-mount-760", Screen.settings, SettingsTab.mount, true, 760f, 640f),
		ViewCase("settings-updates-760", Screen.settings, SettingsTab.updates, true, 760f, 640f),
		ViewCase("settings-whatsnew-light", Screen.settings, SettingsTab.whatsNew, false, 1280f, 820f),
	];

	foreach (c; cases) {
		st.screen = c.scr;
		st.settingsTab = c.tab;
		st.isDark = c.dark;
		app.theme.setMode(c.dark ? ThemeMode.dark : ThemeMode.light);
		app.dew.syncFromFramebuffer(cast(uint) c.w, cast(uint) c.h, ScaleFactor(1, 1));
		app.requestRebuild();
		app.rebuild();
		fixIntrinsicSizes(app.dew.ui.store, app.dew.root);
		layoutTree(app.dew.ui.store, app.dew.root, app.dew.width, app.dew.height);
		app.frame(0);
		auto rep = auditLayout(app.dew.ui.store, app.dew.root, app.dew.list);
		int severe = 0;
		foreach (iss; rep) {
			if (iss.kind == LayoutIssueKind.textOverflowRight
				|| iss.kind == LayoutIssueKind.textOverflowBottom
				|| iss.kind == LayoutIssueKind.childOverflowParent
				|| iss.kind == LayoutIssueKind.zeroSizedVisible) {
				severe++;
				stderr.writefln("[SELF-TEST %s] %s (%s)", c.name, iss.detail, iss.kind);
			}
		}
		totalIssues += severe;
		writefln("self-test %-26s issues=%d (severe=%d)", c.name, rep.length, severe);
	}
	stdout.flush();
	return totalIssues == 0 ? 0 : 1;
}

int dumpVisualShots(string outDir) @trusted {
	version (Windows) {
		import dew.screenshot : encodeRgbaToPng;
		import repodrive_gui.win32_host : GdiBackend, installGdiTextMeasure;

		mkdirRecurse(outDir);
		installGdiTextMeasure();

		GuiState st;
		seedDemoState(st);

		auto backend = new GdiBackend();
		DuiApp app;
		auto sp = &st;
		auto ap = &app;
		initThemeSync(st, ap);
		app.init((ref UiBuilder ui) @trusted {
			return buildRoot(*sp, ap.dew.width > 0 ? ap.dew.width : 1280f, () @safe {
				sp.isDark = !sp.isDark;
				ap.theme.setMode(sp.isDark ? ThemeMode.dark : ThemeMode.light);
				sp.tick = sp.tick.value + 1;
			});
		}, backend);

		void snap(string name, Screen scr, SettingsTab tab, bool dark, float w, float h) {
			st.screen = scr;
			st.settingsTab = tab;
			st.isDark = dark;
			app.theme.setTokens(resolvePresetTokens(
				dark ? defaultDarkThemeId : defaultLightThemeId, dark, repoDriveEmeraldAccent(true)),
				dark ? ThemeMode.dark : ThemeMode.light, 0f);
			app.dew.syncFromFramebuffer(cast(uint) w, cast(uint) h, ScaleFactor(1, 1));
			backend.resize(cast(uint) w, cast(uint) h);
			app.requestRebuild();
			app.rebuild();
			fixIntrinsicSizes(app.dew.ui.store, app.dew.root);
			layoutTree(app.dew.ui.store, app.dew.root, w, h);
			backend.clearColor = app.theme.current.colors.windowBackground;
			app.frame(0);
			ubyte[] rgba;
			uint pw, ph;
			if (backend.captureRgba(rgba, pw, ph)) {
				auto p = buildPath(outDir, name);
				write(p, encodeRgbaToPng(rgba, pw, ph));
				writefln("shot: %s (%dx%d)", p, pw, ph);
			}
		}

		snap("repodrive_home_dark.png", Screen.home, SettingsTab.appearance, true, 1280f, 820f);
		snap("repodrive_home_light.png", Screen.home, SettingsTab.appearance, false, 1280f, 820f);
		snap("repodrive_guide_dark.png", Screen.guide, SettingsTab.appearance, true, 1280f, 820f);
		snap("repodrive_selftest_dark.png", Screen.selfTest, SettingsTab.appearance, true, 1280f, 820f);
		snap("repodrive_repos_dark.png", Screen.repos, SettingsTab.appearance, true, 1280f, 820f);
		snap("repodrive_settings_dark.png", Screen.settings, SettingsTab.updates, true, 1280f, 820f);
		stdout.flush();
		return 0;
	} else {
		return 1;
	}
}

int launchGui() @trusted {
	version (Windows) {
		version (RepoDriveWindowed) {
			import repodrive_gui.win32_host : systemPrefersDark, Win32HostWindow;

			GuiState st;
			st.guiCfg = loadGuiConfig();
			st.schema = loadSchema();
			st.catalog = loadCatalog();
			st.releases = parseChangelogKdl(embeddedChangelogKdl);
			syncDrafts(st);

			// Fresh install records current version silently; upgrade opens What's new once.
			if (!st.guiCfg.lastSeenChangelogVersion.length) {
				st.guiCfg.lastSeenChangelogVersion = repoDriveVersion;
				saveGuiConfig(st.guiCfg);
			} else if (st.guiCfg.showWhatsNewAfterUpdate && st.guiCfg.lastSeenChangelogVersion != repoDriveVersion) {
				st.pendingWhatsNew = true;
				st.guiCfg.lastSeenChangelogVersion = repoDriveVersion;
				saveGuiConfig(st.guiCfg);
			}

			st.isDark = systemPrefersDark();
			refreshRepos(st, true);

			DuiApp app;
			auto sp = &st;
			auto ap = &app;
			auto host = new Win32HostWindow(ap);
			st.onHostInvalidate = () @trusted { host.invalidate(); };
			st.onHostWakePacer = () @trusted { host.syncFramePacer(); };
			st.onPulseChanged = () @trusted { host.updatePulse(); };
			host.hasLivePulse = () @trusted {
				return sp.activeDaemons.length > 0 && (sp.screen == Screen.home || sp.screen == Screen.repos);
			};

			initThemeSync(st, ap, (bool dark) @trusted {
				sp.isDark = dark;
				host.syncThemeChrome();
				ap.requestRebuild();
			});

			app.init((ref UiBuilder ui) @trusted {
				auto root = buildRoot(*sp, ap.dew.width > 0 ? ap.dew.width : 1280f, () @safe {
					if (sp.themeSync !is null)
						sp.themeSync.toggleGlobalLightDark();
					else {
						sp.isDark = !sp.isDark;
						ap.theme.setMode(sp.isDark ? ThemeMode.dark : ThemeMode.light);
					}
					sp.tick = sp.tick.value + 1;
				});
				fixIntrinsicSizes(ap.dew.ui.store, root.id);
				return root;
			}, null);

			if (st.themeSync !is null) {
				bool initDark;
				auto initToks = st.themeSync.resolveCurrentTokens(initDark);
				st.isDark = initDark;
				ap.theme.setTokens(initToks, initDark ? ThemeMode.dark : ThemeMode.light, 0f);
				ap.dew.windowBackground = initToks.colors.windowBackground;
			}

			host.onKeyPre = (KeyEvent ev) @trusted {
				if (sp.screen == Screen.settings) {
					return handleSettingsHotkeys(ev, sp.settingsShell, (string fk) @safe {
						foreach (i, ref n; ap.dew.ui.store.nodes)
							if (n.focusKey == fk) {
								ap.dew.focus(NodeId(cast(uint) i), true);
								return;
							}
					}, () @safe {
						sp.screen = Screen.home;
						sp.tick = sp.tick.value + 1;
					});
				}
				return false;
			};
			host.onCustomMessage = (uint msg, size_t wp, ptrdiff_t lp) @trusted {
				return sp.themeSync !is null && sp.themeSync.handleWin32Message(msg, wp, lp);
			};
			host.onThemeAnimationState = (bool anim) @trusted {
				if (sp.themeSync !is null) sp.themeSync.updateAnimationState(anim);
			};
			host.onSystemTheme = (bool dark) @trusted {
				if (sp.themeSync !is null && sp.themeSync.store.global.mode == ThemeSyncMode.system)
					sp.themeSync.handleWin32Message(0x001A);
			};
			// Refresh active daemon list periodically while window is open.
			int tickCount = 0;
			host.onTick = () @trusted {
				tickCount++;
				if (tickCount % 6 == 0) { // every ~3s
					auto next = loadActiveDaemons(true);
					if (next.length != sp.activeDaemons.length) {
						sp.activeDaemons = next;
						sp.mergedRepos = mergeRepoViews(sp.activeDaemons, sp.recentMounts, sp.discoveredRepos);
						ap.requestRebuild();
						host.invalidate();
						host.updatePulse();
					}
				}
			};

			if (!host.create(appName, 1280, 820))
				return 1;
			if (sp.themeSync !is null)
				sp.themeSync.attachWindow(cast(void*) host.hwnd);
			host.show();
			st.hostHwnd = cast(void*) host.hwnd;
			if (st.pendingWhatsNew)
				presentRepoDriveWhatsNewWindow(st);
			import core.runtime : Runtime;
			signalAppReadyFromArgs(Runtime.args);
			return host.run();
		} else {
			stderr.writeln("This build does not include the native desktop GUI. Rebuild with `-c gui`.");
			return 1;
		}
	} else {
		stderr.writeln("This build does not include the native desktop GUI.");
		return 1;
	}
}
