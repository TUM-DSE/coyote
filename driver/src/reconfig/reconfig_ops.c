/*
 * Copyright (c) 2025,  Systems Group, ETH Zurich
 * All rights reserved.
 *
 * This file is part of the Coyote device driver for Linux.
 * Coyote can be found at: https://github.com/fpgasystems/Coyote
 *
 * This source code is free software; you can redistribute it and/or modify it
 * under the terms and conditions of the GNU General Public License,
 * version 2, as published by the Free Software Foundation.
 *
 * This program is distributed in the hope that it will be useful, but WITHOUT
 * ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
 * FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General Public License for
 * more details.
 *
 * The full GNU General Public License is included in this distribution in
 * the file called "COPYING". If not found, a copy of the GNU General Public  
 * License can be found <https://www.gnu.org/licenses/>.
 */

#include "reconfig_ops.h"
#include "reconfig_app_ioctl.h"

static void app_reconfig_lock(void *context) {
    mutex_lock(&((struct reconfig_dev *)context)->rcnfg_lock);
}

static void app_reconfig_unlock(void *context) {
    mutex_unlock(&((struct reconfig_dev *)context)->rcnfg_lock);
}

static void app_reconfig_clear_completion(void *context) {
    struct reconfig_dev *device = context;
    atomic_set(&device->wait_rcnfg, FLAG_CLR);
}

static void app_reconfig_decouple(void *context, unsigned int mask) {
    struct reconfig_dev *device = context;
    device->bd_data->shell_cnfg->reconfig_dcpl_app_set = mask;
}

static int app_reconfig_start(void *context, const unsigned long args[4]) {
    struct reconfig_dev *device = context;
    return reconfigure_start(device, args[0], args[1], args[2], args[3]);
}

static int app_reconfig_wait_interruptible(void *context) {
    struct reconfig_dev *device = context;
    return wait_event_interruptible(
        device->waitqueue_rcnfg,
        atomic_read(&device->wait_rcnfg) == FLAG_SET
    );
}

static int app_reconfig_wait_uninterruptible(void *context) {
    struct reconfig_dev *device = context;
    /* PR cannot be cancelled safely: remain decoupled until its IRQ arrives. */
    wait_event(
        device->waitqueue_rcnfg,
        atomic_read(&device->wait_rcnfg) == FLAG_SET
    );
    return 0;
}

static void app_reconfig_clear_completed(void *context) {
    struct reconfig_dev *device = context;
    atomic_set(&device->wait_rcnfg, FLAG_CLR);
}

static int app_reconfig_wait(void *context) {
    return coyote_wait_for_completion(
        context,
        app_reconfig_wait_interruptible,
        app_reconfig_wait_uninterruptible,
        app_reconfig_clear_completed
    );
}

static void app_reconfig_couple(void *context, unsigned int mask) {
    struct reconfig_dev *device = context;
    device->bd_data->shell_cnfg->reconfig_dcpl_app_clr = mask;
}

static const struct coyote_app_reconfig_ops app_reconfig_ops = {
    .lock = app_reconfig_lock,
    .unlock = app_reconfig_unlock,
    .clear_completion = app_reconfig_clear_completion,
    .decouple = app_reconfig_decouple,
    .start = app_reconfig_start,
    .wait = app_reconfig_wait,
    .couple = app_reconfig_couple,
};

