# NppBplistPlugin — macOS port

A macOS port of the **Notepad++ bplist plugin** by azerg, for the
[Nextpad++](https://nextpad.org) (Notepad++ macOS) editor.

Original Windows plugin: <https://github.com/azerg/NppBplistPlugin>
(BSD 3-Clause).

## What it does

Open a **binary** property list (`bplist00…`) and the plugin shows it as
editable XML; saving converts it back to binary on disk. Plists that are
already XML are deliberately left alone, exactly like the Windows plugin.
Since `.plist` maps to the XML lexer, the converted view gets XML syntax
highlighting automatically.

If your edits are not valid XML when you save, the plugin restores the last
valid state (buffer and file) and tells you — the bplist on disk is never
left broken.

Conversion uses the OS-native `NSPropertyListSerialization` (the Windows
build vendors [libplist](https://github.com/libimobiledevice/libplist)).

## Menu

`Plugins → Notepad++ bplist plugin`:

| Item | Behaviour |
|------|-----------|
| Is currently opened file a bplist file? | says whether the active tab is a binary plist shown as XML |
| About | version/credits |

No panels, no settings, no configuration files.

## Differences from the Windows build

The end-user behaviour is the same; the mechanics differ because this host
exposes a different save pipeline:

- Windows swaps the buffer to binary right before the host writes it.
  Here the plugin instead converts the buffer's XML and rewrites the file
  itself immediately after each save (restoring the file's timestamp so
  the editor's external-change detection is not triggered). You never see
  binary bytes flash through the editor, and saving does not disturb the
  undo history.
- Detection converts from the file's bytes on disk, and runs when a file
  is opened or its tab is activated.
- A bplist the system parser cannot read is reported once and protected:
  saving that tab restores the original bytes on disk instead of
  overwriting the file with text.

## Limitations

- **"Save a Copy As"** copies and **crash-recovery backups** contain the
  XML form (the data is preserved; the copy is a valid XML plist, and a
  recovered tab becomes binary again on its next real save).
- Keyed archives (`CF$UID` objects, e.g. many `.webarchive`/preferences
  blobs) round-trip **semantically** — `NSKeyedUnarchiver` reads the
  result — but not byte-identically; strict third-party UID parsers see
  dictionaries instead of native UID objects.
- Editing an open bplist in another program while it is open here follows
  the host's normal external-change flow; after a reload the plugin
  re-converts the file when the tab is next activated.

## Build

```sh
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j
```

Produces a universal (`arm64` + `x86_64`) `NppBplistPlugin.dylib`, minimum
macOS 11.0. Install with:

```sh
cmake --install build   # → ~/Library/Application Support/Nextpad++/plugins/NppBplistPlugin/
```

## License

BSD 3-Clause (same as the original). See `LICENSE`.
