#include "provider_internal.h"
#include "provider_protocol.h"

struct cyt_provider {
    struct cyt_provider_transport transport;
    uint32_t endpoint_generation;
    uint32_t binding_generation;
    uint16_t maximum_packet_beats;
    bool opened;
    bool tx_defaults;
    bool rx_nonzero_beats;
    /* Packet mover: bus alignment, programmed buffer addresses, an armed receive and
     * a pull whose completion has not been read. */
    bool mover;
    uint32_t mover_alignment;
    uint32_t mover_rx_address;
    uint32_t mover_rx_capacity;
    uint32_t mover_tx_address;
    bool mover_rx_armed;
    bool mover_tx_outstanding;
    enum cyt_provider_result bus_error; /* the last failed transport access */
};

/* Four beat identities at a time; beat_id follows a size_t, so it is word aligned. */
typedef uint32_t __attribute__((may_alias)) beat_id_word;

static struct cyt_provider singleton;
static volatile uint32_t mover_descriptor[CYT_MOVER_DESCRIPTOR_BYTES / 4u]
    __attribute__((aligned(64)));
static volatile uint32_t mover_completion[CYT_MOVER_COMPLETION_BYTES / 4u]
    __attribute__((aligned(16)));

#if defined(CYT_PROVIDER_MOVER_TIMING)
/* Measurement builds only: PMU cycles of the mover's push (request queued in the
 * provider to its descriptor token in local memory) and pull (doorbell to completion
 * word), for the debugger (symbol cyt_provider_mover_timing). The send waits for its
 * pull, and both waits poll local memory every few tens of cycles. */
struct cyt_provider_mover_timing {
    uint32_t magic;
    uint32_t pushes;
    uint32_t push_last;
    uint32_t push_max;
    uint64_t push_sum;
    uint32_t pulls;
    uint32_t pull_last;
    uint32_t pull_max;
    uint32_t reserved;
    uint64_t pull_sum;
};
__attribute__((used)) volatile struct cyt_provider_mover_timing cyt_provider_mover_timing;

static inline uint32_t timing_cycles(void) {
    uint32_t value;
    __asm__ volatile("mrc p15, 0, %0, c9, c13, 0" : "=r"(value));
    return value;
}

/* Spins without touching memory, so the mover's TCM accesses are not delayed. */
static inline void timing_pause(void) {
    uint32_t count = 16u;
    __asm__ volatile("1: subs %0, %0, #1\n bne 1b" : "+r"(count));
}

static void timing_record(uint32_t start, bool pull) {
    const uint32_t cycles = timing_cycles() - start;
    cyt_provider_mover_timing.magic = UINT32_C(0x4d564552);
    if (pull) {
        cyt_provider_mover_timing.pulls += 1u;
        cyt_provider_mover_timing.pull_last = cycles;
        cyt_provider_mover_timing.pull_sum += cycles;
        if (cycles > cyt_provider_mover_timing.pull_max) {
            cyt_provider_mover_timing.pull_max = cycles;
        }
    } else {
        cyt_provider_mover_timing.pushes += 1u;
        cyt_provider_mover_timing.push_last = cycles;
        cyt_provider_mover_timing.push_sum += cycles;
        if (cycles > cyt_provider_mover_timing.push_max) {
            cyt_provider_mover_timing.push_max = cycles;
        }
    }
}
#endif
static struct cyt_provider_transport installed_transport;
static bool transport_installed;

void cyt_provider_install_transport(const struct cyt_provider_transport *transport) {
    if (transport == (const void *)0 || transport->read32 == (void *)0 ||
        transport->write32 == (void *)0) {
        transport_installed = false;
        return;
    }
    installed_transport = *transport;
    transport_installed = true;
}

/* A read the provider failed closed across a transport-epoch step (SLVERR) is repeated once in the
 * new epoch: provider register reads have no side effects, and the epoch steps once per binding
 * change. See struct cyt_provider_transport. */
static bool read32(cyt_provider *provider, uint16_t offset, uint32_t *value) {
    unsigned attempt;
    for (attempt = 0u; attempt < 2u; ++attempt) {
        if (provider->transport.read32(provider->transport.context, offset, value)) {
            return true;
        }
        provider->bus_error = provider->transport.read_error != (void *)0
                                  ? provider->transport.read_error(provider->transport.context)
                                  : CYT_PROVIDER_BUS_ERROR;
        if (provider->bus_error != CYT_PROVIDER_SLVERR) {
            provider->bus_error = CYT_PROVIDER_BUS_ERROR;
            return false;
        }
    }
    return false;
}

static bool write32(cyt_provider *provider, uint16_t offset, uint32_t value) {
    if (provider->transport.write32(provider->transport.context, offset, value)) {
        return true;
    }
    provider->bus_error = CYT_PROVIDER_BUS_ERROR;
    return false;
}

/* The result for a failed transport access: CYT_PROVIDER_SLVERR after a read that failed closed
 * twice across transport-epoch steps, CYT_PROVIDER_BUS_ERROR otherwise. */
static enum cyt_provider_result bus_failure(const cyt_provider *provider) {
    return provider->bus_error == CYT_PROVIDER_SLVERR ? CYT_PROVIDER_SLVERR
                                                      : CYT_PROVIDER_BUS_ERROR;
}

static void memory_barrier(cyt_provider *provider) {
    provider->transport.memory_barrier(provider->transport.context);
}

