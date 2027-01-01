#pragma once
#include <systemc>
#include <cstdint>
#include <vector>

// Single P4 endpoint. The driver calls tick at a rising edge, after the
// combinational interface has resolved bank priority and byte enables.
struct ProgramL1m : sc_core::sc_module {
    explicit ProgramL1m(sc_core::sc_module_name name) : sc_module(name) {}

    struct Edge {
        bool reset;
        std::uint32_t words;
        bool read_start, read_invalid, read_ready;
        std::uint32_t read_word, read_bytes;
        bool write_start, write_invalid, write_accept, bad_beat, last, response_ready;
        std::uint32_t write_address, write_bytes;
        bool write_enable;
        std::uint64_t write_data, carry_data;
        std::uint8_t enables, carry_mask;
    };
    struct Read {
        bool valid = false, invalid = false;
        std::uint32_t left = 0, next = 0;
        std::uint64_t data = 0;
    } read;
    enum class Phase { idle, payload, flush, response };
    struct Write {
        Phase phase = Phase::idle;
        bool invalid = false;
        std::uint32_t left = 0, word = 0;
        std::uint8_t offset = 0, carry_mask = 0;
        std::uint64_t carry_data = 0;
    } write;

    void tick(const Edge& edge);

private:
    std::vector<std::uint64_t> ram;
};

void init_l1m();
