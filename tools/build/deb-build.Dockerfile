# deb-build.Dockerfile
#
# What building Vesper's own Debian packages needs: the Build-Depends of every
# src/*/debian/control, plus lintian, Python and curl for tools/build/build-deb.sh. `make deb`
# downloads the crates and others' archives with this image, then builds with the network off.
# calamares needs so much more that it has an image of its own, on top of the first; vesper-llama has
# one too, with the ggml of the backports.
#
# Author: Kayyleb
# Created: 2026-12-15
# License: GPL-3.0-or-later
FROM debian:trixie AS vesper
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      build-essential debhelper cargo rustc libsqlite3-dev libdbus-1-dev pkgconf \
      lintian python3 xz-utils ca-certificates curl \
      librsvg2-bin qml-qt6 qml6-module-qtquick \
 && rm -rf /var/lib/apt/lists/*

FROM vesper AS calamares
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      cmake cryptsetup extra-cmake-modules gettext libkf6config-dev libkf6coreaddons-dev \
      libkf6crash-dev libkf6i18n-dev libkf6iconthemes-dev libkf6kio-dev libkf6parts-dev \
      libkf6service-dev libkf6solid-dev libkpmcore-dev libparted-dev libpolkit-qt6-1-dev \
      libpwquality-dev libboost-python-dev libqt6svg6-dev libyaml-cpp-dev os-prober pkg-config \
      pkg-kde-tools pkexec qml-module-qtquick-layouts qml-module-qtquick-privatewidgets \
      qml-module-qtquick-window2 qml-module-qtquick2 qt6-base-dev \
 && rm -rf /var/lib/apt/lists/*

FROM vesper AS vesper-llama
RUN echo 'deb http://deb.debian.org/debian trixie-backports main' >/etc/apt/sources.list.d/backports.list \
 && apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends cmake \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends -t trixie-backports libggml-dev
