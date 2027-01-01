SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

SIM ?= vcs
TEST ?= npu_top_tb
CONFIG ?= default
BUILD_DIR ?= build
RUN_DIR ?= $(BUILD_DIR)/$(SIM)/$(TEST)/$(CONFIG)
VCS ?= vcs
VERILATOR ?= $(if $(shell command -v verilator 2>/dev/null),verilator,verilator-cli)
# Keep legacy model commands usable on this host without changing system Python.
PYTHON ?= $(if $(shell command -v python3 2>/dev/null),python3,$(if $(wildcard $(CURDIR)/build/resnet8-compat/runtime/bin/python),$(CURDIR)/build/resnet8-compat/runtime/bin/python,python3))
FC_PYTHON ?= python
DC ?= dc_shell
LC ?= lc_shell
TMAX ?= tmax
JOBS ?= 4
IDMA_OUTSTANDING ?= 4
GEMV ?= 1
PROGRAM ?= 0
ifeq ($(PROGRAM),1)
FLEXCROSS ?= 1
ifneq ($(FLEXCROSS)$(GEMV),11)
$(error PROGRAM=1 requires FLEXCROSS=1 GEMV=1)
endif
override DEFINES += NPU_PROGRAM
endif
FLEXCROSS ?= 0
CONV_BUF_POLICY ?= cycles
CONV_BUF_FLAGS = $(if $(filter 1,$(CONV_BUF)),--conv-buf --conv-buf-policy "$(CONV_BUF_POLICY)")
DEFINES ?=
PARAMS ?=
COMPILE_ARGS ?=
RUN_ARGS ?=
WAVE ?= 0
VERDI_HOME ?= /home/synopsys/verdi/Verdi_O-2018.09-SP2

# Lesson 1: keep UVM separate from the existing module-based testbenches.
UVM_TEST ?= pe_smoke_test
UVM_VERBOSITY ?= UVM_MEDIUM
UVM_WAVE ?= 0
UVM_RUN_DIR ?= $(BUILD_DIR)/vcs/pe_uvm/$(CONFIG)
UVM_RUN_ABS := $(abspath $(UVM_RUN_DIR))
UVM_PE_DIR := $(abspath sim/uvm/pe)
UVM_PE_SRCS := $(abspath rtl/compute/gemm_pe.sv) \
	$(UVM_PE_DIR)/pe_if.sv $(UVM_PE_DIR)/pe_pkg.sv $(UVM_PE_DIR)/pe_uvm_tb.sv

