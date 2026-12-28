# Only two third-party Verilated designs enter the hybrid simulator.
CYCLE := sim/systemc/cycle
COUT := $(BUILD_DIR)/sc-cycle
SC_VERILATOR ?= $(if $(wildcard $(COUT)/venv/bin/verilator-cli),$(COUT)/venv/bin/verilator-cli,$(VERILATOR))
SC_PYTHON ?= $(if $(wildcard $(COUT)/venv/bin/python),$(COUT)/venv/bin/python,$(PYTHON))
SC_CORE ?= $(COUT)/core/gateware/litedram_core.v
VINC = $(shell $(SC_VERILATOR) --getenv VERILATOR_ROOT)/include
VCMD = $(SC_VERILATOR) --cc --build --assert -Wno-fatal -j $(JOBS) -MAKEFLAGS CFG_CXXFLAGS_PCH_I=-include
VDRAM := $(COUT)/dram/Vdram__ALL.a
VIDMA := $(COUT)/dma/Vdma__ALL.a
VREF := $(COUT)/oracle/Vreference__ALL.a
IDMA_FILES := $(shell cat third_party/idma/rtl.f)
CYCLE_CXX = $(CXX) -std=c++17 -O3 $(CXXFLAGS) -I$(COUT)/dram \
    -isystem $(VINC) -isystem $(VINC)/vltstd $(SC_CFLAGS)
VRUNTIME := $(COUT)/verilated.o $(COUT)/verilated_threads.o

$(COUT)/core/gateware/litedram_core.v: sim/litedram/generate.py sim/litedram/ddr3.yml sim/litedram/requirements.txt
	$(SC_PYTHON) sim/litedram/generate.py --output-dir $(COUT)/core

$(VDRAM): $(SC_CORE)
	@mkdir -p $(@D)
	$(VCMD) --Mdir $(@D) --prefix Vdram --top-module litedram_core $<

$(VIDMA): third_party/idma/rtl.f $(IDMA_FILES)
	@mkdir -p $(@D)
	$(VCMD) --Mdir $(@D) --prefix Vdma --top-module idma_backend_synth_rw_axi_rw_axis \
	    -GDataWidth=64 -GAddrWidth=64 -GNumAxInFlight=4 -f third_party/idma/rtl.f

$(VREF): $(CYCLE)/reference.sv $(IDMA_FILES) $(shell cat sim/filelists/idma.f sim/filelists/rtl.f) \
         third_party/idma/rtl.f sim/filelists/idma.f sim/filelists/rtl.f
	@mkdir -p $(@D)
	$(VCMD) --Mdir $(@D) --prefix Vreference --top-module reference_top -DNPU_IDMA \
	    -f third_party/idma/rtl.f -f sim/filelists/idma.f -f sim/filelists/rtl.f $<

$(VRUNTIME): | $(VDRAM)
	$(CYCLE_CXX) -c $(VINC)/$(@F:.o=.cpp) -o $@

$(COUT)/hybrid: $(CYCLE)/driver.cpp $(wildcard $(CYCLE)/*.hpp) sim/systemc/timing.hpp $(VDRAM) $(VIDMA) $(VRUNTIME)
	$(CYCLE_CXX) -I$(COUT)/dma -Wall -Wextra $< $(VDRAM) $(VIDMA) $(VRUNTIME) $(SC_LIBS) -pthread -o $@

$(COUT)/reference: $(CYCLE)/driver.cpp $(CYCLE)/ports.hpp sim/systemc/timing.hpp $(VDRAM) $(VREF) $(VRUNTIME)
	$(CYCLE_CXX) -I$(COUT)/oracle -Wall -Wextra -DRTL_ORACLE $< $(VDRAM) $(VREF) $(VRUNTIME) $(SC_LIBS) -pthread -o $@

CYCLE_RUN = $(PYTHON) $(CYCLE)/run_cycle.py --bindir "$(COUT)"
.PHONY: sc-cycle sc-diff sc-cycle-check
sc-cycle: $(COUT)/hybrid
	$(CYCLE_RUN) $(SC_ARGS)

sc-diff: $(COUT)/hybrid $(COUT)/reference
	$(CYCLE_RUN) --diff $(SC_ARGS)

sc-cycle-check: $(COUT)/hybrid $(COUT)/reference
	CYCLE_BIN="$(abspath $(COUT))" $(PYTHON) $(CYCLE)/test_cycle.py
