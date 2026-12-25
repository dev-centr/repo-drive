/// Pure D runtime-dynamic Windows ProjFS virtualization backend.
/// Loads `ProjectedFSLib.dll` via `LoadLibraryW`/`GetProcAddress` with zero
/// link-time dependency on `ProjectedFSLib.lib` and zero ImportC/MSVC issues.
module repodrive.projfs_win;

version (Windows):

import core.stdc.string : memcpy, memset;
import core.sync.mutex : Mutex;
import core.sys.windows.windows;
import repodrive.local_git : LocalGitMount, LocalVNodeKind;
import std.utf : toUTF16z;

private:

alias PRJ_NAMESPACE_VIRTUALIZATION_CONTEXT = void*;
alias PRJ_DIR_ENTRY_BUFFER_HANDLE = void*;

struct PRJ_PLACEHOLDER_VERSION_INFO {
	UINT Flags;
	UINT VersionInfoID;
	UINT ProviderID;
	ubyte[128] ContentID;
}

struct PRJ_CALLBACK_DATA {
	UINT Flags;
	UINT CommandId;
	GUID FileId;
	GUID DataStreamId;
	PCWSTR FilePathName;
	PRJ_PLACEHOLDER_VERSION_INFO* VersionInfo;
	UINT TriggeringProcessId;
	PCWSTR TriggeringProcessImageFileName;
	void* InstanceContext;
}

struct PRJ_FILE_BASIC_INFO {
	BOOLEAN IsDirectory;
	long FileSize;
	LARGE_INTEGER CreationTime;
	LARGE_INTEGER LastAccessTime;
	LARGE_INTEGER LastWriteTime;
	LARGE_INTEGER ChangeTime;
	UINT FileAttributes;
}

struct PRJ_EA_INFORMATION {
	UINT EaBufferSize;
	UINT OffsetToFirstEa;
}

struct PRJ_SECURITY_INFORMATION {
	UINT SecurityBufferSize;
	UINT OffsetToSecurityDescriptor;
}

struct PRJ_STREAMS_INFORMATION {
	UINT StreamsInfoBufferSize;
	UINT OffsetToFirstStreamInfo;
}

struct PRJ_PLACEHOLDER_INFO {
	PRJ_FILE_BASIC_INFO FileBasicInfo;
	PRJ_EA_INFORMATION EaInformation;
	PRJ_SECURITY_INFORMATION SecurityInformation;
	PRJ_STREAMS_INFORMATION StreamsInformation;
	PRJ_PLACEHOLDER_VERSION_INFO VersionInfo;
	ubyte[1] VariableData;
}

extern (Windows) nothrow {
	alias PFN_StartDirEnum = HRESULT function(const(PRJ_CALLBACK_DATA)*, const(GUID)*);
	alias PFN_EndDirEnum = HRESULT function(const(PRJ_CALLBACK_DATA)*, const(GUID)*);
	alias PFN_GetDirEnum = HRESULT function(const(PRJ_CALLBACK_DATA)*, const(GUID)*, PCWSTR, PRJ_DIR_ENTRY_BUFFER_HANDLE);
	alias PFN_GetPlaceholderInfo = HRESULT function(const(PRJ_CALLBACK_DATA)*);
	alias PFN_GetFileData = HRESULT function(const(PRJ_CALLBACK_DATA)*, ulong, UINT);
	alias PFN_QueryFileName = HRESULT function(const(PRJ_CALLBACK_DATA)*);
	alias PFN_Notification = HRESULT function(const(PRJ_CALLBACK_DATA)*, BOOLEAN, UINT, PCWSTR, void*);
	alias PFN_CancelCommand = void function(const(PRJ_CALLBACK_DATA)*);

	alias FnPrjMarkDirectoryAsPlaceholder = HRESULT function(PCWSTR, PCWSTR, const(PRJ_PLACEHOLDER_VERSION_INFO)*, const(GUID)*);
	alias FnPrjStartVirtualizing = HRESULT function(PCWSTR, const(PRJ_CALLBACKS)*, const(void)*, const(void)*, PRJ_NAMESPACE_VIRTUALIZATION_CONTEXT*);
	alias FnPrjStopVirtualizing = void function(PRJ_NAMESPACE_VIRTUALIZATION_CONTEXT);
	alias FnPrjFillDirEntryBuffer = HRESULT function(PCWSTR, PRJ_FILE_BASIC_INFO*, PRJ_DIR_ENTRY_BUFFER_HANDLE);
	alias FnPrjWritePlaceholderInfo = HRESULT function(PRJ_NAMESPACE_VIRTUALIZATION_CONTEXT, PCWSTR, const(PRJ_PLACEHOLDER_INFO)*, UINT);
	alias FnPrjAllocateAlignedBuffer = void* function(PRJ_NAMESPACE_VIRTUALIZATION_CONTEXT, size_t);
	alias FnPrjFreeAlignedBuffer = void function(void*);
	alias FnPrjWriteFileData = HRESULT function(PRJ_NAMESPACE_VIRTUALIZATION_CONTEXT, const(GUID)*, void*, ulong, UINT);
	alias FnPrjFileNameMatch = BOOLEAN function(PCWSTR, PCWSTR);
}

