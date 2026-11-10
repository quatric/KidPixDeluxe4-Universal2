#!/bin/sh
# Unpacks the Mac application from the Kid Pix Deluxe 4 (4.1) hybrid disc image
# into orig/app: the installer package's payload is the "Kid Pix Deluxe 4"
# folder that would go to /Applications.
# usage: tools/extract.sh <disc .iso, or the .zip holding it>
set -e
cd "$(dirname "$0")/.."
SRC=$1
[ -n "$SRC" ] || { echo "usage: $0 <disc image>" >&2; exit 1; }
mkdir -p orig
case "$SRC" in
*.zip) unzip -o -q "$SRC" -d orig; ISO=$(ls orig/*.iso | head -1) ;;
*) ISO=$SRC ;;
esac
MNT=$(mktemp -d orig/mnt.XXXXXX)
yes | hdiutil attach -readonly -nobrowse -noverify -noautofsck -mountpoint "$MNT" "$ISO" >/dev/null
PKG=$(ls -d "$MNT"/*.pkg | head -1)
rm -rf orig/app && mkdir -p orig/app
gunzip -c "$PKG/Contents/Archive.pax.gz" | (cd orig/app && pax -r)
hdiutil detach "$MNT" >/dev/null
rmdir "$MNT"
ls orig/app
