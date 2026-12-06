# The S3 suite needs MinIO: scripts/test-s3.sh runs it with `mix test --only s3`.
# A wait on a signal the app always sends fails only on a hang.
ExUnit.start(exclude: [:s3, :helm], assert_receive_timeout: 5_000)
# config/test.exs names the thumbnail cache dir per run, so each run removes its own, and the
# dirs SlimServe.Cluster.start_peer gave its peers.
ExUnit.after_suite(fn _ ->
  dir = Application.fetch_env!(:slimserve, :thumb_cache_dir)
  Enum.each([dir | Path.wildcard(dir <> "-peer-*")], &File.rm_rf!/1)
end)
