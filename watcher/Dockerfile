# Reproducible build of the watcher enclave image. Inputs are pinned: the Rust toolchain image by
# digest (Rust 1.96.1, aarch64-unknown-linux-musl, gcc and musl-dev included, so nothing is
# installed at build time), crates by Cargo.lock (--locked), build paths fixed inside the container,
# and layer timestamps rewritten to SOURCE_DATE_EPOCH by the exporter. Run scripts/build-image.sh.
#
# PROFILE picks the network the image serves (src/config.rs): devnet (no feature), staging or
# mainnet. The binary differs per profile, so each profile has its own PCR0 (pcrs*.json).
FROM rust@sha256:a41f7740f8b45d45795624eec13a8b42263cc700f19f7e4e86e04d3dda08a479 AS build
ARG PROFILE=devnet
WORKDIR /build
ENV CARGO_HOME=/cargo CARGO_TERM_COLOR=never CARGO_INCREMENTAL=0
COPY Cargo.toml Cargo.lock ./
COPY src ./src
RUN case "$PROFILE" in devnet) features="" ;; staging|mainnet) features="--features $PROFILE" ;; *) echo "unknown PROFILE $PROFILE" >&2; exit 1 ;; esac \
 && cargo build --release --locked --target aarch64-unknown-linux-musl --bin ion-watcher $features \
 && install -m 0755 target/aarch64-unknown-linux-musl/release/ion-watcher /ion-watcher \
 && sha256sum /ion-watcher

# The enclave filesystem is this one static binary: no shell, no CA files, no resolver.
FROM scratch
COPY --from=build /ion-watcher /ion-watcher
ENTRYPOINT ["/ion-watcher"]
