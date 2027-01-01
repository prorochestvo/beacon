-include .env

SHELL := /bin/bash

ROOT_DIRECTORY := $(shell pwd)
PROJECT_NAME := $(shell basename "$(PWD)")
# --match 'r_*': describe is otherwise unqualified and an s_* gate tag, which by
# design sits on the commit being checked, outranks the release tag behind it.
# Nothing consumes VERSION today, so that would be harmless right up until
# someone wires it into a build stamp and a gate tag silently brands a binary as
# a release.
VERSION := $(shell git describe --tags --always --match 'r_*')
BRANCH := $(shell git rev-parse --abbrev-ref HEAD)
BUILD := $(shell git rev-parse --short HEAD)
TIME := $(shell date -u +%Y-%m-%dT%H:%M:%SZ)

BUILD_OPTIONS := "-s -w -X main.BuildVersion=${BRANCH} -X main.BuildTime=${TIME} -X main.BuildHash=${BUILD}"

GOLANGCI_VERSION := v2.12.2

# Roots the Go toolchain walks. Explicit rather than ./... because .gitignore is
# invisible to the toolchain: ./tmp/ is untracked but still inside the module, so
# a stale scratch .go file there turns build, test, lint and format red for
# reasons unrelated to the change under review — and the cause is hard to find,
# because nobody looks in a directory git does not track. CI never reproduces it,
# since tmp/ does not exist in a fresh checkout.
#
# An explicit list narrows silently, so scripts/lint-checks.sh fails on any Go
# package outside these roots that is not under ./tmp/. It derives them from this
# line rather than restating them; keep the `GO_PKGS :=` form parseable.
GO_PKGS := ./cmd/... ./internal/... ./migrations/...
# Revision the adoption gate compares against: only code newer than this is
# required to be clean while the standing findings are worked off.
#
# origin/dev, not origin/main: main only ever moves to the latest non-prerelease
# tag, so it trails dev by a whole alpha series. Comparing against it would
# classify that entire series as "new code" and demand it be clean today, which is
# the opposite of a baseline — measured at 88 findings against main versus 0
# against dev.
LINT_BASE ?= origin/dev

.PHONY: all run build build-wasm migrate test lint lint-new format audit audit-help doctor-help swagger clean

## run: apply migrations, then start migrator, collector, notifier and web locally from source
run: migrate
	@set -a; . .env; set +a; CGO_ENABLED=0 go run -ldflags ${BUILD_OPTIONS} ./cmd/migrator/main.go   --logs-dir ./build/logs
	@set -a; . .env; set +a; CGO_ENABLED=0 go run -ldflags ${BUILD_OPTIONS} ./cmd/collector/main.go  --logs-dir ./build/logs
	@set -a; . .env; set +a; CGO_ENABLED=0 go run -ldflags ${BUILD_OPTIONS} ./cmd/notifier/main.go   --logs-dir ./build/logs
	@set -a; . .env; set +a; CGO_ENABLED=0 go run -ldflags ${BUILD_OPTIONS} ./cmd/web                --logs-dir ./build/logs --api-dsn "$${API_DSN:-https://localhost/}"

## migrate: apply pending SQL migrations
migrate: build
	@set -a; . .env; set +a; ./build/migrator

## build-wasm: produce the three embedded static assets — wasm_exec.js, app.wasm, app.wasm.gz
##
## The single definition of how the browser bundle is built. The release workflow calls
## this target rather than restating the commands: it used to restate them and omitted the
## gzip, so production served 4.59 MB where 1.21 MB would do, and no local run could
## reproduce it because `make build` gzipped correctly (#79).
##
## No prerequisites on purpose — CI must not reformat the tree on its way to a build.
build-wasm:
	cp "$$(go env GOROOT)/lib/wasm/wasm_exec.js" ./cmd/web/static/wasm_exec.js
	CGO_ENABLED=0 GOOS=js GOARCH=wasm go build -o ./cmd/web/static/app.wasm ./cmd/wasm
	gzip -kfn -9 ./cmd/web/static/app.wasm