/* The provider's bus address of a mover buffer, or 0 if the mover cannot use it. */
static uint32_t mover_address(cyt_provider *provider, const volatile void *local, size_t bytes) {
    uint32_t address;
    if (!provider->mover) {
        return 0u;
    }
    address = provider->transport.bus_address(provider->transport.context, local, bytes);
    return (address & (provider->mover_alignment - 1u)) == 0u ? address : 0u;
}

static enum cyt_provider_result wait_again(struct cyt_provider_wait *wait) {
    if (wait == (void *)0) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    if (wait->polls_left == 0u) {
        return CYT_PROVIDER_WOULD_BLOCK;
    }
    wait->polls_left -= 1u;
    return wait->polls_left == 0u ? CYT_PROVIDER_TIMEOUT : CYT_PROVIDER_OK;
}

static enum cyt_provider_result command_result(uint32_t result) {
    switch (result & UINT32_C(0xff)) {
    case CYT_COMMAND_OK:
        return CYT_PROVIDER_OK;
    case CYT_COMMAND_EMPTY:
    case CYT_COMMAND_FULL:
    case CYT_COMMAND_BUSY:
        return CYT_PROVIDER_WOULD_BLOCK;
    case CYT_COMMAND_STALE:
        return CYT_PROVIDER_STALE;
    case CYT_COMMAND_QUIESCING:
        return CYT_PROVIDER_QUIESCING;
    case CYT_COMMAND_NOT_READY:
        return CYT_PROVIDER_UNBOUND;
    case CYT_COMMAND_ABORTED:
        return CYT_PROVIDER_RECOVERY_REQUIRED;
    case CYT_COMMAND_TIMEOUT:
        return CYT_PROVIDER_TIMEOUT;
    case CYT_COMMAND_AXI_SLVERR:
        return CYT_PROVIDER_SLVERR;
    case CYT_COMMAND_AXI_DECERR:
        return CYT_PROVIDER_DECERR;
    default:
        return CYT_PROVIDER_PROTOCOL_ERROR;
    }
}

static enum cyt_provider_result read_last_result(cyt_provider *provider) {
    uint32_t value;
    if (!read32(provider, CYT_REG_LAST_COMMAND, &value)) {
        return bus_failure(provider);
    }
    return command_result(value);
}

static enum cyt_provider_result require_session(cyt_provider *provider) {
    uint32_t status;
    uint32_t generation;
    if (provider == (void *)0 || !provider->opened) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    if (!read32(provider, CYT_REG_STATUS, &status) ||
        !read32(provider, CYT_REG_ACTIVE_GENERATION, &generation)) {
        return bus_failure(provider);
    }
    if ((status & CYT_STATUS_ABORTED) != 0u) {
        return CYT_PROVIDER_RECOVERY_REQUIRED;
    }
    if ((status & CYT_STATUS_HEALTHY) == 0u) {
        return (status & CYT_STATUS_AVAILABLE) == 0u ? CYT_PROVIDER_NOT_PRESENT
                                                     : CYT_PROVIDER_FAULTED;
    }
    if ((status & CYT_STATUS_SELECTED) == 0u || generation == 0u) {
        return CYT_PROVIDER_UNBOUND;
    }
    if ((status & CYT_STATUS_QUIESCE_ACK) != 0u) {
        return CYT_PROVIDER_QUIESCING;
    }
    if (generation != provider->binding_generation ||
        (status & CYT_STATUS_GENERATION_ACK) == 0u) {
        return CYT_PROVIDER_STALE;
    }
    return CYT_PROVIDER_OK;
}

static uint32_t load_word_le(const uint8_t *bytes, size_t available) {
    uint32_t value = 0u;
    size_t index;
    for (index = 0u; index < 4u && index < available; ++index) {
        value |= (uint32_t)bytes[index] << (index * 8u);
    }
    return value;
}

static void store_word_le(uint8_t *bytes, size_t available, uint32_t value) {
    size_t index;
    for (index = 0u; index < 4u && index < available; ++index) {
        bytes[index] = (uint8_t)(value >> (index * 8u));
    }
}

