defmodule Pea.Env.PodmanIOTest do
  use ExUnit.Case, async: true

  alias Pea.Env.Podman

  @moduletag :tmp_dir

  # This shim executes the actual IO scripts locally. It tests transport and
  # semantics, NOT mount isolation; that requires the :podman integration tests.
  setup %{tmp_dir: dir} do
    dir = Path.expand(dir)
    shim = Path.join(dir, "podman")

    File.write!(shim, """
    #!/bin/sh
    test "$1" = exec && test "$2" = -i || exit 99
    shift 3
    exec "$@"
    """)

    File.chmod!(shim, 0o700)
    state = %Podman{podman: shim, container: "test", dir: "/nonexistent-stage", mounts: []}
    {:ok, state: state, path: Path.join(dir, "nested/file '$;\n")}
  end

  test "binary and large iodata round trips without argv or staging", %{state: state, path: path} do
    bytes = :binary.copy(<<0, 255, 128, 13, 10>>, 300_000)
    assert Podman.write(state, path, [bytes, ["end"]]) == {:ok, :created}
    assert Podman.read(state, path, :all) == {:ok, bytes <> "end"}
    assert Podman.read(state, path, 7) == {:ok, binary_part(bytes, 0, 7)}
    assert Podman.append(state, path, [<<0>>, "tail"]) == :ok
    assert Podman.stat(state, path) == {:ok, %{type: :regular, size: byte_size(bytes) + 8}}
    assert Podman.write(state, path, "") == {:ok, :replaced}
    assert Podman.read(state, path, 10) == {:ok, ""}
    assert Podman.append(state, path, "") == :ok
  end

  test "replacement is atomic, retains mode, and replaces leaf symlinks", %{
    state: state,
    path: path
  } do
    assert Podman.write(state, path, "old") == {:ok, :created}
    File.chmod!(path, 0o751)
    {:ok, fd} = File.open(path, [:read, :binary])
    on_exit(fn -> File.close(fd) end)
    assert Podman.write(state, path, "new") == {:ok, :replaced}
    assert IO.binread(fd, :eof) == "old"
    assert Bitwise.band(File.stat!(path).mode, 0o7777) == 0o751
    link = path <> "link"
    File.ln_s!(path, link)
    assert Podman.stat(state, link) == {:ok, %{type: :regular, size: 3}}
    assert Podman.write(state, link, "separate") == {:ok, :replaced}
    assert File.read!(path) == "new"
    assert File.lstat!(link).type == :regular
  end

  test "errors and empty append", %{state: state, path: path} do
    assert Podman.read(state, path, :all) == {:error, :enoent}
    assert Podman.stat(state, path) == {:error, :enoent}
    assert Podman.append(state, path, "") == :ok
    assert Podman.read(state, path, :all) == {:ok, ""}
    parent = Path.dirname(path)
    assert Podman.write(state, parent, "x") == {:error, :eisdir}
    assert Podman.append(state, parent, "x") == {:error, :eisdir}
    assert Podman.read(state, parent, :all) == {:error, :eisdir}
    assert Podman.write(state, path <> "/child", "x") == {:error, :enotdir}
  end

  test "newline parents and append through a leaf symlink", %{state: state, path: path} do
    path = Path.join(Path.dirname(path), "parent\n/file")
    assert Podman.write(state, path, "first") == {:ok, :created}
    link = path <> "link"
    File.ln_s!(path, link)
    assert Podman.append(state, link, <<0, 255>>) == :ok
    assert Podman.read(state, path, :all) == {:ok, "first" <> <<0, 255>>}
    assert File.lstat!(link).type == :symlink
  end

  test "failed large writes leave no replacement or temporary file", %{state: state, path: path} do
    File.mkdir_p!(path)
    assert Podman.write(state, path, :binary.copy("x", 2_000_000)) == {:error, :eisdir}
    assert File.ls!(Path.dirname(path)) == [Path.basename(path)]
  end

  test "mounted paths also require container execution", %{state: state, path: path} do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "host secret")

    state = %{
      state
      | podman: System.find_executable("false"),
        mounts: [{Path.dirname(path), Path.dirname(path), :rw}]
    }

    assert Podman.read(state, path, :all) == {:error, :eio}
    assert Podman.stat(state, path) == {:error, :eio}
    assert Podman.write(state, path, "changed") == {:error, :eio}
    assert Podman.append(state, path, "changed") == {:error, :eio}
    assert File.read!(path) == "host secret"
  end
end
