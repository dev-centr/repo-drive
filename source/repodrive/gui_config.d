/// GUI preferences (`gui-config.kdl`) and structured in-app changelog parser (`assets/changelog.kdl`).
module repodrive.gui_config;

import std.conv : to;
import std.file : exists, readText, write;
import std.path : buildPath;
import std.string : replace;
import kdl;
import repodrive.paths : configRoot, ensureDirs;

struct GuiConfig {
	string lastSeenChangelogVersion;
	bool showWhatsNewAfterUpdate = true;
	string defaultExpose = "none"; /// none | projfs | auto
	string defaultMountPoint;
	string codeRootOverride;
	float leftSidebarWidth = 220f;
}

struct WhatsNewItem {
	string icon;
	string title;
	string body;
	string settingTarget;
	string actionLabel;
}

struct WhatsNewRelease {
	string versionText;
	string summary;
	string fullNotesHost = "GitHub";
	string fullNotesUrl;
	WhatsNewItem[] items;
}

string guiConfigPath(string root = null) @trusted {
	return buildPath(configRoot(root), "gui-config.kdl");
}

private string escapeKdl(string s) @safe pure {
	return s.replace(`\`, `\\`).replace(`"`, `\"`).replace("\r", "").replace("\n", " ");
}

GuiConfig loadGuiConfig(string root = null) @trusted {
	GuiConfig cfg;
	auto p = guiConfigPath(root);
	if (!exists(p))
		return cfg;
	try {
		auto doc = parseKdl(readText(p));
		foreach (node; doc.nodes) {
			if (node.name != "gui-config") continue;
			foreach (ch; node.children) {
				if (!ch.arguments.length) continue;
				switch (ch.name) {
				case "last-seen-changelog-version": cfg.lastSeenChangelogVersion = ch.arguments[0].asString; break;
				case "show-whats-new-after-update": cfg.showWhatsNewAfterUpdate = ch.arguments[0].asBool; break;
				case "default-expose": cfg.defaultExpose = ch.arguments[0].asString; break;
				case "default-mount-point": cfg.defaultMountPoint = ch.arguments[0].asString; break;
				case "code-root-override": cfg.codeRootOverride = ch.arguments[0].asString; break;
				case "left-sidebar-width":
					try cfg.leftSidebarWidth = cast(float) ch.arguments[0].asInt; catch (Exception) {}
					break;
				default: break;
				}
			}
		}
	} catch (Exception) {}
	return cfg;
}

void saveGuiConfig(const ref GuiConfig cfg, string root = null) @trusted {
	ensureDirs(root);
	string s = "// RepoDrive desktop GUI settings\n";
	s ~= "gui-config {\n";
	if (cfg.lastSeenChangelogVersion.length)
		s ~= "    last-seen-changelog-version \"" ~ escapeKdl(cfg.lastSeenChangelogVersion) ~ "\"\n";
	s ~= "    show-whats-new-after-update " ~ (cfg.showWhatsNewAfterUpdate ? "#true" : "#false") ~ "\n";
	s ~= "    default-expose \"" ~ escapeKdl(cfg.defaultExpose) ~ "\"\n";
	if (cfg.defaultMountPoint.length)
		s ~= "    default-mount-point \"" ~ escapeKdl(cfg.defaultMountPoint) ~ "\"\n";
	if (cfg.codeRootOverride.length)
		s ~= "    code-root-override \"" ~ escapeKdl(cfg.codeRootOverride) ~ "\"\n";
	s ~= "    left-sidebar-width " ~ to!string(cast(int) cfg.leftSidebarWidth) ~ "\n";
	s ~= "}\n";
	write(guiConfigPath(root), s);
}

WhatsNewRelease[] parseChangelogKdl(string kdlText) @trusted {
	WhatsNewRelease[] outList;
	if (!kdlText.length) return outList;
	try {
		auto doc = parseKdl(kdlText);
		foreach (node; doc.nodes) {
			if (node.name != "release") continue;
			WhatsNewRelease rel;
			if (node.arguments.length)
				rel.versionText = node.arguments[0].asString;
			foreach (ch; node.children) {
				if (ch.name == "summary" && ch.arguments.length)
					rel.summary = ch.arguments[0].asString;
				else if (ch.name == "full-notes-host" && ch.arguments.length)
					rel.fullNotesHost = ch.arguments[0].asString;
				else if (ch.name == "full-notes-url" && ch.arguments.length)
					rel.fullNotesUrl = ch.arguments[0].asString;
				else if (ch.name == "item") {
					WhatsNewItem it;
					foreach (gc; ch.children) {
						if (!gc.arguments.length) continue;
						switch (gc.name) {
						case "icon": it.icon = gc.arguments[0].asString; break;
						case "title": it.title = gc.arguments[0].asString; break;
						case "body": it.body = gc.arguments[0].asString; break;
						case "setting-target": it.settingTarget = gc.arguments[0].asString; break;
						case "action-label": it.actionLabel = gc.arguments[0].asString; break;
						default: break;
						}
					}
					if (it.title.length)
						rel.items ~= it;
				}
			}
			if (rel.versionText.length)
				outList ~= rel;
		}
	} catch (Exception) {}
	return outList;
}

unittest {
	import std.file : mkdirRecurse, rmdirRecurse, tempDir;
	import std.uuid : randomUUID;

	auto tmp = buildPath(tempDir(), "repodrive-guicfg-test-" ~ randomUUID().toString());
	mkdirRecurse(tmp);
	static void tryRm(string p) @trusted { try rmdirRecurse(p); catch (Exception) {} }
	scope (exit) tryRm(tmp);

	GuiConfig cfg;
	cfg.lastSeenChangelogVersion = "0.3.0";
	cfg.showWhatsNewAfterUpdate = false;
	cfg.defaultExpose = "projfs";
	cfg.defaultMountPoint = `G:\MyRepos`;
	cfg.codeRootOverride = `Z:\code`;
	cfg.leftSidebarWidth = 240f;
	saveGuiConfig(cfg, tmp);

	auto loaded = loadGuiConfig(tmp);
	assert(loaded.lastSeenChangelogVersion == "0.3.0");
	assert(!loaded.showWhatsNewAfterUpdate);
	assert(loaded.defaultExpose == "projfs");
	assert(loaded.defaultMountPoint == `G:\MyRepos`);
	assert(loaded.codeRootOverride == `Z:\code`);
	assert(loaded.leftSidebarWidth == 240f);

	auto rels = parseChangelogKdl(`
release "0.3.0" {
    summary "Added native GUI."
    full-notes-host "GitHub"
    full-notes-url "https://github.com/dev-centr/repo-drive/releases/tag/v0.3.0"
    item {
        icon "book"
        title "Developer Guide"
        body "Step-by-step tutorial."
        setting-target "settings.mount"
        action-label "Open this setting"
    }
}
`);
	assert(rels.length == 1);
	assert(rels[0].versionText == "0.3.0");
	assert(rels[0].items.length == 1);
	assert(rels[0].items[0].settingTarget == "settings.mount");
}
