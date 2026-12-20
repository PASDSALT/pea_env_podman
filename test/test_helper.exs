# The tests need the default image. Build it with:
#
#     mix pea_env_podman.build
#
# `:network` tests reach example.com.
#
#     mix test --include network
if System.get_env("PEA_PODMAN_TESTS") != "unit" do
  {out, status} =
    System.cmd("podman", ["image", "exists", "localhost/pea-env-podman:latest"],
      stderr_to_stdout: true
    )

  if status != 0 do
    raise "podman image check failed (#{status}): #{out}\nBuild a missing image with: mix pea_env_podman.build"
  end
end

exclude =
  if System.get_env("PEA_PODMAN_TESTS") == "unit", do: [:network, :podman], else: [:network]

ExUnit.start(exclude: exclude)