enum cyt_provider_result cyt_provider_open(
    const struct cyt_provider_firmware_identity *firmware,
    cyt_provider **provider,
    struct cyt_provider_identity *identity) {
    uint32_t magic;
    uint32_t version;
    uint32_t stream_shape;
    uint32_t queue_shape;
    uint32_t endpoint_generation;
    uint32_t features;
    uint32_t index;

    if (firmware == (const void *)0 || provider == (void *)0 ||
        identity == (void *)0 || !transport_installed ||
        firmware->runtime_abi == 0u || firmware->firmware_abi == 0u) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }

    singleton.transport = installed_transport;
    singleton.opened = false;
    singleton.binding_generation = 0u;
    if (!read32(&singleton, CYT_REG_MAGIC, &magic) ||
        !read32(&singleton, CYT_REG_VERSION, &version) ||
        !read32(&singleton, CYT_REG_STREAM_SHAPE, &stream_shape) ||
        !read32(&singleton, CYT_REG_QUEUE_SHAPE, &queue_shape) ||
        !read32(&singleton, CYT_REG_PROVIDER_FEATURES, &features)) {
        return bus_failure(&singleton);
    }
    if (magic != CYT_PROVIDER_MAGIC) {
        return CYT_PROVIDER_NOT_PRESENT;
    }
    if (version != CYT_PROVIDER_VERSION || (stream_shape & UINT32_C(0xff)) != 64u ||
        ((stream_shape >> 8u) & UINT32_C(0xff)) != 16u ||
        ((stream_shape >> 16u) & UINT32_C(0xff)) == 0u ||
        ((stream_shape >> 16u) & UINT32_C(0xff)) > CYT_PROVIDER_MAX_PACKET_BEATS ||
        ((stream_shape >> 24u) & UINT32_C(0xff)) != 6u ||
        (queue_shape & UINT32_C(0xff)) != ((stream_shape >> 16u) & UINT32_C(0xff)) ||
        ((queue_shape >> 8u) & UINT32_C(0xff)) == 0u ||
        ((queue_shape >> 16u) & UINT32_C(0xff)) == 0u) {
        return CYT_PROVIDER_ABI_MISMATCH;
    }

    if (!write32(&singleton, CYT_REG_RUNTIME_ABI, firmware->runtime_abi) ||
        !write32(&singleton, CYT_REG_FIRMWARE_ABI, firmware->firmware_abi)) {
        return bus_failure(&singleton);
    }
    for (index = 0u; index < CYT_PROVIDER_IMAGE_WORDS; ++index) {
        if (!write32(&singleton, (uint16_t)(CYT_REG_IDENTITY_BASE + index * 4u),
                     firmware->image_identity[index])) {
            return bus_failure(&singleton);
        }
    }
    if (!write32(&singleton, CYT_REG_IDENTITY_COMMIT, CYT_PROVIDER_IDENTITY_COMMIT)) {
        return bus_failure(&singleton);
    }
    if (read_last_result(&singleton) != CYT_PROVIDER_OK ||
        !read32(&singleton, CYT_REG_ENDPOINT_GENERATION, &endpoint_generation) ||
        endpoint_generation == 0u) {
        return CYT_PROVIDER_ABI_MISMATCH;
    }
    if (!write32(&singleton, CYT_REG_FIRMWARE_STATE, 1u)) {
        return bus_failure(&singleton);
    }

    singleton.endpoint_generation = endpoint_generation;
    singleton.maximum_packet_beats = (uint16_t)((stream_shape >> 16u) & UINT32_C(0xff));
    singleton.tx_defaults = (features & CYT_PROVIDER_FEATURE_PRESENT) != 0u &&
                            (features & CYT_PROVIDER_FEATURE_TX_DEFAULTS) != 0u;
    singleton.rx_nonzero_beats = (features & CYT_PROVIDER_FEATURE_PRESENT) != 0u &&
                                 (features & CYT_PROVIDER_FEATURE_RX_NONZERO_BEATS) != 0u;
    singleton.mover = false;
    singleton.mover_rx_address = 0u;
    singleton.mover_rx_capacity = 0u;
    singleton.mover_tx_address = 0u;
    singleton.mover_rx_armed = false;
    singleton.mover_tx_outstanding = false;
    if ((features & CYT_PROVIDER_FEATURE_PRESENT) != 0u &&
        (features & CYT_PROVIDER_FEATURE_MOVER) != 0u &&
        singleton.transport.bus_address != (void *)0 &&
        singleton.transport.memory_barrier != (void *)0) {
        uint32_t mover_status;
        uint32_t descriptor;
        uint32_t completion;
        if (!read32(&singleton, CYT_REG_MOVER_STATUS, &mover_status)) {
            return bus_failure(&singleton);
        }
        singleton.mover_alignment = UINT32_C(1) << ((mover_status >> 8u) & 0xfu);
        singleton.mover = true;
        descriptor = mover_address(&singleton, mover_descriptor, sizeof(mover_descriptor));
        completion = mover_address(&singleton, mover_completion, sizeof(mover_completion));
        singleton.mover = descriptor != 0u && completion != 0u;
        if (singleton.mover &&
            (!write32(&singleton, CYT_REG_MOVER_RX_DESCRIPTOR, descriptor) ||
             !write32(&singleton, CYT_REG_MOVER_TX_COMPLETION, completion))) {
            return bus_failure(&singleton);
        }
    }
    singleton.opened = true;
    identity->protocol_version = version;
    identity->stream_abi = 1u;
    identity->mmio_abi = 1u;
    identity->receive_depth = (uint16_t)((queue_shape >> 8u) & UINT32_C(0xff));
    identity->transmit_depth = (uint16_t)((queue_shape >> 16u) & UINT32_C(0xff));
    identity->max_packet_beats = (uint16_t)(queue_shape & UINT32_C(0xff));
    identity->data_words_per_beat = (uint16_t)((stream_shape >> 8u) & UINT32_C(0xff));
    identity->endpoint_generation = endpoint_generation;
    *provider = &singleton;
    return CYT_PROVIDER_OK;
}

enum cyt_provider_result cyt_provider_refresh_binding(cyt_provider *provider) {
    uint32_t status;
    uint32_t generation;
    enum cyt_provider_result result;
    if (provider == (void *)0 || !provider->opened) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    if (!read32(provider, CYT_REG_STATUS, &status) ||
        !read32(provider, CYT_REG_ACTIVE_GENERATION, &generation)) {
        return bus_failure(provider);
    }
    if ((status & CYT_STATUS_ABORTED) != 0u) {
        return CYT_PROVIDER_RECOVERY_REQUIRED;
    }
    if ((status & CYT_STATUS_SELECTED) == 0u || generation == 0u) {
        return CYT_PROVIDER_UNBOUND;
    }
    if (!write32(provider, CYT_REG_COMMAND_GENERATION, generation)) {
        return bus_failure(provider);
    }
    result = read_last_result(provider);
    if (result != CYT_PROVIDER_OK) {
        return result;
    }
    if (!read32(provider, CYT_REG_STATUS, &status) ||
        (status & CYT_STATUS_GENERATION_ACK) == 0u) {
        return CYT_PROVIDER_STALE;
    }
    provider->binding_generation = generation;
    /* A new binding cancels the mover's arm and any unpublished pull. */
    provider->mover_rx_armed = false;
    provider->mover_tx_outstanding = false;
    return CYT_PROVIDER_OK;
}

