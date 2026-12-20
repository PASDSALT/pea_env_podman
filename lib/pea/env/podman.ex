defmodule Pea.Env.Podman do
  @options [
    image: [
      type: :string,
      default: "localhost/pea-env-podman:latest",
      doc: "The workspace image. `mix pea_env_podman.build` builds the default."
    ],
    network: [
      type: :boolean,
      default: false,
      doc: "Whether the pod has a network. Without one it has only `lo`."
    ],
    read_only: [
      type: {:list, :string},
      default: [],
      doc: "Host paths mounted read-only at the same path."
    ],
    read_write: [
      type: {:list, :string},
      default: [],
      doc: "Host paths mounted read-write at the same path."
    ],
    vcs: [
      type: {:in, [:read_only, :read_write]},
      default: :read_only,
      doc: "How `.jj` and `.git` in the root are mounted."
    ],
    env: [
      type: {:map, :string, :string},
      default: %{},
      doc: "Environment variables, over the image's and `LANG` and `TERM`."
    ],
    userns: [
      type: {:in, [nil, :keep_id]},
      default: nil,
      doc:
        "The pod's user namespace. `nil` maps root inside to you. " <>
          "`:keep_id` runs as your uid inside."
    ],
    cache_dir: [
      type: :string,
      doc: "Where each env's `/tmp` lives on the host. Defaults to `cache_dir/0`."
    ],
    kube: [
      type: :string,
      doc: "A Kubernetes YAML file with one Pod. See the Pod YAML section."
    ]
  ]

  @moduledoc """
  Runs a session's commands and file operations in one rootless podman pod per
  session.

  `start/1` creates a pod and a workspace container in it. The container idles, and
  each command is a `podman exec`. Files in `/tmp` and in the container, processes
  started with `&`, and `ps` last until the session stops. `stop/1` removes the pod.

      Pea.start_session(
        model: model,
        root: "/home/me/app",
        tools: [Pea.Tool.Read, Pea.Tool.Write, Pea.Tool.Edit, Pea.Tool.Bash],
        env: {Pea.Env.Podman, read_only: ["/home/me/reference"]}
      )

  ## Image

  The default image is Alpine with bash, coreutils, procps, util-linux, curl, git and
  busybox-extras.
  Build it once.

  ```sh
  mix pea_env_podman.build
  ```

  `:image` takes another. It needs `bash`, `setsid`, GNU coreutils and procps.

  ## Mounts

  | Path | Inside |
  | ---- | ------ |
  | `/` | the image, writable, removed at `stop/1` |
  | `/tmp` | read-write, the env's own, removed at `stop/1` |
  | the root | read-write from the host, at the same path |
  | `.jj` and `.git` in the root | read-only with `vcs: :read_only` |
  | each `:read_only` path | read-only from the host |
  | each `:read_write` path | read-write from the host |

  `/tmp` is a directory under `:cache_dir`, one per session.

  ## Files

  `Pea.Env.read/3`, `Pea.Env.write/3`, `Pea.Env.append/3` and `Pea.Env.stat/2`
  run inside the workspace container, including for mounted paths. A write to a read-only mount is `{:error, :erofs}`.

  ## Pod YAML

  `:kube` takes a Kubernetes YAML file with one Pod. `start/1` creates the pod
  with `podman kube play`, then adds the workspace container to it. The pod's
  containers share its network, so commands reach them on `127.0.0.1`.

      env: {Pea.Env.Podman, kube: "dev/pod.yaml"}

  ```yaml
  apiVersion: v1
  kind: Pod
  metadata:
    name: app
  spec:
    containers:
      - name: cache
        image: docker.io/library/redis:7-alpine
  ```

  Each session's pod gets a name of its own. The file's other settings stand:
  containers, init containers, users, capabilities and volumes. An `emptyDir`
  volume is removed at `stop/1`. A `persistentVolumeClaim` is a named volume kept
  across sessions. A container that has exited with an error when the workspace
  starts fails the start with its logs. `:network` and `:userns` apply to the pod.

  ## Network

  The network is off by default. The pod has only `lo`. With `network: true`, the
  pod has podman's default network.

  ## User

  Root in the container maps to your user. Files written in the root are yours on
  the host. With `userns: :keep_id`, commands run as your uid inside.

  ## Options

  #{NimbleOptions.docs(@options)}
  """

  @behaviour Pea.Env

  alias Pea.Env.Port, as: EnvPort

  @prefix "pea-"

  # Each command's pgid, written by the command itself, read by kill/2.
  @pgid_dir ".pea-pgid"

  @vcs [".jj", ".git"]

  defstruct [:name, :container, :root, :dir, :mounts, :podman, volumes: []]

  @typedoc "A mount: the host path, the container path, and its access."
  @type mount :: {source :: Path.t(), dest :: Path.t(), :ro | :rw}

  @typedoc "A started env's state."
  @type t :: %__MODULE__{
          name: String.t(),
          container: String.t(),
          root: Path.t(),
          dir: Path.t(),
          mounts: [mount()],
          podman: Path.t(),
          volumes: [String.t()]
        }

  @doc """
  Returns the default `:cache_dir`, `pea_env_podman` in the user cache.

  `XDG_CACHE_HOME` moves it.
  """
  @spec cache_dir() :: Path.t()
  def cache_dir, do: :filename.basedir(:user_cache, "pea_env_podman")

  @doc """
  Creates the pod and the workspace container over `:root`.

  Returns `{:error, text}` when `podman` is missing, the root is not a directory,
  or podman fails. Raises `NimbleOptions.ValidationError` for an invalid option.

  ## Examples

      Pea.Env.start({Pea.Env.Podman, []}, root: "/home/me/app", session_id: "s1")
      #=> {:ok, {Pea.Env.Podman, %Pea.Env.Podman{...}}}
  """
  @impl Pea.Env
  @spec start(keyword()) :: {:ok, t()} | {:error, String.t()}
  def start(opts) when is_list(opts) do
    {base, opts} = Keyword.split(opts, [:root, :session_id])
    opts = NimbleOptions.validate!(opts, @options)
    root = base |> Keyword.fetch!(:root) |> Path.expand()
    name = @prefix <> slug(Keyword.get(base, :session_id, "env")) <> "-#{unique()}"

    with :ok <- directory(root),
         {:ok, podman} <- executable(),
         {:ok, dir} <- session_dir(opts, name) do
      state = %__MODULE__{
        name: name,
        container: name <> "-ws",
        root: root,
        dir: dir,
        mounts: mounts(root, dir, opts),
        podman: podman
      }

      state = %{state | volumes: empty_dirs(opts[:kube], name)}

      case create(state, opts) do
        :ok ->
          {:ok, state}

        {:error, text} ->
          stop(state)
          {:error, text}
      end
    end
  end

  @doc """
  Starts `command` with bash in the workspace container, in `cwd`.

  See `c:Pea.Env.run/3`.
  """
  @impl Pea.Env
  def run(%__MODULE__{} = state, command, cwd) do
    id = "c#{unique()}"
    file = "/tmp/#{@pgid_dir}/#{id}"

    inner =
      ~s(echo $$ > #{file}; exec 0</dev/null 2>&1; bash -c "$1"; s=$?; rm -f #{file}; exit $s)

    EnvPort.run(
      state.podman,
      ["exec", "-w", cwd, state.container, "setsid", "-w", "bash", "-c", inner, "_", command],
      kill: fn _os_pid -> kill_group(state, id, 40) end
    )
  end

  @doc """
  Kills a command's process group in the container.

  The command writes its pgid to a file in `/tmp`. The kill runs in the container.
  """
  @impl Pea.Env
  def kill(_state, handle), do: EnvPort.kill(handle)

  @doc """
  Sends a running command's later messages to `pid`.

  See `c:Pea.Env.handoff/3`.
  """
  @impl Pea.Env
  def handoff(_state, handle, pid), do: EnvPort.handoff(handle, pid)

  @impl Pea.Env
  def read(state, path, max_bytes), do: read_inside(state, path, max_bytes)

  @impl Pea.Env
  def write(state, path, contents), do: write_inside(state, path, contents, :write)

  @impl Pea.Env
  def append(state, path, contents), do: write_inside(state, path, contents, :append)

  @impl Pea.Env
  def stat(state, path), do: stat_inside(state, path)

  @impl Pea.Env
  def root(%__MODULE__{root: root}), do: root

  @doc """
  Removes the pod, its containers and the env's `/tmp`.
  """
  @impl Pea.Env
  def stop(%__MODULE__{} = state) do
    _ = podman(state, ["pod", "rm", "-f", "-t", "0", state.name])
    Enum.each(state.volumes, &podman(state, ["volume", "rm", "-f", &1]))
    _ = File.rm_rf(state.dir)
    :ok
  end

  @doc "Lists the pods whose names start with `pea-`."
  @spec pods() :: [String.t()]
  def pods do
    case control("podman", ["pod", "ls", "--format", "{{.Name}}"]) do
      {out, 0} ->
        out |> String.split("\n", trim: true) |> Enum.filter(&String.starts_with?(&1, @prefix))

      _ ->
        []
    end
  end

  ## Start

  defp directory(root) do
    if File.dir?(root), do: :ok, else: {:error, "#{root} is not a directory"}
  end

  defp executable do
    case System.find_executable("podman") do
      nil -> {:error, "podman is not on the PATH"}
      path -> {:ok, path}
    end
  end

  defp session_dir(opts, name) do
    dir = Path.join([opts[:cache_dir] || cache_dir(), "sessions", name])

    with :ok <- File.mkdir_p(Path.join([dir, "tmp", @pgid_dir])),
         :ok <- File.chmod(Path.join(dir, "tmp"), 0o1777) do
      {:ok, dir}
    else
      {:error, reason} -> {:error, "#{dir} could not be made: #{:file.format_error(reason)}"}
    end
  end

  defp slug(id), do: String.replace(id, ~r/[^A-Za-z0-9_.-]/, "_")
  defp unique, do: System.unique_integer([:positive])

  defp mounts(root, dir, opts) do
    List.flatten([
      {Path.join(dir, "tmp"), "/tmp", :rw},
      {root, root, :rw},
      vcs(root, opts[:vcs]),
      Enum.map(opts[:read_only], &{Path.expand(&1), Path.expand(&1), :ro}),
      Enum.map(opts[:read_write], &{Path.expand(&1), Path.expand(&1), :rw})
    ])
  end

  defp vcs(_root, :read_write), do: []

  defp vcs(root, :read_only) do
    for dir <- @vcs, path = Path.join(root, dir), File.exists?(path), do: {path, path, :ro}
  end

  defp create(state, opts) do
    network = if opts[:network], do: [], else: ["--network", "none"]
    userns = if opts[:userns] == :keep_id, do: ["--userns=keep-id"], else: []

    volumes =
      Enum.flat_map(state.mounts, fn
        {source, dest, :rw} -> ["-v", "#{source}:#{dest}"]
        {source, dest, :ro} -> ["-v", "#{source}:#{dest}:ro"]
      end)

    env =
      %{"LANG" => "C.UTF-8", "TERM" => "dumb"}
      |> Map.merge(opts[:env])
      |> Enum.sort()
      |> Enum.flat_map(fn {key, value} -> ["-e", "#{key}=#{value}"] end)

    with :ok <- pod(state, opts[:kube], userns, network),
         :ok <-
           podman(
             state,
             ["run", "-d", "--pod", state.name, "--name", state.container] ++
               volumes ++
               env ++
               ["-w", state.root, "--stop-signal", "KILL", "--init", opts[:image]] ++
               ["sleep", "infinity"]
           ) do
      running(state)
    end
  end

  ## The pod

  defp pod(state, nil, userns, network) do
    podman(state, ["pod", "create", "--name", state.name] ++ userns ++ network)
  end

  defp pod(state, path, userns, network) do
    kube = Path.join(state.dir, "pod.json")

    with {:ok, docs} <- read_kube(path),
         {:ok, docs} <- rename(docs, path, state.name),
         :ok <- File.write(kube, Enum.map_join(docs, "---\n", &(Jason.encode!(&1) <> "\n"))) do
      podman(state, ["kube", "play", "--start"] ++ userns ++ network ++ [kube])
    end
  end

  defp read_kube(path) do
    case YamlElixir.read_all_from_file(path) do
      {:ok, docs} -> {:ok, Enum.reject(docs, &is_nil/1)}
      {:error, error} -> {:error, "#{path} is not YAML: #{Exception.message(error)}"}
    end
  end

  # Every session's pod has its own name. Container names follow the pod's. Podman
  # names an emptyDir volume after the YAML's volume, so those get the pod's name too.
  defp rename(docs, path, name) do
    case Enum.count(docs, &match?(%{"kind" => "Pod"}, &1)) do
      1 ->
        {:ok,
         Enum.map(docs, fn
           %{"kind" => "Pod"} = doc ->
             doc
             |> put_in([Access.key("metadata", %{}), "name"], name)
             |> Map.update("spec", %{}, &rename_empty_dirs(&1, name))

           doc ->
             doc
         end)}

      count ->
        {:error, "#{path} has #{count} Pods, and :kube takes one"}
    end
  end

  defp rename_empty_dirs(spec, name) do
    dirs = for %{"name" => vol, "emptyDir" => _} <- spec["volumes"] || [], do: vol
    new = fn vol -> if vol in dirs, do: "#{name}-#{vol}", else: vol end

    containers = fn list -> Enum.map(list || [], &rename_mounts(&1, new)) end

    spec
    |> Map.update("volumes", [], fn vols -> Enum.map(vols, &Map.update(&1, "name", nil, new)) end)
    |> Map.update("containers", [], containers)
    |> Map.update("initContainers", [], containers)
  end

  defp rename_mounts(container, new) do
    Map.update(container, "volumeMounts", [], fn mounts ->
      Enum.map(mounts, &Map.update(&1, "name", nil, new))
    end)
  end

  # The emptyDir volumes podman makes for this session's pod, for stop/1.
  defp empty_dirs(nil, _name), do: []

  defp empty_dirs(path, name) do
    with {:ok, docs} <- read_kube(path),
         %{"spec" => spec} <- Enum.find(docs, &match?(%{"kind" => "Pod"}, &1)) do
      for %{"name" => vol, "emptyDir" => _} <- spec["volumes"] || [], do: "#{name}-#{vol}"
    else
      _ -> []
    end
  end

  # A container that has exited with an error fails the start.
  defp running(state) do
    format = "{{.Names}} {{.State}} {{.ExitCode}}"

    case control(
           state.podman,
           ["ps", "-a", "--filter", "pod=#{state.name}", "--format", format]
         ) do
      {out, 0} ->
        out
        |> String.split("\n", trim: true)
        |> Enum.map(&String.split/1)
        |> Enum.find(fn [_name, state, code] -> state == "exited" and code != "0" end)
        |> failed(state)

      {out, status} ->
        {:error, "podman ps exited #{status}: #{String.trim(out)}"}
    end
  end

  defp failed(nil, _state), do: :ok

  defp failed([name, _state, code], state) do
    {logs, _status} =
      control(state.podman, ["logs", "--tail", "20", name])

    container = String.replace_prefix(name, state.name <> "-", "")
    {:error, "container #{container} exited #{code}: #{String.trim(logs)}"}
  end

  ## Commands

  defp kill_group(state, id, tries) do
    case File.read(Path.join([state.dir, "tmp", @pgid_dir, id])) do
      {:ok, pgid} ->
        _ =
          podman(state, ["exec", state.container, "kill", "-KILL", "--", "-" <> String.trim(pgid)])

        :ok

      {:error, _reason} when tries > 0 ->
        Process.sleep(25)
        kill_group(state, id, tries - 1)

      {:error, _reason} ->
        :ok
    end
  end

  ## Files

  # Resolve every path in the container mount namespace. Never open a path
  # supplied by the container (including staging paths) on the host.
  defp read_inside(state, path, max_bytes) do
    {script, args} =
      case max_bytes do
        :all -> {~s(cat -- "$1"), [path]}
        n when is_integer(n) and n > 0 -> {~s(head -c "$2" -- "$1"), [path, to_string(n)]}
      end

    # Encoding also prevents successful CLI diagnostics on merged stderr from
    # silently becoming file contents. Malformed transport fails closed.
    case exec(state, "set -o pipefail; " <> script <> " | base64 -w0", args) do
      {out, 0} ->
        case Base.decode64(out) do
          {:ok, bytes} -> {:ok, bytes}
          :error -> {:error, :eio}
        end

      {out, _status} ->
        {:error, posix(out)}
    end
  end

  defp write_inside(state, path, contents, mode) do
    bytes = IO.iodata_to_binary(contents)

    script =
      case mode do
        :write ->
          ~S"""
          parent=${1%/*}; parent=${parent:-/}
          mkdir -p -- "$parent" || exit
          if test -d "$1"; then echo 'Is a directory'; exit 1; fi
          result=c
          mode=
          if test -e "$1"; then
            mode=$(stat -L -c '%a' -- "$1") || exit
            result=r
          fi
          tmp=$(mktemp -- "$parent/.pea-XXXXXXXXXX") || exit
          trap 'rm -f -- "$tmp"' EXIT
          head -c "$2" > "$tmp" || exit
          if test -n "$mode"; then
            chmod "$mode" -- "$tmp" || exit
          else
            chmod =rw -- "$tmp" || exit
          fi
          sync -f -- "$tmp" || exit
          mv -fT -- "$tmp" "$1" || exit
          echo "$result"
          """

        :append ->
          ~S|parent=${1%/*}; mkdir -p -- "${parent:-/}" && head -c "$2" >> "$1"|
      end

    # Consume the whole transport frame before touching the filesystem. An
    # early file error must not close stdin while the port is still writing,
    # which can cause EPIPE and discard the command's POSIX diagnostic.
    framed =
      "IFS= read -r payload || exit; " <>
        "pea_file_io() {\n" <>
        script <>
        "\n}; " <>
        ~S(printf '%s' "$payload" | base64 -d | pea_file_io "$@")

    input = Base.encode64(bytes) <> "\n"

    case {exec(state, framed, [path, to_string(byte_size(bytes))], input), mode} do
      {{"r\n", 0}, :write} -> {:ok, :replaced}
      {{"c\n", 0}, :write} -> {:ok, :created}
      {{_out, 0}, :append} -> :ok
      {{out, _status}, _mode} -> {:error, posix(out)}
    end
  end

  defp stat_inside(state, path) do
    case exec(state, ~s(stat -L -c '%F %s' -- "$1"), [path]) do
      {out, 0} ->
        [size | kind] = out |> String.trim() |> String.split(" ") |> Enum.reverse()

        {:ok,
         %{type: type(kind |> Enum.reverse() |> Enum.join(" ")), size: String.to_integer(size)}}

      {out, _status} ->
        {:error, posix(out)}
    end
  end

  defp type("regular" <> _), do: :regular
  defp type("directory"), do: :directory
  defp type(_kind), do: :other

  defp posix(out) do
    cond do
      out =~ "No such file" -> :enoent
      out =~ "Is a directory" -> :eisdir
      out =~ "Not a directory" -> :enotdir
      out =~ "mkdir:" and out =~ "File exists" -> :enotdir
      out =~ "Permission denied" -> :eacces
      out =~ "Read-only" -> :erofs
      true -> :eio
    end
  end

  # Encoded stdin/stdout avoid shared staging, argv size limits, and NUL loss.
  # No TTY: the transport does not translate newlines.
  defp exec(state, script, args, input \\ "") do
    # A failed exec may close stdin before consuming a large write (EPIPE).
    # Trap port exits in a worker, without changing the caller's process flags.
    Task.async(fn ->
      Process.flag(:trap_exit, true)
      exec_port(state, script, args, input)
    end)
    |> Task.await(:infinity)
  end

  defp exec_port(state, script, args, input) do
    port =
      Port.open({:spawn_executable, state.podman}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        args: ["exec", "-i", state.container, "env", "LC_ALL=C", "bash", "-c", script, "_" | args]
      ])

    try do
      try do
        if input != "", do: Port.command(port, input)
      rescue
        # The port can exit between opening it and sending stdin.
        ArgumentError -> :ok
      end

      collect(port, [])
    after
      try do
        Port.close(port)
      rescue
        ArgumentError -> :ok
      end
    end
  end

  defp collect(port, chunks) do
    receive do
      {^port, {:data, bytes}} ->
        collect(port, [bytes | chunks])

      {^port, {:exit_status, status}} ->
        {chunks |> Enum.reverse() |> IO.iodata_to_binary(), status}

      {:EXIT, ^port, _reason} ->
        {chunks |> Enum.reverse() |> IO.iodata_to_binary(), 1}

      {:EXIT, _parent, reason} ->
        exit(reason)
    end
  end

  # The session owner traps exits. Keep the short-lived CLI ports in a
  # separate local process so their normal exits stay out of its mailbox.
  defp control(executable, args) do
    :erpc.call(node(), fn -> System.cmd(executable, args, stderr_to_stdout: true) end, %{
      always_spawn: true
    })
  end

  defp podman(state, args) do
    case control(state.podman, args) do
      {_out, 0} -> :ok
      {out, status} -> {:error, "podman #{hd(args)} exited #{status}: #{String.trim(out)}"}
    end
  end
end
