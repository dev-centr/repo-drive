/// Entrypoint for `repodrive-gui` (native desktop GUI + headless `--self-test`).
module app_gui;

import tgc.gcobj;
import std.algorithm : startsWith;
import std.stdio : stdout, stderr, writefln;
import repodrive_gui.console_attach : attachParentConsoleIfAny;
import repodrive_gui.gui : dumpVisualShots, launchGui, runSelfTest;
import repodrive_gui.versioninfo : appName, repoDriveVersion;

int main(string[] args) {
	attachParentConsoleIfAny();
	scope (exit) {
		() @trusted nothrow {
			try { stdout.flush(); } catch (Exception) {}
			try { stderr.flush(); } catch (Exception) {}
		}();
	}

	foreach (a; args[1 .. $]) {
		if (a == "--version" || a == "-V") {
			writefln("%s %s", appName, repoDriveVersion);
			return 0;
		}
		if (a == "--self-test")
			return runSelfTest();
		if (a.startsWith("--dump-shots="))
			return dumpVisualShots(a["--dump-shots=".length .. $]);
	}
	return launchGui();
}
