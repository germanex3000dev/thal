XXD := xxd
AS  := as
LD  := ld

# thal.hex is the complete executable image (ELF headers + code + data),
# one byte per two hex digits - exactly like ../speck/speck.hex.
# Installing it needs no compiler at all, just xxd.
all: thal

thal: thal.hex
	$(XXD) -r -p $< $@
	chmod +x $@

# Regenerate the hex image from the hybrid sources (needs nasm + python3).
hex:
	python3 build.py

# Optional runit-style control commands (tiny static ELF helpers).
tools: tools/ctl tools/thl

tools/ctl: tools/ctl.s
	$(AS) --64 -o tools/ctl.o $<
	$(LD) -s -N -o $@ tools/ctl.o 2>/dev/null || \
		$(LD) -s -N --no-warn-rwx-segments -o $@ tools/ctl.o

tools/thl: tools/thl.s
	$(AS) --64 -o tools/thl.o $<
	$(LD) -s -N -o $@ tools/thl.o 2>/dev/null || \
		$(LD) -s -N --no-warn-rwx-segments -o $@ tools/thl.o

size: thal
	@stat -c '%n: %s bytes' $<
	@for f in tools/ctl tools/thl; do [ -f $$f ] && stat -c '%n: %s bytes' $$f; done || true

clean:
	rm -f thal thal.bin tools/ctl tools/thl tools/ctl.o tools/thl.o \
	      test/svc test/svc.o test/thal.cpio.gz

.PHONY: all hex tools size clean
