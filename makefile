# makefile
PREFIX ?= /usr/local
BINDIR = $(PREFIX)/bin
SHAREDIR = $(PREFIX)/share
BASH_COMPLETION = $(SHAREDIR)/bash-completion/completions/sshbridge
ZSH_COMPLETION = $(SHAREDIR)/zsh/site-functions/_sshbridge
FISH_COMPLETION = $(SHAREDIR)/fish/vendor_completions.d/sshbridge.fish
TARGET = sshbridge
SOURCES = $(shell find src -name '*.cr')

.PHONY: all help build install uninstall spec clean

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
	@echo "Installed $(TARGET) to $(BINDIR)"
	@echo "Set it up with: $(TARGET) enable"

uninstall:          ## Disable sshbridge, then remove it and its completions (sudo)
	-$(BINDIR)/$(TARGET) disable
	sudo rm -f $(BINDIR)/$(TARGET) $(BASH_COMPLETION) $(ZSH_COMPLETION) $(FISH_COMPLETION)
	@echo "Uninstalled $(TARGET)"

spec:               ## Run the spec suite
	crystal spec

clean:              ## Remove the built binary
	rm -f $(TARGET)
