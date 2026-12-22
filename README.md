# monolithic-dev-container/features

[Dev Container Features](https://containers.dev/implementors/features/) for the Monolithic Dev Container base image (`ghcr.io/monolithic-dev-container/base`). Each Feature installs one long-running service and registers it with the base image's supervisord or process-compose, so you pick the services you want in `devcontainer.json` and get fixes by bumping the Feature version.

| Feature | Registry | What it adds |
| --- | --- | --- |
| [`code-server`](src/code-server) | `ghcr.io/monolithic-dev-container/features/code-server` | code-server under supervisord, also in the base image's safe mode |
| [`sshd`](src/sshd) | `ghcr.io/monolithic-dev-container/features/sshd` | OpenSSH server under supervisord, key-only login, host keys made when the container first starts. Starts in a Kubernetes Pod too |
| [`docker-socket`](src/docker-socket) | `ghcr.io/monolithic-dev-container/features/docker-socket` | Docker CLI (compose, buildx) and an s6 relay from the host's Docker socket to `/var/run/docker.sock` as root:docker |
| [`encrypted-dirs`](src/encrypted-dirs) | `ghcr.io/monolithic-dev-container/features/encrypted-dirs` | Directories kept encrypted with gocryptfs, master key wrapped by age for SSH keys; autofs mounts `<name>.plain` on access (git worktrees and `excludePaths` left out; at the mount ceiling, mounts younger than `evictMinAgeSeconds` are kept), `crypt-*` commands by hand. Needs `/dev/fuse` and `SYS_ADMIN` |
| [`host-repos`](src/host-repos) | `ghcr.io/monolithic-dev-container/features/host-repos` | At start, wires repositories the host bind-mounts at their own paths: owners of masked dependency volumes, home-directory aliases, and `~/repos` rebuilt as links to every shared repository (`mdc-refresh-repos` does it by hand) |

## Usage

```jsonc
{
  "image": "ghcr.io/monolithic-dev-container/base@sha256:<digest>",
  "features": {
    "ghcr.io/monolithic-dev-container/features/code-server:1": {
      "port": "4035",
      "secretsFile": "~/.secrets/code-server.env"
    }
  }
}
```

`devcontainer-lock.json` pins each Feature by SHA-256; `devcontainer outdated` and `devcontainer upgrade` move it forward.

Options are written into the image when it is built and act as defaults. Every port a Feature listens on can also be changed when the container starts, by setting that Feature's port variable on the container (for example `MDC_CODE_SERVER_PORT`), with no rebuild.

### Without Dev Container tools at run time

Features are applied only when the image is built, and only by Dev Container tools such as `devcontainer build`; `docker build` or `docker compose build` of a Dockerfile does not apply them. So building and running are split into two layers:

1. **The finished image**: the base image plus the chosen Features, built with `devcontainer build` from one `devcontainer.json` (and its `devcontainer-lock.json`, which pins every Feature). It can be built in either of two places, and both give the same Features at the same versions:
   - **On each machine**: `devcontainer build --workspace-folder <folder with that devcontainer.json> --image-name mdc-features:local`
   - **In CI**: the same command in a workflow, which then publishes the image.
2. **The second layer**: each setup (VS Code on a Mac, Docker Compose on Linux, a Kubernetes Pod) has its own Dockerfile that starts `FROM` the finished image and adds only what belongs to that setup, such as the user and its UID. Compose builds that Dockerfile as before; a Pod runs the image built from it.

One value, `MDC_IMAGE`, says which finished image the second layer starts from, so switching between the two places changes nothing else:

```dockerfile
ARG MDC_IMAGE
FROM ${MDC_IMAGE}
# setup-specific layers, e.g. the user and its UID
```

```yaml
# docker-compose.yml
services:
  dev:
    build:
      args:
        MDC_IMAGE: ${MDC_IMAGE}
```

| Built | `MDC_IMAGE` |
| --- | --- |
| On this machine | `mdc-features:local` |
| In CI | the published image, pinned by digest (`<registry>/<name>@sha256:<digest>`) |

The entrypoint stays the base image's `/init`, so the services the Features added start under `docker run`, Compose and Pods alike. Run-time values go in as environment variables on the container, for example `MDC_CODE_SERVER_PORT`. `devcontainer.json` settings that only Dev Container tools apply at run time (`forwardPorts`, `containerEnv`, `mounts` and the like) do nothing there; give the same values as Compose keys, Pod fields or `docker run` flags.

## Contract with the base image

The base image writes a contract version to `/etc/mdc/contract`. Every Feature here checks it in `install.sh` and stops the build when the base is older than it needs. Contract 1 provides:

| Path | Used for |
| --- | --- |
| `/etc/supervisor/features.d/*.conf` | supervisord programs added by Features |
| `/etc/supervisor/safe.d/*.conf` | programs that also run in the base image's safe mode |
| `/etc/process-compose/features.d/*.yaml` | process-compose processes added by Features |

Your own repository's `workloads/supervisord/conf.d/*.conf` and `workloads/process-compose/*.yaml` are read after the Feature files, so the same `[program:<name>]` section with one key there overrides that key of a Feature's program. See the base image's README for details.

## code-server

| Option | Default | Meaning |
| --- | --- | --- |
| `version` | `4.151.0` | Version installed from the `.deb` on code-server's GitHub releases. The default is checked against a pinned SHA-256; other versions are not checked. |
| `port` | `4035` | Port code-server listens on, bound to `0.0.0.0`, unless `MDC_CODE_SERVER_PORT` is set on the container when it starts. |
| `secretsFile` | (empty) | File of `KEY=VALUE` lines loaded into code-server's environment when it starts, e.g. `~/.secrets/code-server.env` for tokens that must stay out of the repository and the image. The file is read line by line (never sourced), nothing is expanded, values are never logged, and it is made readable by its owner only. If it is missing or cannot be secured, code-server starts without it. |

code-server runs as `$UNAME` in `/home/$UNAME/$MDC_REPO_ROOT` with `--auth password`; set `PASSWORD` or `HASHED_PASSWORD` in the secrets file, or code-server uses the password in its own `~/.config/code-server/config.yaml`. Logs go to `/var/log/supervisor/code-server.log`.

| Variable on the container | Effect |
| --- | --- |
| `MDC_CODE_SERVER_PORT` | Port code-server listens on, read each time it starts (1 to 65535; otherwise it does not start). Overrides the `port` option. code-server also sees it as `CODE_SERVER_PORT`. |

## encrypted-dirs

| Option | Default | Meaning |
| --- | --- | --- |
| `autofsTimeout` | `300` | Seconds autofs keeps an unused `.plain` mounted. |
| `mountCeiling` | `100` | Most gocryptfs mounts at once through autofs. In `/etc/crypt-mount-ceiling`, which can be changed without a rebuild. |
| `evictMinAgeSeconds` | `60` | At the ceiling, the oldest mount is unmounted to admit a new one only if it is at least this old; otherwise the new mount is refused. `0` always evicts (the behaviour of 1.0.0). In `/etc/crypt-mount-evict-min-age`. |
| `excludePaths` | (empty) | Comma-separated paths, relative to the repository root, whose `.encrypted` directories are not mapped. In `/etc/crypt-autofs-exclude`, one per line; after changing it, run `/etc/s6-overlay/scripts/autofs-setup.sh` as root (it tells the running automount to read the map again). |
| `reaperIntervalSeconds` | `300` | How often the reaper unmounts `.plain` mounts that nothing uses. |

**Changed in 1.1.0:** at the ceiling, while every mount is younger than `evictMinAgeSeconds` (60 seconds by default), a new mount is refused instead of evicting the oldest. Right after a tool walked every `.plain` (an editor's file search, `rg --no-ignore`), a `.plain` you open can look empty for up to that long. Each refusal is logged to `/var/log/crypt-mount-ceiling.log` (kept to about 1 MiB, one older copy). Set `evictMinAgeSeconds` to `0` for the 1.0.0 behaviour. A repository that refers to `encrypted-dirs:1` without a lock file gets 1.1.0 at its next build. Git worktrees inside the repository are no longer mapped.

**Fixed in 1.1.1:** a refusal at the ceiling no longer starts several processes for each running gocryptfs process. It reads `/proc` with shell builtins, and after it finds that no mount is old enough, it keeps the time when the oldest one will be in `/run/crypt-mount-next-evict`; until then, refusals do not read `/proc` at all. With about 100 mounts, one refusal used several hundred processes, so a tool walking every `.plain` past the ceiling could exhaust the container and its VM.

| Variable on the container | Effect |
| --- | --- |
| `CRYPT_MOUNT_CEILING`, `CRYPT_EVICT_MIN_AGE_SECONDS` | Override the files above for the mount helper. A value that is not a whole number is logged and the file (or the default) is used. |

## Development

- `src/<id>/` holds `devcontainer-feature.json` and `install.sh`; `test/<id>/` holds `test.sh` (default options) and `scenarios.json` with one script per scenario.
- `.github/base-image` is the base image the tests build on, pinned by index digest. Bump it when a new base is published.
- Run the tests locally with the [Dev Container CLI](https://github.com/devcontainers/cli):

  ```sh
  export MDC_BASE_IMAGE="$(cat .github/base-image)"
  devcontainer features test --project-folder . --features code-server --base-image "$MDC_BASE_IMAGE"
  ```

## Checks and releases

| Workflow | When | What |
| --- | --- | --- |
| `validate.yml` | pull requests, `main` | Schema check of every `devcontainer-feature.json` (`devcontainers/action`, validate only) |
| `test.yml` | pull requests, `main`, by hand | `devcontainer features test` on `ubuntu-24.04` (amd64) and `ubuntu-24.04-arm` (arm64) |
| `forbidden-words.yml` | pull requests, `main` | Stages 1-2 of the clean-room check: every commit of every ref, and the tree of every branch, tag and the pull request's merge commit. It calls the shared `verify-published.yml` of `monolithic-dev-container/images`, pinned by commit SHA; the word list is the `FORBIDDEN_PATTERN` secret and is not stored here. |
| `release.yml` | a GitHub release is published | Runs the forbidden-word check and the tests again, publishes every Feature to GHCR with `devcontainers/action`, then checks each published Feature without credentials (manifest and annotations, and every file in its tar layer) with the same shared workflow. Packages take this repository's visibility (public). |

## License

MIT License. See [LICENSE](LICENSE).
