#pragma once

#include <cstdlib>
#include <cstdint>
#include <stdexcept>
#include <string>
#include <unistd.h>

namespace coyote {

// The device-node and IPC namespace of one Coyote device.
//
// The legacy driver (coyote_driver) names its nodes /dev/coyote_fpga_<device>_*,
// the isolated per-platform drivers (coyote_driver_versal,
// coyote_driver_ultrascale_plus) /dev/coyote_<family>_fpga_<device>_*.
// COYOTE_DEVICE_PREFIX selects the prefix explicitly. Without it, the prefix is
// the one whose reconfiguration node /dev/<prefix>_<device>_reconfig exists
// (every Coyote driver creates it for each device it serves); none or more than
// one of them is an error, never a guess.
//
// Snapshot once per object so device and IPC identities cannot diverge if the
// caller changes its environment or loads another driver between construction
// and destruction.
class cDeviceNamespace {
    std::string prefix_;

    static std::string reconfigurationPath(const std::string &prefix, uint32_t device) {
        return "/dev/" + prefix + "_" + std::to_string(device) + "_reconfig";
    }

    static std::string detect(uint32_t device) {
        static const char *const families[] = {
            "coyote_fpga", "coyote_versal_fpga", "coyote_ultrascale_plus_fpga"};
        std::string found, candidates;
        unsigned matches = 0;
        for (const char *family : families) {
            const std::string node = reconfigurationPath(family, device);
            candidates += (candidates.empty() ? "" : ", ") + node;
            if (::access(node.c_str(), F_OK) == 0) {
                found = family;
                matches++;
            }
        }
        if (matches == 1) return found;
        if (matches == 0) {
            throw std::runtime_error(
                "No Coyote device " + std::to_string(device) + ": none of " + candidates +
                " exists. Is a Coyote driver loaded and bound? Set COYOTE_DEVICE_PREFIX to"
                " use other device names.");
        }
        throw std::runtime_error(
            "Coyote device " + std::to_string(device) + " is ambiguous: more than one of " +
            candidates + " exists. Set COYOTE_DEVICE_PREFIX to the prefix of the intended board's driver.");
    }

public:
    explicit cDeviceNamespace(uint32_t device) {
        const char *value = std::getenv("COYOTE_DEVICE_PREFIX");
        if (!value) {
            prefix_ = detect(device);
            return;
        }
        prefix_ = value;
        if (prefix_.empty() || prefix_.size() > 64) {
            throw std::invalid_argument("Invalid COYOTE_DEVICE_PREFIX length");
        }
        for (unsigned char c : prefix_) {
            if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                  (c >= '0' && c <= '9') || c == '_')) {
                throw std::invalid_argument("Invalid COYOTE_DEVICE_PREFIX character");
            }
        }
    }

    const std::string &prefix() const { return prefix_; }

    bool legacy() const { return prefix_ == "coyote_fpga"; }

    std::string regionPath(uint32_t device, int32_t region) const {
        if (region < 0) throw std::invalid_argument("Negative Coyote region");
        return "/dev/" + prefix_ + "_" + std::to_string(device) +
               "_v" + std::to_string(region);
    }

    std::string reconfigurationPath(uint32_t device) const {
        return reconfigurationPath(prefix_, device);
    }

    std::string regionMutex(uint32_t device, int32_t region) const {
        if (region < 0) throw std::invalid_argument("Negative Coyote region");
        const std::string key = "mutex_dev_" + std::to_string(device) +
                                "_vfpa_" + std::to_string(region);
        return legacy() ? key : prefix_ + "_" + key;
    }

    std::string reconfigurationMutex() const {
        return legacy() ? "reconfig_mtx" : prefix_ + "_reconfig_mtx";
    }
};

} // namespace coyote
