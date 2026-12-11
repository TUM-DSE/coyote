/*
 * Copyright (c) 2025, Systems Group, ETH Zurich
 * All rights reserved.
 *
 * This test is part of the Coyote source tree and is licensed under the MIT
 * License. See LICENSE.md.
 */

#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <stdint.h>
#include <string.h>

#define ERESTARTSYS 512
#include "../../driver/src/reconfig/reconfig_app_ioctl.h"

struct mock {
    unsigned int locks;
    unsigned int unlocks;
    unsigned int sets;
    unsigned int starts;
    unsigned int waits;
    unsigned int completion_resets;
    unsigned int coupled;
    uint32_t decouple_mask;
    uint32_t couple_mask;
    unsigned long start_args[4];
    int start_result;
    int wait_result;
    int completion_pending;
};

static void mock_lock(void *context) { ((struct mock *)context)->locks++; }
static void mock_unlock(void *context) { ((struct mock *)context)->unlocks++; }
static void mock_clear_completion(void *context) {
    struct mock *mock = context;
    mock->completion_resets++;
    mock->completion_pending = 0;
}
static void mock_decouple(void *context, unsigned int mask) {
    struct mock *mock = context;
    mock->sets++;
    mock->decouple_mask = mask;
}
static int mock_start(void *context, const unsigned long args[4]) {
    struct mock *mock = context;
    mock->starts++;
    memcpy(mock->start_args, args, sizeof(mock->start_args));
    if (mock->start_result == 0)
        mock->completion_pending = 1;
    return mock->start_result;
}
static int mock_interruptible_wait(void *context) {
    struct mock *mock = context;
    return mock->wait_result;
}
static int mock_uninterruptible_wait(void *context) {
    struct mock *mock = context;
    assert(mock->completion_pending);
    mock->completion_pending = 0; /* The hardware completion IRQ arrives. */
    return 0;
}
static void mock_clear_completed(void *context) {
    struct mock *mock = context;
    assert(!mock->completion_pending);
    mock->completion_resets++;
}
static int mock_wait(void *context) {
    struct mock *mock = context;
    mock->waits++;
    if (mock->wait_result == 0)
        mock->completion_pending = 0; /* IRQ satisfied the interruptible wait. */
    return coyote_wait_for_completion(
        context, mock_interruptible_wait, mock_uninterruptible_wait,
        mock_clear_completed
    );
}
static void mock_couple(void *context, unsigned int mask) {
    struct mock *mock = context;
    assert(!mock->completion_pending);
    mock->coupled++;
    mock->couple_mask = mask;
}

static const struct coyote_app_reconfig_ops ops = {
    .lock = mock_lock,
    .unlock = mock_unlock,
    .clear_completion = mock_clear_completion,
    .decouple = mock_decouple,
    .start = mock_start,
    .wait = mock_wait,
    .couple = mock_couple,
};

static void test_region_target_independent_of_configuration(void) {
    struct mock mock = {0};
    const unsigned long args[5] = { 0x1234, 4096, 55, 2, 5 };
    int result = coyote_reconfigure_app(&mock, args, 8, 16, &ops);

    assert(result == 0);
    assert(mock.decouple_mask == (1U << 5));
    assert(mock.couple_mask == (1U << 5));
    assert(mock.start_args[3] == 2); /* crid is still used for buffer lookup */
    assert(mock.coupled == 1 && mock.locks == 1 && mock.unlocks == 1);
    assert(mock.completion_resets == 2);
}

static void test_first_and_last_region(void) {
    struct mock first = {0};
    const unsigned long first_args[5] = {0, 0, 0, 9, 0};
    assert(coyote_reconfigure_app(&first, first_args, 8, 16, &ops) == 0);
    assert(first.decouple_mask == 1U && first.couple_mask == 1U);

    struct mock last = {0};
    const unsigned long last_args[5] = {0, 0, 0, 0, 7};
    assert(coyote_reconfigure_app(&last, last_args, 8, 16, &ops) == 0);
    assert(last.decouple_mask == (1U << 7));
}

static void test_invalid_targets_have_no_side_effects(void) {
    const unsigned long out_of_shell[5] = {0, 0, 0, 0, 8};
    const unsigned long out_of_mask[5] = {0, 0, 0, 0, 16};
    struct mock mock = {0};
    assert(coyote_reconfigure_app(&mock, out_of_shell, 8, 16, &ops) == -EINVAL);
    assert(coyote_reconfigure_app(&mock, out_of_mask, 32, 16, &ops) == -EINVAL);
    assert(mock.locks == 0 && mock.sets == 0 && mock.starts == 0);
}

static void test_start_failure_unlocks_and_stays_decoupled(void) {
    struct mock mock = {.start_result = -ENOENT};
    const unsigned long args[5] = {0, 4096, 1, 12, 3};

    assert(coyote_reconfigure_app(&mock, args, 8, 16, &ops) == -1);
    assert(mock.locks == 1 && mock.unlocks == 1);
    assert(mock.decouple_mask == (1U << 3));
    assert(mock.coupled == 0 && mock.waits == 0);
}

static void test_interrupted_wait_finishes_before_coupling(void) {
    struct mock mock = {.wait_result = -ERESTARTSYS};
    const unsigned long args[5] = {0, 4096, 1, 4, 6};

    assert(coyote_reconfigure_app(&mock, args, 8, 16, &ops) == -EINTR);
    assert(mock.waits == 1 && mock.coupled == 1);
    assert(mock.couple_mask == (1U << 6));
    assert(mock.completion_pending == 0);
    assert(mock.completion_resets == 2);
    assert(mock.unlocks == 1);
}

int main(void) {
    test_region_target_independent_of_configuration();
    test_first_and_last_region();
    test_invalid_targets_have_no_side_effects();
    test_start_failure_unlocks_and_stays_decoupled();
    test_interrupted_wait_finishes_before_coupling();
    puts("app PR ioctl behavior tests passed");
    return 0;
}
