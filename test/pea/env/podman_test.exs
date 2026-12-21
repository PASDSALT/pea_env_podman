defmodule Pea.Env.PodmanTest do
  use ExUnit.Case, async: true

  @moduletag :podman

  alias Pea.Env.Podman

  @cache Path.join(System.tmp_dir!(), "pea_env_podman_conformance")

  use Pea.Env.ConformanceTest,
    env: {Podman, cache_dir: @cache},
    leftovers: &__MODULE__.leftovers/0

  @spec leftovers() :: [String.t()]
  def leftovers do
    sessions =
      case File.ls(Path.join(@cache, "sessions")) do
        {:ok, names} -> names
        {:error, :enoent} -> []
      end

    Enum.sort(sessions ++ Enum.filter(Podman.pods(), &String.contains?(&1, "conformance")))
  end
end

defmodule Pea.Env.PodmanDriverTest do
  use ExUnit.Case, async: true

  @moduletag :podman

  alias Pea.Env
  alias Pea.Env.ConformanceTest
  alias Pea.Env.Podman

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    dir = Path.expand(tmp_dir)
    root = Path.join(dir, "root")
    File.mkdir_p!(root)
    {:ok, dir: dir, root: root}
  end

  defp start!(root, opts \\ []) do
    {:ok, env} = Env.start({Podman, opts}, root: root, session_id: "s1")
    on_exit(fn -> Env.stop(env) end)
    env
  end

  defp sh(env, command), do: ConformanceTest.sh(env, command)

  defp volumes do
    {out, 0} = System.cmd("podman", ["volume", "ls", "--format", "{{.Name}}"])
    String.split(out, "\n", trim: true) |> Enum.sort()
  end

  describe "start" do
    test "session startup leaves no unexpected port exits", %{root: root, dir: dir} do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:ok, session} =
            Pea.start_session(
              model: Pea.Model.new(Pea.API.LocalMessages, "qwen3-8b"),
              root: root,
              env: {Podman, cache_dir: Path.join(dir, "cache")}
            )

          :ok = Pea.stop_session(session)
        end)

      refute log =~ "received unexpected message"
    end

    test "a root that is not a directory is an error", %{dir: dir} do
      missing = Path.join(dir, "missing")

      assert Env.start(Podman, root: missing, session_id: "s1") ==
               {:error, "#{missing} is not a directory"}
    end

    test "a missing image is an error", %{root: root} do
      assert {:error, "podman run exited " <> _} =
               Env.start({Podman, image: "localhost/pea-env-podman-missing:none"},
                 root: root,
                 session_id: "s1"
               )

      refute Enum.any?(Podman.pods(), &String.starts_with?(&1, "pea-s1-"))
    end

    test "stop removes the pod and the env's /tmp", %{dir: dir, root: root} do
      cache = Path.join(dir, "cache")

      {:ok, {Podman, state} = env} =
        Env.start({Podman, cache_dir: cache}, root: root, session_id: "s1")

      assert state.name in Podman.pods()
      :ok = Env.stop(env)

      refute state.name in Podman.pods()
      assert File.ls!(Path.join(cache, "sessions")) == []
    end
  end

  describe "isolation" do
    test "the network is off and only lo exists", %{root: root} do
      env = start!(root)

      assert {status, _} = sh(env, "curl -sS -m 5 -o /dev/null https://example.com/")
      assert status != 0
      assert sh(env, "ls /sys/class/net") == {0, "lo\n"}
    end

    @tag :network
    test "network: true reaches the internet", %{root: root} do
      env = start!(root, network: true)

      assert {0, _} = sh(env, "curl -sS -m 10 -o /dev/null https://example.com/")
    end

    test "files written in the root are yours on the host", %{root: root} do
      env = start!(root)
      {0, _} = sh(env, "echo hi > mine")

      assert File.stat!(Path.join(root, "mine")).uid == File.stat!(root).uid
    end
  end

  describe "kube" do
    @image "localhost/pea-env-podman:latest"

    defp kube!(dir, yaml) do
      path = Path.join(dir, "pod-#{System.unique_integer([:positive])}.yaml")
      File.write!(path, yaml)
      path
    end

    defp web(dir, extra \\ "") do
      kube!(dir, """
      apiVersion: v1
      kind: Pod
      metadata:
        name: app
      spec:
        containers:
          - name: web
            image: #{@image}
            command: ["sh", "-c", "mkdir -p /srv && echo hello > /srv/index.html && exec httpd -f -p 8080 -h /srv"]
      #{extra}
      """)
    end

    # A GET to 127.0.0.1:port every 100 ms until it answers.
    defp wait_for(port, path) do
      "for i in $(seq 100); do curl -sf http://127.0.0.1:#{port}#{path} && exit 0; sleep 0.1; done; echo down"
    end

    test "the pod's containers are reachable on localhost, with no internet", %{
      dir: dir,
      root: root
    } do
      env = start!(root, kube: web(dir))

      assert sh(env, wait_for(8080, "/index.html")) == {0, "hello\n"}
      assert {status, _} = sh(env, "curl -sS -m 5 -o /dev/null https://example.com/")
      assert status != 0
    end

    test "two sessions run the same file side by side", %{dir: dir, root: root} do
      path = web(dir)
      one = start!(root, kube: path)
      two = start!(root, kube: path)

      assert sh(one, wait_for(8080, "/index.html")) == {0, "hello\n"}
      assert sh(two, wait_for(8080, "/index.html")) == {0, "hello\n"}
    end

    test "init containers and emptyDir volumes, removed at stop", %{dir: dir, root: root} do
      path =
        kube!(dir, """
        apiVersion: v1
        kind: Pod
        metadata:
          name: app
        spec:
          volumes:
            - name: site
              emptyDir: {}
          initContainers:
            - name: seed
              image: #{@image}
              command: ["sh", "-c", "echo seeded > /srv/index.html"]
              volumeMounts: [{name: site, mountPath: /srv}]
          containers:
            - name: web
              image: #{@image}
              command: ["httpd", "-f", "-p", "8081", "-h", "/srv"]
              volumeMounts: [{name: site, mountPath: /srv}]
        """)

      before = volumes()
      {:ok, env} = Env.start({Podman, kube: path}, root: root, session_id: "s1")

      assert sh(env, wait_for(8081, "/index.html")) == {0, "seeded\n"}
      :ok = Env.stop(env)
      assert volumes() == before
    end

    test "a persistentVolumeClaim is kept across sessions", %{dir: dir, root: root} do
      claim = "pea-test-claim-#{Base.encode16(:crypto.strong_rand_bytes(10), case: :lower)}"
      on_exit(fn -> System.cmd("podman", ["volume", "rm", "-f", claim]) end)

      path =
        kube!(dir, """
        apiVersion: v1
        kind: Pod
        metadata:
          name: app
        spec:
          volumes:
            - name: data
              persistentVolumeClaim: {claimName: #{claim}}
          containers:
            - name: keeper
              image: #{@image}
              command: ["sh", "-c", "date >> /data/starts && exec sleep infinity"]
              volumeMounts: [{name: data, mountPath: /data}]
        """)

      {:ok, env} = Env.start({Podman, kube: path}, root: root, session_id: "s1")
      :ok = Env.stop(env)
      assert claim in volumes()

      {:ok, env} = Env.start({Podman, kube: path}, root: root, session_id: "s1")
      :ok = Env.stop(env)

      {out, 0} =
        System.cmd("podman", [
          "run",
          "--rm",
          "-v",
          "#{claim}:/data",
          @image,
          "wc",
          "-l",
          "/data/starts"
        ])

      assert out =~ ~r/^2 /
    end

    test "postgres from a Pod file", %{dir: dir, root: root} do
      path =
        kube!(dir, """
        apiVersion: v1
        kind: Pod
        metadata:
          name: app
        spec:
          volumes:
            - name: pgdata
              emptyDir: {}
          containers:
            - name: postgres
              image: docker.io/library/postgres:17-alpine
              env: [{name: POSTGRES_PASSWORD, value: dev}]
              volumeMounts: [{name: pgdata, mountPath: /var/lib/postgresql/data}]
        """)

      env = start!(root, kube: path)

      wait =
        "for i in $(seq 100); do (exec 3<>/dev/tcp/127.0.0.1/5432) 2>/dev/null && echo up && exit 0; sleep 0.1; done; echo down"

      assert sh(env, wait) == {0, "up\n"}
    end

    test "a container that exits with an error fails the start with its logs", %{
      dir: dir,
      root: root
    } do
      path =
        kube!(dir, """
        apiVersion: v1
        kind: Pod
        metadata:
          name: app
        spec:
          restartPolicy: Never
          containers:
            - name: broken
              image: #{@image}
              command: ["sh", "-c", "echo boom; exit 3"]
        """)

      assert {:error, "container broken exited 3: boom"} =
               Env.start({Podman, kube: path}, root: root, session_id: "s1")
    end

    test "userns: :keep_id runs commands as your uid", %{dir: dir, root: root} do
      path =
        kube!(dir, """
        apiVersion: v1
        kind: Pod
        metadata:
          name: app
        spec:
          containers:
            - name: idle
              image: #{@image}
              command: ["sleep", "infinity"]
        """)

      env = start!(root, kube: path, userns: :keep_id)
      {uid, 0} = System.cmd("id", ["-u"])

      assert sh(env, "id -u") == {0, uid}
    end

    test "a file without exactly one Pod is refused", %{dir: dir, root: root} do
      path = kube!(dir, "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: c\n")

      assert Env.start({Podman, kube: path}, root: root, session_id: "s1") ==
               {:error, "#{path} has 0 Pods, and :kube takes one"}
    end

    test "a file that isn't YAML is refused", %{dir: dir, root: root} do
      path = kube!(dir, "kind: [unclosed")

      assert {:error, message} = Env.start({Podman, kube: path}, root: root, session_id: "s1")
      assert message =~ "is not YAML"
    end
  end

  describe "mounts and files" do
    test "symlinks cannot reach unmounted host files", %{dir: dir, root: root} do
      outside = Path.join(dir, "host-only")
      File.mkdir_p!(outside)
      File.write!(Path.join(outside, "secret"), "host secret")
      File.ln_s!(outside, Path.join(root, "escape"))
      env = start!(root)

      assert Env.read(env, "escape/secret") == {:error, :enoent}
      assert Env.stat(env, "escape/secret") == {:error, :enoent}
      # mkdir may create the missing target in the image, never on the host.
      Env.write(env, "escape/secret", "replacement")
      Env.append(env, "escape/secret", "append")
      assert File.read!(Path.join(outside, "secret")) == "host secret"
    end

    test "directory and file aliases respect read-only mounts", %{dir: dir, root: root} do
      ro = Path.join(dir, "readonly")
      File.mkdir_p!(ro)
      File.write!(Path.join(ro, "f"), "kept")
      File.mkdir_p!(Path.join(root, ".git"))
      File.write!(Path.join(root, ".git/HEAD"), "kept")
      File.ln_s!(ro, Path.join(root, "alias"))
      File.ln_s!(".git", Path.join(root, "vcs-alias"))
      File.ln_s!(Path.join(ro, "f"), Path.join(root, "file-alias"))
      env = start!(root, read_only: [ro])

      for path <- ["alias/f", "vcs-alias/HEAD"] do
        assert Env.read(env, path) == {:ok, "kept"}
        assert Env.stat(env, path) == {:ok, %{type: :regular, size: 4}}
        assert Env.write(env, path, "changed") == {:error, :erofs}
        assert Env.append(env, path, "changed") == {:error, :erofs}
      end

      assert Env.append(env, "file-alias", "changed") == {:error, :erofs}
      # Atomic write replaces a leaf symlink, not its read-only referent.
      assert Env.write(env, "file-alias", "local") == {:ok, :replaced}
      assert File.read!(Path.join(ro, "f")) == "kept"
    end

    test "hostile former staging directory is never accessed on host", %{dir: dir, root: root} do
      outside = Path.join(dir, "host-stage")
      File.mkdir_p!(outside)
      File.write!(Path.join(outside, "sentinel"), "kept")
      env = start!(root)
      assert {0, _} = sh(env, "rm -rf /tmp/.pea-stage && ln -s #{outside} /tmp/.pea-stage")
      assert Env.write(env, "/opt/binary", <<0, 255, 10>>) == {:ok, :created}
      assert Env.append(env, "/opt/binary", <<128>>) == :ok
      assert Env.read(env, "/opt/binary") == {:ok, <<0, 255, 10, 128>>}
      assert File.ls!(outside) == ["sentinel"]
      assert File.read!(Path.join(outside, "sentinel")) == "kept"
    end

    test ".jj and .git are read-only by default", %{root: root} do
      File.mkdir_p!(Path.join(root, ".git"))
      File.write!(Path.join(root, ".git/HEAD"), "old\n")
      env = start!(root)

      assert {status, _} = sh(env, "echo new > .git/HEAD")
      assert status != 0
      assert Env.write(env, ".git/HEAD", "new\n") == {:error, :erofs}
      assert Env.read(env, ".git/HEAD") == {:ok, "old\n"}
    end

    test ":read_only and :read_write paths", %{dir: dir, root: root} do
      ro = Path.join(dir, "ro")
      rw = Path.join(dir, "rw")
      File.mkdir_p!(ro)
      File.mkdir_p!(rw)
      File.write!(Path.join(ro, "f"), "ro\n")
      env = start!(root, read_only: [ro], read_write: [rw])

      assert sh(env, "cat #{ro}/f") == {0, "ro\n"}
      assert Env.write(env, Path.join(ro, "f"), "x") == {:error, :erofs}
      assert {0, ""} = sh(env, "echo rw > #{rw}/f")
      assert File.read!(Path.join(rw, "f")) == "rw\n"
    end

    test "paths outside the mounts are the container's", %{root: root} do
      env = start!(root)

      assert {:ok, issue} = Env.read(env, "/etc/issue")
      assert issue =~ "Alpine"

      assert Env.write(env, "/opt/pea/note", "inside\n") == {:ok, :created}
      assert Env.write(env, "/opt/pea/note", "again\n") == {:ok, :replaced}
      assert Env.append(env, "/opt/pea/note", "more\n") == :ok
      assert sh(env, "cat /opt/pea/note") == {0, "again\nmore\n"}
      assert Env.read(env, "/opt/pea/note", 5) == {:ok, "again"}
      assert Env.stat(env, "/opt/pea/note") == {:ok, %{type: :regular, size: 11}}
      assert {:ok, %{type: :directory}} = Env.stat(env, "/opt/pea")
      assert Env.read(env, "/opt/pea/missing") == {:error, :enoent}
      assert Env.write(env, "/opt/pea", "x") == {:error, :eisdir}
    end

    test "files the commands write in the image are readable", %{root: root} do
      env = start!(root)
      {0, _} = sh(env, "echo kept > /root/note")

      assert sh(env, "cat /root/note") == {0, "kept\n"}
      assert Env.read(env, "/root/note") == {:ok, "kept\n"}
    end
  end
end
