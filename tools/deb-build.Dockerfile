# The toolchain for building vesper-search's .deb: trixie's own Rust and the libraries
# it links. `make deb` vendors the crates with this image, then builds with the
# network off.
FROM debian:trixie
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      cargo rustc libsqlite3-dev libdbus-1-dev pkg-config dpkg-dev ca-certificates \
 && rm -rf /var/lib/apt/lists/*