static void decode_status(uint32_t raw, struct cyt_provider_status *status) {
    status->available = (raw & CYT_STATUS_AVAILABLE) != 0u;
    status->healthy = (raw & CYT_STATUS_HEALTHY) != 0u;
    status->selected = (raw & CYT_STATUS_SELECTED) != 0u;
    status->generation_acknowledged = (raw & CYT_STATUS_GENERATION_ACK) != 0u;
    status->quiesce_requested = (raw & CYT_STATUS_QUIESCE_REQUEST) != 0u;
    status->quiesce_acknowledged = (raw & CYT_STATUS_QUIESCE_ACK) != 0u;
    status->idle = (raw & CYT_STATUS_IDLE) != 0u;
    status->aborted = (raw & CYT_STATUS_ABORTED) != 0u;
}

/* The fault code, read only when STATUS is not healthy: STATUS reports HEALTHY only
 * while the fault code is zero (r5_packet_queue_provider.sv: provider_healthy =
 * identity_valid && fault_code == 0). */
static bool read_fault_code(cyt_provider *provider, uint32_t raw,
                            struct cyt_provider_status *status) {
    if ((raw & CYT_STATUS_HEALTHY) != 0u) {
        status->fault_code = 0u;
        return true;
    }
    return read32(provider, CYT_REG_FAULT, &status->fault_code);
}

enum cyt_provider_result cyt_provider_read_status(
    cyt_provider *provider,
    struct cyt_provider_status *status) {
    uint32_t raw;
    if (provider == (void *)0 || status == (void *)0 || !provider->opened ||
        !read32(provider, CYT_REG_STATUS, &raw) ||
        !read32(provider, CYT_REG_ENDPOINT_GENERATION, &status->endpoint_generation) ||
        !read32(provider, CYT_REG_ACTIVE_GENERATION, &status->binding_generation) ||
        !read_fault_code(provider, raw, status)) {
        return provider == (void *)0 || status == (void *)0 ? CYT_PROVIDER_INVALID_ARGUMENT
                                                            : bus_failure(provider);
    }
    decode_status(raw, status);
    return CYT_PROVIDER_OK;
}

/* STATUS alone, with the generations this firmware published and acknowledged. They equal
 * the provider's registers whenever STATUS reports the provider healthy, selected and the
 * generation acknowledged (r5_packet_queue_provider.sv):
 * - GENERATION_ACK is COMMAND_GENERATION == ACTIVE_GENERATION != 0. COMMAND_GENERATION is
 *   written only by this firmware's acknowledgement (cyt_provider_refresh_binding, which
 *   records the generation it acknowledged) and is cleared whenever ACTIVE_GENERATION
 *   changes, the provider is deselected, aborts or is recovered.
 * - ENDPOINT_GENERATION advances only on this firmware's identity commit
 *   (cyt_provider_open, which records it), which the provider refuses while selected;
 *   a recovery clears the identity, so the provider is no longer healthy.
 * When those three flags are not all set, read the registers with cyt_provider_read_status. */
enum cyt_provider_result cyt_provider_read_binding_status(
    cyt_provider *provider,
    struct cyt_provider_status *status) {
    uint32_t raw;
    if (provider == (void *)0 || status == (void *)0 || !provider->opened) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    if (!read32(provider, CYT_REG_STATUS, &raw) || !read_fault_code(provider, raw, status)) {
        return bus_failure(provider);
    }
    status->endpoint_generation = provider->endpoint_generation;
    status->binding_generation = provider->binding_generation;
    decode_status(raw, status);
    return CYT_PROVIDER_OK;
}

static bool beat_occupied(uint32_t occupied_low, uint32_t occupied_high, size_t beat) {
    return beat < 32u ? ((occupied_low >> beat) & 1u) != 0u
                      : ((occupied_high >> (beat - 32u)) & 1u) != 0u;
}

/* Receive through the mover: arm once, then wait for the descriptor token in local
 * memory. The mover has popped the packet when the token is visible. */
