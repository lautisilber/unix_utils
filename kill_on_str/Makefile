# Build and install kill_on_str.
#
#   make                  build ./kill_on_str
#   make test             run the test suite
#   make install          install to $(PREFIX)/bin (default /usr/local/bin)
#   make uninstall
#   make clean
#
# Common overrides:
#   make install PREFIX=$HOME/.local        (no sudo needed)
#   make install DESTDIR=/tmp/stage         (staged install for packaging)
#   make CC=gcc CFLAGS='-O2 -g'

PREFIX  ?= /usr/local
BINDIR  ?= $(PREFIX)/bin
CFLAGS  ?= -O2 -Wall -Wextra

all: kill_on_str

kill_on_str: kill_on_str.c
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ kill_on_str.c

install: kill_on_str
	mkdir -p $(DESTDIR)$(BINDIR)
	install -m 755 kill_on_str $(DESTDIR)$(BINDIR)/kill_on_str

uninstall:
	rm -f $(DESTDIR)$(BINDIR)/kill_on_str

test:
	bash test_kill_on_str.sh kill_on_str.c

clean:
	rm -f kill_on_str

.PHONY: all install uninstall test clean
