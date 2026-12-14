# makefile
PREFIX ?= /usr/local
BINDIR = $(PREFIX)/bin
SHAREDIR = $(PREFIX)/share
BASH_COMPLETION = $(SHAREDIR)/bash-completion/completions/sshbridge
ZSH_COMPLETION = $(SHAREDIR)/zsh/site-functions/_sshbridge
FISH_COMPLETION = $(SHAREDIR)/fish/vendor_completions.d/sshbridge.fish
DATADIR = $(SHAREDIR)/sshbridge
TARGET = sshbridge
SOURCES = $(shell find src -name '*.cr')
DIST = dist/$(TARGET)-$(shell shards version)-linux-x86_64

.PHONY: all help build install uninstall dist spec clean

all: build

help:               ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36mmake %-10s\033[0m \033[2;37m%s\033[0m\n", $$1, $$2}'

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

clean:              ## Remove the built binary and dist/
	rm -rf $(TARGET) dist