static enum cyt_provider_result mover_receive(
    cyt_provider *provider,
    uint32_t address,
    size_t capacity,
    size_t *length,
    struct cyt_provider_packet_metadata *metadata,
    struct cyt_provider_wait *wait) {
    beat_id_word *ids = (beat_id_word *)metadata->beat_id;
    enum cyt_provider_result result;
    uint32_t info;
    uint32_t beats;
    uint32_t bytes;
    uint32_t word;
    uint32_t final;

    if (!provider->mover_rx_armed) {
        const bool configure = address != provider->mover_rx_address ||
                               capacity != provider->mover_rx_capacity;
        result = require_session(provider);
        if (result != CYT_PROVIDER_OK) {
            return result;
        }
        if (configure &&
            (!write32(provider, CYT_REG_MOVER_RX_ADDRESS, address) ||
             !write32(provider, CYT_REG_MOVER_RX_CAPACITY, (uint32_t)capacity))) {
            return bus_failure(provider);
        }
        mover_descriptor[0] = 0u;
        memory_barrier(provider);
        if (!write32(provider, CYT_REG_MOVER_RX_ARM, 1u)) {
            return bus_failure(provider);
        }
        if (configure) {
            result = read_last_result(provider);
            if (result != CYT_PROVIDER_OK) {
                return result;
            }
            provider->mover_rx_address = address;
            provider->mover_rx_capacity = (uint32_t)capacity;
        }
        provider->mover_rx_armed = true;
    }
#if defined(CYT_PROVIDER_MOVER_TIMING)
    if (mover_descriptor[0] == 0u) {
        uint32_t rx_status;
        if (!read32(provider, CYT_REG_RX_STATUS, &rx_status)) {
            return bus_failure(provider);
        }
        if ((rx_status & CYT_RX_EMPTY) == 0u) {
            const uint32_t start = timing_cycles();
            uint32_t spins;
            for (spins = 0u; spins < UINT32_C(1) << 16 && mover_descriptor[0] == 0u; ++spins) {
                timing_pause();
            }
            if (mover_descriptor[0] != 0u) {
                timing_record(start, false);
            }
        }
    }
#endif
#if defined(CYT_PROVIDER_MOVER_STATUS_POLL)
    /* Wait on the mover status, a provider read, instead of local memory: the core
     * then leaves the TCM to the mover until the push has finished. */
    while (mover_descriptor[0] == 0u) {
        uint32_t status;
        if (!read32(provider, CYT_REG_MOVER_STATUS, &status)) {
            return bus_failure(provider);
        }
        if ((status & UINT32_C(3)) == 0u) {
            break;
        }
        result = wait_again(wait);
        if (result != CYT_PROVIDER_OK) {
            return result;
        }
    }
#endif
    while (mover_descriptor[0] == 0u) {
        result = wait_again(wait);
        if (result != CYT_PROVIDER_OK) {
            return result;
        }
    }
    memory_barrier(provider);
    provider->mover_rx_armed = false;
    info = mover_descriptor[1];
    bytes = info & UINT32_C(0x1fff);
    beats = (info >> 16u) & UINT32_C(0x7f);
    if (mover_descriptor[2] != provider->binding_generation || beats == 0u ||
        beats > provider->maximum_packet_beats || bytes == 0u || bytes > beats * 64u ||
        bytes <= (beats - 1u) * 64u) {
        return CYT_PROVIDER_PROTOCOL_ERROR;
    }
    *length = bytes;
    metadata->beat_count = beats;
    if ((info & CYT_MOVER_RX_TOO_LARGE) != 0u) {
        return CYT_PROVIDER_BUFFER_TOO_SMALL;
    }
    /* Attribute bytes are ID | last << 6, four per word; only the final beat has last. */
    final = (beats - 1u) / 4u;
    for (word = 0u; word < final; ++word) {
        const uint32_t attributes = mover_descriptor[4u + word];
        if ((attributes & UINT32_C(0x40404040)) != 0u) {
            return CYT_PROVIDER_PROTOCOL_ERROR;
        }
        ids[word] = attributes & UINT32_C(0x3f3f3f3f);
    }
    {
        const uint32_t tail = beats - final * 4u;
        const uint32_t valid = tail == 4u ? UINT32_C(0xffffffff) : (UINT32_C(1) << (tail * 8u)) - 1u;
        const uint32_t attributes = mover_descriptor[4u + final] & valid;
        if ((attributes & UINT32_C(0x40404040)) != UINT32_C(0x40) << ((tail - 1u) * 8u)) {
            return CYT_PROVIDER_PROTOCOL_ERROR;
        }
        ids[final] = attributes & UINT32_C(0x3f3f3f3f);
    }
    return CYT_PROVIDER_OK;
}

