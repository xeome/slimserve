# Builder and runner tags: https://bob.hex.pm/docker?repo=hexpm/elixir&os=debian
# Keep the versions in step with .tool-versions.
ARG ELIXIR_VERSION=1.20.5
ARG OTP_VERSION=29.1.3
ARG DEBIAN_VERSION=trixie-20261123-slim

ARG RUST_VERSION=1.100.1

ARG BUILDER_IMAGE="docker.io/hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-${DEBIAN_VERSION}"
ARG RUNNER_IMAGE="docker.io/debian:${DEBIAN_VERSION}"

FROM docker.io/library/rust:${RUST_VERSION}-slim-trixie AS rust

FROM ${BUILDER_IMAGE} AS builder

# Debian's own rustc is older than the crates in native/ need.
COPY --from=rust /usr/local/cargo /usr/local/cargo
COPY --from=rust /usr/local/rustup /usr/local/rustup
ENV RUSTUP_HOME=/usr/local/rustup CARGO_HOME=/usr/local/cargo PATH=/usr/local/cargo/bin:$PATH

RUN apt-get update \
  && apt-get install -y --no-install-recommends build-essential git \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /app

RUN mix local.hex --force \
  && mix local.rebar --force

ENV MIX_ENV="prod"

COPY mix.exs mix.lock ./
RUN mix deps.get --only $MIX_ENV
RUN mkdir config

# Compile-time config goes in before the dependencies compile, so a change to it recompiles them.
COPY config/config.exs config/${MIX_ENV}.exs config/
RUN mix deps.compile

RUN mix assets.setup

COPY priv priv
COPY native native
COPY lib lib

# Before the assets: compiling writes the colocated hooks that app.js imports.
RUN mix compile

COPY assets assets
RUN mix assets.deploy

# Changes to config/runtime.exs don't require recompiling the code
COPY config/runtime.exs config/
COPY rel rel

RUN mix release

FROM ${RUNNER_IMAGE} AS final

# No libncurses6: ldd on every ELF file of the release finds only libtinfo6 from ncurses, which the base
# image already has.
RUN apt-get update \
  && apt-get install -y --no-install-recommends libstdc++6 openssl ca-certificates \
  && rm -rf /var/lib/apt/lists/*

# Built into glibc, so stdout, logs and rpc output print non-ASCII names as UTF-8. +fnui in
# rel/vm.args.eex covers the file names themselves.
ENV LANG=C.UTF-8

# The same non-root uid as the Go image, so a volume prepared for one works with the other.
RUN groupadd --gid 1001 slimserve \
  && useradd --uid 1001 --gid 1001 --no-create-home --home-dir /app slimserve \
  && mkdir /data \
  && chown slimserve:slimserve /data

WORKDIR "/app"
RUN chown slimserve /app

COPY --from=builder --chown=slimserve:root /app/_build/prod/rel/slimserve ./

USER slimserve

ENV PHX_SERVER=true
ENV PORT=8080
ENV SLIMSERVE_ROOT=/data
EXPOSE 8080

CMD ["/app/bin/slimserve", "start"]
