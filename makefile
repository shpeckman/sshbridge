# makefile
PREFIX ?= /usr/local
BINDIR = $(PREFIX)/bin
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
	@echo "Installed $(TARGET) to $(BINDIR)"
	@echo "Set it up with: $(TARGET) enable"

uninstall:
	-$(BINDIR)/$(TARGET) disable
	sudo rm -f $(BINDIR)/$(TARGET)
	@echo "Uninstalled $(TARGET)"

clean:
	rm -f $(TARGET)
	@echo "Cleaned up build artifacts"