enum cyt_provider_result cyt_provider_receive(
    cyt_provider *provider,
    void *buffer,
    size_t capacity,
    size_t *length,
    struct cyt_provider_packet_metadata *metadata,
    struct cyt_provider_wait *wait) {
    uint32_t rx_status;
    uint32_t token;
    uint32_t generation_before;
    uint32_t generation_after;
    uint32_t beats;
    uint32_t bytes;
    size_t beat;
    size_t word;
    enum cyt_provider_result result;
    uint8_t *output = buffer;
    uint32_t occupied_low = 0u;
    uint32_t occupied_high = 0u;
    bool occupancy_known = false;

    if (buffer == (void *)0 || length == (void *)0 || metadata == (void *)0) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    if (provider != (void *)0 && provider->opened && provider->mover) {
        const size_t mover_capacity = capacity < provider->maximum_packet_beats * 64u ?
            capacity : provider->maximum_packet_beats * 64u;
        const uint32_t address = mover_address(provider, buffer, mover_capacity);
        if (address != 0u && mover_capacity != 0u) {
            return mover_receive(provider, address, mover_capacity, length, metadata, wait);
        }
    }
    result = require_session(provider);
    if (result != CYT_PROVIDER_OK) {
        return result;
    }
    for (;;) {
        if (!read32(provider, CYT_REG_RX_STATUS, &rx_status)) {
            return bus_failure(provider);
        }
        if ((rx_status & CYT_RX_EMPTY) == 0u) {
            break;
        }
        result = wait_again(wait);
        if (result != CYT_PROVIDER_OK) {
            return result;
        }
    }
    if (!read32(provider, CYT_REG_RX_TOKEN, &token) ||
        !read32(provider, CYT_REG_RX_GENERATION, &generation_before) ||
        !read32(provider, CYT_REG_RX_BEATS, &beats) ||
        !read32(provider, CYT_REG_RX_BYTES, &bytes)) {
        return bus_failure(provider);
    }
    if (generation_before != provider->binding_generation || beats == 0u ||
        beats > provider->maximum_packet_beats ||
        beats > CYT_PROVIDER_MAX_PACKET_BEATS || bytes == 0u ||
        bytes > CYT_PROVIDER_MAX_PACKET_BYTES || bytes > beats * 64u) {
        return CYT_PROVIDER_PROTOCOL_ERROR;
    }
    *length = bytes;
    metadata->beat_count = beats;
    if (capacity < bytes) {
        return CYT_PROVIDER_BUFFER_TOO_SMALL;
    }
    if (provider->rx_nonzero_beats) {
        if (!read32(provider, CYT_REG_RX_NONZERO_BEATS_LO, &occupied_low) ||
            !read32(provider, CYT_REG_RX_NONZERO_BEATS_HI, &occupied_high)) {
            return bus_failure(provider);
        }
        occupancy_known = true;
    }
    for (beat = 0u; beat < beats; ++beat) {
        uint32_t attribute;
        if (!read32(provider, (uint16_t)(CYT_RX_ATTR_BASE + beat * 4u), &attribute)) {
            return bus_failure(provider);
        }
        metadata->beat_id[beat] = (uint8_t)(attribute & UINT32_C(0x3f));
        if (((attribute >> 6u) & 1u) != (beat + 1u == beats)) {
            return CYT_PROVIDER_PROTOCOL_ERROR;
        }
        for (word = 0u; word < 16u; ++word) {
            const size_t offset = beat * 64u + word * 4u;
            uint32_t value;
            /* Words past the packet end carry no data; the RX data read has no side effect. */
            if (offset >= bytes) {
                continue;
            }
            /* A beat whose data is all zero is zero-filled without a read. */
            if (occupancy_known && !beat_occupied(occupied_low, occupied_high, beat)) {
                value = 0u;
            } else if (!read32(provider, (uint16_t)(CYT_RX_DATA_BASE + offset), &value)) {
                return bus_failure(provider);
            }
            store_word_le(output + offset, bytes - offset < 4u ? bytes - offset : 4u, value);
        }
    }
    if (!read32(provider, CYT_REG_ACTIVE_GENERATION, &generation_after) ||
        generation_after != generation_before) {
        return CYT_PROVIDER_STALE;
    }
    if (!write32(provider, CYT_REG_RX_POP, token)) {
        return bus_failure(provider);
    }
    return read_last_result(provider);
}

/* Wait for the completion of the previous pull. On a missing completion the mover
 * status tells a refused doorbell from one still in progress. */
static enum cyt_provider_result mover_complete(cyt_provider *provider,
                                               struct cyt_provider_wait *wait) {
    enum cyt_provider_result result;
    uint32_t completion;
#if defined(CYT_PROVIDER_MOVER_STATUS_POLL)
    /* As the receive: wait on the mover status until the pull is no longer pending or
     * busy, then read the completion word once. */
    if ((mover_completion[0] & CYT_MOVER_TX_DONE) == 0u) {
        for (;;) {
            uint32_t status;
            if (!read32(provider, CYT_REG_MOVER_STATUS, &status)) {
                return bus_failure(provider);
            }
            if ((status & CYT_MOVER_TX_BUSY) == 0u) {
                break;
            }
            result = wait_again(wait);
            if (result != CYT_PROVIDER_OK) {
                return result;
            }
        }
    }
#endif
    while (((completion = mover_completion[0]) & CYT_MOVER_TX_DONE) == 0u) {
        uint32_t status;
        result = wait_again(wait);
        if (result == CYT_PROVIDER_OK) {
            continue;
        }
        if (!read32(provider, CYT_REG_MOVER_STATUS, &status)) {
            return bus_failure(provider);
        }
        if ((status & CYT_MOVER_TX_BUSY) == 0u && (status >> 24u) != CYT_COMMAND_OK) {
            provider->mover_tx_outstanding = false;
            return command_result(status >> 24u);
        }
        return result;
    }
    provider->mover_tx_outstanding = false;
    return command_result(completion);
}

/* Send through the mover: the pull reads the buffer after the doorbell. The send
 * returns once the doorbell is posted, so the buffer must not change until
 * cyt_provider_send_complete or the next send or receive returns; the result of the
 * pull is returned by the first of them. */
static enum cyt_provider_result mover_send(cyt_provider *provider, uint32_t address,
                                           size_t length, uint8_t id,
                                           struct cyt_provider_wait *wait) {
    enum cyt_provider_result result;
    if (provider->mover_tx_outstanding) {
        result = mover_complete(provider, wait);
        if (result != CYT_PROVIDER_OK) {
            return result;
        }
    }
    if (address != provider->mover_tx_address) {
        if (!write32(provider, CYT_REG_MOVER_TX_ADDRESS, address)) {
            return bus_failure(provider);
        }
        provider->mover_tx_address = address;
    }
    mover_completion[0] = 0u;
    memory_barrier(provider);
    if (!write32(provider, CYT_REG_MOVER_TX_PULL, (uint32_t)length | ((uint32_t)id << 16u))) {
        return bus_failure(provider);
    }
    provider->mover_tx_outstanding = true;
#if defined(CYT_PROVIDER_MOVER_TIMING)
    {
        const uint32_t start = timing_cycles();
        uint32_t spins;
        for (spins = 0u; spins < UINT32_C(1) << 16 &&
                         (mover_completion[0] & CYT_MOVER_TX_DONE) == 0u; ++spins) {
            timing_pause();
        }
        if ((mover_completion[0] & CYT_MOVER_TX_DONE) != 0u) {
            timing_record(start, true);
        }
    }
#endif
    return CYT_PROVIDER_OK;
}

