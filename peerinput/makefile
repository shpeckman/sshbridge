PREFIX ?= /usr/local
BINDIR := $(PREFIX)/bin

peerinput: $(wildcard src/*.cr src/peerinput/*.cr)
	crystal build src/peerinput.cr --progress --release --no-debug -o peerinput

.PHONY: install uninstall spec clean
install: peerinput
	sudo install -d $(BINDIR)
	sudo install -m 755 peerinput $(BINDIR)/peerinput
	@echo "Set it up with: peerinput enable"

uninstall:
	-$(BINDIR)/peerinput disable
	sudo rm -f $(BINDIR)/peerinput

spec:
	crystal spec

clean:
	rm -f peerinput
