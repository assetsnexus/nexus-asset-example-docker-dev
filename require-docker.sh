#!/usr/bin/env bash
# Resolve the docker client once and require the Compose plugin.
# Sourced by prepare.sh, up.sh, and down.sh.
#
# This script never runs as root. It only *suggests* installing the Compose
# plugin, and offers an interactive apt install (which uses sudo) when a TTY is
# available. Non-interactive runs just print the command and exit.

_anx_compose_install_hint() {
  cat >&2 <<'EOF'
Install the Docker Compose plugin (v2). Pick the line that matches your distro:

  # Docker's official repository (recommended on Raspberry Pi OS / Debian):
  sudo apt-get update && sudo apt-get install -y docker-compose-plugin

  # Ubuntu 24.04+:
  sudo apt-get update && sudo apt-get install -y docker-compose-v2

  # Debian / Raspberry Pi OS fallback (older package name):
  sudo apt-get update && sudo apt-get install -y docker-compose

Then re-run this script.
EOF
}

# Try an interactive apt install of the Compose plugin. Returns 0 on success.
# $1 = docker binary to re-check with.
_anx_try_install_compose() {
  local docker_bin="$1"
  if [[ ! -t 0 ]] || ! command -v apt-get >/dev/null 2>&1; then
    return 1
  fi
  local ans=""
  read -r -p "Install the Docker Compose plugin now with apt? [y/N] " ans || true
  case "$ans" in
    y|Y|yes|YES) ;;
    *) return 1 ;;
  esac
  local pkg
  for pkg in docker-compose-plugin docker-compose-v2 docker-compose; do
    echo "  trying: sudo apt-get install -y ${pkg}" >&2
    if sudo apt-get update >/dev/null 2>&1 && sudo apt-get install -y "$pkg" >/dev/null 2>&1; then
      if "$docker_bin" compose version >/dev/null 2>&1; then
        return 0
      fi
    fi
  done
  return 1
}

require_docker() {
  if [[ "${_ANX_DOCKER_READY:-}" == 1 ]]; then
    return 0
  fi

  local candidate=""
  local path=""
  if candidate="$(command -v docker 2>/dev/null)" && [[ -n "$candidate" && -x "$candidate" ]]; then
    :
  else
    candidate=""
    for path in /usr/bin/docker /usr/local/bin/docker; do
      if [[ -x "$path" ]]; then
        candidate="$path"
        break
      fi
    done
  fi

  if [[ -z "$candidate" ]]; then
    echo "ERROR: docker was not found." >&2
    echo "Install Docker Engine and the Docker Compose plugin, and ensure docker is on PATH." >&2
    echo "  curl -fsSL https://get.docker.com | sudo sh" >&2
    echo "  sudo usermod -aG docker \"\$USER\"   # then log out and back in" >&2
    echo "Also checked /usr/bin/docker and /usr/local/bin/docker." >&2
    exit 1
  fi

  if ! "$candidate" compose version >/dev/null 2>&1; then
    echo "ERROR: Docker Compose plugin was not found (docker compose failed)." >&2
    _anx_compose_install_hint
    if _anx_try_install_compose "$candidate" && "$candidate" compose version >/dev/null 2>&1; then
      echo "  Docker Compose plugin installed." >&2
    else
      echo "Install the Docker Compose plugin, then re-run this script." >&2
      exit 1
    fi
  fi

  # Docker needs the daemon and group access. Fail early with a clear hint
  # instead of a cryptic compose error later.
  if ! "$candidate" info >/dev/null 2>&1; then
    echo "ERROR: cannot talk to the Docker daemon." >&2
    echo "  - Is the daemon running?  sudo systemctl enable --now docker" >&2
    echo "  - Are you in the docker group?  sudo usermod -aG docker \"\$USER\"  (then log out and back in)" >&2
    exit 1
  fi

  DOCKER="$candidate"
  _ANX_DOCKER_READY=1
}