struct PRJ_CALLBACKS {
	PFN_StartDirEnum StartDirectoryEnumerationCallback;
	PFN_EndDirEnum EndDirectoryEnumerationCallback;
	PFN_GetDirEnum GetDirectoryEnumerationCallback;
	PFN_GetPlaceholderInfo GetPlaceholderInfoCallback;
	PFN_GetFileData GetFileDataCallback;
	PFN_QueryFileName QueryFileNameCallback;
	PFN_Notification NotificationCallback;
	PFN_CancelCommand CancelCommandCallback;
}

__gshared HMODULE gDll;
__gshared FnPrjMarkDirectoryAsPlaceholder pMarkDir;
__gshared FnPrjStartVirtualizing pStart;
__gshared FnPrjStopVirtualizing pStop;
__gshared FnPrjFillDirEntryBuffer pFill;
__gshared FnPrjWritePlaceholderInfo pWritePh;
__gshared FnPrjAllocateAlignedBuffer pAlloc;
__gshared FnPrjFreeAlignedBuffer pFree;
__gshared FnPrjWriteFileData pWriteData;
__gshared FnPrjFileNameMatch pMatch;
__gshared PRJ_NAMESPACE_VIRTUALIZATION_CONTEXT gCtx;
__gshared LocalGitMount gMount;
__gshared bool[GUID] gEnumDone;
__gshared Mutex gEnumMu;

static bool loadProjFs() @trusted nothrow {
	if (gDll !is null) return true;
	auto h = LoadLibraryW("ProjectedFSLib.dll"w.ptr);
	if (h is null) return false;
	pMarkDir = cast(FnPrjMarkDirectoryAsPlaceholder) GetProcAddress(h, "PrjMarkDirectoryAsPlaceholder");
	pStart = cast(FnPrjStartVirtualizing) GetProcAddress(h, "PrjStartVirtualizing");
	pStop = cast(FnPrjStopVirtualizing) GetProcAddress(h, "PrjStopVirtualizing");
	pFill = cast(FnPrjFillDirEntryBuffer) GetProcAddress(h, "PrjFillDirEntryBuffer");
	pWritePh = cast(FnPrjWritePlaceholderInfo) GetProcAddress(h, "PrjWritePlaceholderInfo");
	pAlloc = cast(FnPrjAllocateAlignedBuffer) GetProcAddress(h, "PrjAllocateAlignedBuffer");
	pFree = cast(FnPrjFreeAlignedBuffer) GetProcAddress(h, "PrjFreeAlignedBuffer");
	pWriteData = cast(FnPrjWriteFileData) GetProcAddress(h, "PrjWriteFileData");
	pMatch = cast(FnPrjFileNameMatch) GetProcAddress(h, "PrjFileNameMatch");
	if (!pMarkDir || !pStart || !pStop || !pFill || !pWritePh || !pAlloc || !pFree || !pWriteData) {
		FreeLibrary(h);
		return false;
	}
	gDll = h;
	return true;
}

static string wideToUtf8Norm(PCWSTR w) @trusted nothrow {
	if (w is null || w[0] == 0) return "";
	try {
		import std.conv : to;
		import std.string : replace;
		size_t n = 0;
		while (w[n] != 0) n++;
		return to!string(w[0 .. n]).replace("\\", "/");
	} catch (Throwable) {
		return "";
	}
}

