# What building Vesper's own Debian packages needs: the Build-Depends of every
# src/*/debian/control, plus lintian, Python and curl for tools/build-deb.sh. `make deb`
# downloads the crates and Fluent's archive with this image, then builds with the network off.
FROM debian:trixie
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      build-essential debhelper cargo rustc libsqlite3-dev libdbus-1-dev pkgconf \
      lintian python3 xz-utils ca-certificates curl \
 && rm -rf /var/lib/apt/lists/*
