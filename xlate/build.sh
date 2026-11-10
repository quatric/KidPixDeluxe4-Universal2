#!/bin/sh
# Translates Kid Pix Deluxe 4.1 for Mac (a PowerPC CFM Carbon application) into
# build/Kid Pix Deluxe 4.app.
# usage: xlate/build.sh [lift]
#
# The original is the "Kid Pix Deluxe 4" folder the disc's installer package
# puts in /Applications (tools/extract.sh unpacks it into orig/app). Its data
# fork is a single Carbon PEF container; the folder beside it holds the data
# (Data, Libraries, KP.cfg, the MHK archives), which the bundle's Resources
# folder mirrors. STANDALONE=1 copies that data in; otherwise the bundle links
# to orig/app.
set -e
cd "$(dirname "$0")/.."
PY=${PY:-python3}
NAME="Kid Pix Deluxe 4"
GAME=orig/app
ORIG="$GAME/$NAME"
OUT=build/ppc/kp
SRC=$OUT/kp.pef
[ -f "$ORIG" ] || { echo "no $ORIG: run tools/extract.sh first" >&2; exit 1; }
mkdir -p $OUT
[ -f "$SRC" ] && [ "$SRC" -nt "$ORIG" ] || cp "$ORIG" "$SRC"
$PY -I tools/carboncheck.py "$SRC" | grep -q ', 0 Classic' \
	|| { echo "$SRC is not a Carbon build" >&2; exit 1; }
if [ "$1" = lift ] || [ ! -f $OUT/x/code.bin ]; then
	mkdir -p $OUT/x
	$PY -I xlate/liftppc.py "$SRC" $OUT/x
fi
# one pass per architecture: arm64 keeps the plain ".o" object names, other
# architectures get a ".<arch>.o" suffix (and build/ppc/rt-<arch>/)
EXE="Kid Pix Deluxe 4"
for ARCH in ${ARCHS:-arm64 x86_64}; do
	CC="clang -arch $ARCH -mmacosx-version-min=11.0"
	if [ $ARCH = arm64 ]; then SUF=.o; RTD=build/ppc/rt; else SUF=.$ARCH.o; RTD=build/ppc/rt-$ARCH; fi
	find $OUT/x -name '*.c' | while read c; do
		o=$c$SUF
		if [ ! -f $o ] || [ $c -nt $o ] || [ xlate/rt/ppccode.h -nt $o ] || [ xlate/rt/ppc.h -nt $o ]; then echo $c; fi
	done | SUF=$SUF CC="$CC" xargs -P 10 -I{} sh -c '$CC -O1 -w -fno-strict-aliasing -Ixlate/rt -c {} -o {}$SUF'
	[ -f $OUT/x/blob.S$SUF ] && [ $OUT/x/blob.S$SUF -nt $OUT/x/code.bin ] || $CC -c $OUT/x/blob.S -o $OUT/x/blob.S$SUF
	mkdir -p $RTD
	for f in xlate/rt/*.m xlate/rt/*.c; do
		o=$RTD/$(basename $f).o
		if [ ! -f $o ] || [ $f -nt $o ] || [ -n "$(find xlate/rt -name '*.h' -newer $o)" ]; then
			echo "cc[$ARCH] $f"
			ARC=-fno-objc-arc
			case $(basename $f) in ae.m|nav.m|movie.m) ARC=-fobjc-arc ;; esac
			$CC -O1 -g -Wall -Wno-unused-function -Wno-deprecated-declarations $ARC -fno-strict-aliasing -Ixlate/rt -c $f -o $o
		fi
	done
	if [ $ARCH = arm64 ]; then XO="$OUT/x/*.c.o $OUT/x/blob.S.o"; else XO="$OUT/x/*.c$SUF $OUT/x/blob.S$SUF"; fi
	$CC -o "$OUT/$EXE.$ARCH" $RTD/*.o $XO \
		-framework AppKit -framework Foundation -framework Carbon -framework CoreText -framework ImageIO \
		-framework AudioToolbox -framework AVFoundation -framework CoreMedia -framework CoreVideo -framework QuartzCore -framework PDFKit \
		-framework IOKit -framework GameController -framework OpenGL -Wl,-w
done
set --
for ARCH in ${ARCHS:-arm64 x86_64}; do set -- "$@" "$OUT/$EXE.$ARCH"; done
lipo -create "$@" -output "$OUT/$EXE"

# the bundle: the translated executable, the original's resource fork and,
# beside it, the application folder's data
APP="build/$NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$OUT/$EXE" "$APP/Contents/MacOS/$EXE"
cp "$ORIG/..namedfork/rsrc" "$APP/Contents/Resources/Application.rsrc"
ABS=$(cd "$GAME" && pwd)
# the clip-art movies are Sorenson Video, which macOS no longer decodes: H.264 copies, same names
# (needs ffmpeg; without it the movies keep their sound but show no picture)
MOV=build/movies/QTmovies
if command -v ffmpeg >/dev/null; then
	mkdir -p $MOV
	for m in "$GAME"/QTmovies/*.mov; do
		o="$MOV/$(basename "$m")"
		[ -f "$o" ] && [ "$o" -nt "$m" ] && continue
		if ffprobe -v error -show_entries stream=codec_tag_string -of csv=p=0 "$m" | grep -q SVQ; then
			echo "convert $(basename "$m")"
			ffmpeg -v error -y -i "$m" -map 0 -c:v libx264 -preset slow -crf 16 -pix_fmt yuv420p -c:a copy "$o.tmp.mov"
			mv "$o.tmp.mov" "$o"
		else
			cp "$m" "$o"
		fi
	done
fi
ls -A "$GAME" | while read f; do
	case "$f" in "$NAME"|.DS_Store|Mac_Reg|Users) continue ;; esac
	if [ "$f" = QTmovies ] && [ -d $MOV ]; then ditto $MOV "$APP/Contents/Resources/QTmovies"; continue; fi
	if [ -n "$STANDALONE" ]; then ditto "$GAME/$f" "$APP/Contents/Resources/$f"
	else ln -s "$ABS/$f" "$APP/Contents/Resources/$f"; fi
done
mkdir -p "$APP/Contents/Resources/Users"
$PY -I xlate/mkinfo.py "$ORIG" "$EXE" "$NAME" "$APP"
# the program asks for an 800x600 screen: it gets one, scaled up to the display
/usr/libexec/PlistBuddy -c "Add :PPCScreenSize string 800x600" "$APP/Contents/Info.plist"
# the child records their own sounds
/usr/libexec/PlistBuddy -c "Add :NSMicrophoneUsageDescription string 'Kid Pix records the sounds you make for your pictures.'" "$APP/Contents/Info.plist"
V=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
for K in CFBundleShortVersionString CFBundleVersion; do
	/usr/libexec/PlistBuddy -c "Set :$K $V${VERSION_SUFFIX--U2B}" "$APP/Contents/Info.plist"
done
echo "$APP"
