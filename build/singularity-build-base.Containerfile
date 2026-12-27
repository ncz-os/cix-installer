# Build base for a Singularity payload rebuild with the toolchain of an earlier
# payload. Forky moves on: on 2026-12-23 its libinput 1.33 switch type broke
# the pinned labwc (-Werror=switch), and a newer compiler changes the
# libsingularity bytes the screensaver plugin lock is tied to. The default date
# is the one the 20261201 payload was built on.
#
#   podman build -t localhost/sing-build:forky-20261201 \
#       -f build/singularity-build-base.Containerfile build
#   SINGULARITY_IMAGE=localhost/sing-build:forky-20261201 bash build/build-singularity.sh
FROM docker.io/library/debian:forky-20261123
ARG SNAPSHOT=20261201T060000Z
RUN rm -f /etc/apt/sources.list.d/* \
 && printf 'deb [check-valid-until=no] http://snapshot.debian.org/archive/debian/%s forky main\n' "$SNAPSHOT" > /etc/apt/sources.list \
 && printf 'Acquire::Retries "8";\nAcquire::Check-Valid-Until "false";\n' > /etc/apt/apt.conf.d/99snapshot \
 && apt-get update && apt-get -y dist-upgrade