# All RTL is listed once. Testbench and shared verification sources are separate.
RTL_SRCS := $(shell cat sim/filelists/rtl.f)
ifeq ($(FLEXCROSS),1)
DMA ?= idma
ifneq ($(DMA),idma)
$(error FLEXCROSS=1 requires DMA=idma)
endif
override DEFINES += NPU_FLEXCROSS
ifeq ($(GEMV),0)
override DEFINES += NPU_DISABLE_GEMV
endif
endif
ifeq ($(DMA),idma)
RTL_SRCS := $(shell cat third_party/idma/rtl.f sim/filelists/idma.f) $(RTL_SRCS)
override DEFINES += NPU_IDMA NPU_IDMA_OUTSTANDING=$(IDMA_OUTSTANDING)
endif
TESTBENCHES := $(sort $(wildcard sim/tb/unit/*/*_tb.sv sim/tb/integration/*_tb.sv sim/tb/system/*_tb.sv))
TB_SRC := $(filter %/$(TEST).sv,$(TESTBENCHES))
ifeq ($(TEST),gemm_pe_wave_tb)
TB_SRC += sim/tb/unit/compute/gemm_pe_tb.sv
endif
SUPPORT_SRCS := $(wildcard sim/tb/support/*.sv)
SIM_SRCS := $(abspath $(RTL_SRCS) $(SUPPORT_SRCS) $(TB_SRC))
RUN_ABS := $(abspath $(RUN_DIR))
RUN_CWD ?= $(RUN_ABS)
EDA_ENV = NPU_BUILD_DIR="$(abspath $(BUILD_DIR))" NPU_PDK_ROOT="$(PDK_ROOT)"

ifeq ($(SIM),vcs)
SIM_EXE := $(RUN_ABS)/simv
SIM_COMPILE = $(VCS) -full64 -sverilog -timescale=1ns/1ps \
	-top $(TEST) $(SIM_SRCS) $(addprefix +define+,$(DEFINES)) \
	$(foreach p,$(PARAMS),-pvalue+$(TEST).$(p)) \
	$(if $(filter 1,$(WAVE)),-debug_access+all -P $(VERDI_HOME)/share/PLI/VCS/linux64/novas.tab $(VERDI_HOME)/share/PLI/VCS/linux64/pli.a) \
	-Mdir=$(RUN_ABS)/csrc -o $(SIM_EXE) -l $(RUN_ABS)/compile.log $(COMPILE_ARGS)
else ifeq ($(SIM),verilator)
SIM_EXE := $(RUN_ABS)/V$(TEST)
SIM_COMPILE = $(VERILATOR) --binary --timing --assert --trace \
	-Wall -Wno-TIMESCALEMOD -j $(JOBS) --top-module $(TEST) \
	$(if $(filter verilator-cli,$(notdir $(VERILATOR))),-MAKEFLAGS CFG_CXXFLAGS_PCH_I=-include) \
	--Mdir $(RUN_ABS) $(addprefix -D,$(DEFINES)) \
	$(addprefix -G,$(PARAMS)) $(SIM_SRCS) $(COMPILE_ARGS) \
	2>&1 | tee $(RUN_ABS)/compile.log
else
$(error SIM must be vcs or verilator)
endif

.PHONY: help list-tests compile test lint-rtl regression tail-check fusion-check pool-fifo-check fc-pool-check fc-alignment-check parameter-check stress wave uvm-pe uvm-pe-compile \
	mnist mnist-all mnist-fused resnet8-model resnet8 resnet8-perf resnet8-benchmark compiler-test python-check compiler-check \
	resnet50-prepare resnet50-model resnet50-reference resnet50-benchmark resnet50-compare resnet50-readpath-benchmark \
	synth synth-hold sram-lib sram-generate dft-precheck dft atpg atpg-resume \
	atpg-smoke mbist mbist-sim clean

help:
	@printf '%s\n' \
	  'make test TEST=npu_top_tb [SIM=vcs|verilator]' \
	  'make perf                  Full ResNet-50 INT8, PULP iDMA and native 64-bit LiteDRAM' \
	  'make perf DMA=legacy       Same network and DRAM with the original DMA' \
	  'make queue5-recovery-check       Queue 5 compiler, VAE, SC and RTL regression' \
	  'make queue5-resnet50-sc          Queue 5 INT8 ResNet-50 with streaming DDR' \
	  'make queue5-resnet50-softmax-sc  Same workload including FP16 Softmax' \
	  'make sc-perf               Fast SystemC estimate for the ResNet-50 replay' \
	  'make sc-dse                Sweep SystemC design points and rank by cycles' \
	  'make sc-check              Check timing model against V22 and directed cases' \
	  'make sc-cycle              SystemC NPU with only iDMA and LiteDRAM RTL' \
	  'make sc-diff               Compare hybrid and offline NPU RTL cycle traces' \
	  'make sc-cycle-check        Check mixed simulation and system counters' \
	  'make perf PROGRAM=1        Run the six-port ResNet-50 program with AXI64 LiteDRAM' \
	  'make perf PROGRAM=1 SC_MODEL=1  SystemC with RTL backend. SC_LOCKSTEP=1 checks every cycle, SC_PGO=0 disables GCC profiling' \
	  'make systemc-check         Lockstep program and L1M tests plus randomized crossbar comparison' \
	  'make program-check         Test the AXI64 instruction frontend, TRANS and compiler on Verilator' \
	  'make perf FLEXCROSS=1      Run AXI64 FlexCross with shared L1M and GEMM scheduling' \
	  'make flexcross-check       Check switch, tensor reads, GEMV and routed iDMA systems' \
	  'make idma-check            Verilator stream, response, tile, Pool and ADD checks' \
	  'make idma-system-check     End-to-end iDMA Pool, fusion, residual ADD and tail checks' \
	  'make memory-benchmark      Same as perf. Set MEMORY_MODES="fast64 litedram64" for comparison' \
	  'make perf-prepare          Generate ResNet-50 inputs, integer reference and DDR3 core only' \
	  'make memory-smoke          Explicit five-layer AXI64/LiteDRAM functional check' \
	  'make lint-rtl              Strict top-level Verilator lint' \
	  'make regression            All three functional suites with the original DMA' \
	  'make unit-check | integration-check | system-check   Run just one suite' \
	  'make unified-c-check       C bank access, PSUM priority, prefetch and write stalls' \
	  'make tail-check            Logical M/N/K tails, masked writes and Conv chaining' \
	  'make fusion-check          Streaming pool and fused/unfused Conv comparison' \
	  'make pool-fifo-check       FIFO capacity, independent writeback and completion checks' \
	  'make fc-pool-check         FC reshape coordinates and streaming MaxPool comparison' \
	  'make fc-alignment-check    FC software packing, hardware output and logical cropping' \
	  'make parameter-check       Rectangular and 1x1 array configurations' \
	  'make stress                Output/parameter reuse and dataflow checks' \
	  'make wave                  PE FSDB/VCD waveform (VCS + Verdi)' \
	  'make uvm-pe                First UVM lesson: one PE, directed checks (VCS)' \
	  'make uvm-pe UVM_WAVE=1     Also write pe_uvm.vcd; see docs/uvm_pe_tutorial.md' \
	  'make mnist | mnist-all     Checked-in MNIST inference artifacts' \
	  'make mnist-fused           Four MNIST images with on-chip Conv/MaxPool fusion' \
	  'make resnet8 | resnet8-perf MODEL=path/to/model.tflite' \
	  'make resnet8-benchmark      Same-input baseline/current integer correctness and performance' \
	  'make compiler-test         Compiler and dataflow unit tests with Python 3 and NumPy' \
	  'make python-check          Compiler, model tools and graph comparison without archived logs' \
	  'make compiler-check        Shared ABI, ONNX, legacy compatibility and residual graph RTL' \
	  'make resnet50-prepare      Normalize real ResNet-50 and emit a calibration template' \
	  'make resnet50-benchmark    Same as perf. Synthetic seed-8 weights, CBUF cycles schedule' \
	  'make resnet50-onnx-benchmark  Historical real-weight VCS run with fixed memory latency' \
	  'make conv-buf-benchmark    Same as perf. Use conv-buf-microbenchmark for three small cases' \
	  'make resnet50-compare      Matched baseline/current full-network performance comparison' \
	  'make resnet50-readpath-benchmark  Matched cache/prefetch ablation; reuses prepared model/goldens' \
	  'make synth [DESIGN=npu|gemm_pe] Synthesis using local process libraries' \
	  'make dft-precheck | dft | atpg | atpg-smoke | mbist | mbist-sim' \
	  'make list-tests            Available testbench names' \
	  'PARAMS="ROWS=2 COLS=3" DEFINES="NPU_PERF_ENABLE" RUN_ARGS="+K=17"' \
	  'COMPILE_ARGS adds simulator options; CONFIG selects a build directory.'

list-tests:
	@printf '%s\n' $(sort $(basename $(notdir $(TESTBENCHES))))

compile:
	@test -n "$(TB_SRC)" || { echo "Unknown testbench: $(TEST). Run make list-tests." >&2; exit 1; }
	@mkdir -p "$(RUN_ABS)"
	cd "$(RUN_ABS)" && $(SIM_COMPILE)

test: compile
	cd "$(RUN_CWD)" && $(SIM_EXE) +NPU_DATA_ROOT=$(CURDIR)/artifacts/npu $(RUN_ARGS) | tee "$(RUN_ABS)/simulation.log"
	@! grep -E '(^Fatal:|^Error:|^FAIL|TEST FAIL|TEST_FAIL)' "$(RUN_ABS)/simulation.log"
	@grep -Eiq 'PASS|RESNET8 NPU FINISHED' "$(RUN_ABS)/simulation.log"

lint-rtl:
	$(VERILATOR) --lint-only -Wall -Wno-TIMESCALEMOD --top-module npu_top $(addprefix -D,$(DEFINES)) $(RTL_SRCS) $(COMPILE_ARGS)

# Keep model-dependent, waveform and iDMA-only tests in their dedicated targets.
UNIT_TESTS := gemm_pe_tb gemm_array_tb gemm_cycle_controller_tb gemm_postprocess_tb \
	pool2d_configurable_tb pool2d_global_avg_tb pool_coordinate_mapper_tb pool_window_buffer_tb stream_maxpool2x2_tb \
	conv_buf_tb gemm_tile_order_multik_tb gemm_tile_order_pool_channel_tb gemm_tile_scheduler_tb npu_command_reader_tb \
	axi_read_mux_tb axi_read_width_adapter_tb axi_write_width_adapter_tb conv_patch_reader_tb pool_result_dma_tb result_write_dma_tb \
	npu_add_engine_tb conv_buf_bank_tb operand_bank_controller_tb operand_packer_tb result_param_buffer_tb
INTEGRATION_TESTS := operand_path_tb gemm_tile_compute_tb npu_gemm_engine_tb \
	gemm_dma_integration_tb gemm_read_error_tb gemm_output_tb
SYSTEM_TESTS := conv2d_npu_tb conv_pool_fused_npu_tb fc_pool_fused_npu_tb \
	maxpool_padding_npu_tb tail_tiles_npu_tb npu_fault_recovery_tb npu_top_tb
REGRESSION_TESTS := $(UNIT_TESTS) $(INTEGRATION_TESTS) $(SYSTEM_TESTS)
.PHONY: unit-check integration-check system-check
unit-check: CASES = $(UNIT_TESTS)
integration-check: CASES = $(INTEGRATION_TESTS)
system-check: CASES = $(SYSTEM_TESTS)
regression: CASES = $(REGRESSION_TESTS)
regression unit-check integration-check system-check:
	@for tb in $(CASES); do \
	    $(MAKE) --no-print-directory test TEST=$$tb; \
	done

RESNET50_ONNX ?= build/nvidia_reference_models/resnet50/resnet50_v1.onnx
RESNET50_OUT ?= $(BUILD_DIR)/resnet50-compiler
resnet50-prepare:
	$(FC_PYTHON) compiler/compile_onnx.py prepare --model "$(RESNET50_ONNX)" --out "$(RESNET50_OUT)"

RESNET50_BENCH_DIR ?= $(BUILD_DIR)/resnet50-benchmark
RESNET50_MODEL_DIR ?= $(RESNET50_BENCH_DIR)/model
RESNET50_CHECK_DIR ?= $(RESNET50_BENCH_DIR)/check
RESNET50_INPUT_SEED ?= 8
RESNET50_BENCH_SCALE ?= 0.0625
BENCH_BASELINE_REF ?= 9d3ccce
BENCH_CANDIDATE_REF ?= HEAD
DDR_WR_LATENCY ?= 0
resnet50-model:
	$(PYTHON) compiler/compile_onnx.py compile --model "$(RESNET50_ONNX)" \
		--out "$(RESNET50_MODEL_DIR)" --benchmark-only --dataflow "$(DATAFLOW)" $(CONV_BUF_FLAGS) \
		--benchmark-scale $(RESNET50_BENCH_SCALE) --input-seed $(RESNET50_INPUT_SEED)

resnet50-reference: resnet50-model
	$(PYTHON) scripts/model/run_graph_model.py prepare \
		--package "$(RESNET50_MODEL_DIR)" --out "$(RESNET50_CHECK_DIR)"

.PHONY: resnet50-onnx-benchmark
resnet50-onnx-benchmark: resnet50-model
	$(PYTHON) scripts/model/run_graph_model.py all \
		--package "$(RESNET50_MODEL_DIR)" --out "$(RESNET50_CHECK_DIR)" \
		--source-ref "$(BENCH_CANDIDATE_REF)" --label current \
		--read-latency $(DDR_RD_LATENCY) --write-latency $(DDR_WR_LATENCY)

resnet50-compare: resnet50-reference
	$(PYTHON) scripts/model/run_graph_model.py run --package "$(RESNET50_MODEL_DIR)" \
		--out "$(RESNET50_CHECK_DIR)" --source-ref "$(BENCH_BASELINE_REF)" --label baseline \
		--read-latency $(DDR_RD_LATENCY) --write-latency $(DDR_WR_LATENCY)
	$(PYTHON) scripts/model/run_graph_model.py check --package "$(RESNET50_MODEL_DIR)" \
		--out "$(RESNET50_CHECK_DIR)" --label baseline \
		--read-latency $(DDR_RD_LATENCY) --write-latency $(DDR_WR_LATENCY)
	$(PYTHON) scripts/model/run_graph_model.py run --package "$(RESNET50_MODEL_DIR)" \
		--out "$(RESNET50_CHECK_DIR)" --source-ref "$(BENCH_CANDIDATE_REF)" --label current \
		--read-latency $(DDR_RD_LATENCY) --write-latency $(DDR_WR_LATENCY)
	$(PYTHON) scripts/model/run_graph_model.py check --package "$(RESNET50_MODEL_DIR)" \
		--out "$(RESNET50_CHECK_DIR)" --label current \
		--read-latency $(DDR_RD_LATENCY) --write-latency $(DDR_WR_LATENCY)
	$(PYTHON) scripts/analysis/compare_graph_benchmarks.py \
		--baseline "$(RESNET50_CHECK_DIR)/baseline-report.json" \
		--current "$(RESNET50_CHECK_DIR)/current-report.json" --out "$(RESNET50_CHECK_DIR)/comparison.json"

RESNET50_READPATH_DIR ?= $(BUILD_DIR)/resnet50-readpath-benchmark
RESNET50_READPATH_REF ?= f7419986f24fb7a2ba9902eb5e451e147d6b7abc
resnet50-readpath-benchmark:
	$(PYTHON) scripts/model/benchmark_resnet50_readpath.py prepare \
		--package "$(RESNET50_MODEL_DIR)" --reference "$(RESNET50_CHECK_DIR)" --out "$(RESNET50_READPATH_DIR)"
	$(PYTHON) scripts/model/benchmark_resnet50_readpath.py run \
		--package "$(RESNET50_MODEL_DIR)" --reference "$(RESNET50_CHECK_DIR)" --out "$(RESNET50_READPATH_DIR)" \
		--source-ref "$(RESNET50_READPATH_REF)" --variant baseline \
		--read-latency $(DDR_RD_LATENCY) --write-latency $(DDR_WR_LATENCY)
	$(PYTHON) scripts/model/benchmark_resnet50_readpath.py check \
		--package "$(RESNET50_MODEL_DIR)" --reference "$(RESNET50_CHECK_DIR)" --out "$(RESNET50_READPATH_DIR)" --variant baseline \
		--read-latency $(DDR_RD_LATENCY) --write-latency $(DDR_WR_LATENCY)
	$(PYTHON) scripts/model/benchmark_resnet50_readpath.py run \
		--package "$(RESNET50_MODEL_DIR)" --reference "$(RESNET50_CHECK_DIR)" --out "$(RESNET50_READPATH_DIR)" \
		--source-ref "$(RESNET50_READPATH_REF)" --variant optimized \
		--read-latency $(DDR_RD_LATENCY) --write-latency $(DDR_WR_LATENCY)
	$(PYTHON) scripts/model/benchmark_resnet50_readpath.py check \
		--package "$(RESNET50_MODEL_DIR)" --reference "$(RESNET50_CHECK_DIR)" --out "$(RESNET50_READPATH_DIR)" --variant optimized \
		--read-latency $(DDR_RD_LATENCY) --write-latency $(DDR_WR_LATENCY)
	$(PYTHON) scripts/model/benchmark_resnet50_readpath.py compare \
		--package "$(RESNET50_MODEL_DIR)" --reference "$(RESNET50_CHECK_DIR)" --out "$(RESNET50_READPATH_DIR)"

compiler-check:
	$(FC_PYTHON) compiler/test_target_compat.py
	$(FC_PYTHON) compiler/test_onnx_frontend.py
	$(FC_PYTHON) compiler/test_graph_compiler.py
	$(FC_PYTHON) compiler/test_reference_int8.py
	$(FC_PYTHON) compiler/test_resnet8_compat.py
	$(FC_PYTHON) compiler/test_fc_layout.py
	$(FC_PYTHON) compiler/test_fc_pool.py
	$(FC_PYTHON) compiler/test_pool_channel_tiling.py
	$(FC_PYTHON) compiler/check_graph_compiler.py generate --out "$(BUILD_DIR)/compiler-graph-check"
	$(MAKE) test TEST=resnet8_npu_tb CONFIG=compiler-graph RUN_ARGS="$$($(FC_PYTHON) compiler/check_graph_compiler.py rtl-args --out '$(BUILD_DIR)/compiler-graph-check')"
	$(FC_PYTHON) compiler/check_graph_compiler.py check --out "$(BUILD_DIR)/compiler-graph-check"

tail-check:
	$(FC_PYTHON) compiler/test_pool_channel_tiling.py
	$(MAKE) test TEST=result_write_dma_tb CONFIG=tails-cols4 PARAMS="COLS=4"
	$(MAKE) test TEST=result_write_dma_tb CONFIG=tails-cols8 PARAMS="COLS=8"
	$(MAKE) test TEST=result_write_dma_tb CONFIG=tails-1x4 PARAMS="ROWS=1 COLS=4"
	$(MAKE) test TEST=result_write_dma_tb CONFIG=tails-3x5 PARAMS="ROWS=3 COLS=5"
	$(MAKE) test TEST=tail_tiles_npu_tb CONFIG=cols4 PARAMS="COLS=4"
	$(MAKE) test TEST=tail_tiles_npu_tb CONFIG=cols8 PARAMS="COLS=8"
	$(MAKE) test TEST=tail_tiles_npu_tb CONFIG=rows3-cols4 PARAMS="ROWS=3 COLS=4"
	$(MAKE) test TEST=tail_tiles_npu_tb CONFIG=rows8-cols4 PARAMS="ROWS=8 COLS=4"
	$(MAKE) test TEST=tail_tiles_npu_tb CONFIG=k24 PARAMS="K_TILE_SIZE=24"
	$(MAKE) test TEST=tail_tiles_npu_tb CONFIG=fused-tail-cols4 PARAMS="COLS=4 POOL_LINE_WORDS=14 FUSED_ONLY=1"
	$(MAKE) test TEST=tail_tiles_npu_tb CONFIG=fused-tail-cols8 PARAMS="COLS=8 POOL_LINE_WORDS=28 FUSED_ONLY=1"

fc-alignment-check:
	$(FC_PYTHON) compiler/test_fc_layout.py
	@for fc_case in resnet50 small-int8 resnet50-repeat; do \
	  $(FC_PYTHON) scripts/model/check_fc_alignment.py generate --case $$fc_case --out $(BUILD_DIR)/fc-alignment/$$fc_case; \
	  $(MAKE) --no-print-directory test TEST=fc_alignment_npu_tb CONFIG=$$fc_case RUN_ARGS="+CASE_DIR=$(abspath $(BUILD_DIR))/fc-alignment/$$fc_case"; \
	  $(FC_PYTHON) scripts/model/check_fc_alignment.py check --out $(BUILD_DIR)/fc-alignment/$$fc_case; \
	done

fc-pool-check:
	$(FC_PYTHON) compiler/test_fc_pool.py
	$(MAKE) test TEST=pool_window_buffer_tb
	$(MAKE) test TEST=pool_coordinate_mapper_tb
	$(MAKE) test TEST=fc_pool_fused_npu_tb CONFIG=fused-fc
	$(MAKE) test TEST=fc_pool_fused_npu_tb CONFIG=channels12 PARAMS="RESHAPE_C=12"
	$(MAKE) test TEST=fc_pool_fused_npu_tb CONFIG=overlap PARAMS="RESHAPE_H=3 RESHAPE_W=3 POOL_SH=1 POOL_SW=1"
	$(MAKE) test TEST=fc_pool_fused_npu_tb CONFIG=cols8 PARAMS="COLS=8 RESHAPE_C=8"
	$(MAKE) test TEST=fc_pool_fused_npu_tb CONFIG=cols8-channels16 PARAMS="COLS=8 RESHAPE_C=16 K=8 WRITE_RESPONSE_DELAY=50 EXPECT_POOL_BACKPRESSURE=1"
	$(MAKE) test TEST=fc_pool_fused_npu_tb CONFIG=gap-tail PARAMS="RESHAPE_H=6 RESHAPE_W=6 POOL_SH=3 POOL_SW=3 K=8 WRITE_RESPONSE_DELAY=50 EXPECT_POOL_BACKPRESSURE=1"
	$(MAKE) test TEST=fc_pool_fused_npu_tb CONFIG=single-k PARAMS="K=8"
	$(MAKE) test TEST=fc_pool_fused_npu_tb CONFIG=padding-rows PARAMS="REPEAT_INPUT_ROW=0"
	@set -e; for fc_pool_case in per-channel per-tensor overlap; do \
	  $(FC_PYTHON) scripts/model/check_fc_pool.py generate --case $$fc_pool_case --out $(BUILD_DIR)/fc-pool/$$fc_pool_case; \
	  $(MAKE) --no-print-directory test TEST=fc_alignment_npu_tb CONFIG=fc-pool-$$fc_pool_case RUN_ARGS="+CASE_DIR=$(abspath $(BUILD_DIR))/fc-pool/$$fc_pool_case"; \
	  $(FC_PYTHON) scripts/model/check_fc_pool.py check --out $(BUILD_DIR)/fc-pool/$$fc_pool_case; \
	done

pool-fifo-check:
	$(MAKE) test TEST=pool_result_dma_tb CONFIG=fifo1 PARAMS="FIFO_DEPTH=1"
	$(MAKE) test TEST=pool_result_dma_tb CONFIG=fifo3 PARAMS="FIFO_DEPTH=3"
	$(MAKE) test TEST=pool_result_dma_tb CONFIG=fifo16 PARAMS="FIFO_DEPTH=16"
	$(MAKE) test TEST=stream_maxpool2x2_tb CONFIG=fifo1-cols4 PARAMS="COLS=4 OUTPUT_FIFO_DEPTH=1"
	$(MAKE) test TEST=stream_maxpool2x2_tb CONFIG=fifo3-cols8 PARAMS="COLS=8 OUTPUT_FIFO_DEPTH=3"
	$(MAKE) test TEST=stream_maxpool2x2_tb CONFIG=fifo16-cols12 PARAMS="COLS=12 OUTPUT_FIFO_DEPTH=16"
	$(MAKE) test TEST=conv_pool_fused_npu_tb CONFIG=fifo-overlap PARAMS="WRITE_RESPONSE_DELAY=2000 POOL_OUTPUT_FIFO_DEPTH=3 EXPECT_POOL_OVERLAP=1 EXPECT_POOL_BACKPRESSURE=1"

fusion-check:
	$(MAKE) test TEST=pool_window_buffer_tb CONFIG=cols4 PARAMS="COLS=4"
	$(MAKE) test TEST=pool_window_buffer_tb CONFIG=cols8 PARAMS="COLS=8"
	$(MAKE) test TEST=stream_maxpool2x2_tb CONFIG=cols4 PARAMS="COLS=4"
	$(MAKE) test TEST=stream_maxpool2x2_tb CONFIG=cols8 PARAMS="COLS=8"
	$(MAKE) test TEST=stream_maxpool2x2_tb CONFIG=cols12 PARAMS="COLS=12"
	$(MAKE) test TEST=conv_pool_fused_npu_tb CONFIG=fused-system
	$(MAKE) test TEST=conv_pool_fused_npu_tb CONFIG=width6-rows3 PARAMS="OUT_W=6 ROWS=3"
	$(MAKE) test TEST=conv_pool_fused_npu_tb CONFIG=cols8 PARAMS="COLS=8"
	$(MAKE) test TEST=conv_pool_fused_npu_tb CONFIG=tile-crosses-row PARAMS="OUT_H=6 ROWS=3"
	$(MAKE) test TEST=conv_pool_fused_npu_tb CONFIG=overlap PARAMS="POOL_SH=1 POOL_SW=1"
	$(MAKE) test TEST=conv_pool_fused_npu_tb CONFIG=kernel3-stride2 PARAMS="OUT_H=6 ROWS=3 POOL_KH=3 POOL_KW=3"
	$(MAKE) test TEST=conv_pool_fused_npu_tb CONFIG=asymmetric PARAMS="OUT_W=9 ROWS=3 POOL_KH=3 POOL_KW=2 POOL_SH=1 POOL_SW=3"
	$(MAKE) test TEST=conv_pool_fused_npu_tb CONFIG=stride5-gaps PARAMS="OUT_H=9 OUT_W=9 ROWS=3 POOL_SH=5 POOL_SW=3"
	$(MAKE) test TEST=conv_pool_fused_npu_tb CONFIG=capacity-fallback PARAMS="POOL_SH=1 POOL_SW=1 LINE_WORDS=1 CAPACITY_FALLBACK=1"
	$(MAKE) test TEST=conv_pool_fused_npu_tb CONFIG=channel-tiling PARAMS="COUT=12 LINE_WORDS=16"
	$(MAKE) test TEST=conv_pool_fused_npu_tb CONFIG=channel-tiling-overlap PARAMS="COUT=12 POOL_SH=1 POOL_SW=1 LINE_WORDS=16 WRITE_RESPONSE_DELAY=30"
	$(MAKE) test TEST=conv_pool_fused_npu_tb CONFIG=channel-tiling-cols8 PARAMS="COUT=24 COLS=8 LINE_WORDS=32"
	$(MAKE) test TEST=conv_pool_fused_npu_tb CONFIG=full-buffer-stall PARAMS="POOL_SH=1 POOL_SW=1 WRITE_RESPONSE_DELAY=2000 POOL_OUTPUT_FIFO_DEPTH=1 REQUIRE_FULL_BUFFER=1"
	$(MAKE) test TEST=pool2d_configurable_tb

parameter-check:
	$(MAKE) test TEST=gemm_tile_scheduler_tb CONFIG=short-k PARAMS="TILE_COUNT_WIDTH=8 K_TILE_SIZE=16 ENABLE_MULTI_K_A_REUSE=0"
	$(MAKE) test TEST=gemm_tile_scheduler_tb CONFIG=single-ab PARAMS="A_BUFFER_COUNT=1 B_BUFFER_COUNT=1"
	$(MAKE) test TEST=npu_gemm_engine_tb CONFIG=1x1 PARAMS="ROWS=1 COLS=1"
	$(MAKE) test TEST=npu_gemm_engine_tb CONFIG=3x5 PARAMS="ROWS=3 COLS=5"
	$(MAKE) test TEST=gemm_tile_compute_tb CONFIG=2x3 PARAMS="ROWS=2 COLS=3 A_BUFFER_COUNT=2 B_BUFFER_COUNT=1"
	$(MAKE) test TEST=gemm_tile_compute_tb CONFIG=3x2 PARAMS="ROWS=3 COLS=2 A_BUFFER_COUNT=1 B_BUFFER_COUNT=2"
	$(MAKE) test TEST=gemm_tile_compute_tb CONFIG=1x1 PARAMS="ROWS=1 COLS=1"
	$(MAKE) test TEST=gemm_tile_compute_tb CONFIG=depth1 PARAMS="ROWS=4 COLS=3 DEPTH=1 A_BUFFER_COUNT=2 B_BUFFER_COUNT=1"
	$(MAKE) test TEST=gemm_tile_compute_tb CONFIG=int4 PARAMS="DATA_WIDTH=4 ACC_WIDTH=24 MEM_WORD_WIDTH=32"
	$(MAKE) test TEST=gemm_tile_compute_tb CONFIG=int16 PARAMS="DATA_WIDTH=16 ACC_WIDTH=48 MEM_WORD_WIDTH=64"
	$(MAKE) test TEST=result_write_dma_tb CONFIG=cols2 PARAMS="COLS=2"
	$(MAKE) test TEST=result_write_dma_tb CONFIG=cols3 PARAMS="COLS=3"
	$(MAKE) test TEST=result_write_dma_tb CONFIG=cols4 PARAMS="COLS=4"
	$(MAKE) test TEST=result_write_dma_tb CONFIG=cols5 PARAMS="COLS=5"

stress:
	$(MAKE) test TEST=param_slot_stress_npu_tb
	$(MAKE) test TEST=param_slot_stress_npu_tb CONFIG=a-reuse RUN_ARGS="+A_REUSE=1"
	$(MAKE) test TEST=gemm_output_tb CONFIG=a-reuse RUN_ARGS="+K=260 +A_REUSE=1 +INT8=1 +WRITE_GAP=3"
	$(MAKE) test TEST=gemm_output_tb CONFIG=b-reuse RUN_ARGS="+K=513 +N=20 +B_STATIONARY=1 +INT8=1 +WRITE_GAP=3 +CHECK_B_PREFETCH"

wave:
	$(MAKE) test SIM=vcs TEST=gemm_pe_wave_tb WAVE=1

# VCS supplies the real UVM 1.2 library and its DPI support.
uvm-pe-compile:
	@mkdir -p "$(UVM_RUN_ABS)"
	cd "$(UVM_RUN_ABS)" && $(VCS) -full64 -sverilog -timescale=1ns/1ps \
		-ntb_opts uvm-1.2 +incdir+$(UVM_PE_DIR) -top pe_uvm_tb $(UVM_PE_SRCS) \
		$(addprefix +define+,$(DEFINES)) $(if $(filter 1,$(UVM_WAVE)),-debug_access+all) \
		-Mdir=$(UVM_RUN_ABS)/csrc -o $(UVM_RUN_ABS)/simv \
		-l $(UVM_RUN_ABS)/compile.log $(COMPILE_ARGS)

uvm-pe: uvm-pe-compile
	cd "$(UVM_RUN_ABS)" && ./simv +UVM_TESTNAME=$(UVM_TEST) \
		+UVM_VERBOSITY=$(UVM_VERBOSITY) $(if $(filter 1,$(UVM_WAVE)),+UVM_WAVE) \
		$(RUN_ARGS) | tee simulation.log
	@grep -Eq '\[TEST_PASS\]' "$(UVM_RUN_ABS)/simulation.log"
	@grep -Eq '^UVM_ERROR[[:space:]]*:[[:space:]]*0[[:space:]]*$$' "$(UVM_RUN_ABS)/simulation.log"
	@grep -Eq '^UVM_FATAL[[:space:]]*:[[:space:]]*0[[:space:]]*$$' "$(UVM_RUN_ABS)/simulation.log"
	@! grep -Eq '^(Fatal:|Error:)' "$(UVM_RUN_ABS)/simulation.log"

mnist:
	$(MAKE) test TEST=mnist_npu_tb DEFINES="$(DEFINES) NPU_PERF_ENABLE" RUN_ARGS="+IMAGE=0 $(RUN_ARGS)"

mnist-all:
	$(MAKE) test TEST=mnist_npu_tb DEFINES="$(DEFINES) NPU_PERF_ENABLE"

mnist-fused:
	$(MAKE) test TEST=mnist_npu_tb CONFIG=fused-model \
		DEFINES="$(DEFINES) NPU_PERF_ENABLE" RUN_ARGS="+FUSE_CONV_POOL=1 $(RUN_ARGS)"

# The quick compiler suite needs only the dataflow tests from scripts/model.
# The full Python suite discovers those once alongside the other model tests.
MODEL_TEST_PATTERN := test_optimize_dataflow.py
compiler-test:
	$(PYTHON) -m unittest discover -s compiler -p 'test_*.py'
	$(PYTHON) -m unittest discover -s scripts/model -p '$(MODEL_TEST_PATTERN)'

python-check: MODEL_TEST_PATTERN := test_*.py
python-check: compiler-test
	$(PYTHON) -m unittest discover -s scripts/model/rollback_compat -p 'test_*.py'
	$(PYTHON) scripts/analysis/test_compare_graph_benchmarks.py

MODEL ?= models/resnet8/pretrainedResnet_quant.tflite
DATAFLOW ?= auto
MODEL_DIR ?= $(BUILD_DIR)/resnet8_model
resnet8-model:
	$(PYTHON) scripts/model/compile_resnet8_tflite.py "$(MODEL)" --output "$(MODEL_DIR)" --dataflow "$(DATAFLOW)"
	$(PYTHON) scripts/model/optimize_dataflow.py --model-dir "$(MODEL_DIR)" --dataflow "$(DATAFLOW)" $(CONV_BUF_FLAGS)

# Keep manifest decoding here: no generated shell environment or helper script.
RESNET_ARGS = $(shell $(PYTHON) -c 'import json; m=json.load(open("$(MODEL_DIR)/manifest.json")); print("+DESC_BASE=%x +DESC_COUNT=%d +LOGITS_BASE=%x" % (m["descriptor_addr"], m["descriptor_count"], m["logits_addr"]))')
resnet8: resnet8-model
	$(MAKE) test TEST=resnet8_npu_tb RUN_ARGS="+DDR_HEX=$(abspath $(MODEL_DIR))/ddr.hex $(RESNET_ARGS) $(RUN_ARGS)"

resnet8-perf:
	$(MAKE) resnet8 MODEL_DIR=$(BUILD_DIR)/resnet8_perf/model \
		RUN_DIR=$(BUILD_DIR)/resnet8_perf DEFINES="$(DEFINES) NPU_PERF_ENABLE" \
		RUN_ARGS="+DDR_RD_LATENCY=$(DDR_RD_LATENCY) $(RUN_ARGS)"
	cp "$(BUILD_DIR)/resnet8_perf/simulation.log" "$(BUILD_DIR)/resnet8_perf/perf.log"
	$(PYTHON) scripts/analysis/report_resnet8_perf.py --dir "$(BUILD_DIR)/resnet8_perf"
DDR_RD_LATENCY ?= 20

RESNET8_BENCH_DIR ?= $(BUILD_DIR)/resnet8-benchmark
RESNET8_BENCH_ZERO ?= $(BUILD_DIR)/resnet8-compat/zero
RESNET8_BENCH_NONZERO ?= $(BUILD_DIR)/resnet8-compat/nonzero
resnet8-benchmark:
	$(PYTHON) scripts/model/benchmark_resnet8.py \
		--model-dir "zero=$(RESNET8_BENCH_ZERO)" \
		--model-dir "nonzero=$(RESNET8_BENCH_NONZERO)" \
		--zero-input zero --seeded-input nonzero=8 \
		--baseline-ref "$(BENCH_BASELINE_REF)" --current-ref "$(BENCH_CANDIDATE_REF)" \
		--ddr-read-latency $(DDR_RD_LATENCY) --output "$(RESNET8_BENCH_DIR)"

# EDA commands are explicit targets and use the existing local technology setup.
DESIGN ?= npu
synth:
	mkdir -p "$(BUILD_DIR)/dc/$(DESIGN)"
	cd "$(BUILD_DIR)/dc/$(DESIGN)" && $(EDA_ENV) $(DC) -f "$(CURDIR)/scripts/synth/$(DESIGN).tcl" | tee run.log

synth-hold:
	mkdir -p "$(BUILD_DIR)/dc/npu_hold"
	cd "$(BUILD_DIR)/dc/npu_hold" && $(EDA_ENV) $(DC) -f "$(CURDIR)/scripts/synth/npu_fix_hold.tcl" | tee run.log

sram-lib:
	mkdir -p "$(BUILD_DIR)/dc/sram_lib"
	cd "$(BUILD_DIR)/dc/sram_lib" && $(EDA_ENV) $(LC) -f "$(CURDIR)/scripts/synth/operand_sram_lib.tcl" | tee run.log

PDK_ROOT ?= /home/ICer/eda/pdk/tsmc28
SRAM_MACRO_DIR ?= $(PDK_ROOT)/Memory/macros/operand_32x64
MC_HOME ?= $(PDK_ROOT)/Memory/compilers/tsn28hpcp1prf_20120200_130a
sram-generate:
	mkdir -p "$(SRAM_MACRO_DIR)"
	cp scripts/synth/operand_32x64.txt "$(SRAM_MACRO_DIR)/"
	cd "$(SRAM_MACRO_DIR)" && MC_HOME="$(MC_HOME)" \
		PATH="$(PDK_ROOT)/Memory/compilers/MC2_2012.02.00.d/bin/Linux-64:$$PATH" \
		perl "$(MC_HOME)/tsn28hpcp1prf_130a.pl" \
		-file operand_32x64.txt -SVT -NonBWEB -NonBIST -NonSLP -NonSD

dft-precheck:
	mkdir -p "$(BUILD_DIR)/dft/npu_precheck"
	cd "$(BUILD_DIR)/dft/npu_precheck" && $(EDA_ENV) $(DC) -f "$(CURDIR)/scripts/dft/npu_precheck.tcl" | tee run.log

dft:
	mkdir -p "$(BUILD_DIR)/dft/npu_scan"
	cd "$(BUILD_DIR)/dft/npu_scan" && $(EDA_ENV) $(DC) -f "$(CURDIR)/scripts/dft/npu_insert_scan.tcl" | tee run.log

ATPG_DIR ?= $(BUILD_DIR)/atpg/npu
atpg:
	mkdir -p "$(ATPG_DIR)"
	cd "$(ATPG_DIR)" && $(EDA_ENV) $(TMAX) -shell -tcl "$(CURDIR)/scripts/atpg/npu_stuck_at.tcl" | tee run.log

atpg-resume:
	cd "$(ATPG_DIR)" && $(EDA_ENV) $(TMAX) -shell -tcl "$(CURDIR)/scripts/atpg/npu_resume_stuck_at.tcl" | tee resume.log

STDCELL_V ?= $(PDK_ROOT)/logic/tcbn28hpcplusbwp40p140_180b/verilog/tcbn28hpcplusbwp40p140.v
SRAM_V ?= $(SRAM_MACRO_DIR)/ts5n28hpcpsvta32x64m2f_130a/VERILOG/ts5n28hpcpsvta32x64m2f_130a_tt0p9v25c.v
SYNOPSYS_TMAX ?= /home/synopsys/txs/O-2018.06-SP1
SCAN_NETLIST ?= $(BUILD_DIR)/dft/npu_scan/npu_scan.v
atpg-smoke:
	cd "$(ATPG_DIR)" && SYNOPSYS_TMAX="$(SYNOPSYS_TMAX)" \
		"$(SYNOPSYS_TMAX)/bin/stil2verilog" npu_stuck_at.stil npu_patterns_tb \
		-parallel 2 -first 0 -last 9 -tb_module_name npu_patterns_tb -replace -log stil2verilog.log
	cd "$(ATPG_DIR)" && $(VCS) -full64 -sverilog -timescale=1ns/1ps \
		+define+UNIT_DELAY +notimingcheck -debug_access+all -debug_region+cell \
		-top npu_patterns_tb "$(STDCELL_V)" "$(SRAM_V)" \
		"$(abspath $(SCAN_NETLIST))" npu_patterns_tb.v -o simv_patterns -l vcs_compile.log
	cd "$(ATPG_DIR)" && ./simv_patterns -l vcs_sim.log
	grep 'Simulation of 10 patterns completed with 0 mismatches' "$(ATPG_DIR)/vcs_sim.log"

MBIST_DIR ?= $(BUILD_DIR)/mbist/sram_probe
mbist:
	mkdir -p "$(MBIST_DIR)"
	cd "$(MBIST_DIR)" && $(EDA_ENV) $(DC) -f "$(CURDIR)/scripts/mbist/dc_sram_probe.tcl" | tee run.log

mbist-sim:
	cd "$(MBIST_DIR)" && $(VCS) -full64 -sverilog -timescale=1ns/1ps \
		+define+UNIT_DELAY +notimingcheck -top dw_mbist_sram_probe_tb \
		"$(STDCELL_V)" "$(SRAM_V)" mbist_mapped.v \
		"$(CURDIR)/sim/mbist/dw_mbist_sram_probe_tb.sv" -o simv -l vcs_compile.log
	cd "$(MBIST_DIR)" && ./simv -l vcs_sim.log
	grep 'PASS: DC DesignWare MBIST normal and injected-fault tests' "$(MBIST_DIR)/vcs_sim.log"

# Preserve reports, logs, generated models and waveforms for later inspection.
clean:
	find "$(BUILD_DIR)" -type f \( -name '*.o' -o -name '*.d' \) -delete

.PHONY: unified-c-check unified-c-cases
unified-c-check:
	$(MAKE) test TEST=gemm_output_tb CONFIG=unified-c RUN_ARGS="+K=260 +A_REUSE=1 +WRITE_GAP=9 +CHECK_A_PREFETCH"
	$(MAKE) unified-c-cases TEST=gemm_output_tb CONFIG=unified-c
	$(MAKE) test TEST=gemm_output_tb CONFIG=unified-c-single-a \
		PARAMS="A_BUFFER_COUNT=1" RUN_ARGS="+K=517 +N=20 +A_REUSE=1 +WRITE_GAP=9"
	$(MAKE) test TEST=gemm_output_tb CONFIG=unified-c-small \
		PARAMS="K_TILE_SIZE=8 PSUM_SLOTS=3" RUN_ARGS="+K=21 +N=20 +A_REUSE=1 +WRITE_GAP=5"

unified-c-cases:
	cd "$(RUN_CWD)" && for args in "+K=32 +CHECK_A_PREFETCH" "+K=32 +B_STATIONARY=1" \
	    "+K=260" "+K=517 +N=20 +A_REUSE=1 +WRITE_GAP=9" \
	    "+K=773 +N=20 +A_REUSE=1 +INT8=1 +WRITE_GAP=13" \
	    "+K=257 +N=20 +A_REUSE=1 +INT8=1 +WRITE_GAP=10 +CHECK_PSUM_PRIORITY" \
	    "+K=257 +M=20 +B_STATIONARY=1 +INT8=1 +WRITE_GAP=12 +CHECK_PSUM_PRIORITY" \
	    "+K=257 +N=20 +A_REUSE=1 +WRITE_GAP=256 +CHECK_PSUM_WRAP"; do \
	    $(SIM_EXE) $$args | tee "case-$$args.log"; \
	    grep -q '^TEST_PASS gemm_output_tb' "case-$$args.log"; \
	done

CONV_BUF_OUT ?= build/conv_buf
CONV_BUF_RUN = CONV_BUF_OUT="$(CONV_BUF_OUT)" CONV_BUF_POLICY="$(CONV_BUF_POLICY)" \
	CONV_DATAFLOW="$(DATAFLOW)" $(PYTHON) scripts/model/benchmark_conv_buf.py
CONV_BUF_CASES ?= tiny tail fused point partial both:off:a:b ring unaligned fallback
.PHONY: conv-buf-build conv-buf-check conv-buf-benchmark
conv-buf-build:
	mkdir -p $(CONV_BUF_OUT)
	$(VERILATOR) --cc --exe --build -j $(JOBS) --assert -Wno-fatal -DNPU_PERF_ENABLE \
		--top-module npu_top -f sim/filelists/rtl.f -CFLAGS "-std=c++20 -O3" \
		-MAKEFLAGS CFG_CXXFLAGS_PCH_I=-include --Mdir $(CONV_BUF_OUT)/obj \
		"$(CURDIR)/scripts/model/rollback_compat/graph_driver.cpp"

conv-buf-check: conv-buf-build
	$(MAKE) test TEST=conv_buf_bank_tb
	$(MAKE) test TEST=conv_buf_tb
	$(MAKE) test TEST=conv2d_npu_tb CONFIG=conv-buf RUN_ARGS="+CONV_BUF +RANDOM_STALL"
	$(CONV_BUF_RUN) $(CONV_BUF_CASES)

.PHONY: conv-buf-microbenchmark
conv-buf-microbenchmark: conv-buf-build
	$(CONV_BUF_RUN) case1 case2 case3
	$(PYTHON) scripts/analysis/report_conv_buf.py $(CONV_BUF_OUT) case1 case2 case3

.PHONY: conv-buf-resnet8
conv-buf-resnet8: conv-buf-build
	$(MAKE) resnet8-model MODEL_DIR=$(CONV_BUF_OUT)/model CONV_BUF=0
	$(PYTHON) -c "import numpy as np; np.save('$(CONV_BUF_OUT)/seed.npy',np.random.RandomState(8).randint(-128,128,size=(32,32,3)).astype(np.int8))"
	$(PYTHON) scripts/model/compile_resnet8_tflite.py "$(MODEL)" --output "$(CONV_BUF_OUT)/seed" --dataflow "$(DATAFLOW)" --input-npy "$(CONV_BUF_OUT)/seed.npy"
	$(PYTHON) scripts/model/optimize_dataflow.py --model-dir "$(CONV_BUF_OUT)/seed" --dataflow "$(DATAFLOW)"
	$(CONV_BUF_RUN) resnet8 resnet8seed

.PHONY: conv-buf-resnet50
conv-buf-resnet50: conv-buf-build
	printf '%s  %s\n' 358c5906f4057cfff3506a63bcf7b502e69e566bdaa9ea598466fe002c3bd3fa "$(RESNET50_ONNX)" | sha256sum -c -
	$(MAKE) resnet50-model RESNET50_MODEL_DIR=$(CONV_BUF_OUT)/r50-model CONV_BUF=0
	$(CONV_BUF_RUN) resnet50
	$(PYTHON) scripts/analysis/report_conv_buf.py $(CONV_BUF_OUT) resnet50

# The optional SystemC model is independent of the RTL simulator.
SC_DIR := $(BUILD_DIR)/sc-perf
SC_BIN := $(SC_DIR)/npu_perf
SYSTEMC_HOME ?= $(if $(wildcard $(CURDIR)/build/systemc/usr/include/systemc),$(CURDIR)/build/systemc/usr)
ifneq ($(SYSTEMC_HOME),)
SC_LIBDIR ?= $(dir $(firstword $(wildcard $(SYSTEMC_HOME)/lib*/libsystemc.so $(SYSTEMC_HOME)/lib/*/libsystemc.so)))
SC_CFLAGS = -isystem "$(SYSTEMC_HOME)/include"
SC_LIBS = -L"$(SC_LIBDIR)" -Wl,-rpath,"$(SC_LIBDIR)" -lsystemc
else
SC_CFLAGS = $(shell pkg-config --cflags systemc)
SC_LIBS = $(shell pkg-config --libs systemc)
endif
SC_SWEEP ?= --sweep rows=4,8 --sweep k_tile=256,128 --sweep bank_bytes=4096,2048
SC_RUN = $(PYTHON) sim/systemc/run.py --binary "$(SC_BIN)"
.PHONY: sc-build sc-perf sc-dse sc-check
sc-build: $(SC_BIN)
$(SC_BIN): sim/systemc/npu_perf.cpp sim/systemc/timing.hpp
	@if [[ -z "$(SYSTEMC_HOME)" ]] && ! pkg-config --exists systemc; then \
	    echo "Install libsystemc-dev or set SYSTEMC_HOME. See docs/systemc_perf.md" >&2; exit 1; fi
	@mkdir -p "$(@D)"
	$(CXX) -std=c++17 -O3 -Wall -Wextra $(CXXFLAGS) $(SC_CFLAGS) $< -o "$@" $(SC_LIBS) -pthread

sc-perf: sc-build
	$(SC_RUN) --out "$(SC_DIR)/single" $(SC_ARGS)

sc-dse: sc-build
	$(SC_RUN) --out "$(SC_DIR)/sweep" $(SC_SWEEP) $(SC_ARGS)

sc-check: sc-build
	SC_BINARY="$(abspath $(SC_BIN))" $(PYTHON) sim/systemc/test_model.py

include sim/systemc/cycle/cycle.mk

# System performance always starts with the full scheduled ResNet-50 replay.
# Explicit microbenchmarks and historical comparisons keep their original models.
MEMORY_MODES ?= litedram64
MEMORY_WORKLOAD ?= resnet50
LITEDRAM_OUT ?= $(BUILD_DIR)/litedram
.PHONY: perf perf-prepare memory-benchmark memory-smoke litedram-core idma-check idma-system-check flexcross-check
perf resnet50-benchmark conv-buf-benchmark: memory-benchmark
perf-prepare: MEMORY_PREPARE_ONLY = 1
memory-smoke: MEMORY_WORKLOAD = smoke

ifneq ($(wildcard .venv/bin/python),)
perf-prepare memory-smoke memory-benchmark litedram-core idma-check idma-system-check flexcross-check: export PATH := $(CURDIR)/.venv/bin:$(PATH)
endif

idma-check: IDMA_TESTS = npu_idma_read_tb npu_idma_write_tb idma_result_writer_tb \
    axi_read_mux_tb gemm_read_error_tb conv_buf_idma_tb idma_operand_fetch_tb \
    idma_read_align_tb idma_pool_engine_tb idma_add_engine_tb pool_result_dma_tb stream_maxpool2x2_tb
IDMA_SYSTEM_TESTS := idma_aux_npu_tb npu_fault_recovery_tb maxpool_padding_npu_tb conv_pool_fused_npu_tb \
    fc_pool_fused_npu_tb tail_tiles_npu_tb
idma-system-check: IDMA_TESTS = $(IDMA_SYSTEM_TESTS)
flexcross-check: IDMA_TESTS = npu_command_reader_tb flexcross_prefetch_npu_tb \
    npu_flexcross_tb flexcross_tensor_reader_tb flexcross_gemv_tb gemm_tile_scheduler_tb \
    idma_operand_fetch_tb idma_pool_engine_tb conv_buf_idma_tb $(IDMA_SYSTEM_TESTS)
flexcross-check: FLEXCROSS = 1
idma-check idma-system-check flexcross-check:
	@for tb in $(IDMA_TESTS); do \
	    $(MAKE) --no-print-directory test TEST=$$tb SIM=verilator DMA=idma FLEXCROSS=$(FLEXCROSS) \
	        CONFIG=$(if $(filter 1,$(FLEXCROSS)),flexcross,idma)-$(IDMA_OUTSTANDING) \
	        COMPILE_ARGS="-Wno-fatal --trace-depth 1"; \
	done

.PHONY: systemc-check
systemc-check: export VERILATOR := $(VERILATOR)
systemc-check: export JOBS := $(JOBS)
systemc-check: export LOCKSTEP := 1
systemc-check:
	@for test in smoke l1m; do \
	    dir="$(abspath $(BUILD_DIR))/systemc/$$test"; \
	    bash sim/systemc/build.sh "$$dir" --$$test; \
	    "$$dir/Vgraph_model_npu_tb"; \
	done
	bash sim/systemc/tests/crossbar_diff.sh "$(abspath $(BUILD_DIR))/systemc/crossbar"

# Program v1 uses a different image ABI. Keep the descriptor regression separate.
.PHONY: program-check
PROGRAM_DIR := $(abspath $(BUILD_DIR)/program)
PROGRAM_FLAGS := -Wno-fatal --no-trace --output-split 0 -MAKEFLAGS VM_PARALLEL_BUILDS=0 \
                 -MAKEFLAGS OPT_FAST=-O0 -MAKEFLAGS OPT_SLOW=-O0 -MAKEFLAGS OPT_GLOBAL=-O0 -CFLAGS -pipe
program-check:
	$(PYTHON) -m unittest discover -s compiler -p 'test_program.py'
	@for tb in program_reader_tb program_l1m_tb program_npu_tb program_image_tb; do \
	    action=test; if [[ $$tb == program_image_tb ]]; then action=compile; fi; \
	    $(MAKE) --no-print-directory $$action \
	        TEST=$$tb SIM=verilator PROGRAM=1 RUN_DIR="$(PROGRAM_DIR)/$$tb" \
	        COMPILE_ARGS="$(PROGRAM_FLAGS)"; \
	done
	$(PYTHON) compiler/check_program.py --rtl "$(PROGRAM_DIR)/program_image_tb/Vprogram_image_tb"

litedram-core:
	$(PYTHON) sim/litedram/generate.py --output-dir "$(LITEDRAM_OUT)" $(if $(LITEDRAM_CONFIG),--config "$(LITEDRAM_CONFIG)")

perf-prepare memory-smoke memory-benchmark:
	VERILATOR="$(VERILATOR)" $(PYTHON) scripts/model/benchmark_memory.py \
		--jobs $(JOBS) --modes $(MEMORY_MODES) $(if $(filter 1,$(PROGRAM)),--program $(if $(filter 1,$(PROGRAM_WHOLE)),--whole-tensors)) \
		$(if $(filter 1,$(SC_MODEL)),--systemc) $(if $(filter 1,$(SC_LOCKSTEP)),--lockstep) $(if $(SC_PGO),--sc-pgo $(SC_PGO)) \
		$(if $(DMA),--dma $(DMA)) --outstanding $(IDMA_OUTSTANDING) $(if $(filter 1,$(FLEXCROSS)),--flexcross $(if $(filter 0,$(GEMV)),--no-gemv)) \
		$(if $(MEMORY_OUT),--out "$(MEMORY_OUT)",--out-root "$(BUILD_DIR)/memory-perf") \
		$(if $(MEMORY_PACKAGE),--package "$(MEMORY_PACKAGE)",--workload $(MEMORY_WORKLOAD)) \
		$(if $(LITEDRAM_CONFIG),--config "$(LITEDRAM_CONFIG)") $(if $(BASELINE_TOP),--baseline-top "$(BASELINE_TOP)") \
		$(if $(filter 1,$(MEMORY_PREPARE_ONLY)),--prepare-only)

.PHONY: queue5-recovery-check
queue5-recovery-check:
	bash sim/recovery/check.sh

.PHONY: queue5-resnet50-sc queue5-resnet50-softmax-sc
queue5-resnet50-sc queue5-resnet50-softmax-sc: Q5_RUN = $(BUILD_DIR)/$(patsubst %-sc,%,$@)
queue5-resnet50-sc queue5-resnet50-softmax-sc:
	$(PYTHON) scripts/model/prepare_queue5_resnet50.py "$(Q5_RUN)/image"
	$(if $(findstring softmax,$@),$(PYTHON) scripts/model/prepare_queue5_softmax.py "$(Q5_RUN)/image/queue5" "$(Q5_RUN)/mixed")
	VERILATOR="$(VERILATOR)" bash sim/recovery/graph_build.sh "$(Q5_RUN)/model"
	$(PYTHON) sim/recovery/graph_run.py "$(Q5_RUN)/$(if $(findstring softmax,$@),mixed,image/queue5)" \
	    "$(Q5_RUN)/model/Vqueue5_graph" "$(Q5_RUN)/results"
