/*
 * NppBplistPlugin — macOS (Nextpad++) port of the "Notepad++ bplist plugin"
 * by azerg (https://github.com/azerg/NppBplistPlugin, BSD 3-Clause).
 *
 * Open a BINARY property list (bplist) and the plugin shows it as editable
 * XML; saving converts it back to binary. XML plists are deliberately left
 * alone (parity with the Windows plugin). Conversion uses the OS-native
 * NSPropertyListSerialization (the Windows build vendors libplist).
 *
 * ── Platform mapping (why this port is structured differently) ───────────
 *
 * The Windows plugin works entirely inside the Scintilla buffer:
 *   load:  NPPN_BUFFERACTIVATED  — buffer holds the raw binary bytes
 *                                  (Windows loads files binary-faithfully),
 *                                  detect "bplist00", convert in-buffer.
 *   save:  NPPN_FILEBEFORESAVE   — swap buffer XML→binary so the host
 *                                  writes binary, then NPPN_FILESAVED swaps
 *                                  the XML view back in.
 *
 * This host does not fire NPPN_FILEBEFORESAVE, and its loader decodes
 * non-UTF-8 files through a legacy-encoding fallback that re-encodes
 * bytes ≥ 0x80 — the buffer does NOT hold the original binary bytes.
 * Both are worked around without host changes:
 *
 *   load:  NPPN_FILEOPENED + NPPN_BUFFERACTIVATED — the ASCII "bplist00"
 *          prefix survives the loader's re-encoding, so the buffer prefix
 *          is still a reliable (and cheap) detector. The actual conversion
 *          input is read from DISK (NPPM_GETFULLPATHFROMBUFFERID), which
 *          has the true bytes. The XML replaces the buffer content; the
 *          undo buffer is emptied so the user can never undo back to
 *          mangled binary.
 *   save:  nothing happens before the save. The host writes the XML text
 *          (a throwaway — possibly lossy in the host's detected legacy
 *          encoding, which does not matter). On NPPN_FILESAVED the plugin
 *          reads the buffer text (Scintilla stores documents as UTF-8
 *          internally, so this is clean regardless of the host's encoding
 *          tag), converts XML→binary, overwrites the file on disk, and
 *          restores the file's modification date so the host's 1 Hz
 *          external-change poll never sees the rewrite. Net effect equals
 *          Windows, with a nicer UX: no binary flash in the editor and no
 *          undo pollution on save.
 *
 *   Invalid XML on save: Windows parity — the last-good binary goes back
 *   to disk, the last-good XML goes back into the buffer (the broken edits
 *   are discarded), and the user is told.
 *
 *   A bplist that NSPropertyListSerialization cannot parse is tracked as
 *   corrupted so that a later save RESTORES the original bytes to disk
 *   instead of letting the host's text write destroy the file (on Windows
 *   the buffer holds the raw bytes so a save is harmless; here it is not).
 *
 * ── Documented limitations (see README) ──────────────────────────────────
 *   - "Save a Copy As" copies and crash-recovery backups contain the XML
 *     form (data preserved, format converted on the next real save).
 *   - Keyed archives (CF$UID) round-trip semantically (NSKeyedUnarchiver
 *     reads the result) but not byte-identically.
 *
 * License: BSD 3-Clause (same as the original).
 */

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"
#import <Cocoa/Cocoa.h>
#include <cstring>
#include <string>
#include <vector>
#include <unordered_map>
#include <sys/stat.h>
#include <fcntl.h>

#ifndef BPLIST_PORT_VERSION_STR
#define BPLIST_PORT_VERSION_STR "0.0.0"
#endif

// ── Plugin state ────────────────────────────────────────────────────────

static const char *PLUGIN_NAME = "Notepad++ bplist plugin";
static const int NB_FUNC = 3;
static FuncItem funcItem[NB_FUNC];
static NppData nppData;

static const char BPLIST_HEADER[8] = { 'b', 'p', 'l', 'i', 's', 't', '0', '0' };

