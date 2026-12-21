# makefile
PREFIX ?= /usr/local
TARGET = sshbridge
VERSION = $(shell shards version)
SOURCES = $(shell find src -name '*.cr')
DIST = dist/$(TARGET)-$(VERSION)-linux-x86_64

# Install layout relative to PREFIX; `install` and `stage` (packager) share it.
BIN_PATH = bin/$(TARGET)
BASH_COMPLETION_PATH = share/bash-completion/completions/sshbridge
ZSH_COMPLETION_PATH = share/zsh/site-functions/_sshbridge
FISH_COMPLETION_PATH = share/fish/vendor_completions.d/sshbridge.fish
DATA_PATH = share/sshbridge

BINDIR = $(PREFIX)/bin
BASH_COMPLETION = $(PREFIX)/$(BASH_COMPLETION_PATH)
ZSH_COMPLETION = $(PREFIX)/$(ZSH_COMPLETION_PATH)
FISH_COMPLETION = $(PREFIX)/$(FISH_COMPLETION_PATH)
DATADIR = $(PREFIX)/$(DATA_PATH)

# Static builds run in Alpine (musl); release.yml uses the same image.
CONTAINER ?= podman
ALPINE_IMAGE = crystallang/crystal:latest-alpine
ALPINE_PACKAGES = make tar yaml-static openssl-libs-static zlib-static pcre2-static
# Rootless podman maps container root to the caller; docker leaves root-owned files.
CONTAINER_CHOWN = $(if $(filter docker,$(notdir $(CONTAINER))), && chown -R $(shell id -u):$(shell id -g) bin share)

.PHONY: all help build install uninstall stage stage-static dist spec clean

all: build

help:               ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36mmake %-12s\033[0m \033[2;37m%s\033[0m\n", $$1, $$2}'

$(TARGET): $(SOURCES)
	crystal build src/sshbridge.cr --progress --release --no-debug -o $@

build: $(TARGET)    ## Build sshbridge when its sources changed

install: $(TARGET)  ## Build and install sshbridge and its shell completions (sudo)
	sudo install -D -m 755 $(TARGET) $(BINDIR)/$(TARGET)
	./$(TARGET) completion bash | sudo install -D -m 644 /dev/stdin $(BASH_COMPLETION)
	./$(TARGET) completion zsh | sudo install -D -m 644 /dev/stdin $(ZSH_COMPLETION)
	./$(TARGET) completion fish | sudo install -D -m 644 /dev/stdin $(FISH_COMPLETION)
	sudo rm -rf $(DATADIR)
	sudo install -d -m 755 $(DATADIR)
	sudo cp -R plugin $(DATADIR)/plugin
	sudo install -m 644 config.example.yml $(DATADIR)/config.example.yml
	@echo "Installed $(TARGET) to $(BINDIR)"
	@echo "Set it up with: $(TARGET) enable"

uninstall:          ## Disable sshbridge, then remove it and its completions (sudo)
	-$(BINDIR)/$(TARGET) disable
	sudo rm -rf $(BINDIR)/$(TARGET) $(BASH_COMPLETION) $(ZSH_COMPLETION) $(FISH_COMPLETION) $(DATADIR)
	@echo "Uninstalled $(TARGET)"

stage:              ## Lay out the install tree in bin/ and share/ for packager (STATIC=1 links statically)
	@[ -z "$$PACKAGER_VERSION" ] || [ "$$PACKAGER_VERSION" = "$(VERSION)" ] || \
		{ echo "packager.json version $$PACKAGER_VERSION does not match shard.yml $(VERSION)" >&2; exit 1; }
	rm -rf bin share
	mkdir -p bin
	crystal build src/sshbridge.cr --release --no-debug $(if $(STATIC),--static) -o $(BIN_PATH)
	strip $(BIN_PATH)
	./$(BIN_PATH) completion bash | install -D -m 644 /dev/stdin $(BASH_COMPLETION_PATH)
	./$(BIN_PATH) completion zsh | install -D -m 644 /dev/stdin $(ZSH_COMPLETION_PATH)
	./$(BIN_PATH) completion fish | install -D -m 644 /dev/stdin $(FISH_COMPLETION_PATH)
	install -d -m 755 $(DATA_PATH)
	cp -R plugin $(DATA_PATH)/plugin
	install -m 644 config.example.yml $(DATA_PATH)/config.example.yml

stage-static:       ## Run stage with a static binary in an Alpine container (CONTAINER=podman|docker)
	$(CONTAINER) run --rm -v "$(CURDIR):/src:z" -w /src -e PACKAGER_VERSION $(ALPINE_IMAGE) \
		sh -euc 'apk add --no-cache $(ALPINE_PACKAGES) && make stage STATIC=1$(CONTAINER_CHOWN)'

dist:               ## Build the static release tarball, SHA256SUMS and install.sh in dist/ (Alpine)
	rm -rf dist
	mkdir -p $(DIST)/completions
	crystal build src/sshbridge.cr --release --no-debug --static -o $(DIST)/$(TARGET)
	strip $(DIST)/$(TARGET)
	$(DIST)/$(TARGET) completion bash > $(DIST)/completions/sshbridge.bash
	$(DIST)/$(TARGET) completion zsh > $(DIST)/completions/_sshbridge
	$(DIST)/$(TARGET) completion fish > $(DIST)/completions/sshbridge.fish
	cp -R plugin $(DIST)/plugin
	cp config.example.yml LICENSE README.md $(DIST)/
	tar -czf $(DIST).tar.gz -C dist $(notdir $(DIST))
	cd dist && sha256sum $(notdir $(DIST)).tar.gz > SHA256SUMS
	cp install.sh dist/

spec:               ## Run the spec suite
	crystal spec

clean:              ## Remove the built binary, the packager staging tree and dist/
	rm -rf $(TARGET) bin share dist
