/// Full-color RepoDrive feature icons, VCS fallback icons, dynamic project SVG loader,
/// and smooth pulsing LED indicator for active repositories.
module repodrive_gui.icons;

import dew;
import dew.svg : parseSvgIcon;
import dui.anim : AnimationRegistry;
import dui.theme : ThemeTokens;
import dui.theme_paint : hintCustomPaint;
import repodrive.repo_scanner : VcsKind;
import std.algorithm : min;
import std.file : exists, getSize, readText;
import std.math : PI, sin;

private ColorRgba withAlpha(ColorRgba c, ubyte a) @safe @nogc pure nothrow {
	return ColorRgba(c.r, c.g, c.b, a);
}

// ---------------------------------------------------------------------------
// App Mark (mirrors assets/icons/repodrive-mark.svg)
// ---------------------------------------------------------------------------
static immutable IconGlyph appIconRepoDrive = IconGlyph("repodrive-app", 128f, [
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x12, 0x18, 0x21, 255), [
		IconPrim.rect(1f, 1f, 126f, 126f, 28f),
	]),
	IconLayer(IconColorSlot.custom, false, 2f, true, ColorRgba(0x24, 0x32, 0x44, 255), [
		IconPrim.rect(1f, 1f, 126f, 126f, 28f),
	]),
	// Folder tab (emerald)
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x10, 0xB9, 0x81, 255), [
		IconPrim.moveTo(29f, 28f),
		IconPrim.lineTo(48f, 28f),
		IconPrim.lineTo(59f, 40f),
		IconPrim.lineTo(98f, 40f),
		IconPrim.quadTo(107f, 40f, 107f, 49f),
		IconPrim.lineTo(107f, 60f),
		IconPrim.lineTo(21f, 60f),
		IconPrim.lineTo(21f, 37f),
		IconPrim.quadTo(21f, 28f, 29f, 28f),
		IconPrim.close(),
	]),
	// Folder body (steel silver)
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0xCB, 0xD5, 0xE1, 255), [
		IconPrim.rect(21f, 48f, 86f, 52f, 9f),
	]),
	// Branch fork lines (deep teal/emerald)
	IconLayer(IconColorSlot.custom, false, 7f, true, ColorRgba(0x0F, 0x76, 0x6E, 255), [
		IconPrim.line(50f, 99f, 50f, 67f),
		IconPrim.moveTo(50f, 84f),
		IconPrim.cubicTo(62f, 84f, 78f, 82f, 78f, 67f),
	]),
	// Branch nodes
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x0F, 0x76, 0x6E, 255), [
		IconPrim.circle(50f, 63f, 8f),
		IconPrim.circle(78f, 63f, 8f),
	]),
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0xEC, 0xFD, 0xF5, 255), [
		IconPrim.circle(50f, 63f, 3.2f),
		IconPrim.circle(78f, 63f, 3.2f),
	]),
]);

// ---------------------------------------------------------------------------
// Home Feature Card Icons (128x128 full-color rounded tiles)
// ---------------------------------------------------------------------------

/// Card 1: Developer Guide (emerald/teal open book with branch node)
static immutable IconGlyph cardIconGuide = IconGlyph("card-guide", 128f, [
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x0D, 0x22, 0x1E, 255), [
		IconPrim.rect(0f, 0f, 128f, 128f, 28f),
	]),
	IconLayer(IconColorSlot.custom, false, 2.5f, true, ColorRgba(0x10, 0xB9, 0x81, 255), [
		IconPrim.rect(1.5f, 1.5f, 125f, 125f, 27f),
	]),
	// Book pages
	IconLayer(IconColorSlot.custom, false, 7f, true, ColorRgba(0x6E, 0xE7, 0xB7, 255), [
		IconPrim.moveTo(64f, 40f),
		IconPrim.cubicTo(52f, 32f, 34f, 32f, 24f, 36f),
		IconPrim.lineTo(24f, 92f),
		IconPrim.cubicTo(34f, 88f, 52f, 88f, 64f, 96f),
		IconPrim.cubicTo(76f, 88f, 94f, 88f, 104f, 92f),
		IconPrim.lineTo(104f, 36f),
		IconPrim.cubicTo(94f, 32f, 76f, 32f, 64f, 40f),
		IconPrim.line(64f, 40f, 64f, 96f),
	]),
	// Text lines
	IconLayer(IconColorSlot.custom, false, 5f, true, ColorRgba(0x34, 0xD3, 0x99, 255), [
		IconPrim.line(35f, 52f, 53f, 52f),
		IconPrim.line(35f, 65f, 50f, 65f),
		IconPrim.line(75f, 52f, 93f, 52f),
		IconPrim.line(75f, 65f, 90f, 65f),
	]),
	// Spark dot
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x38, 0xBD, 0xF8, 255), [
		IconPrim.circle(64f, 26f, 6f),
	]),
]);

