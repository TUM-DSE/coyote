/*
 * Copyright (c) 2025, Systems Group, ETH Zurich
 * All rights reserved.
 *
 * This file is part of the Coyote device driver for Linux and is licensed
 * under the GNU General Public License, version 2. See COPYING.
 */

#ifndef _RECONFIG_APP_IOCTL_H_
#define _RECONFIG_APP_IOCTL_H_

typedef int (*coyote_completion_wait_fn)(void *context);
typedef void (*coyote_completion_clear_fn)(void *context);

static inline int coyote_wait_for_completion(
    void *context,
    coyote_completion_wait_fn wait_interruptible,
    coyote_completion_wait_fn wait_uninterruptible,
    coyote_completion_clear_fn clear_completion
) {
    int ret_val = wait_interruptible(context);

    if (ret_val != 0)
        wait_uninterruptible(context);
    clear_completion(context);
    return ret_val;
}

struct coyote_app_reconfig_ops {
    void (*lock)(void *context);
    void (*unlock)(void *context);
    void (*clear_completion)(void *context);
    void (*decouple)(void *context, uint32_t mask);
    int (*start)(void *context, const unsigned long args[4]);
    int (*wait)(void *context);
    void (*couple)(void *context, uint32_t mask);
};

/* Shared by the ioctl and its host-side behavioral test. */
static inline int coyote_reconfigure_app(
    void *context,
    const unsigned long args[5],
    unsigned int n_regions,
    unsigned int max_regions,
    const struct coyote_app_reconfig_ops *ops
) {
    unsigned long target = args[4];
    uint32_t mask;
    int ret_val;

    if (target >= n_regions || target >= max_regions)
        return -EINVAL;

    mask = (uint32_t)(1U << target);
    ops->lock(context);
    ops->clear_completion(context);
    ops->decouple(context, mask);

    ret_val = ops->start(context, args);
    if (ret_val != 0) {
        ops->unlock(context);
        return -1;
    }

    ret_val = ops->wait(context);
    ops->couple(context, mask);
    ops->unlock(context);
    return ret_val;
}

#endif
