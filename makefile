# makefile
PREFIX ?= /usr/local
BINDIR = $(PREFIX)/bin
SHAREDIR = $(PREFIX)/share
BASH_COMPLETION = $(SHAREDIR)/bash-completion/completions/sshbridge
ZSH_COMPLETION = $(SHAREDIR)/zsh/site-functions/_sshbridge
FISH_COMPLETION = $(SHAREDIR)/fish/vendor_completions.d/sshbridge.fish
TARGET = sshbridge

# Source files
SRC = src/sshbridge.cr

.PHONY: all build install uninstall clean

all: build install clean

build:
	crystal build $(SRC) --progress --release --no-debug -o $(TARGET)

install: build
	# Install the binary
	sudo install -d $(BINDIR)
	sudo install -m 755 $(TARGET) $(BINDIR)/$(TARGET)
	# Install shell completions where bash, zsh and fish load them
	./$(TARGET) completion bash | sudo install -D -m 644 /dev/stdin $(BASH_COMPLETION)
	./$(TARGET) completion zsh | sudo install -D -m 644 /dev/stdin $(ZSH_COMPLETION)
	./$(TARGET) completion fish | sudo install -D -m 644 /dev/stdin $(FISH_COMPLETION)
	@echo "Installed $(TARGET) to $(BINDIR)"
	@echo "Set it up with: $(TARGET) enable"

uninstall:
	-$(BINDIR)/$(TARGET) disable
	sudo rm -f $(BINDIR)/$(TARGET) $(BASH_COMPLETION) $(ZSH_COMPLETION) $(FISH_COMPLETION)
	@echo "Uninstalled $(TARGET)"

clean:
	rm -f $(TARGET)
	@echo "Cleaned up build artifacts"