// Per-buffer tracking. Key = buffer ID (EditorView*).
struct PlistEntry {
    bool corrupted = false;       // detected a bplist we could not parse
    NSData *lastGoodBinary = nil; // bytes the file on disk should hold
    NSData *lastGoodXML = nil;    // XML view matching lastGoodBinary
};
static std::unordered_map<intptr_t, PlistEntry> gTracked;

// ── Message helpers ─────────────────────────────────────────────────────

static intptr_t npp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0)
{
    return nppData._sendMessage(nppData._nppHandle, msg, w, l);
}

static NppHandle getCurScintilla()
{
    int which = -1;
    npp(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    if (which == -1) return 0;
    return (which == 0) ? nppData._scintillaMainHandle : nppData._scintillaSecondHandle;
}

static intptr_t sci(NppHandle h, uint32_t msg, uintptr_t w = 0, intptr_t l = 0)
{
    return nppData._sendMessage(h, msg, w, l);
}

static intptr_t currentBufferId()
{
    return npp(NPPM_GETCURRENTBUFFERID);
}

static NSString *pathForBufferId(intptr_t bufferId)
{
    char buf[2048] = {0};
    npp(NPPM_GETFULLPATHFROMBUFFERID, (uintptr_t)bufferId, (intptr_t)buf);
    if (!buf[0]) return nil;
    return [NSString stringWithUTF8String:buf];
}

// ── Alert helper ────────────────────────────────────────────────────────

static void showBplistAlert(NSString *title, NSString *message)
{
    @autoreleasepool {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = title;
        alert.informativeText = message ?: @"";
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
    }
}

// ── Plist conversion (NSPropertyListSerialization) ──────────────────────

static NSData *bplistToXML(NSData *bin, NSString **errOut)
{
    NSError *err = nil;
    id plist = [NSPropertyListSerialization propertyListWithData:bin
                                                         options:NSPropertyListMutableContainersAndLeaves
                                                          format:nil
                                                           error:&err];
    if (!plist) {
        if (errOut) *errOut = [NSString stringWithFormat:@"Invalid bplist file: %@",
                               err.localizedDescription ?: @"unknown parse error"];
        return nil;
    }
    NSData *xml = [NSPropertyListSerialization dataWithPropertyList:plist
                                                             format:NSPropertyListXMLFormat_v1_0
                                                            options:0
                                                              error:&err];
    if (!xml && errOut)
        *errOut = [NSString stringWithFormat:@"Error converting bplist to XML: %@",
                   err.localizedDescription ?: @"unknown error"];
    return xml;
}

static NSData *xmlToBplist(NSData *xml, NSString **errOut)
{
    NSError *err = nil;
    // The parser auto-detects XML, binary AND the legacy OpenStep text format
    // (where e.g. a bare "5" is a valid plist). The buffer must be the XML
    // document we put there — anything else is a user editing accident, so
    // reject it like the Windows build's XML-only parser would (verified:
    // without this check, saving a buffer containing just "5" replaced the
    // whole file with a plist of the string "5").
    NSPropertyListFormat fmt = NSPropertyListOpenStepFormat;
    id plist = [NSPropertyListSerialization propertyListWithData:xml
                                                         options:NSPropertyListMutableContainersAndLeaves
                                                          format:&fmt
                                                           error:&err];
    if (plist && fmt != NSPropertyListXMLFormat_v1_0) {
        plist = nil;
        err = nil;
        if (errOut) *errOut = @"The buffer is not an XML property list.";
    } else if (!plist) {
        if (errOut) *errOut = [NSString stringWithFormat:@"Error parsing XML plist: %@",
                               err.localizedDescription ?: @"unknown parse error"];
    }
    if (!plist)
        return nil;
    NSData *bin = [NSPropertyListSerialization dataWithPropertyList:plist
                                                             format:NSPropertyListBinaryFormat_v1_0
                                                            options:0
                                                              error:&err];
    if (!bin && errOut)
        *errOut = [NSString stringWithFormat:@"Error converting XML to bplist: %@",
                   err.localizedDescription ?: @"unknown error"];
    return bin;
}

// ── Scintilla buffer helpers (CURRENT buffer only — this host routes
//    scintilla handles to the active editor view) ──────────────────────

static bool currentBufferStartsWithBplistHeader(NppHandle h)
{
    if ((int)sci(h, SCI_GETLENGTH) < (int)sizeof(BPLIST_HEADER))
        return false;
    char head[sizeof(BPLIST_HEADER) + 1] = {0};
    sci(h, SCI_GETTEXT, sizeof(head), (intptr_t)head);
    return memcmp(head, BPLIST_HEADER, sizeof(BPLIST_HEADER)) == 0;
}

static NSData *readCurrentBuffer(NppHandle h)
{
    intptr_t len = sci(h, SCI_GETLENGTH);
    if (len <= 0) return [NSData data];
    std::vector<char> buf((size_t)len + 1);
    sci(h, SCI_GETTEXT, (uintptr_t)(len + 1), (intptr_t)buf.data());
    return [NSData dataWithBytes:buf.data() length:(NSUInteger)len];
}

// Replace the current buffer's content. emptyUndo wipes history so the
// user cannot undo across a representation change (binary ↔ XML).
static void replaceCurrentBuffer(NppHandle h, NSData *data, bool emptyUndo)
{
    sci(h, SCI_CLEARALL);
    sci(h, SCI_ADDTEXT, (uintptr_t)data.length, (intptr_t)data.bytes);
    if (emptyUndo) sci(h, SCI_EMPTYUNDOBUFFER);
    sci(h, SCI_SETSAVEPOINT);
}

// ── Disk helpers ────────────────────────────────────────────────────────

// Overwrite `path` with `data`, then put the file's modification date back
// to what it was before the write. The host records the post-save mtime and
// polls it at 1 Hz to detect external edits (default ON); restoring it makes
// this rewrite invisible — exactly the intent, since the buffer already
// matches what we wrote (it is the XML view of these bytes).
//
// The restore MUST be bit-perfect: the host compares NSDates, and a
// round-trip through NSFileManager/NSDate loses nanosecond precision, which
// (observed in testing) can leave the restored mtime a hair NEWER than the
// host's record — triggering a silent reload that drops the mangled binary
// back into the buffer. stat()/utimensat() preserve the exact timespec.
static bool rewriteFilePreservingMtime(NSString *path, NSData *data, NSString **errOut)
{
    const char *fsPath = path.fileSystemRepresentation;
    struct stat st;
    bool haveTimes = (stat(fsPath, &st) == 0);

    NSError *err = nil;
    if (![data writeToFile:path options:NSDataWritingAtomic error:&err]) {
        if (errOut) *errOut = [NSString stringWithFormat:@"Could not write %@: %@",
                               path.lastPathComponent, err.localizedDescription ?: @"unknown error"];
        return false;
    }
    if (haveTimes) {
        struct timespec times[2] = { st.st_atimespec, st.st_mtimespec };
        utimensat(AT_FDCWD, fsPath, times, 0);
    }
    return true;
}

static bool dataHasBplistHeader(NSData *data)
{
    return data.length >= sizeof(BPLIST_HEADER) &&
           memcmp(data.bytes, BPLIST_HEADER, sizeof(BPLIST_HEADER)) == 0;
}

// ── Detection / conversion (NPPN_FILEOPENED + NPPN_BUFFERACTIVATED) ─────
//
// Idempotent: a converted buffer starts with "<?xml", not "bplist00", so
// repeated activations fall through the prefix check. The same handler
// also self-heals after an external reload (host reloads the binary →
// the mangled buffer starts with "bplist00" again → reconvert from disk).

static void detectAndConvert(intptr_t bufferId)
{
    if (bufferId != currentBufferId())
        return;                       // buffer reads only work on the active view
    NppHandle h = getCurScintilla();
    if (!h) return;

    if (!currentBufferStartsWithBplistHeader(h))
        return;                       // not a bplist (or already converted)
    if (sci(h, SCI_GETMODIFY))
        return;                       // never clobber unsaved user edits

    NSString *path = pathForBufferId(bufferId);
    if (!path) return;                // untitled buffers have no disk bytes
    NSData *disk = [NSData dataWithContentsOfFile:path];
    if (!dataHasBplistHeader(disk))
        return;                       // disk is the truth; buffer was stale

    auto it = gTracked.find(bufferId);
    if (it != gTracked.end() && it->second.corrupted &&
        [disk isEqualToData:it->second.lastGoodBinary])
        return;                       // same unparseable bytes — don't re-alert

    NSString *convErr = nil;
    NSData *xml = bplistToXML(disk, &convErr);
    if (!xml) {
        // Track it anyway: if the user saves this buffer, onFileSaved restores
        // these original bytes so the host's text write cannot destroy the file.
        PlistEntry entry;
        entry.corrupted = true;
        entry.lastGoodBinary = disk;
        gTracked[bufferId] = entry;
        showBplistAlert(@"Bplist Plugin Error",
                        [NSString stringWithFormat:@"%@\n\nThe file is left untouched; "
                         @"saving this tab will keep the original bytes on disk.", convErr]);
        return;
    }

    replaceCurrentBuffer(h, xml, /*emptyUndo*/true);
    sci(h, SCI_SETEOLMODE, SC_EOL_LF);   // the generated XML uses \n

    PlistEntry entry;
    entry.lastGoodBinary = disk;
    entry.lastGoodXML = xml;
    gTracked[bufferId] = entry;
}

// ── Save handling (NPPN_FILESAVED) ──────────────────────────────────────
//
// The host has just written the buffer's TEXT to `path` and recorded the
// resulting mtime. For a tracked buffer that text is the XML view (or, for
// a corrupted entry, mangled binary-as-text) — either way the file must
// become binary again before anyone sees it.

static NSData *xmlTextForSavedBuffer(intptr_t bufferId, NSString *path)
{
    if (bufferId == currentBufferId()) {
        NppHandle h = getCurScintilla();
        if (h) return readCurrentBuffer(h);   // always clean UTF-8
    }
    // Save All can save background buffers, which this host gives us no way
    // to read. Fall back to the file the host just wrote. It was encoded in
    // the buffer's detected legacy encoding, so try UTF-8 first (always
    // right for pure-ASCII XML, which plists overwhelmingly are), then the
    // two legacy decodings the host's fallback chain uses.
    NSData *fileData = [NSData dataWithContentsOfFile:path];
    if (!fileData) return nil;
    if ([[NSString alloc] initWithData:fileData encoding:NSUTF8StringEncoding])
        return fileData;
    for (NSStringEncoding enc : {(NSStringEncoding)NSWindowsCP1252StringEncoding,
                                 (NSStringEncoding)NSISOLatin1StringEncoding}) {
        NSString *s = [[NSString alloc] initWithData:fileData encoding:enc];
        NSData *utf8 = [s dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8) return utf8;
    }
    return fileData;   // let the plist parser produce the error message
}

static void onFileSaved(intptr_t bufferId)
{
    auto it = gTracked.find(bufferId);
    if (it == gTracked.end())
        return;
    NSString *path = pathForBufferId(bufferId);   // honours Save As renames
    if (!path) return;

    if (it->second.corrupted) {
        // The buffer never became XML; the host just wrote its mangled text.
        // Put the original bytes back — the save must not destroy the file.
        NSString *werr = nil;
        if (it->second.lastGoodBinary)
            rewriteFilePreservingMtime(path, it->second.lastGoodBinary, &werr);
        showBplistAlert(@"Bplist Save",
                        @"This binary plist could not be parsed when it was opened, "
                        @"so the original file bytes were restored on disk. "
                        @"Your save did not change the file.");
        return;
    }

    NSData *xml = xmlTextForSavedBuffer(bufferId, path);
    NSString *convErr = nil;
    NSData *bin = xml ? xmlToBplist(xml, &convErr) : nil;

    if (bin) {
        NSString *werr = nil;
        if (!rewriteFilePreservingMtime(path, bin, &werr)) {
            showBplistAlert(@"Bplist Save Error", werr);
            return;
        }
        it->second.lastGoodBinary = bin;
        it->second.lastGoodXML = xml;
        return;
    }

    // Invalid XML — Windows parity: restore the last-good binary to disk and
    // the last-good XML into the buffer (the broken edits are discarded).
    NSString *werr = nil;
    if (it->second.lastGoodBinary)
        rewriteFilePreservingMtime(path, it->second.lastGoodBinary, &werr);
    if (bufferId == currentBufferId()) {
        NppHandle h = getCurScintilla();
        if (h && it->second.lastGoodXML)
            replaceCurrentBuffer(h, it->second.lastGoodXML, /*emptyUndo*/true);
    }
    showBplistAlert(@"Bplist Save Error",
                    [NSString stringWithFormat:@"%@\n\nThe bplist was restored to its "
                     @"last valid state.", convErr ?: @"Could not read the saved XML."]);
}

// ── Menu commands ───────────────────────────────────────────────────────

static void isItABplistFile()
{
    auto it = gTracked.find(currentBufferId());
    bool isBplist = (it != gTracked.end() && !it->second.corrupted);
    showBplistAlert(@"Bplist Check",
                    isBplist
                      ? @"The current file IS a binary plist file (being shown as XML)."
                      : @"The current file is NOT a binary plist file.");
}

static void aboutDlg()
{
    showBplistAlert(@"Notepad++ bplist plugin",
                    @"Opens binary property-list (bplist) files as editable XML and "
                    @"converts them back to binary on save.\n\n"
                    @"Original Windows plugin by azerg "
                    @"(github.com/azerg/NppBplistPlugin, BSD 3-Clause).\n"
                    @"macOS port for Nextpad++, ver. " @BPLIST_PORT_VERSION_STR @".\n"
                    @"Conversion via macOS NSPropertyListSerialization.");
}

// ── Plugin exports ──────────────────────────────────────────────────────

extern "C" NPP_EXPORT void setInfo(NppData data)
{
    nppData = data;

    strlcpy(funcItem[0]._itemName, "Is currently opened file a bplist file?", NPP_MENU_ITEM_SIZE);
    funcItem[0]._pFunc = isItABplistFile;
    funcItem[0]._init2Check = false;
    funcItem[0]._pShKey = nullptr;

    strlcpy(funcItem[1]._itemName, "-", NPP_MENU_ITEM_SIZE);
    funcItem[1]._pFunc = nullptr;
    funcItem[1]._init2Check = false;
    funcItem[1]._pShKey = nullptr;

    strlcpy(funcItem[2]._itemName, "About", NPP_MENU_ITEM_SIZE);
    funcItem[2]._pFunc = aboutDlg;
    funcItem[2]._init2Check = false;
    funcItem[2]._pShKey = nullptr;
}

extern "C" NPP_EXPORT const char *getName()
{
    return PLUGIN_NAME;
}

extern "C" NPP_EXPORT FuncItem *getFuncsArray(int *nbF)
{
    *nbF = NB_FUNC;
    return funcItem;
}

extern "C" NPP_EXPORT void beNotified(SCNotification *notifyCode)
{
    @autoreleasepool {
        @try {
            intptr_t bufferId = (intptr_t)notifyCode->nmhdr.idFrom;
            switch (notifyCode->nmhdr.code) {
                case NPPN_SHUTDOWN:
                    gTracked.clear();
                    break;
                case NPPN_FILEOPENED:          // fires after load, incl. session restore
                case NPPN_BUFFERACTIVATED:
                    detectAndConvert(bufferId);
                    break;
                case NPPN_FILESAVED:
                    onFileSaved(bufferId);
                    break;
                case NPPN_FILECLOSED:
                    gTracked.erase(bufferId);
                    break;
                default:
                    break;
            }
        } @catch (NSException *ex) {
            showBplistAlert(@"Bplist Plugin Error", [ex reason] ?: @"Unknown error");
        }
    }
}

extern "C" NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t)
{
    return 1;
}
