#!/bin/bash
# Radiance Music for iOS on ribs02 (owner: builds on ribs02, never on the laptop; no Mac).
#   scripts/ribs.sh test       the RadianceKit tests (Linux, swift test)
#   scripts/ribs.sh build      the app for the iPhone (xtool dev build --ipa): the .ipa comes back to ./build/
#   scripts/ribs.sh install    build, then put it on the iPhone on the laptop's USB (ribs02 reaches it through
#                              the laptop's usbmuxd, forwarded over ssh)
#   scripts/ribs.sh clean      delete the scratch copy's build folder on ribs02
# Runs as radmin at nice 19 in the scratch copy /srv/build/src/rm-ios.
set -euo pipefail
cd "$(dirname "$0")/.."
SRC=/srv/build/src/rm-ios
# ONNX Runtime's iPhone binary: Microsoft's own zip, kept on ribs02 since Microsoft took its package down. Not in git
ORT_ZIP=/srv/build/src/keep-onnxruntime-1.24.2/pod-archive-onnxruntime-c-1.24.2.zip
ORT_SHA=f7100a992d2a8135168c8afd831e6a58b465349101982aa58b3e11d36e600b54
ORT=ThirdParty/onnxruntime/onnxruntime.xcframework
what=${1:-test}
quiet() { grep -v -e '^---' -e 'Radiance Innovation' -e AUTHORIZED -e 'Personal data' -e 'Questions:' || true; }

sync() {
    rsync -a --copy-links --delete --exclude .build --exclude /build --exclude /xtool --exclude /.bsp --exclude .git --exclude '*.ipa' --exclude "/$ORT" ./ "ribs:$SRC/" 2>&1 | quiet
    ssh ribs "chown -R radmin: $SRC" 2>&1 | quiet
}

# unpack the binary into the scratch copy (sync leaves it alone), only from the zip with the known sha256
runtime() {
    ssh ribs "sudo -u radmin -H bash -c 'set -e; cd $SRC
        [ -f $ORT_ZIP ] || { echo \"ONNX Runtime zip missing on ribs02: $ORT_ZIP\"; exit 1; }
        echo \"$ORT_SHA  $ORT_ZIP\" | sha256sum --check --status || { echo \"ONNX Runtime zip has the wrong sha256: $ORT_ZIP\"; exit 1; }
        rm -rf $ORT $ORT.tmp
        nice -n 19 unzip -q $ORT_ZIP \"onnxruntime.xcframework/*\" -d $ORT.tmp
        mv $ORT.tmp/onnxruntime.xcframework $ORT
        rmdir $ORT.tmp'" 2>&1 | quiet
}

case "$what" in
test)
    sync
    ssh ribs "cd $SRC && sudo -u radmin -H bash -c '. /srv/build/ios/env.sh; cd $SRC; RADIANCE_KIT_ONLY=1 RADIANCE_LIVE=${RADIANCE_LIVE:-0} nice -n 19 swift test ${TEST_FILTER:+--filter $TEST_FILTER} 2>&1'" 2>&1 | quiet
    ;;
build|install)
    sync
    runtime
    ssh ribs "cd $SRC && sudo -u radmin -H bash -c '. /srv/build/ios/env.sh; cd $SRC; nice -n 19 xtool dev build --ipa ${CONFIG:+-c $CONFIG} 2>&1'" 2>&1 | quiet
    mkdir -p build
    ipa=$(ssh ribs "ls -t $SRC/xtool/*.ipa 2>/dev/null | head -1" 2>/dev/null | quiet)
    [ -n "$ipa" ] || { echo "no .ipa made"; exit 1; }
    scp -q "ribs:$ipa" build/RadianceMusic.ipa 2>&1 | quiet
    ls -la build/RadianceMusic.ipa
    if [ "$what" = install ]; then
        # ribs02's xtool talks to the iPhone through this laptop's usbmuxd (the phone on this USB), over a socket in
        # ribs02's /tmp that lasts only while this runs (SELinux lets sshd make one there, not in /srv/build or a port)
        sock=/tmp/rm-usbmuxd-$$.sock
        ssh -o ExitOnForwardFailure=yes -R "$sock:/var/run/usbmuxd" ribs \
            "chown radmin: $sock && cd $SRC && sudo -u radmin -H env USBMUXD_SOCKET_ADDRESS=UNIX:$sock bash -c '. /srv/build/ios/env.sh; cd $SRC
              nice -n 19 xtool dev build -c ${CONFIG:-release} 2>&1 | tail -3
              # ONNX Runtime is built into the app itself: the static framework xtool copies beside it would only break signing
              rm -rf xtool/RadianceMusic.app/Frameworks/onnxruntime.framework
              rmdir xtool/RadianceMusic.app/Frameworks 2>/dev/null
              xtool install --usb xtool/RadianceMusic.app 2>&1'; rm -f $sock" 2>&1 | quiet
    fi
    ;;
clean)
    ssh ribs "rm -rf $SRC/.build $SRC/xtool" 2>&1 | quiet
    ;;
*)
    echo "usage: $0 test|build|install|clean"; exit 2 ;;
esac