enum cyt_provider_result cyt_provider_send_complete(
    cyt_provider *provider,
    struct cyt_provider_wait *wait) {
    if (provider == (void *)0 || !provider->mover_tx_outstanding) {
        return CYT_PROVIDER_OK;
    }
    return mover_complete(provider, wait);
}

static bool uniform_beat_ids(const struct cyt_provider_packet_metadata *metadata,
                             size_t beats) {
    const beat_id_word *ids = (const beat_id_word *)metadata->beat_id;
    const uint32_t pattern = metadata->beat_id[0] * UINT32_C(0x01010101);
    const size_t full = beats / 4u;
    size_t word;
    if (metadata->beat_id[0] >= 64u) {
        return false;
    }
    for (word = 0u; word < full; ++word) {
        if (ids[word] != pattern) {
            return false;
        }
    }
    return beats % 4u == 0u ||
           ((ids[full] ^ pattern) & ((UINT32_C(1) << ((beats % 4u) * 8u)) - 1u)) == 0u;
}

enum cyt_provider_result cyt_provider_send(
    cyt_provider *provider,
    const void *buffer,
    size_t length,
    const struct cyt_provider_packet_metadata *metadata,
    struct cyt_provider_wait *wait) {
    const uint8_t *input = buffer;
    const size_t beats = (length + 63u) / 64u;
    uint32_t tx_status;
    uint32_t token;
    size_t beat;
    size_t word;
    enum cyt_provider_result result;

    if (buffer == (const void *)0 || metadata == (const void *)0 || length == 0u ||
        length > CYT_PROVIDER_MAX_PACKET_BYTES || metadata->beat_count != beats) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    if (provider != (void *)0 && provider->opened && provider->mover &&
        beats <= provider->maximum_packet_beats && uniform_beat_ids(metadata, beats)) {
        const uint32_t address = mover_address(provider, buffer, length);
        if (address != 0u) {
            return mover_send(provider, address, length, metadata->beat_id[0], wait);
        }
    }
    result = require_session(provider);
    if (result != CYT_PROVIDER_OK) {
        return result;
    }
    if (beats > provider->maximum_packet_beats) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    for (;;) {
        if (!read32(provider, CYT_REG_TX_STATUS, &tx_status)) {
            return bus_failure(provider);
        }
        if ((tx_status & CYT_TX_FULL) == 0u) {
            break;
        }
        result = wait_again(wait);
        if (result != CYT_PROVIDER_OK) {
            return result;
        }
    }
    if (!read32(provider, CYT_REG_TX_TOKEN, &token) ||
        !write32(provider, CYT_REG_TX_BEATS, (uint32_t)beats)) {
        return bus_failure(provider);
    }
    if (provider->tx_defaults && uniform_beat_ids(metadata, beats)) {
        /* The stage defaults supply zero data lanes, full keep words and the packet
         * identity, so only the nonzero words and the keep of a partial beat are written. */
        if (!write32(provider, CYT_REG_TX_DEFAULTS,
                     CYT_TX_DEFAULTS_ENABLE | (uint32_t)metadata->beat_id[0])) {
            return bus_failure(provider);
        }
        for (beat = 0u; beat < beats; ++beat) {
            const size_t remaining = length - beat * 64u;
            const size_t valid = remaining < 64u ? remaining : 64u;
            for (word = 0u; word < 16u; ++word) {
                const size_t offset = beat * 64u + word * 4u;
                const size_t available = offset < length ?
                    (length - offset < 4u ? length - offset : 4u) : 0u;
                const uint32_t value = available == 0u ? 0u : load_word_le(input + offset, available);
                if (value != 0u &&
                    !write32(provider, (uint16_t)(CYT_TX_DATA_BASE + offset), value)) {
                    return bus_failure(provider);
                }
            }
            if (valid < 64u) {
                const uint64_t keep = (UINT64_C(1) << valid) - UINT64_C(1);
                if (!write32(provider, (uint16_t)(CYT_TX_KEEP_BASE + beat * 8u), (uint32_t)keep) ||
                    !write32(provider, (uint16_t)(CYT_TX_KEEP_BASE + beat * 8u + 4u),
                             (uint32_t)(keep >> 32u))) {
                    return bus_failure(provider);
                }
            }
        }
    } else {
        for (beat = 0u; beat < beats; ++beat) {
            uint64_t keep;
            const size_t remaining = length - beat * 64u;
            const size_t valid = remaining < 64u ? remaining : 64u;
            if (metadata->beat_id[beat] >= 64u) {
                (void)write32(provider, CYT_REG_TX_CANCEL, token);
                return CYT_PROVIDER_INVALID_ARGUMENT;
            }
            for (word = 0u; word < 16u; ++word) {
                const size_t offset = beat * 64u + word * 4u;
                const size_t available = offset < length ?
                    (length - offset < 4u ? length - offset : 4u) : 0u;
                const uint32_t value = available == 0u ? 0u : load_word_le(input + offset, available);
                if (!write32(provider, (uint16_t)(CYT_TX_DATA_BASE + offset), value)) {
                    return bus_failure(provider);
                }
            }
            keep = valid == 64u ? UINT64_MAX : (UINT64_C(1) << valid) - UINT64_C(1);
            if (!write32(provider, (uint16_t)(CYT_TX_KEEP_BASE + beat * 8u), (uint32_t)keep) ||
                !write32(provider, (uint16_t)(CYT_TX_KEEP_BASE + beat * 8u + 4u),
                         (uint32_t)(keep >> 32u)) ||
                !write32(provider, (uint16_t)(CYT_TX_ATTR_BASE + beat * 4u),
                         (uint32_t)metadata->beat_id[beat] |
                         (beat + 1u == beats ? UINT32_C(1) << 6u : 0u))) {
                return bus_failure(provider);
            }
        }
    }
    if (!write32(provider, CYT_REG_TX_COMMIT, token)) {
        return bus_failure(provider);
    }
    return read_last_result(provider);
}

