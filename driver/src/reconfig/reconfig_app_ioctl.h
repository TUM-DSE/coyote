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

int coyote_wait_for_completion(
    void *context,
    coyote_completion_wait_fn wait_interruptible,
    coyote_completion_wait_fn wait_uninterruptible,
    coyote_completion_clear_fn clear_completion
);

struct coyote_app_reconfig_ops {
    void (*lock)(void *context);
    void (*unlock)(void *context);
    void (*clear_completion)(void *context);
    void (*decouple)(void *context, unsigned int mask);
    int (*start)(void *context, const unsigned long args[4]);
    int (*wait)(void *context);
    void (*couple)(void *context, unsigned int mask);
};

int coyote_reconfigure_app(
    void *context,
    const unsigned long args[5],
    unsigned int n_regions,
    unsigned int max_regions,
    const struct coyote_app_reconfig_ops *ops
);

#endif
