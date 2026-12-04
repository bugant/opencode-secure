#!/bin/bash
# Usage: ./opencode-secure.sh /path/to/repo [/path/to/another/repo ...]
# set -e

if [ $# -eq 0 ]; then
  echo "Usage: $0 /path/to/your/project [/path/to/another/project ...]"
  exit 1
fi

# Resolve the provided paths to absolute paths and verify they are directories
TARGET_DIRS=()
declare -A SEEN_TARGET_DIRS=()
for path in "$@"; do
  if [ ! -d "$path" ]; then
    echo "Error: Directory '$path' does not exist."
    exit 1
  fi

  TARGET_DIR=$(realpath "$path") || {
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

PROJECT_RPMS=()
declare -A PROJECT_RPM_SEEN=()

get_project_rpms() {
  local target_dir="$1"
  local manifest=""
  local f
  for f in .opencode-secure.toml .opencode-secure.yaml .opencode-secure.yml \
           .opencode.toml .opencode.yaml .opencode.yml; do
    if [ -f "$target_dir/$f" ]; then
      manifest="$target_dir/$f"
      break
    fi
  done
  [ -z "$manifest" ] && return 0

  echo "Found project dependency manifest: $manifest"

  local name
  while IFS= read -r name; do
    [ -z "$name" ] && continue
    case "$name" in
      *[!a-zA-Z0-9._+-]*|"") continue ;;
    esac
    if [ -z "${PROJECT_RPM_SEEN[$name]:-}" ]; then
      PROJECT_RPM_SEEN[$name]=1
      PROJECT_RPMS+=("$name")
    fi
  done < <(awk '
    BEGIN { block = 0 }
    {
      line = $0
      if (block && $0 ~ /^[[:space:]]*\[[^]]*\]/) block = 0
      if (block && $0 ~ /^[[:space:]]*[a-zA-Z_][a-zA-Z0-9_]*[[:space:]]*[=:]/) block = 0
      if ($0 ~ /^[[:space:]]*(rpm_packages|rpms|packages|dependencies)[[:space:]]*[=:]/) {
        block = 1
        line = $0
      }
      if (!block) next

      if ($0 ~ /^[[:space:]]*-[[:space:]]+/) {
        item = $0
        sub(/^[[:space:]]*-[[:space:]]+/, "", item)
        sub(/[[:space:]]*#.*$/, "", item)
        gsub(/["'"'"']/, "", item)
        gsub(/[[:space:]]/, "", item)
        if (item != "") print item
        next
      }

      sub(/[[:space:]]*#.*$/, "", line)
      while (match(line, /["'"'"'][^"'"'"']*["'"'"']/)) {
        pkg = substr(line, RSTART + 1, RLENGTH - 2)
        gsub(/[[:space:]]/, "", pkg)
        if (pkg != "") print pkg
        line = substr(line, RSTART + RLENGTH)
      }
      while (match(line, /\[[^]]*\]/)) {
        arr = substr(line, RSTART, RLENGTH)
        gsub(/[][[:space:]"'"'"']/, "", arr)
        n = split(arr, t, ",")
        for (i = 1; i <= n; i++) if (t[i] != "") print t[i]
        line = substr(line, RSTART + RLENGTH)
      }
    }
  ' "$manifest")

  if [ ${#PROJECT_RPMS[@]} -gt 0 ]; then
    echo "Additional RPM packages to install: ${PROJECT_RPMS[*]}"
  fi
}

for TARGET_DIR in "${TARGET_DIRS[@]}"; do
  get_project_rpms "$TARGET_DIR"
done

cat <<'DOCKERFILE' > "$OPENCODE_WORKSPACE/Dockerfile.opencode-fedora"
FROM fedora:44

ARG BUILD_USER=opencodeuser
ARG BUILD_USER_ID=1000
ARG BUILD_GROUP_ID=1000

# Install minimal tooling. Use podman-remote instead of full podman —
# it talks to the host's podman socket and avoids needing nested
# user namespaces, CAP_SYS_ADMIN, or /dev/fuse inside the container.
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
    && mkdir -p /home/$BUILD_USER/.local/state \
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
  -v "$OPENCODE_CONFIG_DIR":/home/opencodeuser/.opencode:cached \
  -v "$OPENCODE_LOCAL_DIR":/home/opencodeuser/.local/share/opencode:cached \
  -v "$PODMAN_SOCK":/run/podman/podman.sock \
  -e HOST_WORKSPACE_FOLDER="$HOST_WORKSPACE_FOLDER" \
  -w /workspace \
  --security-opt label=disable \
  --security-opt no-new-privileges \
  --pids-limit=4096 \
  opencode-fedora
