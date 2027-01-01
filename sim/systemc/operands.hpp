#pragma once
#include <cstdint>

void init_operands();
void report_operands();

// Both PE4 MATRIX and DOT4 access the same two 1 KiB slots per operand.
// Offset counts 64-bit load beats, k and pitch count 32-bit vectors.
void operand_write(bool weights, unsigned slot, unsigned offset, std::uint64_t data);
std::uint32_t operand_read(bool weights, unsigned slot, unsigned k, unsigned pitch);

// Only a currently executing PE4 MATRIX enables packed operand accesses.
unsigned sc_pe4_pitch(bool weights);