/// Card 2: Self-Test (diagnostic shield + checkmark)
static immutable IconGlyph cardIconSelfTest = IconGlyph("card-selftest", 128f, [
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x13, 0x20, 0x1A, 255), [
		IconPrim.rect(0f, 0f, 128f, 128f, 28f),
	]),
	IconLayer(IconColorSlot.custom, false, 2f, true, ColorRgba(0x28, 0x4A, 0x39, 255), [
		IconPrim.rect(1f, 1f, 126f, 126f, 27f),
	]),
	IconLayer(IconColorSlot.custom, false, 7.5f, true, ColorRgba(0x34, 0xD3, 0x99, 255), [
		IconPrim.moveTo(64f, 22f),
		IconPrim.lineTo(100f, 36f),
		IconPrim.lineTo(100f, 64f),
		IconPrim.cubicTo(100f, 84f, 84f, 98f, 64f, 106f),
		IconPrim.cubicTo(44f, 98f, 28f, 84f, 28f, 64f),
		IconPrim.lineTo(28f, 36f),
		IconPrim.close(),
	]),
	IconLayer(IconColorSlot.custom, false, 9f, true, ColorRgba(0xA7, 0xF3, 0xD0, 255), [
		IconPrim.moveTo(46f, 64f),
		IconPrim.lineTo(59f, 77f),
		IconPrim.lineTo(84f, 50f),
	]),
]);

/// Card 3: Repositories (stacked drive folders)
static immutable IconGlyph cardIconRepos = IconGlyph("card-repos", 128f, [
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x10, 0x1D, 0x2C, 255), [
		IconPrim.rect(0f, 0f, 128f, 128f, 28f),
	]),
	IconLayer(IconColorSlot.custom, false, 2f, true, ColorRgba(0x24, 0x3D, 0x5B, 255), [
		IconPrim.rect(1f, 1f, 126f, 126f, 27f),
	]),
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x02, 0x84, 0xC7, 255), [
		IconPrim.rect(24f, 34f, 34f, 16f, 5f),
		IconPrim.rect(24f, 44f, 80f, 50f, 9f),
	]),
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x38, 0xBD, 0xF8, 255), [
		IconPrim.rect(34f, 58f, 32f, 8f, 4f),
		IconPrim.rect(34f, 72f, 52f, 8f, 4f),
	]),
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x10, 0xB9, 0x81, 255), [
		IconPrim.circle(90f, 80f, 7f),
	]),
]);

/// Card 4: Virtual Tree (branching folder hierarchy)
static immutable IconGlyph cardIconVirtualTree = IconGlyph("card-tree", 128f, [
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x17, 0x1A, 0x2B, 255), [
		IconPrim.rect(0f, 0f, 128f, 128f, 28f),
	]),
	IconLayer(IconColorSlot.custom, false, 2f, true, ColorRgba(0x33, 0x39, 0x5E, 255), [
		IconPrim.rect(1f, 1f, 126f, 126f, 27f),
	]),
	IconLayer(IconColorSlot.custom, false, 7.5f, true, ColorRgba(0x81, 0x8C, 0xF8, 255), [
		IconPrim.line(38f, 34f, 38f, 92f),
		IconPrim.line(38f, 62f, 68f, 62f),
		IconPrim.line(38f, 90f, 68f, 90f),
	]),
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x10, 0xB9, 0x81, 255), [
		IconPrim.rect(24f, 24f, 28f, 22f, 6f),
	]),
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x38, 0xBD, 0xF8, 255), [
		IconPrim.rect(66f, 51f, 38f, 22f, 6f),
	]),
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0xC0, 0x84, 0xFC, 255), [
		IconPrim.rect(66f, 79f, 38f, 22f, 6f),
	]),
]);