extern (Windows) nothrow {
	HRESULT cbStartEnum(const(PRJ_CALLBACK_DATA)* cd, const(GUID)* id) {
		try {
			if (gEnumMu is null) gEnumMu = new Mutex();
			synchronized (gEnumMu) gEnumDone[*id] = false;
		} catch (Throwable) {}
		return S_OK;
	}

	HRESULT cbEndEnum(const(PRJ_CALLBACK_DATA)* cd, const(GUID)* id) {
		try {
			if (gEnumMu !is null)
				synchronized (gEnumMu) gEnumDone.remove(*id);
		} catch (Throwable) {}
		return S_OK;
	}

	HRESULT cbGetEnum(const(PRJ_CALLBACK_DATA)* cd, const(GUID)* id,
		PCWSTR search, PRJ_DIR_ENTRY_BUFFER_HANDLE buf) {
		try {
			if (gMount is null) return E_FAIL;
			bool restart = (cd.Flags & 0x01) != 0;
			if (gEnumMu !is null) {
				synchronized (gEnumMu) {
					if (auto done = (*id) in gEnumDone) {
						if (*done && !restart) return S_OK;
						*done = true;
					}
				}
			}
			auto dirPath = wideToUtf8Norm(cd.FilePathName);
			foreach (entry; gMount.readdir(dirPath)) {
				auto wn = entry.name.toUTF16z;
				if (pMatch !is null && search !is null && search[0] != 0 && !pMatch(wn, search))
					continue;
				PRJ_FILE_BASIC_INFO info;
				info.IsDirectory = entry.kind == LocalVNodeKind.dir ? TRUE : FALSE;
				info.FileSize = entry.kind == LocalVNodeKind.dir ? 0 : cast(long) entry.size;
				info.FileAttributes = entry.kind == LocalVNodeKind.dir
					? FILE_ATTRIBUTE_DIRECTORY
					: FILE_ATTRIBUTE_READONLY;
				auto hr = pFill(wn, &info, buf);
				if (FAILED(hr)) break;
			}
			return S_OK;
		} catch (Throwable) {
			return E_FAIL;
		}
	}

	HRESULT cbGetPlaceholder(const(PRJ_CALLBACK_DATA)* cd) {
		try {
			if (gMount is null) return E_FAIL;
			auto p = wideToUtf8Norm(cd.FilePathName);
			PRJ_PLACEHOLDER_INFO ph;
			if (gMount.isDirPath(p)) {
				ph.FileBasicInfo.IsDirectory = TRUE;
				ph.FileBasicInfo.FileAttributes = FILE_ATTRIBUTE_DIRECTORY;
			} else {
				ubyte[] data;
				if (!gMount.readFile(p, data))
					return cast(HRESULT) 0x80070002; // ERROR_FILE_NOT_FOUND
				ph.FileBasicInfo.IsDirectory = FALSE;
				ph.FileBasicInfo.FileSize = cast(long) data.length;
				ph.FileBasicInfo.FileAttributes = FILE_ATTRIBUTE_READONLY;
			}
			return pWritePh(gCtx, cd.FilePathName, &ph, cast(UINT) PRJ_PLACEHOLDER_INFO.sizeof);
		} catch (Throwable) {
			return E_FAIL;
		}
	}

	HRESULT cbGetFileData(const(PRJ_CALLBACK_DATA)* cd, ulong byteOffset, UINT length) {
		try {
			if (gMount is null) return E_FAIL;
			auto p = wideToUtf8Norm(cd.FilePathName);
			ubyte[] data;
			if (!gMount.readFile(p, data))
				return cast(HRESULT) 0x80070002;
			if (byteOffset >= data.length)
				return S_OK;
			auto avail = data.length - cast(size_t) byteOffset;
			auto n = avail < length ? avail : cast(size_t) length;
			auto aligned = pAlloc(gCtx, n);
			if (aligned is null) return E_OUTOFMEMORY;
			scope (exit) pFree(aligned);
			memcpy(aligned, data.ptr + cast(size_t) byteOffset, n);
			return pWriteData(gCtx, &cd.DataStreamId, aligned, byteOffset, cast(UINT) n);
		} catch (Throwable) {
			return E_FAIL;
		}
	}
}

public:

bool projFsAvailable() @trusted nothrow {
	return loadProjFs();
}

int projFsStart(LocalGitMount mount, string mountDir) @trusted {
	if (!loadProjFs()) return 2;
	if (gCtx !is null) return 0;
	gMount = mount;
	if (gEnumMu is null) gEnumMu = new Mutex();
	auto wdir = mountDir.toUTF16z;
	CreateDirectoryW(wdir, null);
	GUID inst = GUID(0x9E4B3A11, 0x7C22, 0x4E8D, [0x81, 0x55, 0x2A, 0x90, 0xD3, 0x6F, 0x12, 0x01]);
	pMarkDir(wdir, null, null, &inst);
	PRJ_CALLBACKS cbs;
	cbs.StartDirectoryEnumerationCallback = &cbStartEnum;
	cbs.EndDirectoryEnumerationCallback = &cbEndEnum;
	cbs.GetDirectoryEnumerationCallback = &cbGetEnum;
	cbs.GetPlaceholderInfoCallback = &cbGetPlaceholder;
	cbs.GetFileDataCallback = &cbGetFileData;
	auto hr = pStart(wdir, &cbs, null, null, &gCtx);
	return SUCCEEDED(hr) ? 0 : cast(int) hr;
}

void projFsStop() @trusted nothrow {
	if (gCtx !is null && pStop !is null) {
		pStop(gCtx);
		gCtx = null;
	}
}
