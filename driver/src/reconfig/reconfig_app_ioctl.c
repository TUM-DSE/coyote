/*
 * Copyright (c) 2025, Systems Group, ETH Zurich
 * All rights reserved.
 *
 * This file is part of the Coyote device driver for Linux and is licensed
 * under the GNU General Public License, version 2. See COPYING.
 */

#ifdef __KERNEL__
#include <linux/errno.h>
#else
#include <errno.h>
#endif

#include "reconfig_app_ioctl.h"

int coyote_wait_for_completion(
    void *context,
    coyote_completion_wait_fn wait_interruptible,
    coyote_completion_wait_fn wait_uninterruptible,
    coyote_completion_clear_fn clear_completion
) {
    int ret_val = wait_interruptible(context);

    if (ret_val != 0) {
        wait_uninterruptible(context);
        clear_completion(context);
        /* Avoid -ERESTARTSYS: the PR completed, so restarting would repeat it. */
        return -EINTR;
    }

    clear_completion(context);
    return 0;
}

int coyote_reconfigure_app(
    void *context,
    const unsigned long args[5],
    unsigned int n_regions,
    unsigned int max_regions,
    const struct coyote_app_reconfig_ops *ops
) {
    unsigned long target = args[4];
    unsigned int mask;
    int ret_val;

    if (target >= n_regions || target >= max_regions)
        return -EINVAL;

    mask = 1U << target;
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
