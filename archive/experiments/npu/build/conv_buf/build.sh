source ../npu-env/bin/activate
verilator-cli --cc --exe --build -j 4 --assert -Wno-fatal -DNPU_PERF_ENABLE --top-module npu_top -f sim/filelists/rtl.f -CFLAGS "-std=c++20 -O3" -MAKEFLAGS CFG_CXXFLAGS_PCH_I=-include --Mdir build/conv_buf/obj "$PWD/scripts/model/rollback_compat/graph_driver.cpp" >build/conv_buf/build.log 2>&1
