#!/bin/sh
# Signs an app bundle: tools/sign.sh Nanowhisper.app [IDENTITY]
#
# With this Mac's Developer ID Application certificate when there is one (or
# the identity named), macOS knows the app by that certificate, so the
# permissions given to it (Accessibility, the microphone) stay given across
# rebuilds. Without one the bundle is signed ad hoc: macOS then knows it by
# the hash of this one build, and a rebuild has to be allowed again.
set -e
app=$1
id=$2
if [ -z "$id" ]; then
    id=$(security find-identity -v -p codesigning 2>/dev/null | awk '/Developer ID Application/ { print $2; exit }')
fi
codesign --force --deep --timestamp=none -s "${id:--}" "$app"
