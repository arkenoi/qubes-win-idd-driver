#!/bin/bash
# lab-build.sh: makes an empty ubuntu:25.10 (a container, or WSL from one) into the lab: KWin, and Qubes' GUI daemon as it is in dom0, over sockets instead of Xen.
set -e
export DEBIAN_FRONTEND=noninteractive ; H=$(dirname "$(readlink -f "$0")")
apt-get -qq update
apt-get -qq install -y --no-install-recommends kwin-wayland kwin-style-breeze xwayland xvfb xdotool imagemagick dbus-daemon systemd procps python3 fonts-dejavu-core libgl1-mesa-dri libegl1 \
    ca-certificates curl gcc make pkg-config linux-libc-dev libxen-dev libx11-dev libxext-dev libxcb1-dev libx11-xcb-dev libxcb-shm0-dev libxcb-util-dev libxcomposite-dev libxdamage-dev libxfixes-dev \
    libxi-dev libxtst-dev libxkbfile-dev libxrandr-dev libxt-dev libconfig-dev libpng-dev libnotify-dev libunistring-dev libicu-dev libcap2-bin libsystemd-dev > /dev/null
mkdir -p /src /w2 /run/qubes /var/log/qubes /dev/xen ; cd /src
get() { mkdir "$1" ; curl -sfL "https://codeload.github.com/QubesOS/$1/tar.gz/$2" | tar xz -C "$1" --strip 1 ; }
get qubes-core-vchan-socket HEAD ; get qubes-linux-utils HEAD ; get qubes-gui-common HEAD ; get qubes-gui-daemon 954b409b8107e5b9ffd1c4fff845fef77f3340ab
L=/usr/lib/x86_64-linux-gnu
make -s -C qubes-core-vchan-socket/vchan LIBDIR=$L libvchan-socket.so vchan-socket.pc CFLAGS='-g -Wall -fPIC -O2'
cp qubes-core-vchan-socket/vchan/libvchan-socket.so $L/ ; cp qubes-core-vchan-socket/vchan/libvchan.h /usr/include/ ; cp qubes-core-vchan-socket/vchan/vchan-socket.pc $L/pkgconfig/
make -s -C qubes-linux-utils/qrexec-lib libqubes-pure.so.0 || true
mkdir -p /usr/include/qubes ; cp qubes-linux-utils/qrexec-lib/libqubes-pure.so.0 $L/ ; ln -sf libqubes-pure.so.0 $L/libqubes-pure.so ; cp qubes-linux-utils/qrexec-lib/pure.h /usr/include/qubes/
cp qubes-gui-common/include/*.h /usr/include/
make -s -C qubes-gui-daemon/gui-daemon BACKEND_VMM=socket CFLAGS='-Wno-error -O2' qubes-guid ; install qubes-gui-daemon/gui-daemon/qubes-guid /usr/bin/
gcc -shared -fPIC -O2 -o /w2/grants.so "$H/grants.c" -ldl
magick -size 48x48 xc:'#aa0000' PNG32:/w2/icon.png
mkdir -p /w/test ; cp "$H"/{lab,bridge.py,run.sh} /w/test/
id dom0 > /dev/null 2>&1 || useradd -m dom0
ldd /usr/bin/qubes-guid | grep 'not found' && exit 1 ; echo LAB BUILT
