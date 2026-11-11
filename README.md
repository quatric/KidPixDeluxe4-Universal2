# Kid Pix Deluxe 4 Universal 2

Port of Kid Pix Deluxe 4.1 for Mac (`com.riverdeep.kidpix`, the 2008 rerelease disc) to x86_64 and arm64.
The shipped application is a PowerPC CFM Carbon program (one PEF container importing CarbonLib,
QuickTime and OpenGL/AGL), so it cannot run on current macOS.

The port is a static translation: `xlate/liftppc.py` turns every PowerPC function of the PEF into C,
and `xlate/rt/` is the runtime the translated code runs on (guest memory, the CPU state, and the
Carbon, QuickTime, AGL/OpenGL and Speech Manager calls the program makes, on AppKit and the host
frameworks). The data (Mohawk `.MHK` archives, libraries, movies, `KP.cfg`) is used as shipped.

## Getting the original
`tools/extract.sh "Kid Pix Deluxe 4 (USA) (En,Es) (Rerelease).zip"` mounts the disc image, unpacks the
installer package's payload and leaves the application folder in `orig/app`. Nothing of the original
is committed.

## Build and run
- `xlate/build.sh` lifts the PEF (first run, or `xlate/build.sh lift`), compiles both architectures and
  assembles `build/Kid Pix Deluxe 4.app`. `ARCHS=arm64` builds one. `STANDALONE=1` copies the data into
  the bundle instead of linking to `orig/app`.
- `tools/run.sh` runs it on a virtual display for `SECS` seconds and lists the unimplemented imports it
  reached; `tools/shot.sh` screenshots its window into `build/shot.png`.
- Runtime switches: `PPC_VERBOSE=1|2`, `PPC_CALLS=1|2` (toolbox calls), `PPC_TRACE=1|<addr>` (function entries).

## Tools
- `tools/importcov.py` splits the imports into those the runtime has and those it lacks (`analysis/`).
- `tools/xref.py` answers which functions call an import or a function, by name or address.

## Status
Both architectures build and run. The program passes its start-up checks (system version, Display
Manager, AGL, QuickTime, Speech Manager) on an 800x600 guest screen shown full screen and scaled. It plays
its splash, takes a name at the login screen and opens the easel. Tested and working: the pencil, the
paint brushes and the wacky brushes (the OpenGL ones through AGL offscreen contexts on CGL), the paint
bucket, text, stickers and animations (Flash art drawn through GL into movies made in memory, shown with
their alpha over the page), rubber stamps, backgrounds, the eraser, undo, saving and opening pictures, and
the slide show (adding a saved picture to a slide and playing it), and exporting a slide show as a
QuickTime movie (File > Export, written as H.264 with its transitions and stickers; slide sounds are mixed in). Sound plays through Mohawk's own mixer
on the Sound Manager double-buffer; recording uses an AudioQueue and music the DLS synth.

When the audio output can't start, sounds play silently on a timer so the program still sees them finish.

Not yet there: parts of the program not tried yet (printing, the help demos, every tool option), and slide
shows with sound have not been exported in a test yet.

For scripted runs, `PPC_HIDDEN=1` keeps the window invisible and click-through, without the virtual
display; `PPC_NAV_FILE` takes a `|`-separated list of answers for successive file dialogs.
