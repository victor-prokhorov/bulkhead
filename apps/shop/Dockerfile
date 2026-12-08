FROM rust:1-alpine AS build
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY src ./src
# Cache mounts keep crates and compiled deps between builds (much faster rebuilds).
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/src/target \
    cargo build --release --locked && cp target/release/api target/release/recommendations /

FROM alpine:3
COPY --from=build /api /recommendations /usr/local/bin/
USER 65532
EXPOSE 8080
# The chart picks the binary: `api` or `recommendations`.
ENTRYPOINT ["/usr/local/bin/api"]
