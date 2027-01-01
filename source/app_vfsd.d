/// Standalone RepoDrive Virtual FS Daemon (`repodrive-vfsd`).
/// Auto-closes when all `--watch-pid` / subscribed client PIDs exit unless `--persistent`.
module app_vfsd;

import core.stdc.string : memcpy;
import std.conv : to;
import std.getopt;
import std.stdio : stderr, writeln;
import std.string : fromStringz, strip;
import repodrive.vfs_daemon;
import repodrive.vtree;
import repodrive.local_git;
import repodrive.schema : loadSchema, defaultSchema, MountSchema;
import tgc.gcobj;
import dui.cli_launch : CliLaunchSpec;
import dui.window.cli_launch_window : runServiceWithLaunchWindow;

__gshared LocalGitMount gProjMount;

extern (C) {
	export int rd_getattr(const(char)* path, long* size, int* isDir) {
		try {
			if (gProjMount is null) return -1;
			auto p = fromStringz(path).idup;
			if (gProjMount.isDirPath(p)) {
				*isDir = 1;
				*size = 0;
				return 0;
			}
			ubyte[] data;
			if (gProjMount.readFile(p, data)) {
				*isDir = 0;
				*size = cast(long) data.length;
				return 0;
			}
			return -2;
		} catch (Exception) {
			return -1;
		}
	}

	export int rd_readdir(const(char)* path, void* buf, int function(void*, const(char)*, int isDir) filler) {
		try {
			if (gProjMount is null) return -1;
			auto p = fromStringz(path).idup;
			foreach (n; gProjMount.readdir(p)) {
				auto namez = (n.name ~ "\0").dup;
				if (filler(buf, namez.ptr, n.kind == LocalVNodeKind.dir ? 1 : 0) != 0)
					break;
			}
			return 0;
		} catch (Exception) {
			return -1;
		}
	}

	export int rd_read(const(char)* path, char* buf, ulong size, long offset) {
		try {
			if (gProjMount is null) return -1;
			auto p = fromStringz(path).idup;
			ubyte[] data;
			if (!gProjMount.readFile(p, data)) return -2;
			if (offset >= cast(long) data.length) return 0;
			auto avail = data.length - cast(size_t) offset;
			auto n = avail < size ? avail : cast(size_t) size;
			memcpy(buf, data.ptr + cast(size_t) offset, n);
			return cast(int) n;
		} catch (Exception) {
			return -1;
		}
	}
}

int main(string[] args) {
	CliLaunchSpec spec;
	spec.toolName = "RepoDrive VFS";
	spec.designatedGuiTitle = "RepoDrive";
	return runServiceWithLaunchWindow(spec, () => runVfsDaemon(args));
}

int runVfsDaemon(string[] args) {
	VfsDaemonOptions opts;
	bool showVersion;
	string[] watchPidStrs;

	getopt(args,
		"repo", &opts.repos,
		"mount", &opts.mountPoint,
		"expose", &opts.expose,
		"watch-pid", &watchPidStrs,
		"grace-ms", &opts.graceMs,
		"persistent", &opts.persistent,
		"endpoint", &opts.endpoint,
		"version|V", &showVersion,
	);

	if (showVersion) {
		writeln(strip(import("VERSION")));
		return 0;
	}

	foreach (ps; watchPidStrs) {
		try opts.watchPids ~= to!uint(ps); catch (Exception) {}
	}
	if (!opts.repos.length) {
		opts.repos ~= ".";
	}

	auto server = new VfsDaemonServer(opts);
	if (server.mounts.length)
		gProjMount = server.mounts[0];

	server.run();
	return 0;
}