static long service_ctrl_batch_ioctl(
    struct reconfig_dev *device,
    struct bus_driver_data *bus_data,
    unsigned long arg
) {
    struct cyt_service_ctrl_batch *batch;
    void __iomem *shell_base;
    uint64_t control_cnfg;
    uint64_t control_base;
    uint64_t control_bytes;
    uint32_t control_version;
    uint32_t control_data_bits;
    long ret_val = 0;
    uint32_t i;

    if (!capable(CAP_SYS_ADMIN))
        return -EPERM;

    batch = memdup_user((void __user *)arg, sizeof(*batch));
    if (IS_ERR(batch))
        return PTR_ERR(batch);

    if (batch->interface_version != SERVICE_CTRL_INTERFACE_VERSION ||
        batch->count == 0 || batch->count > SERVICE_CTRL_MAX_OPS) {
        ret_val = -EINVAL;
        goto out_free;
    }

    control_cnfg = READ_ONCE(bus_data->shell_cnfg->service_ctrl_cnfg);
    control_base = READ_ONCE(bus_data->shell_cnfg->service_ctrl_base);
    control_version = (control_cnfg >> 8) & 0xff;
    control_data_bits = (control_cnfg >> 24) & 0xff;
    control_bytes = control_cnfg >> 32;

    if (!(control_cnfg & 0x1) ||
        control_version != SERVICE_CTRL_INTERFACE_VERSION) {
        ret_val = -ENODEV;
        goto out_free;
    }
    if (control_data_bits != 64 || control_bytes < sizeof(uint64_t) ||
        (control_base & (sizeof(uint64_t) - 1)) != 0 ||
        control_base >= FPGA_SHELL_CNFG_SIZE ||
        control_bytes > FPGA_SHELL_CNFG_SIZE - control_base) {
        ret_val = -EPROTO;
        goto out_free;
    }

    for (i = 0; i < batch->count; i++) {
        if ((batch->ops[i].flags & ~SERVICE_CTRL_OP_WRITE) != 0 ||
            (batch->ops[i].offset & (sizeof(uint64_t) - 1)) != 0 ||
            batch->ops[i].offset > control_bytes - sizeof(uint64_t)) {
            ret_val = -EINVAL;
            goto out_free;
        }
    }

    /* Probe output writability before issuing any MMIO write. */
    if (copy_to_user((void __user *)arg, batch, sizeof(*batch))) {
        ret_val = -EFAULT;
        goto out_free;
    }

    shell_base = (void __iomem *)bus_data->shell_cnfg;
    mutex_lock(&device->rcnfg_lock);
    for (i = 0; i < batch->count; i++) {
        void __iomem *address = shell_base + control_base + batch->ops[i].offset;
        if (batch->ops[i].flags & SERVICE_CTRL_OP_WRITE)
            writeq(batch->ops[i].value, address);
        else
            batch->ops[i].value = readq(address);
    }
    wmb();

    if (copy_to_user((void __user *)arg, batch, sizeof(*batch)))
        ret_val = -EFAULT;
    mutex_unlock(&device->rcnfg_lock);

out_free:
    kfree(batch);
    return ret_val;
}

int reconfig_dev_open(struct inode *inode, struct file *file) {
    // Parse inode arg into reconfig_dev struct and check it's non-null (BUG_ON)
    int minor = iminor(inode);
    struct reconfig_dev *device = container_of(inode->i_cdev, struct reconfig_dev, cdev);
    BUG_ON(!device);

    // Set file private data, so the attributes of the opened reconfig_dev can be accessed in other methods
    file->private_data = (void *) device;

    dbg_info("reconfiguration device %d acquired, pid %d\n", minor, current->pid);    
    return 0;
}

int reconfig_dev_release(struct inode *inode, struct file *file) {
    // The release method for reconfig_dev is largely obsolete
    // Since `open` did not allocate any dynamic memory or interact with hardware
    // Therefore, we simply check that the device is non-null with BUG_ON
    int minor = iminor(inode);
    struct reconfig_dev *device = container_of(inode->i_cdev, struct reconfig_dev, cdev);
    BUG_ON(!device);

    dbg_info("reconfiguration device %d released, pid %d\n", minor, current->pid);
    return 0;
}

