XXD := xxd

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

size: thal
	@stat -c '%n: %s bytes' $<

clean:
	rm -f thal thal.bin test/svc test/svc.o test/thal.cpio.gz

.PHONY: all hex size clean
