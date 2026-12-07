# Nice RF Receiver in Odin -  Contact Detector and Info Gattering - Build and Run Makefile
# All code compiled with Odin using -o:speed for real-time 6 MSPS f64/complex128 DSP.

BIN := nice_rf_receiver.exe
ODIN := odin
ODIN_ROOT := $(shell $(ODIN) root)

# On rolling distros (e.g. Arch Linux), system libraylib.so may be newer (6.2.0) than Odin's
# vendor/raylib/linux/libraylib.so.600 symlink. Bridge transparently without modifying /usr.
RAYLIB_OK := $(shell test -e "$(ODIN_ROOT)/vendor/raylib/linux/libraylib.so.600" && echo yes || echo no)
ifeq ($(RAYLIB_OK),yes)
  VENDOR_FLAG := -collection:rlv=$(ODIN_ROOT)/vendor
  BRIDGE_DEP  :=
else
  VENDOR_FLAG := -collection:rlv=.vendor_bridge
  BRIDGE_DEP  := .vendor_bridge
endif

.PHONY: all debug test self-test run-cb run-scan run-sim-cb run-sim-hf run-fm clean count-files

.vendor_bridge:
	@rm -rf .vendor_bridge
	@mkdir -p .vendor_bridge/raylib/linux .vendor_bridge/raylib/rlgl
	@cp "$(ODIN_ROOT)"/vendor/raylib/*.odin .vendor_bridge/raylib/
	@cp "$(ODIN_ROOT)"/vendor/raylib/rlgl/rlgl.odin .vendor_bridge/raylib/rlgl/
	@ln -sfn /usr/lib/libraylib.so .vendor_bridge/raylib/linux/libraylib.so.600

all: $(BRIDGE_DEP)
	$(ODIN) build src -out:$(BIN) $(VENDOR_FLAG) -o:speed -microarch:native -lto:thin

debug: $(BRIDGE_DEP)
	$(ODIN) build src -out:$(BIN) $(VENDOR_FLAG) -debug

test: $(BRIDGE_DEP)
	$(ODIN) test src $(VENDOR_FLAG) -o:speed

self-test: all
	./$(BIN) --self-test

# Live SDRplay RSP in Portugal Citizen Band (4K Fullscreen WWII British Radio GUI)
run-cb: all
	./$(BIN) --cb --auto-gain --refresh 1 --log cb_signals.log

# Live SDRplay RSP in Portugal FM Broadcast Stereo + RDS (4K Fullscreen WWII British Radio GUI)
run-fm: all
	./$(BIN) --band fm --freq 97.4 --auto-gain --refresh 1

# Live SDRplay RSP wideband archaeological scan (example: 26.8 to 27.6 MHz)
run-scan: all
	./$(BIN) --auto-gain --start 26.8 --stop 27.6 --refresh 1 --log scan_signals.log

# Calibrated RF Simulator in Portugal CB mode (includes sub-noise AM, FM, USB, LSB, CW signals)
run-sim-cb: all
	./$(BIN) --sim --cb --refresh 1 --log sim_cb.log

# Calibrated RF Simulator in HF Archaeological mode (includes -18 dB AM, -10 dB USB/LSB, FT8, WSPR, CW, RTTY)
run-sim-hf: all
	./$(BIN) --sim --start 14.000 --stop 14.350 --refresh 1 --log sim_hf.log

count-files:
	@echo "Project files (excluding executables and logs):"
	@find . -maxdepth 3 -type f ! -name "$(BIN)" ! -name "*.log" ! -path './.vendor_bridge*' | sort
	@echo "Total:"
	@find . -maxdepth 3 -type f ! -name "$(BIN)" ! -name "*.log" ! -path './.vendor_bridge*' | wc -l

clean:
	rm -rf $(BIN) *.log .vendor_bridge
