/// Single-source version and product metadata for RepoDrive GUI.
module repodrive_gui.versioninfo;

import std.string : strip;

enum string appId = "repodrive";
enum string appName = "RepoDrive";
enum string repoDriveVersion = strip(import("VERSION"));
enum string repoSlug = "dev-centr/repo-drive";
enum string wingetId = "DevCentr.RepoDrive";
enum string issuesUrl = "https://github.com/dev-centr/repo-drive/issues";
enum string docsUrl = "https://docs.devcentr.org/repo-drive/";
enum string releasesUrl = "https://github.com/dev-centr/repo-drive/releases";