/// Card 5: Schema & Facets (KDL facet sliders)
static immutable IconGlyph cardIconSchema = IconGlyph("card-schema", 128f, [
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x1C, 0x17, 0x29, 255), [
		IconPrim.rect(0f, 0f, 128f, 128f, 28f),
	]),
	IconLayer(IconColorSlot.custom, false, 2f, true, ColorRgba(0x3F, 0x33, 0x5C, 255), [
		IconPrim.rect(1f, 1f, 126f, 126f, 27f),
	]),
	IconLayer(IconColorSlot.custom, false, 7f, true, ColorRgba(0x94, 0xA3, 0xB8, 255), [
		IconPrim.line(26f, 38f, 102f, 38f),
		IconPrim.line(26f, 64f, 102f, 64f),
		IconPrim.line(26f, 90f, 102f, 90f),
	]),
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0xA7, 0x8B, 0xFA, 255), [
		IconPrim.circle(48f, 38f, 10f),
	]),
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x10, 0xB9, 0x81, 255), [
		IconPrim.circle(80f, 64f, 10f),
	]),
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x38, 0xBD, 0xF8, 255), [
		IconPrim.circle(58f, 90f, 10f),
	]),
]);

/// Card 6: Forge Catalog (amber/sky remote globe)
static immutable IconGlyph cardIconForge = IconGlyph("card-forge", 128f, [
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x21, 0x1A, 0x12, 255), [
		IconPrim.rect(0f, 0f, 128f, 128f, 28f),
	]),
	IconLayer(IconColorSlot.custom, false, 2f, true, ColorRgba(0x4E, 0x3D, 0x26, 255), [
		IconPrim.rect(1f, 1f, 126f, 126f, 27f),
	]),
	IconLayer(IconColorSlot.custom, false, 7f, true, ColorRgba(0xFB, 0xBF, 0x24, 255), [
		IconPrim.circle(64f, 64f, 36f),
		IconPrim.line(28f, 64f, 100f, 64f),
		IconPrim.line(64f, 28f, 64f, 100f),
	]),
	IconLayer(IconColorSlot.custom, false, 5.5f, true, ColorRgba(0xFD, 0xE6, 0x8A, 255), [
		IconPrim.moveTo(64f, 28f),
		IconPrim.cubicTo(46f, 44f, 46f, 84f, 64f, 100f),
		IconPrim.moveTo(64f, 28f),
		IconPrim.cubicTo(82f, 44f, 82f, 84f, 64f, 100f),
	]),
]);

// ---------------------------------------------------------------------------
// VCS-specific fallback icons (shown when a repo has no project SVG icon)
// ---------------------------------------------------------------------------

static immutable IconGlyph vcsIconGit = IconGlyph("vcs-git", 64f, [
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x28, 0x18, 0x14, 255), [
		IconPrim.rect(1f, 1f, 62f, 62f, 14f),
	]),
	IconLayer(IconColorSlot.custom, false, 1.5f, true, ColorRgba(0xF0, 0x50, 0x32, 255), [
		IconPrim.rect(1f, 1f, 62f, 62f, 14f),
	]),
	IconLayer(IconColorSlot.custom, false, 4f, true, ColorRgba(0xF0, 0x50, 0x32, 255), [
		IconPrim.line(24f, 48f, 24f, 18f),
		IconPrim.moveTo(24f, 36f),
		IconPrim.cubicTo(32f, 36f, 40f, 32f, 40f, 22f),
	]),
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0xFB, 0x92, 0x3C, 255), [
		IconPrim.circle(24f, 18f, 5f),
		IconPrim.circle(40f, 22f, 5f),
		IconPrim.circle(24f, 46f, 5f),
	]),
]);

