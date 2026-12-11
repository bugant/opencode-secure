# opencode-secure

Runs [OpenCode](https://opencode.ai) inside a rootless, sandboxed Fedora
container using Podman, keeping the AI agent isolated from the host while
still giving it access to your project.

## Requirements

- Linux with `bash`
- Python 3 on the host if building the default image with a project dependency
  manifest. TOML requires Python 3.11 or newer; YAML requires PyYAML in the
  system Python or active virtual environment (`python3-pyyaml` on Fedora).
- Podman with the rootless socket enabled:

  ```sh
  systemctl --user start podman.socket
  ```

## Usage

```sh
./opencode-secure.sh /path/to/your/project
```

You can pass more than one path:

```sh
./opencode-secure.sh /path/to/frontend /path/to/backend
```

By default, the script:

1. Resolves the project paths to absolute paths.
2. Builds a Fedora image with OpenCode and the base tooling (git, gcc, make,
   python3, nodejs, podman-remote, etc.).
3. Starts a container with your project mounted at `/workspace`, a persistent
   OpenCode config at `~/.config/opencode-secure`, and the host's Podman
   socket, so OpenCode can manage containers as if it were running on the host.
4. Drops you into a shell inside the container (as an unprivileged user).

If `~/.config/opencode` exists on the host, the launcher mounts it read-only
at `/mnt/opencode-config` and links its contents into the container user's
`~/.config/opencode`. OpenCode loads your global settings there and creates
its own `service.json`. To change the shared settings, edit them on the host.

A single path is mounted directly at `/workspace`, as before. When you pass
several paths, each one is mounted in its own subdirectory named after the
path's basename, for example `/workspace/frontend` and `/workspace/backend`.
If two paths have the same basename, later ones get a numeric suffix such as
`backend-2`. Duplicate paths are ignored.

## Using a prepared image

Pass `--image IMAGE` before the project paths to start the sandbox from an
image that already contains OpenCode and your project's dependencies:

```sh
./opencode-secure.sh --image localhost/opencode-dev -- /path/to/project
```

The launcher passes the image directly to `podman run`, skipping the Fedora
image build and all project RPM manifests. Workspace mounts, `--env`, and
credential forwarding work as usual.

After a default launch, you can use `FROM localhost/opencode-fedora` in your
Containerfile to inherit OpenCode and the sandbox user. The launcher starts
`/bin/bash` as UID/GID `1000:1000` and mounts OpenCode's files under
`/home/opencodeuser`, so keep that user's writable home in the image.

## Forwarding environment variables

Use `--env NAME` before the project paths for each exported host variable you
want in the running container. For example:

```sh
export YOUR_VAR=foo ANOTHER_VAR=bar
./opencode-secure.sh --env YOUR_VAR --env ANOTHER_VAR -- /path/to/project
```

The `--` separator is optional. Pass names only; unset variables, `NAME=value`
arguments to `--env`, and wildcard patterns are rejected. Values are available
to OpenCode and the commands it runs. The launcher passes only the names to
`podman run` and does not add them as image build arguments.

## Using an AI gateway with a credentials file

Configure the gateway provider and models in your host OpenCode config first.
If the provider reads its key from `{file:~/.config/company-gateway/key}`,
start the sandbox with the matching path relative to your home directory:

```sh
./opencode-secure.sh --ai-gateway-credentials-file .config/company-gateway/key -- /path/to/project
```

Run `opencode` in the container shell. The option makes the selected file
available read-only at the same `~/` path, without mounting its parent directory
or putting the key in an environment variable. You can combine it with `--env`.
Pass the path to one existing, readable regular file under your home directory;
omit the leading `~/` and use the real path (no symlinks or `..` components).
Colons and newlines in the mount path are unsupported.

## Installing extra packages per project

Some projects need tools that aren't in the base image. To have the script
install additional RPM packages when the container is built, add a dependency
manifest to the project directory. When multiple paths are passed, the
manifests from all of them are merged. The script looks for (first match wins
per project):

- `.opencode-secure.toml`
- `.opencode-secure.yaml`
- `.opencode-secure.yml`
- `.opencode.toml`
- `.opencode.yaml`
- `.opencode.yml`

List the RPM package names under the `rpm_packages` key (`rpms`, `packages`,
and `dependencies` are accepted as aliases). Both TOML and YAML are supported:

```toml
# .opencode.toml
rpm_packages = ["gcc", "openssl-devel"]

# or under a table:
[rpms]
packages = ["gcc", "make"]
```

```yaml
# .opencode.yaml
rpm_packages:
  - gcc
  - openssl-devel
  - vim
```

Use a list of strings. Package names may contain ASCII letters, digits, `.`,
`_`, `+`, and `-`, but must not start with `-`. Both formats support comments
and multiline lists. Manifests are limited to 1 MiB; YAML aliases (`*anchor`)
are not supported. An invalid manifest or package name stops the launcher
before it builds the image. Valid names are deduplicated across projects and
passed to `dnf install` during the image build.

## Notes

- The default image is rebuilt on every launch so OpenCode is always up to date.
- The container runs with `--security-opt no-new-privileges`, a PID limit, and
  `--userns=keep-id`, so everything inside runs as your current user.
- The OpenCode config is shared via `~/.config/opencode-secure` so your setup
  persists between runs.
