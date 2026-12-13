import Config

config :logger, level: :warning

config :phoenix, :plug_init_mode, :runtime

config :phoenix,
  sort_verified_routes_query_params: true

config :phoenix_live_view,
  enable_expensive_runtime_checks: true

config :slimserve, SlimServeWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "hfGnos88mk6PwrAwSuQjWhzaRVRYO/HGS91BUY9Ez87VjFS9rVbrA1QJBmc8d0gr",
  server: false

# `mix test` exits without the shutdown accept window.
config :slimserve, shutdown_wait_ms: 0

# Small thumbnail limits, so the tests need only small fixtures.
config :slimserve,
  thumb_max_dim: 64,
  thumb_max_file_bytes: 1024 * 1024,
  # A fixture written just before its request is still stored.
  thumb_settle_seconds: 0,
  thumb_cache_bytes: 1024 * 1024,
  thumb_cache_dir: Path.join(System.tmp_dir!(), "slimserve-thumbs-test-#{System.pid()}")