static immutable IconGlyph vcsIconJujutsu = IconGlyph("vcs-jj", 64f, [
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x18, 0x18, 0x2E, 255), [
		IconPrim.rect(1f, 1f, 62f, 62f, 14f),
	]),
	IconLayer(IconColorSlot.custom, false, 1.5f, true, ColorRgba(0x81, 0x8C, 0xF8, 255), [
		IconPrim.rect(1f, 1f, 62f, 62f, 14f),
	]),
	IconLayer(IconColorSlot.custom, false, 5f, true, ColorRgba(0xA5, 0xB4, 0xFC, 255), [
		IconPrim.moveTo(24f, 16f),
		IconPrim.lineTo(24f, 40f),
		IconPrim.quadTo(24f, 48f, 16f, 48f),
		IconPrim.moveTo(42f, 16f),
		IconPrim.lineTo(42f, 40f),
		IconPrim.quadTo(42f, 48f, 34f, 48f),
	]),
]);

static immutable IconGlyph vcsIconMercurial = IconGlyph("vcs-hg", 64f, [
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x10, 0x22, 0x29, 255), [
		IconPrim.rect(1f, 1f, 62f, 62f, 14f),
	]),
	IconLayer(IconColorSlot.custom, false, 1.5f, true, ColorRgba(0x22, 0xD3, 0xEE, 255), [
		IconPrim.rect(1f, 1f, 62f, 62f, 14f),
	]),
	IconLayer(IconColorSlot.custom, false, 4f, true, ColorRgba(0x67, 0xE8, 0xF9, 255), [
		IconPrim.circle(32f, 28f, 12f),
		IconPrim.line(32f, 40f, 32f, 52f),
		IconPrim.line(23f, 47f, 41f, 47f),
	]),
]);

static immutable IconGlyph vcsIconSubversion = IconGlyph("vcs-svn", 64f, [
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x17, 0x1E, 0x2B, 255), [
		IconPrim.rect(1f, 1f, 62f, 62f, 14f),
	]),
	IconLayer(IconColorSlot.custom, false, 1.5f, true, ColorRgba(0x60, 0xA5, 0xFA, 255), [
		IconPrim.rect(1f, 1f, 62f, 62f, 14f),
	]),
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x93, 0xC5, 0xFD, 255), [
		IconPrim.rect(16f, 16f, 32f, 8f, 3f),
		IconPrim.rect(16f, 28f, 32f, 8f, 3f),
		IconPrim.rect(16f, 40f, 32f, 8f, 3f),
	]),
]);

static immutable IconGlyph vcsIconFossil = IconGlyph("vcs-fossil", 64f, [
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x26, 0x1E, 0x12, 255), [
		IconPrim.rect(1f, 1f, 62f, 62f, 14f),
	]),
	IconLayer(IconColorSlot.custom, false, 1.5f, true, ColorRgba(0xF5, 0x9E, 0x0B, 255), [
		IconPrim.rect(1f, 1f, 62f, 62f, 14f),
	]),
	IconLayer(IconColorSlot.custom, false, 4f, true, ColorRgba(0xFC, 0xD3, 0x4D, 255), [
		IconPrim.circle(32f, 32f, 16f),
		IconPrim.circle(32f, 32f, 8f),
		IconPrim.circle(32f, 32f, 2.5f),
	]),
]);

static immutable IconGlyph vcsIconPijul = IconGlyph("vcs-pijul", 64f, [
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x10, 0x24, 0x20, 255), [
		IconPrim.rect(1f, 1f, 62f, 62f, 14f),
	]),
	IconLayer(IconColorSlot.custom, false, 1.5f, true, ColorRgba(0x2D, 0xD4, 0xBF, 255), [
		IconPrim.rect(1f, 1f, 62f, 62f, 14f),
	]),
	IconLayer(IconColorSlot.custom, false, 4f, true, ColorRgba(0x5E, 0xEA, 0xD4, 255), [
		IconPrim.moveTo(16f, 44f),
		IconPrim.lineTo(32f, 18f),
		IconPrim.lineTo(48f, 44f),
		IconPrim.close(),
	]),
]);

