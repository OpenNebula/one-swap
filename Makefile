all: sesparse

sesparse:
	gcc -w -std=c99 -o sesparse vendor/any2kvm/sesparse.c

# oneswap.1 is the --help output converted by Ronn, the way OpenNebula's
# share/man/build.sh makes the other CLI man pages. Run it where OneSwap is
# installed (it needs the OpenNebula CLI libraries), with ronn 0.7.3
# (gem install ronn). ONESWAP selects another oneswap to read --help from.
ONESWAP ?= oneswap
MAN_TITLE = oneswap(1) -- OpenNebula OneSwap Tool

man:
	{ echo '# $(MAN_TITLE)'; echo; $(ONESWAP) --help || true; } > oneswap.1.ronn
	ronn --roff --manual='$(MAN_TITLE)' oneswap.1.ronn
	rm -f oneswap.1.ronn

.PHONY: all man
