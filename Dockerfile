# syntax=docker/dockerfile:1

# Release image: web, collector, notifier and migrator as static binaries.
# No Chromium: a rate source with fetcher_kind='chromedp' fails in this image.
FROM golang:1.26 AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .

ARG BUILD_VERSION=dev
ARG BUILD_HASH=unknown
ARG BUILD_TIME=unknown
ENV CGO_ENABLED=0 GOOS=linux

# make build-wasm is the single definition of the embedded browser bundle
# (app.wasm and its gzip); cmd/web embeds it.
RUN make build-wasm
RUN BUILD_OPTIONS="-s -w -X main.BuildVersion=${BUILD_VERSION} -X main.BuildTime=${BUILD_TIME} -X main.BuildHash=${BUILD_HASH}" && \
    go build -o /out/web       -ldflags "${BUILD_OPTIONS}" ./cmd/web && \
    go build -o /out/collector -ldflags "${BUILD_OPTIONS}" ./cmd/collector && \
    go build -o /out/notifier  -ldflags "${BUILD_OPTIONS}" ./cmd/notifier && \
    go build -o /out/migrator  -ldflags "${BUILD_OPTIONS}" ./cmd/migrator

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /out/web /out/collector /out/notifier /out/migrator /
USER 10002:10002
ENTRYPOINT ["/web"]