static immutable IconGlyph vcsIconFolder = IconGlyph("vcs-folder", 64f, [
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x1E, 0x24, 0x30, 255), [
		IconPrim.rect(1f, 1f, 62f, 62f, 14f),
	]),
	IconLayer(IconColorSlot.custom, false, 1.5f, true, ColorRgba(0x64, 0x74, 0x8B, 255), [
		IconPrim.rect(1f, 1f, 62f, 62f, 14f),
	]),
	IconLayer(IconColorSlot.custom, true, 0f, true, ColorRgba(0x94, 0xA3, 0xB8, 255), [
		IconPrim.rect(14f, 20f, 16f, 8f, 3f),
		IconPrim.rect(14f, 25f, 36f, 23f, 5f),
	]),
]);

const(IconGlyph)* vcsIconGlyph(VcsKind vcs) @trusted pure nothrow {
	final switch (vcs) {
	case VcsKind.git: return &vcsIconGit;
	case VcsKind.jujutsu: return &vcsIconJujutsu;
	case VcsKind.mercurial: return &vcsIconMercurial;
	case VcsKind.subversion: return &vcsIconSubversion;
	case VcsKind.fossil: return &vcsIconFossil;
	case VcsKind.pijul: return &vcsIconPijul;
	case VcsKind.none: return &vcsIconFolder;
	}
}

// ---------------------------------------------------------------------------
// Dynamic project SVG icon cache (falls back cleanly to VCS icon)
// ---------------------------------------------------------------------------
private __gshared IconGlyph*[string] gSvgIconCache;

// Sidebar nav icons reused from the DevHome / DevCentr chrome set (fg + accent tint).
static immutable IconGlyph navIconHome = IconGlyph("nav-home", 24f, [
	IconLayer(IconColorSlot.fg, false, 1.8f, true, ColorRgba.init, [
		IconPrim.moveTo(3.5f, 11.2f),
		IconPrim.lineTo(12f, 4f),
		IconPrim.lineTo(20.5f, 11.2f),
		IconPrim.moveTo(6f, 9.5f),
		IconPrim.lineTo(6f, 20f),
		IconPrim.lineTo(18f, 20f),
		IconPrim.lineTo(18f, 9.5f),
	]),
	IconLayer(IconColorSlot.accent, false, 1.7f, true, ColorRgba.init, [
		IconPrim.moveTo(10f, 20f),
		IconPrim.lineTo(10f, 14.2f),
		IconPrim.lineTo(14f, 14.2f),
		IconPrim.lineTo(14f, 20f),
	]),
]);

static immutable IconGlyph navIconGuide = IconGlyph("nav-guide", 24f, [
	IconLayer(IconColorSlot.fg, false, 1.75f, true, ColorRgba.init, [
		IconPrim.moveTo(5f, 5f),
		IconPrim.lineTo(11.2f, 5f),
		IconPrim.lineTo(12f, 6.4f),
		IconPrim.lineTo(12.8f, 5f),
		IconPrim.lineTo(19f, 5f),
		IconPrim.lineTo(19f, 19f),
		IconPrim.lineTo(12.8f, 19f),
		IconPrim.lineTo(12f, 17.6f),
		IconPrim.lineTo(11.2f, 19f),
		IconPrim.lineTo(5f, 19f),
		IconPrim.close(),
	]),
	IconLayer(IconColorSlot.accent, false, 1.6f, true, ColorRgba.init, [
		IconPrim.line(12f, 6.4f, 12f, 17.6f),
	]),
]);

static immutable IconGlyph navIconSelfTest = IconGlyph("nav-selftest", 24f, [
	IconLayer(IconColorSlot.fg, false, 1.75f, true, ColorRgba.init, [
		IconPrim.rect(3.5f, 4.5f, 17f, 15f, 2f),
		IconPrim.line(3.5f, 9f, 20.5f, 9f),
	]),
	IconLayer(IconColorSlot.accent, false, 1.75f, true, ColorRgba.init, [
		IconPrim.moveTo(9f, 12.5f),
		IconPrim.lineTo(6.8f, 14.5f),
		IconPrim.lineTo(9f, 16.5f),
		IconPrim.moveTo(15f, 12.5f),
		IconPrim.lineTo(17.2f, 14.5f),
		IconPrim.lineTo(15f, 16.5f),
		IconPrim.line(13f, 12f, 11f, 17f),
	]),
]);

