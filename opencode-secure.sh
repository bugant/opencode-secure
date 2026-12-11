#!/bin/bash
# Usage: ./opencode-secure.sh [--env NAME]... [--ai-gateway-credentials-file HOME_RELATIVE_PATH] [--] PROJECT...
# set -e

PODMAN_ENV_ARGS=()
credentials_path=
while [[ $# -gt 0 ]]; do
  case $1 in
    --env)
      if [[ ! ${2-} =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
        echo "Error: --env requires a variable name, not a value or pattern." >&2
        exit 1
      fi
      if ! printenv "$2" >/dev/null; then
        echo "Error: $2 is not exported in the launcher environment." >&2
        exit 1
      fi
      PODMAN_ENV_ARGS+=(--env "$2")
      ;;
    --ai-gateway-credentials-file)
      if [[ -n $credentials_path ]]; then
        echo "Error: --ai-gateway-credentials-file may only be specified once." >&2
        exit 1
      fi
      if [[ -z ${2-} || $2 == --* || $2 == /* || /$2/ == */../* ]]; then
        echo "Error: --ai-gateway-credentials-file requires a home-relative file path without '..'." >&2
        exit 1
      fi
      credentials_path=$2
      ;;
    --) shift; break ;;
    *) break ;;
  esac
  shift 2
done

if [ $# -eq 0 ]; then
  echo "Usage: $0 [--env NAME]... [--ai-gateway-credentials-file HOME_RELATIVE_PATH] [--] PROJECT..." >&2
  exit 1
fi

PODMAN_CREDENTIALS_MOUNT=()
if [[ -n $credentials_path ]]; then
  source_file="$HOME/$credentials_path"
  if [[ ! -f $source_file || ! -r $source_file ]]; then
    echo "Error: gateway credentials must be a readable regular file." >&2
    exit 1
  fi
  if [[ $source_file == *:* || $source_file == *$'\n'* ]]; then
    echo "Error: credentials mount paths cannot contain colons or newlines." >&2
    exit 1
  fi
  # Keep the host and container paths identical relative to their respective homes.
  relative_path=$(realpath -es --relative-to="$HOME" -- "$source_file") || exit 1
  if [[ $(realpath -e --relative-to="$HOME" -- "$source_file") != "$relative_path" ]]; then
    echo "Error: use the gateway credentials file's real path under your home directory (no symlinks)." >&2
    exit 1
  fi
  case $relative_path in
    .config/opencode/service.json)
      echo "Error: .config/opencode/service.json is reserved for the sandbox's OpenCode service." >&2
      exit 1
      ;;
    .config/opencode/*) ;; # Already shared read-only by the global config mount.
    *) PODMAN_CREDENTIALS_MOUNT=(-v "$source_file:/home/opencodeuser/$relative_path:ro") ;;
  esac
fi

# Resolve the provided paths to absolute paths and verify they are directories
TARGET_DIRS=()
declare -A SEEN_TARGET_DIRS=()
for path in "$@"; do
  if [ ! -d "$path" ]; then
    echo "Error: Directory '$path' does not exist."
    exit 1
  fi

  TARGET_DIR=$(realpath -- "$path") || {
    echo "Error: Could not resolve path '$path'."
    exit 1
  }

  if [ -n "${SEEN_TARGET_DIRS[$TARGET_DIR]:-}" ]; then
    echo "Skipping duplicate path: $TARGET_DIR"
    continue
  fi
  SEEN_TARGET_DIRS[$TARGET_DIR]=1
  TARGET_DIRS+=("$TARGET_DIR")
done

OPENCODE_WORKSPACE="$HOME/opencode-workspace"
OPENCODE_CONFIG_DIR="$HOME/.config/opencode-secure"
OPENCODE_LOCAL_DIR="$HOME/.local/share/opencode-secure"
mkdir -p "$OPENCODE_WORKSPACE" "$OPENCODE_CONFIG_DIR" "$OPENCODE_LOCAL_DIR"

PODMAN_CONFIG_MOUNT=()
if [ -d "$HOME/.config/opencode" ]; then
  PODMAN_CONFIG_MOUNT=(-v "$HOME/.config/opencode:/mnt/opencode-config:ro")
fi

# Mount each path inside /workspace. A single path keeps the original
# behaviour and is mounted directly at /workspace; with multiple paths, each
# one gets its own subdirectory named after the path's basename.
PODMAN_WORKSPACE_MOUNTS=()
declare -A USED_WORKSPACE_NAMES=()
if [ ${#TARGET_DIRS[@]} -eq 1 ]; then
  HOST_WORKSPACE_FOLDER="${TARGET_DIRS[0]}"
  PODMAN_WORKSPACE_MOUNTS+=(-v "${TARGET_DIRS[0]}:/workspace:cached")
else
  for TARGET_DIR in "${TARGET_DIRS[@]}"; do
    WORKSPACE_NAME=$(basename "$TARGET_DIR")
    if [ "$WORKSPACE_NAME" = "/" ] || [ -z "$WORKSPACE_NAME" ]; then
      WORKSPACE_NAME="root"
    fi

    # Avoid clashing subdirectories when two paths share a basename
    CANDIDATE="$WORKSPACE_NAME"
    n=2
    while [ -n "${USED_WORKSPACE_NAMES[$CANDIDATE]:-}" ]; do
      CANDIDATE="${WORKSPACE_NAME}-${n}"
      n=$((n + 1))
    done
    USED_WORKSPACE_NAMES[$CANDIDATE]=1

    PODMAN_WORKSPACE_MOUNTS+=(-v "$TARGET_DIR:/workspace/$CANDIDATE:cached")
    echo "Mounting $TARGET_DIR at /workspace/$CANDIDATE"
  done

  # Colon-separated list, matching the order of the workspace mounts
  HOST_WORKSPACE_FOLDER=$(IFS=:; echo "${TARGET_DIRS[*]}")
fi

# Determine the host user's podman socket
HOST_UID=$(id -u)
HOST_GID=$(id -g)
PODMAN_SOCK="/run/user/${HOST_UID}/podman/podman.sock"

# Verify the podman socket exists
if [ ! -S "$PODMAN_SOCK" ]; then
  echo "Error: Podman socket not found at $PODMAN_SOCK"
  echo "Ensure rootless podman is running: systemctl --user start podman.socket"
  exit 1
fi

echo "Starting opencode sandbox setup"

# ---------------------------------------------------------------------------
# Optional per-project RPM dependencies
#
# Place one of the following files in the project directory to declare extra
# packages that should be installed inside the sandbox. List the RPM package
# names under the "rpm_packages" key (aliases: rpms, packages, dependencies).
#
#   .opencode.toml          rpm_packages = ["gcc", "openssl-devel"]
#   .opencode-secure.toml
#   .opencode.yaml          rpm_packages:
#   .opencode-secure.yaml      - gcc
#   .opencode.yml              - openssl-devel
#   .opencode-secure.yml
# ---------------------------------------------------------------------------

PROJECT_MANIFESTS=()
for TARGET_DIR in "${TARGET_DIRS[@]}"; do
  for f in .opencode-secure.toml .opencode-secure.yaml .opencode-secure.yml \
           .opencode.toml .opencode.yaml .opencode.yml; do
    if [ -f "$TARGET_DIR/$f" ]; then
      PROJECT_MANIFESTS+=("$TARGET_DIR/$f")
      echo "Found project dependency manifest: $TARGET_DIR/$f"
      break
    fi
  done
done

PROJECT_RPMS=()
if [ ${#PROJECT_MANIFESTS[@]} -gt 0 ]; then
  # Isolated mode keeps modules in the current project off Python's import path.
  package_names=$(python3 -I - "${PROJECT_MANIFESTS[@]}" <<'PYTHON'
import re
import sys
from pathlib import Path

PACKAGE_KEYS = {"rpm_packages", "rpms", "packages", "dependencies"}
PACKAGE_NAME = re.compile(r"[A-Za-z0-9._+][A-Za-z0-9._+-]*")
MAX_BYTES = 1024 * 1024


def load_manifest(path):
    with path.open("rb") as stream:
        data = stream.read(MAX_BYTES + 1)
    if len(data) > MAX_BYTES:
        raise ValueError("manifest exceeds 1 MiB")
    if path.suffix == ".toml":
        try:
            import tomllib
        except ImportError:
            raise ValueError("TOML manifests require Python 3.11 or newer")
        return tomllib.loads(data.decode("utf-8"))

    try:
        import yaml
    except ImportError:
        raise ValueError("YAML manifests require PyYAML (Fedora: python3-pyyaml)")
    try:
        # A small input with aliases can expand into a much larger structure.
        if any(isinstance(token, yaml.AliasToken) for token in yaml.scan(data)):
            raise ValueError("YAML aliases are not supported")
        return yaml.safe_load(data)
    except yaml.YAMLError as error:
        raise ValueError(str(error)) from error


def package_names(table):
    for key, value in table.items():
        # A table can group declarations, e.g. [rpms] with a packages list.
        if isinstance(value, dict) and (key not in PACKAGE_KEYS or PACKAGE_KEYS.intersection(value)):
            yield from package_names(value)
        elif key in PACKAGE_KEYS:
            if not isinstance(value, list):
                raise ValueError(f"{key} must be a list of package names")
            for name in value:
                if not isinstance(name, str) or not PACKAGE_NAME.fullmatch(name):
                    raise ValueError(f"invalid RPM package name in {key}: {name!r}")
                yield name


packages = {}
for filename in sys.argv[1:]:
    try:
        manifest = load_manifest(Path(filename))
        if manifest is None:  # Empty YAML document
            continue
        if not isinstance(manifest, dict):
            raise ValueError("expected a mapping of keys to values")
        for name in package_names(manifest):
            packages[name] = None  # Deduplicate while preserving declaration order.
    except (OSError, ValueError, RecursionError) as error:
        sys.exit(f"Error reading {filename}: {error}")

for name in packages:
    print(name)
PYTHON
  ) || exit 1
  if [ -n "$package_names" ]; then
    mapfile -t PROJECT_RPMS <<< "$package_names"
    echo "Additional RPM packages to install: ${PROJECT_RPMS[*]}"
  fi
fi

cat <<'DOCKERFILE' > "$OPENCODE_WORKSPACE/Dockerfile.opencode-fedora"
FROM fedora:44

ARG BUILD_USER=opencodeuser
ARG BUILD_USER_ID=1000
ARG BUILD_GROUP_ID=1000

# Install minimal tooling. Use podman-remote instead of full podman —
# it talks to the host's podman socket and avoids needing nested
# user namespaces, CAP_SYS_ADMIN, or /dev/fuse inside the container.
# Create a user-owned ~/.config before Podman creates any file mount points there.
RUN dnf install -y \
    bash \
    curl \
    git \
    jq \
    gcc \
    glibc-devel \
    gdb \
    make \
    podman-remote \
    python3 \
    python3-lsp-server \
    socat \
    tar \
    gzip \
    vim \
    nodejs \
    npm \
    libcurl-devel \
    sqlite-devel \
    libpq-devel \
    && dnf clean all \
    && mkdir -p /etc/containers \
    && printf '[engine]\nactive_service = "host"\n\n[engine.service_destinations.host]\nuri = "unix:///run/podman/podman.sock"\n' \
       > /etc/containers/containers.conf \
    && ln -s /usr/bin/podman-remote /usr/bin/podman \
    && groupadd --gid $BUILD_GROUP_ID $BUILD_USER \
    && useradd --create-home --uid $BUILD_USER_ID --gid $BUILD_GROUP_ID $BUILD_USER \
    && mkdir -p /home/$BUILD_USER/.config /home/$BUILD_USER/.local/state \
    && chown -R $BUILD_USER:$BUILD_USER /home/$BUILD_USER

# Download a fresh OpenCode every time
ARG CACHEBUST=1
RUN curl -fsSL https://opencode.ai/v2/install | bash && \
    mv /root/.opencode/bin/opencode /usr/bin/opencode && \
    chmod +x /usr/bin/opencode
DOCKERFILE

# Install any project-specific RPM packages declared in the project directory
if [ ${#PROJECT_RPMS[@]} -gt 0 ]; then
  {
    echo "RUN dnf install -y \\"
    for pkg in "${PROJECT_RPMS[@]}"; do
      echo "    $pkg \\"
    done
    echo "    && dnf clean all"
  } >> "$OPENCODE_WORKSPACE/Dockerfile.opencode-fedora"
fi

cat <<'DOCKERFILE' >> "$OPENCODE_WORKSPACE/Dockerfile.opencode-fedora"
USER $BUILD_USER
WORKDIR /workspace

ENV PATH="/usr/bin:${PATH}"

ENTRYPOINT ["/bin/bash"]
DOCKERFILE

echo "Building the OpenCode Fedora image"
podman build --build-arg CACHEBUST=$(date +%s) -t opencode-fedora -f "$OPENCODE_WORKSPACE/Dockerfile.opencode-fedora" "$OPENCODE_WORKSPACE"
rm "$OPENCODE_WORKSPACE/Dockerfile.opencode-fedora"
echo "Built OpenCode Fedora image successfully"

echo "Starting opencode-secure sandbox"
podman run -it --rm \
  --userns=keep-id:uid=1000,gid=1000 \
  "${PODMAN_WORKSPACE_MOUNTS[@]}" \
  "${PODMAN_CONFIG_MOUNT[@]}" \
  -v "$OPENCODE_CONFIG_DIR":/home/opencodeuser/.opencode:cached \
  -v "$OPENCODE_LOCAL_DIR":/home/opencodeuser/.local/share/opencode:cached \
  "${PODMAN_CREDENTIALS_MOUNT[@]}" \
  -v "$PODMAN_SOCK":/run/podman/podman.sock \
  "${PODMAN_ENV_ARGS[@]}" \
  -e HOST_WORKSPACE_FOLDER="$HOST_WORKSPACE_FOLDER" \
  -w /workspace \
  --security-opt label=disable \
  --security-opt no-new-privileges \
  --pids-limit=4096 \
  opencode-fedora -ec '
    if [[ -d /mnt/opencode-config ]]; then
      # OpenCode needs a writable config directory for its own service.json.
      config="$HOME/.config/opencode"
      mkdir -p "$config"
      find /mnt/opencode-config -mindepth 1 -maxdepth 1 ! -name service.json \
        -exec ln -s -t "$config" -- {} +
    fi
    exec /bin/bash
  '
