# Pea.Env.Podman

**Pea.Env.Podman** is a rootless container environment driver for [Pea](https://github.com/PASDSALT/pea) (Pat's Elixir Agent). It implements `Pea.Env` using [Podman](https://podman.io) so every shell command and file tool in a Pea session runs inside one dedicated, session-scoped rootless pod—with its own container image, disposable root filesystem, and optional sidecar services (such as PostgreSQL or Redis) defined in a Kubernetes Pod YAML file.

By default, the workspace container mounts the session's workspace root read-write (with `.git` and `.jj` mounted read-only), provides a private `/tmp` directory, disables outbound networking, and removes the pod, its containers, any `emptyDir` volumes, and `/tmp` when the session stops.

> **Note:** Linux only—requires rootless `podman` on `PATH` and a built workspace image (`mix pea_env_podman.build`, which pulls `docker.io/library/alpine:3.22` and installs `bash`, GNU coreutils, `procps`, `util-linux`, `curl`, `git`, and supporting utilities). Containers share the host Linux kernel rather than running inside a hardware VM, and the session's `:root` directory is mounted read-write (except `.git` and `.jj` by default). As with any `Pea.Env` driver, the BEAM node itself, model API requests, and session storage stay on the host.

## Why this exists

Pea's built-in `Pea.Env.Local` runs tools directly on the host with no isolation, and host-filesystem sandboxes still rely on whatever OS packages and language toolchains happen to live on your host machine—and cannot spin up per-session sidecar services like a database or cache.

`Pea.Env.Podman` brings rootless container images and multi-container pods to Pea's session-scoped `Pea.Env` contract:

- **Reproducible toolchains, isolated per session.** Every session runs inside a container started from an image with a writable root filesystem that is discarded on stop, so packages installed or temporary files created during a session never pollute your host OS.
- **Sidecar services via Kubernetes Pod YAML.** Pass a single-Pod YAML file via `:kube` to start databases, caches, or test services alongside the workspace container on the same pod network—reachable on `127.0.0.1` even while outbound networking stays disabled.
- **In-container file operations and command handoff.** Pea's file tools (`Pea.Tool.Read`, `Pea.Tool.Write`, `Pea.Tool.Edit`) execute inside the workspace container's mount namespace rather than opening paths on the host, matching what `Pea.Tool.Bash` sees (returning `{:error, :erofs}` on read-only mounts). Timed-out foreground commands hand off cleanly to background tasks via `Pea.Env.handoff/3`.

## How it works

### Session pod and commands

`Pea.Env.Podman.start/1` creates one uniquely named `pea-*` pod (with `podman pod create`, or `podman kube play` when `:kube` is set) and starts a long-lived workspace container inside it. Each shell command runs via `podman exec` through `Pea.Env.Port`, supporting per-command process-group termination (`Pea.Env.kill/2`) and foreground-to-background handoff (`Pea.Env.handoff/3`).

File reads, writes, appends, and stats run inside the container over framed `podman exec -i` streams so host code never opens container-supplied paths. When the session stops, `Pea.Env.Podman.stop/1` forcefully removes the pod, all of its containers, any per-session `emptyDir` volumes, and the session's `/tmp` directory.

### Default mounts

| Path inside env | Access | Source |
| --- | --- | --- |
| `/` | Read-write | Container image layer (discarded on stop) |
| `/tmp` | Read-write | Private per-session directory under `:cache_dir` (deleted on stop) |
| Workspace `:root` | Read-write | Host `:root` directory mounted at the same path |
| `.git`, `.jj` inside `:root` | Read-only | Host VCS directories (set `vcs: :read_write` to allow writes) |
| `:read_only` paths | Read-only | Optional extra host paths mounted at the same path |
| `:read_write` paths | Read-write | Optional extra host paths mounted at the same path |

### Options

Configure `{Pea.Env.Podman, opts}` with any of:

- `:image` — workspace container image (defaults to `"localhost/pea-env-podman:latest"`, built by `mix pea_env_podman.build`). Custom images must provide `bash`, `setsid`, GNU coreutils, and `procps`.
- `:kube` — path to a Kubernetes YAML file containing one Pod. Each session receives a unique pod name and isolated `emptyDir` volumes (removed on stop), while `persistentVolumeClaim` volumes persist across sessions. Sidecar containers share the pod network (`127.0.0.1`), and if any container exits non-zero during startup, `Pea.Env.Podman.start/1` fails with its recent logs.
- `:network` — `false` by default (`--network none`, loopback `lo` only). Set `true` to use Podman's default network.
- `:read_only` / `:read_write` — lists of extra host paths mounted at the same path inside the workspace container.
- `:vcs` — `:read_only` (default) or `:read_write` for `.git` and `.jj` inside `:root`.
- `:userns` — `nil` (default: container root maps to your host user, so files written in `:root` belong to you on the host) or `:keep_id` (run inside the container under your host UID).
- `:env` — map of extra environment variables merged over the image's environment plus `LANG` and `TERM`.
- `:cache_dir` — host directory where per-session `/tmp` directories are created (defaults to `Pea.Env.Podman.cache_dir/0`, respecting `XDG_CACHE_HOME`).
- `:setup` — standard `Pea.Env` option running a one-time bash command in `:root` before the session's first turn.

### Isolation limits

Rootless Podman provides container and namespace isolation, not hardware virtualization. Containers share the host Linux kernel, can modify files inside the writable `:root` workspace and any `:read_write` mounts, and can read any `:read_only` mounts. No independent security assessment has been performed.

## Try it

### Prerequisites

Requires Linux with rootless `podman` on `PATH`, Elixir 1.20 or later, and Erlang/OTP 29 (verified on rootless Podman 6.2.1, Elixir 1.20.4, and OTP 29). Confirm Podman is running rootless and build the default workspace image once:

```sh
podman info --format '{{.Host.Security.Rootless}}'   # true
mix pea_env_podman.build
```

Building the default image pulls `docker.io/library/alpine:3.22` and its packages (pass `--tag <name>` to build under a custom tag).

### Install

Add `:pea` and `:pea_env_podman` to your `mix.exs` dependencies:

```elixir
def deps do
  [
    {:pea, github: "PASDSALT/pea", tag: "v0.1.0"},
    {:pea_env_podman, github: "PASDSALT/pea_env_podman", tag: "v0.1.0"}
  ]
end
```

### Run the standalone offline example (no `llama-server` or API keys needed)

From a checkout of this repository, after building the default workspace image (`mix pea_env_podman.build`), run [examples/offline.exs](examples/offline.exs). It creates a disposable temp workspace and cache directory, runs a `:setup` command inside a real Podman pod, verifies in-container file reads/writes and a shell command, confirms session cleanup, and starts and stops a Pea session—making no model calls:

```sh
mix deps.get --check-locked
mix run examples/offline.exs
```

### Use in a Pea session

Pass `Pea.Env.Podman` as the session's `:env`. The snippet below mounts the current working directory (`File.cwd!()`) as the session's writable workspace root and stops immediately without making a model call:

```elixir
{:ok, session} =
  Pea.start_session(
    model: Pea.Model.new(Pea.API.LlamaCpp, "qwen3-8b"),
    root: File.cwd!(),
    tools: [Pea.Tool.Read, Pea.Tool.Write, Pea.Tool.Edit, Pea.Tool.Bash],
    env: Pea.Env.Podman
  )

:ok = Pea.stop_session(session)
```

To run sidecar services alongside the workspace container—reachable on `127.0.0.1` inside the pod—pass a single-Pod Kubernetes YAML file via `:kube`:

```elixir
{:ok, session} =
  Pea.start_session(
    model: Pea.Model.new(Pea.API.LlamaCpp, "qwen3-8b"),
    root: File.cwd!(),
    tools: [Pea.Tool.Read, Pea.Tool.Write, Pea.Tool.Edit, Pea.Tool.Bash],
    env: {Pea.Env.Podman, kube: "dev/pod.yaml"}
  )

:ok = Pea.stop_session(session)
```

See Pea's [Environments](https://github.com/PASDSALT/pea/blob/v0.1.0/guides/topics/environments.md) and [How to run a session in an env](https://github.com/PASDSALT/pea/blob/v0.1.0/guides/howtos/how-to-run-a-session-in-an-env.md) guides for more on session environments and sharing an env with subagents.

### Run the test suite

From a checkout of this repository:

```sh
PEA_PODMAN_TESTS=unit mix test    # 6 file I/O unit tests (no Podman needed)
mix test                          # 48 tests (unit + Podman integration & conformance)
mix test --include network        # 49 tests (also connects to example.com)
```

- **Unit mode (`PEA_PODMAN_TESTS=unit`)** runs 6 file-transport tests using a local shell shim—no Podman installation or container images required (this checks file I/O semantics, not mount isolation). Run `PEA_PODMAN_TESTS=unit mix check` to execute formatting (`format --check-formatted`), strict compilation (`compile --warnings-as-errors`), `credo --strict`, ExDoc (`docs --warnings-as-errors`), unit tests, and Dialyzer without Podman.
- **Default integration suite (`mix test`)** runs 48 tests—including `Pea.Env.ConformanceTest`, real rootless Podman isolation, volume lifecycle, and PostgreSQL sidecar tests—excluding the 1 opt-in network test. It requires the built default workspace image (`localhost/pea-env-podman:latest`) and `docker.io/library/postgres:17-alpine`.
- **Network test (`mix test --include network`)** adds 1 opt-in test (49 total) verifying `network: true` against `example.com`.

## License and dependencies

The MIT License covers Pea.Env.Podman's original code, Containerfile, tests, examples, and documentation in this repository.

Mix fetches dependencies separately, each under its own license:

- **Runtime:** [pea](https://github.com/PASDSALT/pea) (MIT, pinned at `v0.1.0`), [nimble_options](https://hex.pm/packages/nimble_options) (Apache 2.0), [yaml_elixir](https://hex.pm/packages/yaml_elixir) (MIT, with transitive dependency [yamerl](https://hex.pm/packages/yamerl), BSD 2-Clause), and [jason](https://hex.pm/packages/jason) (Apache 2.0), along with Pea's Hex dependencies.
- **Development and test:** [credo](https://hex.pm/packages/credo) (MIT), [dialyxir](https://hex.pm/packages/dialyxir) (Apache 2.0), and [ex_doc](https://hex.pm/packages/ex_doc) (Apache 2.0).
