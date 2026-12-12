#!/usr/bin/env bash
# Disk-space helper for the terminal workflow.
#   disk.sh free     run first on a fresh runner: remove unused toolchains, drop preinstalled docker
#                    images and the swap file, and move the scratch dir ($RUNNER_TEMP/state-work) to /mnt.
#   disk.sh reclaim  safe, quick clean-up of regenerable files; run right before the final save.
# Both modes are best-effort and never fail the job.
set -uo pipefail

SUDO=""; [ "$(id -u)" -eq 0 ] || SUDO="sudo"
show() { df -h / /mnt 2>/dev/null | sed 's/^/  /'; }

case "${1:-}" in
free)
  echo "[disk] before:"; show

  # 1. Big preinstalled toolchains that this workflow never uses (deleted in parallel).
  for d in /usr/share/dotnet /usr/local/lib/android /opt/ghc /opt/hostedtoolcache/CodeQL \
           /usr/local/share/boost /usr/local/.ghcup /usr/share/swift /usr/local/share/powershell \
           /usr/local/julia* /opt/az /usr/lib/google-cloud-sdk /usr/lib/jvm /opt/microsoft; do
    [ -e "$d" ] && { $SUDO rm -rf "$d" & }
  done
  # 2. Swap file: several GB on /mnt that the state snapshot needs more.
  $SUDO swapoff -a 2>/dev/null || true
  $SUDO rm -f /mnt/swapfile 2>/dev/null || true
  # 3. Preinstalled docker images, caches, logs.
  docker system prune -af >/dev/null 2>&1 || true
  $SUDO apt-get clean >/dev/null 2>&1 || true
  $SUDO journalctl --vacuum-size=50M >/dev/null 2>&1 || true
  wait

  # 4. The state snapshot is downloaded/streamed through $RUNNER_TEMP/state-work. Put it on /mnt
  #    (the large disk) so it never competes with docker images for space on /.
  if [ -n "${RUNNER_TEMP:-}" ] && [ -d /mnt ]; then
    # Verify every step: if the target cannot be created, keep the original scratch dir. (A blind
    # `ln -sfn` onto a still-existing real directory would nest a link inside it and silently keep
    # using the root filesystem -- exactly the disk pressure this move exists to avoid.)
    if $SUDO mkdir -p /mnt/state-work && $SUDO chown "$(id -u):$(id -g)" /mnt/state-work && [ -d /mnt/state-work ]; then
      if rm -rf "$RUNNER_TEMP/state-work" 2>/dev/null \
         && ln -s /mnt/state-work "$RUNNER_TEMP/state-work" \
         && [ "$(readlink "$RUNNER_TEMP/state-work" 2>/dev/null || true)" = "/mnt/state-work" ]; then
        echo "[disk] scratch dir -> /mnt/state-work"
      else
        echo "[disk] WARNING: could not move scratch dir to /mnt; keeping $RUNNER_TEMP/state-work" >&2
        mkdir -p "$RUNNER_TEMP/state-work" 2>/dev/null || true
      fi
    else
      echo "[disk] WARNING: /mnt/state-work unavailable; keeping $RUNNER_TEMP/state-work" >&2
    fi
  fi

  echo "[disk] after:"; show
  ;;
reclaim)
  echo "[disk] before reclaim:"; show
  W="${RUNNER_TEMP:-/tmp}/state-work"
  rm -rf "$W"/dl "$W"/clientbuild "$W"/out.* "$W"/snap.* "$W/tg-mirror-stage" "$W/tg-restore" "$W"/tg-mirror-*.log "$W/tg-restore.log" 2>/dev/null || true
  docker builder prune -af >/dev/null 2>&1 || true
  docker image prune -f >/dev/null 2>&1 || true
  $SUDO apt-get clean >/dev/null 2>&1 || true
  $SUDO journalctl --vacuum-size=20M >/dev/null 2>&1 || true
  $SUDO rm -rf /tmp/*.deb /tmp/pull.log.* 2>/dev/null || true
  echo "[disk] after reclaim:"; show
  ;;
*)
  echo "usage: disk.sh free|reclaim" >&2; exit 2
  ;;
esac
exit 0
