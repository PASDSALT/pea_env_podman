defmodule Mix.Tasks.PeaEnvPodman.Build do
  @shortdoc "Builds the default Pea.Env.Podman workspace image"
  @moduledoc """
  Builds `localhost/pea-env-podman:latest` from the package's `Containerfile`.

  ```sh
  mix pea_env_podman.build
  mix pea_env_podman.build --tag localhost/my-workspace:latest
  ```
  """

  use Mix.Task

  @containerfile Path.expand("../../../priv/Containerfile", __DIR__)
  @external_resource @containerfile

  @impl Mix.Task
  def run(argv) do
    {opts, _rest} = OptionParser.parse!(argv, strict: [tag: :string])
    tag = Keyword.get(opts, :tag, "localhost/pea-env-podman:latest")
    podman = System.find_executable("podman") || Mix.raise("podman is not on the PATH")

    {_out, status} =
      System.cmd(podman, ["build", "-t", tag, "-f", @containerfile, Path.dirname(@containerfile)],
        into: IO.stream()
      )

    if status != 0, do: Mix.raise("podman build exited #{status}")
  end
end
