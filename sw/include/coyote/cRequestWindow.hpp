/**
 * This file is part of the Coyote <https://github.com/fpgasystems/Coyote>
 *
 * MIT Licence
 * Copyright (c) 2026, Systems Group, ETH Zurich
 * All rights reserved.
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */

#ifndef _COYOTE_CREQUESTWINDOW_HPP_
#define _COYOTE_CREQUESTWINDOW_HPP_

#include <cstddef>
#include <cstdint>
#include <algorithm>
#include <atomic>
#include <cstring>
#include <stdexcept>
#include <sys/mman.h>
#include "cDefs.hpp"
#if defined(__x86_64__) || defined(__i386__)
#include <immintrin.h>
#endif

namespace coyote {

/*
 * Host side of the R5 provider posted request window (hw/hdl/coprocessor/r5_request_window.sv).
 * The window is mapped write-only at its base address. A request is written as 64 B beats in any
 * order at beat offsets (beat i at i * 64), then one doorbell write carries the byte count and the
 * stream ID. Use a write-combining mapping and send with AVX-512 stores when available.
 */
namespace request_window {
    constexpr size_t BEAT_BYTES = 64;
    constexpr size_t MAX_BEATS = 16;
    constexpr size_t DOORBELL_OFFSET = MAX_BEATS * BEAT_BYTES;
    constexpr size_t MAX_BYTES = DOORBELL_OFFSET;
    constexpr size_t REGION_BYTES = 4096;
}

/*
 * Maps the request window of vFPGA `fd` write-combining (MMAP_REQUEST_WINDOW, a driver built with
 * EN_V80_R5_PROVIDER_REQUEST_ROUTE). Returns the window base.
 */
inline volatile uint8_t *mapRequestWindow(int fd) {
    void *base = mmap(nullptr, request_window::REGION_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd,
                      MMAP_REQUEST_WINDOW);
    if (base == MAP_FAILED) throw std::runtime_error("ERROR: request window mmap failed");
    return static_cast<volatile uint8_t *>(base);
}

/*
 * Drains the write-combining buffers: the window's WC stores are weakly ordered, and a doorbell that
 * reaches the window before its data is refused. A compiler or C++ release fence does not do this on x86.
 */
inline void flushRequestWindow() {
#if defined(__x86_64__) || defined(__i386__)
    _mm_sfence();
#elif defined(__aarch64__)
    asm volatile("dsb st" ::: "memory");
#else
    std::atomic_thread_fence(std::memory_order_seq_cst);
#endif
}

/*
 * Writes one 64 B beat from the 64 B-aligned `beat` to the 64 B-aligned `dst` with full-width stores.
 * The window refuses any write narrower than a beat, so the copy must not become narrow string or byte
 * stores (a memcpy into the mapping compiles to rep movsl, 4 B writes). Without AVX-512, four 16 B
 * stores fill one write-combining line, which the flush emits as one 64 B write.
 */
inline void storeRequestWindowBeat(volatile uint8_t *dst, const uint8_t *beat) {
    uint8_t *out = const_cast<uint8_t *>(dst);
#if defined(__AVX512F__)
    _mm512_store_si512(out, _mm512_load_si512(beat));
#elif defined(__x86_64__) || defined(__i386__)
    for (size_t i = 0; i < request_window::BEAT_BYTES; i += 16) {
        _mm_stream_si128(reinterpret_cast<__m128i *>(out + i),
                         _mm_load_si128(reinterpret_cast<const __m128i *>(beat + i)));
    }
#elif defined(__aarch64__)
    for (size_t i = 0; i < request_window::BEAT_BYTES; i += 16) {
        uint64_t lo, hi;
        std::memcpy(&lo, beat + i, 8);
        std::memcpy(&hi, beat + i + 8, 8);
        asm volatile("stp %x0, %x1, [%2]" ::"r"(lo), "r"(hi), "r"(out + i) : "memory");
    }
#else
    std::memcpy(out, beat, request_window::BEAT_BYTES);
#endif
}

/*
 * Writes one request of `bytes` from `data` into the window at `window`, then rings the doorbell.
 * Returns false (and writes nothing) if the request does not fit the window or `window` is not 64 B
 * aligned (mapRequestWindow returns a page-aligned base).
 */
inline bool sendRequestWindow(volatile uint8_t *window, const void *data, size_t bytes, uint32_t streamId) {
    if (bytes == 0 || bytes > request_window::MAX_BYTES) return false;
    if (reinterpret_cast<uintptr_t>(window) % request_window::BEAT_BYTES != 0) return false;
    const auto *src = static_cast<const uint8_t *>(data);
    size_t beats = (bytes + request_window::BEAT_BYTES - 1) / request_window::BEAT_BYTES;

    for (size_t beat = 0; beat < beats; beat++) {
        alignas(64) uint8_t buf[request_window::BEAT_BYTES] = {0};
        size_t off = beat * request_window::BEAT_BYTES;
        std::memcpy(buf, src + off, std::min(request_window::BEAT_BYTES, bytes - off));
        storeRequestWindowBeat(window + off, buf);
    }
    // The data before the doorbell, so the doorbell never passes it; then the doorbell itself, so it is
    // not held in a write-combining buffer.
    flushRequestWindow();
    uint32_t doorbell = static_cast<uint32_t>(bytes) | (streamId << 16);
    *reinterpret_cast<volatile uint32_t *>(window + request_window::DOORBELL_OFFSET) = doorbell;
    flushRequestWindow();
    return true;
}

}

#endif // _COYOTE_CREQUESTWINDOW_HPP_
