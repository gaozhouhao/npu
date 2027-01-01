#pragma once

#ifndef SC_PE_SIZE
#define SC_PE_SIZE 4
#endif

namespace sc_geometry {
inline constexpr unsigned side = SC_PE_SIZE;
static_assert(side == 4 || side == 16);
inline constexpr unsigned groups = side / 4; // packed K-by-four streams
#ifdef SC_MESH_DOT4
inline constexpr unsigned dot_lanes = 4;
static_assert(side == 4);
#else
inline constexpr unsigned dot_lanes = 1;
#endif
inline constexpr unsigned slot_bytes = side * dot_lanes * 256;
inline constexpr unsigned l1m_bank_bytes = 4096;
inline constexpr unsigned legacy_l1m = 16 * l1m_bank_bytes;
inline constexpr unsigned wide_l1m = 256 * l1m_bank_bytes;
}

void init_array();
void report_array();