static enum cyt_provider_result wait_mmio(
    cyt_provider *provider,
    uint32_t token,
    uint64_t *read_value,
    struct cyt_provider_wait *wait) {
    uint32_t status;
    uint32_t result_value;
    enum cyt_provider_result result;
    for (;;) {
        if (!read32(provider, CYT_REG_MMIO_STATUS, &status)) {
            return bus_failure(provider);
        }
        if ((status & CYT_MMIO_DONE) != 0u) {
            break;
        }
        result = wait_again(wait);
        if (result != CYT_PROVIDER_OK) {
            return result;
        }
    }
    if (!read32(provider, CYT_REG_MMIO_RESULT, &result_value)) {
        return bus_failure(provider);
    }
    result = command_result(result_value);
    if (result == CYT_PROVIDER_OK && read_value != (void *)0) {
        uint32_t low;
        uint32_t high;
        if (!read32(provider, CYT_REG_MMIO_READ_LO, &low) ||
            !read32(provider, CYT_REG_MMIO_READ_HI, &high)) {
            return bus_failure(provider);
        }
        *read_value = (uint64_t)low | ((uint64_t)high << 32u);
    }
    if (!write32(provider, CYT_REG_MMIO_ACK, token)) {
        return bus_failure(provider);
    }
    return result;
}

enum cyt_provider_result cyt_provider_app_read64(
    cyt_provider *provider,
    uint16_t application_offset,
    uint64_t *value,
    struct cyt_provider_wait *wait) {
    uint32_t token;
    enum cyt_provider_result result;
    if (value == (void *)0 || (application_offset & 7u) != 0u || application_offset > 0xff8u) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    result = require_session(provider);
    if (result != CYT_PROVIDER_OK) {
        return result;
    }
    if (!read32(provider, CYT_REG_MMIO_TOKEN, &token) ||
        !write32(provider, CYT_REG_MMIO_ADDRESS, application_offset) ||
        !write32(provider, CYT_REG_MMIO_OPERATION, 0u) ||
        !write32(provider, CYT_REG_MMIO_SUBMIT, token)) {
        return bus_failure(provider);
    }
    result = read_last_result(provider);
    return result == CYT_PROVIDER_OK ? wait_mmio(provider, token, value, wait) : result;
}

enum cyt_provider_result cyt_provider_app_write64(
    cyt_provider *provider,
    uint16_t application_offset,
    uint64_t value,
    uint8_t byte_strobe,
    struct cyt_provider_wait *wait) {
    uint32_t token;
    enum cyt_provider_result result;
    if ((application_offset & 7u) != 0u || application_offset > 0xff8u || byte_strobe == 0u) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    result = require_session(provider);
    if (result != CYT_PROVIDER_OK) {
        return result;
    }
    if (!read32(provider, CYT_REG_MMIO_TOKEN, &token) ||
        !write32(provider, CYT_REG_MMIO_ADDRESS, application_offset) ||
        !write32(provider, CYT_REG_MMIO_WRITE_LO, (uint32_t)value) ||
        !write32(provider, CYT_REG_MMIO_WRITE_HI, (uint32_t)(value >> 32u)) ||
        !write32(provider, CYT_REG_MMIO_OPERATION, ((uint32_t)byte_strobe << 1u) | 1u) ||
        !write32(provider, CYT_REG_MMIO_SUBMIT, token)) {
        return bus_failure(provider);
    }
    result = read_last_result(provider);
    return result == CYT_PROVIDER_OK ? wait_mmio(provider, token, (void *)0, wait) : result;
}

enum cyt_provider_result cyt_provider_set_idle(cyt_provider *provider, bool idle) {
    if (provider == (void *)0 || !provider->opened) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    return write32(provider, CYT_REG_FIRMWARE_STATE, idle ? 1u : 0u)
               ? CYT_PROVIDER_OK
               : bus_failure(provider);
}

enum cyt_provider_result cyt_provider_ack_quiesce(cyt_provider *provider) {
    enum cyt_provider_result result = require_session(provider);
    if (result != CYT_PROVIDER_OK && result != CYT_PROVIDER_QUIESCING) {
        return result;
    }
    if (!write32(provider, CYT_REG_QUIESCE_ACK, provider->binding_generation)) {
        return bus_failure(provider);
    }
    return read_last_result(provider);
}

enum cyt_provider_result cyt_provider_report_fault(
    cyt_provider *provider,
    uint16_t code,
    uint16_t detail) {
    uint32_t value;
    if (provider == (void *)0 || !provider->opened || code == 0u) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    value = ((uint32_t)code << 16u) |
            (((uint32_t)detail & UINT32_C(0x3fff)) << 2u) | UINT32_C(2);
    return write32(provider, CYT_REG_FIRMWARE_STATE, value)
               ? CYT_PROVIDER_OK
               : bus_failure(provider);
}