static immutable IconGlyph navIconRepos = IconGlyph("nav-repos", 24f, [
	IconLayer(IconColorSlot.fg, false, 1.75f, true, ColorRgba.init, [
		IconPrim.moveTo(3f, 6.5f),
		IconPrim.lineTo(9.2f, 6.5f),
		IconPrim.lineTo(11.2f, 8.8f),
		IconPrim.lineTo(20.5f, 8.8f),
		IconPrim.lineTo(20.5f, 19f),
		IconPrim.lineTo(3f, 19f),
		IconPrim.close(),
	]),
	IconLayer(IconColorSlot.accent, false, 1.6f, true, ColorRgba.init, [
		IconPrim.line(7f, 13.8f, 17f, 13.8f),
	]),
]);

static immutable IconGlyph navIconTree = IconGlyph("nav-tree", 24f, [
	IconLayer(IconColorSlot.fg, false, 1.75f, true, ColorRgba.init, [
		IconPrim.moveTo(12f, 4f),
		IconPrim.lineTo(20f, 8.5f),
		IconPrim.lineTo(12f, 13f),
		IconPrim.lineTo(4f, 8.5f),
		IconPrim.close(),
	]),
	IconLayer(IconColorSlot.accent, false, 1.75f, true, ColorRgba.init, [
		IconPrim.moveTo(4f, 13.5f),
		IconPrim.lineTo(12f, 18f),
		IconPrim.lineTo(20f, 13.5f),
	]),
]);

static immutable IconGlyph navIconSchema = IconGlyph("nav-schema", 24f, [
	IconLayer(IconColorSlot.fg, false, 1.75f, true, ColorRgba.init, [
		IconPrim.line(5f, 19f, 14f, 10f),
		IconPrim.moveTo(13.5f, 6.5f),
		IconPrim.lineTo(17.5f, 10.5f),
		IconPrim.lineTo(19.5f, 8.5f),
		IconPrim.lineTo(15.5f, 4.5f),
		IconPrim.close(),
	]),
	IconLayer(IconColorSlot.accent, false, 1.7f, true, ColorRgba.init, [
		IconPrim.line(16.5f, 13.5f, 19.5f, 19f),
	]),
]);

static immutable IconGlyph navIconForge = IconGlyph("nav-forge", 24f, [
	IconLayer(IconColorSlot.fg, false, 1.75f, true, ColorRgba.init, [
		IconPrim.circle(12f, 12f, 8.2f),
		IconPrim.line(3.8f, 12f, 20.2f, 12f),
	]),
	IconLayer(IconColorSlot.accent, false, 1.6f, true, ColorRgba.init, [
		IconPrim.moveTo(12f, 3.8f),
		IconPrim.cubicTo(9.2f, 6.6f, 9.2f, 17.4f, 12f, 20.2f),
		IconPrim.moveTo(12f, 3.8f),
		IconPrim.cubicTo(14.8f, 6.6f, 14.8f, 17.4f, 12f, 20.2f),
	]),
]);