long reconfig_dev_ioctl(struct file *file, unsigned int command, unsigned long arg) {
    int ret_val = 0;

    // Parse device attributes and PCIe driver data
    struct reconfig_dev *device = (struct reconfig_dev *) file->private_data;
    BUG_ON(!device);
    struct bus_driver_data *bus_data = device->bd_data;
    BUG_ON(!bus_data);

    // Array of arguments passed from/back to user-space; number of arguments depends on IOCTL call
    unsigned long tmp[MAX_USER_ARGS];

    switch (command) {
        // Host-side memory allocation to hold bitstreams
        // Args: n_pages, host PID, configuration ID (crid)
        case IOCTL_ALLOC_HOST_RECONFIG_MEM:
            ret_val = copy_from_user(&tmp, (unsigned long *) arg, 3 * sizeof(unsigned long));
            if (ret_val != 0) {
                pr_warn("user data could not be coppied, return %d\n", ret_val);
            } else {
                ret_val = alloc_reconfig_buffer(device, tmp[0], tmp[1], tmp[2]);
                if (ret_val != 0) {
                    pr_warn("reconfig buffers could not be allocated, return %d\n", ret_val);
                } else {
                    dbg_info("allocated reconfig buffers, n_pages %d\n", device->curr_buff.n_pages);
                }
            }
            break;

        // Release host-side memory for bitstream
        // Args: virtual address, host PID, configuration ID (crid)
        case IOCTL_FREE_HOST_RECONFIG_MEM:
            ret_val = copy_from_user(&tmp, (unsigned long *) arg, 3 * sizeof(unsigned long));
            if (ret_val != 0) {
                pr_warn("user data could not be coppied, return %d\n", ret_val);
            }
            else {
                // NOTE: free_reconfig_buffer always returns zero; hence no error handling
                ret_val = free_reconfig_buffer(device, tmp[0], tmp[1], tmp[2]);
                dbg_info("reconfig buffer freed, virtual address 0x%lx\n", tmp[0]);
            }
            break;

        // Reconfigure shell
        // Args: bitstream virtual address, buffer length, host PID, configuration ID (crid)
        case IOCTL_RECONFIGURE_SHELL:
            ret_val = copy_from_user(&tmp, (unsigned long *)arg, 4 * sizeof(unsigned long));
            if (ret_val != 0) {
                pr_warn("user data could not be coppied, return %d\n", ret_val);
            } else {
                if (!bus_data->en_shell_pblock) {
                    ret_val = -1;
                    pr_warn("shell reconfiguration not enabled, cannot reconfigure shell, return %d\n", ret_val);
                    return ret_val;
                }

                dbg_info("starting shell reconfiguration, pid %d\n", current->pid);
                uint64_t start_time = ktime_get_ns();

                // Lock mutex, to avoid multiple reconfigurations at the same time
                mutex_lock(&device->rcnfg_lock);

                // Clean up current shell state
                shell_pci_remove(bus_data);
                
                // Decouple
                bus_data->stat_cnfg->reconfig_dcpl_set = 0x1;

                // Reconfigure and wait until completion
                ret_val = reconfigure_start(device, tmp[0], tmp[1], tmp[2], tmp[3]);
                if (ret_val != 0) {
                    pr_warn("shell reconfiguration not successful, return %d\n", ret_val);
                    return -1;
                }

                wait_event_interruptible(device->waitqueue_rcnfg, atomic_read(&device->wait_rcnfg) == FLAG_SET);
                atomic_set(&device->wait_rcnfg, FLAG_CLR);

                // Reset end-of-start up time (active-low)
                bus_data->stat_cnfg->reconfig_eost_reset = 0x0;
                bus_data->stat_cnfg->reconfig_eost_reset = 0x1;

                // Couple and re-init the shell, unlock mutex
                dbg_info("shell reconfiguration complete, coupling the design and unlocking mutex\n");
                bus_data->stat_cnfg->reconfig_dcpl_clr = 0x1;
                shell_pci_init(bus_data);
                mutex_unlock(&device->rcnfg_lock);

                uint64_t stop_time = ktime_get_ns();
                dbg_info("shell reconfiguration time %llu ms\n", (stop_time - start_time) / (1000 * 1000));
                
            }
            break;
        
        // Reconfigure app
        // Args: virtual address, buffer length, host PID, configuration ID (crid), vFPGA ID
        case IOCTL_RECONFIGURE_APP:
            ret_val = copy_from_user(&tmp, (unsigned long *) arg, 5 * sizeof(unsigned long));
            if (ret_val != 0) {
                pr_warn("user data could not be coppied, return %d\n", ret_val);
                ret_val = -EFAULT;
            } else {
                if (!bus_data->en_pr) {
                    ret_val = -1;
                    pr_warn("partial reconfiguration not enabled, cannot reconfigure app, return %d\n", ret_val);
                    return ret_val;
                }

                dbg_info("trying to obtain reconfig lock, pid %d\n", current->pid);
                uint64_t start_time = ktime_get_ns();

                ret_val = coyote_reconfigure_app(
                    device, tmp, bus_data->n_fpga_reg, MAX_N_REGIONS,
                    &app_reconfig_ops
                );
                if (ret_val != 0) {
                    pr_warn("app reconfiguration not successful, return %d\n", ret_val);
                    break;
                }

                dbg_info("app reconfiguration complete, coupling the design and unlocking mutex\n");
                uint64_t stop_time = ktime_get_ns();
                dbg_info("app reconfiguration time %llu ms\n", (stop_time - start_time) / (1000 * 1000));
            }
            break;

        // Read PR config
        // Return: partial reconfiguration (EN_PR) enabled or not
        case IOCTL_PR_CNFG:
            tmp[0] = (uint64_t) bus_data->en_pr;
            dbg_info("reading PR config 0x%lx\n", tmp[0]);
            ret_val = copy_to_user((unsigned long *) arg, &tmp, sizeof(unsigned long));
            if (ret_val != 0) {
                pr_warn("could not copy data to user space, return %d\n", ret_val);
            }
            break;

        // Read PR and writeback stats
        // Return: Number of DMA requests, completions and data beats on the PR & WB channel
        case IOCTL_PR_WB_STATS:
            dbg_info("retrieving PR & WB stats from the static layer");
            for (int i = 0; i < N_HDMA_STAT_CH_REGS; i++) {
                tmp[i] = bus_data->stat_cnfg->hdma_debug[i];
            }
            ret_val = copy_to_user((unsigned long *) arg, &tmp, N_HDMA_STAT_CH_REGS * sizeof(unsigned long));
            if (ret_val != 0) {
                pr_warn("could not copy data to user space, return %d\n", ret_val);
            }
            break;

        case IOCTL_SERVICE_CTRL_BATCH:
            ret_val = service_ctrl_batch_ioctl(device, bus_data, arg);
            break;

        default: 
            dbg_info("reconfig device received unknown IOCTL call %d", command);
            ret_val = 1;
            break;
    }

    return ret_val;
}

