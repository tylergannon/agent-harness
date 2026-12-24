# Build on Bob using the existing per-architecture runner images. No runner secrets.
ARG BASE=localhost:15000/github-actions-runner-poc:local
FROM rust:1.99.0-slim-bookworm@sha256:2c3a22f0a5533ea2dd5a16627bc841228151faa2d4de2644ac9987e4a2f1f2fa AS rust
RUN rustup component add clippy rustfmt
FROM ${BASE}
USER root
COPY --from=rust --chown=1001 /usr/local/rustup /opt/rustup
COPY --from=rust /usr/local/cargo/bin /opt/rust/bin
ENV RUSTUP_HOME=/opt/rustup PATH="/opt/rust/bin:/opt/zig:${PATH}"
WORKDIR /tmp/harness-tools
COPY zig/.zigversion zig/
COPY zig/release/toolchain.sh zig/release/
RUN set -eu; export RUNNER_TEMP=$PWD GITHUB_PATH=$PWD/path; \
    mv "$(zig/release/toolchain.sh)" /opt/zig; \
    case "$(uname -m)" in \
      x86_64) digest=409044617b6f06517c1035e55ca38c8c856ff8b650e41bc2aa1ef82d5903a23e ;; \
      aarch64) digest=23871b1702bfd550fb5f901778fd4290ecf2ee034a45a889fbe96d89b188086d ;; \
    esac; \
    curl -fsSL --retry 3 -o just.tar.gz "https://github.com/casey/just/releases/download/1.59.0/just-1.59.0-$(uname -m)-unknown-linux-musl.tar.gz"; \
    echo "$digest  just.tar.gz" | sha256sum -c -; \
    tar -C /usr/local/bin -xzf just.tar.gz just; rm -f *.tar.*
WORKDIR /home/runner
USER runner
RUN zig version && rustc --version && just --version && go version