static immutable IconGlyph navIconSettings = IconGlyph("nav-settings", 24f, [
	IconLayer(IconColorSlot.fg, false, 1.75f, true, ColorRgba.init, [
		IconPrim.circle(12f, 12f, 2.9f),
		IconPrim.moveTo(10.6f, 2.5f),
		IconPrim.lineTo(13.4f, 2.5f),
		IconPrim.lineTo(13.9f, 4.9f),
		IconPrim.lineTo(15.7f, 5.6f),
		IconPrim.lineTo(17.7f, 4.3f),
		IconPrim.lineTo(19.7f, 6.3f),
		IconPrim.lineTo(18.4f, 8.3f),
		IconPrim.lineTo(19.1f, 10.1f),
		IconPrim.lineTo(21.5f, 10.6f),
		IconPrim.lineTo(21.5f, 13.4f),
		IconPrim.lineTo(19.1f, 13.9f),
		IconPrim.lineTo(18.4f, 15.7f),
		IconPrim.lineTo(19.7f, 17.7f),
		IconPrim.lineTo(17.7f, 19.7f),
		IconPrim.lineTo(15.7f, 18.4f),
		IconPrim.lineTo(13.9f, 19.1f),
		IconPrim.lineTo(13.4f, 21.5f),
		IconPrim.lineTo(10.6f, 21.5f),
		IconPrim.lineTo(10.1f, 19.1f),
		IconPrim.lineTo(8.3f, 18.4f),
		IconPrim.lineTo(6.3f, 19.7f),
		IconPrim.lineTo(4.3f, 17.7f),
		IconPrim.lineTo(5.6f, 15.7f),
		IconPrim.lineTo(4.9f, 13.9f),
		IconPrim.lineTo(2.5f, 13.4f),
		IconPrim.lineTo(2.5f, 10.6f),
		IconPrim.lineTo(4.9f, 10.1f),
		IconPrim.lineTo(5.6f, 8.3f),
		IconPrim.lineTo(4.3f, 6.3f),
		IconPrim.lineTo(6.3f, 4.3f),
		IconPrim.lineTo(8.3f, 5.6f),
		IconPrim.lineTo(10.1f, 4.9f),
		IconPrim.close(),
	]),
]);

const(IconGlyph)* resolveRepoIcon(string iconSvgPath, VcsKind vcs) @trusted {
	if (!iconSvgPath.length)
		return vcsIconGlyph(vcs);
	import std.path : baseName;
	import std.string : toLower;
	if (baseName(iconSvgPath).toLower == "repodrive-mark.svg")
		return &appIconRepoDrive;
	if (auto cached = iconSvgPath in gSvgIconCache)
		return *cached !is null ? *cached : vcsIconGlyph(vcs);
	try {
		if (!exists(iconSvgPath) || getSize(iconSvgPath) > 131_072) {
			gSvgIconCache[iconSvgPath] = null;
			return vcsIconGlyph(vcs);
		}
		auto xml = readText(iconSvgPath);
		auto parsed = parseSvgIcon(xml, "repo-svg", IconColorSlot.accent);
		if (!parsed.layers.length) {
			gSvgIconCache[iconSvgPath] = null;
			return vcsIconGlyph(vcs);
		}
		auto heapGlyph = new IconGlyph(parsed.name, parsed.viewBox, parsed.layers);
		gSvgIconCache[iconSvgPath] = heapGlyph;
		return heapGlyph;
	} catch (Exception) {
		gSvgIconCache[iconSvgPath] = null;
		return vcsIconGlyph(vcs);
	}
}

// ---------------------------------------------------------------------------
// Smoothly pulsing LED indicator for active repos
// ---------------------------------------------------------------------------
Widget PulsingLed(ColorRgba color, bool active, float diameter = 8f) @safe {
	const box = diameter + 10f; // room for breathing outer glow ring
	auto g = Container().width(box).height(box);
	return hintCustomPaint(g, (ref DisplayList list, const ref ThemeTokens tokens,
		float x, float y, float w, float h) @safe {
		const cx = x + w * 0.5f;
		const cy = y + h * 0.5f;
		const r = diameter * 0.5f;
		if (active) {
			const phase = AnimationRegistry.shimmerPhase(1600f);
			const pulse = 0.5f + 0.5f * cast(float) sin(cast(double) phase * 2.0 * PI);
			// Outer breathing halo
			list.fillCircle(cx, cy, r + 1.5f + 3.2f * pulse, withAlpha(color, cast(ubyte)(28 + 82 * pulse)));
			// Inner crisp halo
			list.fillCircle(cx, cy, r + 1.0f, withAlpha(color, cast(ubyte)(70 + 60 * pulse)));
			// Core LED lens
			list.fillCircle(cx, cy, r, color);
			// Specular highlight
			list.fillCircle(cx - r * 0.30f, cy - r * 0.30f, r * 0.32f, ColorRgba(255, 255, 255, 190));
		} else {
			list.fillCircle(cx, cy, r, withAlpha(tokens.colors.tertiaryLabel, 80));
			list.strokeCircle(cx, cy, r, 1f, tokens.colors.controlBorder);
		}
	});
}