int reconfig_dev_mmap(struct file *file, struct vm_area_struct *vma) {
    // Parse device attributes
    struct reconfig_dev *device = (struct reconfig_dev *) file->private_data;
    BUG_ON(!device);

    // Map previously allocated reconfiguration buffers to user-space
    // Buffers must have been allocated using IOCTL_ALLOC_HOST_RECONFIG_MEM
    vma->vm_page_prot = pgprot_noncached(vma->vm_page_prot);
    if (vma->vm_pgoff == MMAP_RECONFIG) {
        dbg_info("reconfig device, starting mmap\n");

        // Align virtual address (vma->vm_start) to page boundary
        uint64_t vaddr = ((vma->vm_start + RECONFIG_BUFF_PAGE_SIZE - 1) >> RECONFIG_BUFF_PAGE_SHIFT) << RECONFIG_BUFF_PAGE_SHIFT;

        // Check pages have been allocated and the current process was the one that allocated them 
        if (device->curr_buff.n_pages != 0 && device->curr_buff.pid == current->pid) {
            spin_lock(&device->mem_lock);

            // Store metadata about the recently allocated buffer to the map (reconfig_buffs_map)
            struct reconfig_buff_metadata *new_buff = kzalloc(sizeof(struct reconfig_buff_metadata), GFP_KERNEL);
            BUG_ON(!new_buff);
            new_buff->vaddr = vaddr;
            new_buff->pid = current->pid;
            new_buff->crid = device->curr_buff.crid;
            new_buff->n_pages = device->curr_buff.n_pages;
            new_buff->pages = device->curr_buff.pages;
            new_buff->hpages = device->curr_buff.hpages;
            hash_add(reconfig_buffs_map, &new_buff->entry, vaddr);
            
            // Remap each page to user-space
            uint64_t virtual_address_tmp = vaddr;
            for (int i = 0; i < new_buff->n_pages; i++) {
                if (remap_pfn_range(
                        vma, virtual_address_tmp, 
                        page_to_pfn(device->curr_buff.pages[i]), RECONFIG_BUFF_PAGE_SIZE, vma->vm_page_prot)
                    ) {
                        pr_warn("failed to remap, virtual address 0x%llx\n", virtual_address_tmp);
                        return -EIO;
                    }
                virtual_address_tmp += RECONFIG_BUFF_PAGE_SIZE;
            }

            // Mark current buff as empty, to allo future mmaps (see first if in this function)
            device->curr_buff.n_pages = 0;

            spin_unlock(&device->mem_lock);
            dbg_info("reconfig device, completed mmap\n");
            return 0;
        }
    }

    return -EINVAL;
}