## build: format, build the WASM bundle (+gzip), then compile all service binaries into ./build/
build: format build-wasm
	go vet $(GO_PKGS)
	CGO_ENABLED=0 go build -o ./build/collector  -ldflags ${BUILD_OPTIONS} ./cmd/collector/main.go
	CGO_ENABLED=0 go build -o ./build/notifier   -ldflags ${BUILD_OPTIONS} ./cmd/notifier/main.go
	CGO_ENABLED=0 go build -o ./build/migrator   -ldflags ${BUILD_OPTIONS} ./cmd/migrator
	CGO_ENABLED=0 go build -o ./build/web        -ldflags ${BUILD_OPTIONS} ./cmd/web
	CGO_ENABLED=0 go build -o ./build/doctor     -ldflags ${BUILD_OPTIONS} ./cmd/doctor

## doctor-help: print doctor combined usage and subcommand descriptions
doctor-help: build
	./build/doctor --help 2>&1 || true

## audit-help: print doctor audit usage and exit codes
audit-help: build
	./build/doctor audit --help 2>&1 || true



## test: format, go vet, the full race-enabled native suite, and the WASM-runtime tests (WASM skipped with a warning if Node is absent)
test: format
	go clean -cache
	CGO_ENABLED=0 go vet $(GO_PKGS)
	# -race requires cgo: macOS bundles the race runtime so CGO_ENABLED=0 works
	# there, but Linux (CI) needs a C toolchain. The pure-Go production build
	# stays CGO_ENABLED=0; this is the documented race-detector exception.
	CGO_ENABLED=1 go test -race $(GO_PKGS)
	@if command -v node >/dev/null 2>&1; then \
		echo "running WASM tests..."; \
		CGO_ENABLED=0 GOOS=js GOARCH=wasm go test \
			-exec "$$(go env GOROOT)/lib/wasm/go_js_wasm_exec" \
			./cmd/wasm/dom/... ./cmd/wasm/apiclient/...; \
	else \
		echo "WARNING: 'node' not found — skipping WASM tests (install Node.js 18+ to run them)"; \
	fi

## lint: golangci-lint over the whole tree, then the text-level review checks
lint:
	@command -v golangci-lint >/dev/null 2>&1 || { \
		echo "golangci-lint not found — install $(GOLANGCI_VERSION): https://golangci-lint.run/docs/welcome/install/local/"; \
		exit 1; \
	}
	CGO_ENABLED=0 golangci-lint run $(GO_PKGS)
	@scripts/lint-checks.sh

## lint-new: lint only code changed since $(LINT_BASE); this is the mergeable gate
lint-new:
	@command -v golangci-lint >/dev/null 2>&1 || { \
		echo "golangci-lint not found — install $(GOLANGCI_VERSION): https://golangci-lint.run/docs/welcome/install/local/"; \
		exit 1; \
	}
	CGO_ENABLED=0 golangci-lint run --new-from-rev=$(LINT_BASE) $(GO_PKGS)
	@scripts/lint-checks.sh $(LINT_BASE)

## audit: probe seeded rate sources; default audits all sources; override with ARGS="--source halyk_usd" (exits non-zero on any MISS)
ARGS ?= --all
audit: build
	./build/doctor audit $(ARGS)

## swagger: regenerate Swagger/OpenAPI documentation
swagger:
	swag init -g cmd/web/main.go -o internal/gateway/swagger



## format: run go fmt across all packages
format:
	go fmt $(GO_PKGS)



## clean: remove built binaries and generated WASM assets, then go mod tidy
clean:
	rm -f ./build/collector ./build/notifier ./build/migrator ./build/web ./build/beacon.db
	rm -f ./build/doctor
	rm -f ./cmd/web/static/app.wasm ./cmd/web/static/wasm_exec.js
	rm -rf ./build/static
	go mod tidy
