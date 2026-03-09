PREFIX ?= $(HOME)/.local
BINDIR = $(PREFIX)/bin

shortcut-maker: shortcut-maker.m
	clang -framework Foundation -fno-objc-arc -O2 -o $@ $<

install: shortcut-maker
	mkdir -p $(BINDIR)
	cp shortcut-maker $(BINDIR)/shortcut-maker
	@echo "Installed to $(BINDIR)/shortcut-maker"

uninstall:
	rm -f $(BINDIR)/shortcut-maker

clean:
	rm -f shortcut-maker

.PHONY: install uninstall clean
