.PHONY: help test build lint run docker-build docker-run clean

# ─── Variables ───
BINARY     := bin/api
IMAGE      := payment-ledger-api
TAG        := local
COVERAGE   := coverage.out
GO         := go

# ─── Default ───
help: ## Show this help
	@echo "Available targets:"
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | sort | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-15s\033[0m %s\n", $$1, $$2}'

# ─── Development ───
test: ## Run tests with race detector and coverage
	$(GO) test ./... -race -coverprofile=$(COVERAGE) -covermode=atomic

test-verbose: ## Run tests with verbose output
	$(GO) test ./... -race -v

build: ## Build the binary into bin/api
	$(GO) build -trimpath -ldflags="-s -w" -o $(BINARY) ./cmd/api

lint: ## Run golangci-lint
	golangci-lint run

vet: ## Run go vet
	$(GO) vet ./...

run: ## Run the API locally
	$(GO) run ./cmd/api

# ─── Docker ───
docker-build: ## Build the Docker image
	docker build -t $(IMAGE):$(TAG) .

docker-run: ## Run the Docker image (foreground)
	docker run --rm -p 8080:8080 $(IMAGE):$(TAG)

# ─── Quality ───
check: test lint vet ## Run all checks (test + lint + vet)

# ─── Cleanup ───
clean: ## Remove build artefacts and coverage file
	rm -rf bin/ $(COVERAGE)