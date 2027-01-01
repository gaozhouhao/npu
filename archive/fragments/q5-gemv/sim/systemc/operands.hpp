#pragma once
#include <cstdint>
#include <array>
#include "array.hpp"

void init_operands();
void report_operands();

// MATRIX and GEMV share two slots per operand. The 4x4 DOT4 mesh has
// the same 128-bit aggregate read width as the 16x16 scalar mesh.
#ifdef SC_MESH_DOT4
inline constexpr unsigned operand_vector_bytes = sc_geometry::side * sc_geometry::dot_lanes;
static_assert(operand_vector_bytes == 16 && sc_geometry::slot_bytes == 4096);
#else
inline constexpr unsigned operand_vector_bytes = sc_geometry::side;
#endif
// Offset counts 64-bit load beats.
void operand_write(bool weights, unsigned slot, unsigned offset, std::uint64_t data);
using OperandVector = std::array<std::uint32_t, operand_vector_bytes / 4>;
OperandVector operand_read(bool weights, unsigned slot, unsigned step, unsigned bytes);

// Only a currently executing PE4 MATRIX enables packed operand accesses.
unsigned sc_pe4_pitch(bool weights);
