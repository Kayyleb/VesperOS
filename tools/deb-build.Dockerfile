# What building vesper-search's Debian package needs: the Build-Depends of its
# debian/control, plus lintian and Python for tools/build-deb.sh. `make deb` vendors the
# crates with this image, then builds with the network off.
FROM debian:trixie
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      build-essential debhelper cargo rustc libsqlite3-dev libdbus-1-dev pkgconf \
      lintian python3 xz-utils ca-certificates \
 && rm -rf /var/lib/apt/lists/*
