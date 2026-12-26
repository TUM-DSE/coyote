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

// Host-side check of sendRequestWindow against a plain buffer: beat bytes, zero padding after the
// request, the doorbell word, and refusal of requests that do not fit or of a misaligned window.
#include <cassert>
#include <cstdio>
#include <vector>
#include "coyote/cRequestWindow.hpp"

using namespace coyote;

static void checkRequest(size_t bytes, uint32_t streamId) {
    alignas(64) static uint8_t window[request_window::REGION_BYTES];
    std::vector<uint8_t> data(bytes);
    for (size_t i = 0; i < bytes; i++) data[i] = static_cast<uint8_t>(i * 7 + bytes);
    for (size_t i = 0; i < sizeof(window); i++) window[i] = 0xee;

    bool ok = sendRequestWindow(window, data.data(), bytes, streamId);
    assert(ok);
    for (size_t i = 0; i < request_window::DOORBELL_OFFSET; i++) {
        uint8_t expect = i < bytes ? data[i] : (i < ((bytes + 63) / 64) * 64 ? 0 : 0xee);
        assert(window[i] == expect);
    }
    uint32_t doorbell;
    std::memcpy(&doorbell, window + request_window::DOORBELL_OFFSET, sizeof(doorbell));
    assert(doorbell == (static_cast<uint32_t>(bytes) | (streamId << 16)));
    std::printf("request %4zu B, stream %2u: beats and doorbell match\n", bytes, streamId);
}

int main() {
    checkRequest(808, 9);
    checkRequest(112, 3);
    checkRequest(64, 1);
    checkRequest(1024, 63);
    alignas(64) static uint8_t window[request_window::REGION_BYTES];
    uint8_t byte = 0;
    assert(!sendRequestWindow(window, &byte, 0, 0));
    assert(!sendRequestWindow(window, window, 1025, 0));
    // A window base that is not 64 B aligned would split beats: refused, nothing written.
    for (size_t i = 0; i < sizeof(window); i++) window[i] = 0xee;
    assert(!sendRequestWindow(window + 16, &byte, 1, 0));
    for (size_t i = 0; i < sizeof(window); i++) assert(window[i] == 0xee);
    std::printf("r5_request_window_test: PASS\n");
    return 0;
}
