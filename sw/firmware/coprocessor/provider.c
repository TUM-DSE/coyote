#include "provider_internal.h"
#include "provider_protocol.h"

/* 1: while a pre-staged fill runs, receive polls and status reads leave the provider
 * alone (status reads return the last status), so the fill has the provider port to
 * itself; a request, quiesce or rebind is then seen when the fill ends. */
#ifndef CYT_PROVIDER_QUIET_FILL
#define CYT_PROVIDER_QUIET_FILL 0
#endif

struct cyt_provider {
    struct cyt_provider_transport transport;
    uint32_t endpoint_generation;
    uint32_t binding_generation;
    uint16_t maximum_packet_beats;
    bool opened;
    /* An open transmit stage, filled with a zero response of this length and stream id,
     * or (prestage_due) one to open at the next receive. */
    bool prestaged;
    bool prestage_due;
    /* The last status read, returned while a quiet fill runs. */
    struct cyt_provider_status last_status;
    bool last_status_valid;
    uint32_t prestage_token;
    size_t prestage_length;
    uint8_t prestage_id;
};

static struct cyt_provider singleton;

static void cancel_prestage(cyt_provider *provider);
static void prestage(cyt_provider *provider, uint32_t token, size_t length, uint8_t id);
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

static bool read32(cyt_provider *provider, uint16_t offset, uint32_t *value) {
    return provider->transport.read32(provider->transport.context, offset, value);
}

static bool write32(cyt_provider *provider, uint16_t offset, uint32_t value) {
    return provider->transport.write32(provider->transport.context, offset, value);
}

/* Block copies apply to 4-byte aligned packet buffers on a transport that has them. */
static bool block_reads(const cyt_provider *provider, const void *buffer) {
    return provider->transport.read_blocks != (void *)0 && ((uintptr_t)buffer & 3u) == 0u;
}

static bool block_writes(const cyt_provider *provider, const void *buffer) {
    return provider->transport.write_blocks != (void *)0 && ((uintptr_t)buffer & 3u) == 0u;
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
        return CYT_PROVIDER_BUS_ERROR;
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
        return CYT_PROVIDER_BUS_ERROR;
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

static uint32_t load_full_word_le(const uint8_t *bytes) {
    return (uint32_t)bytes[0] | ((uint32_t)bytes[1] << 8u) |
           ((uint32_t)bytes[2] << 16u) | ((uint32_t)bytes[3] << 24u);
}

static void store_full_word_le(uint8_t *bytes, uint32_t value) {
    bytes[0] = (uint8_t)value;
    bytes[1] = (uint8_t)(value >> 8u);
    bytes[2] = (uint8_t)(value >> 16u);
    bytes[3] = (uint8_t)(value >> 24u);
}

/* Reads the data words of receive beat `beat` that lie inside the `bytes`-byte packet,
 * in offset order, into `output`. Whole words are stored at once; only a final partial
 * word goes through the byte-count path. Words past the packet end are not read (the RX
 * data read has no side effect). */
static bool receive_beat_words(cyt_provider *provider, uint8_t *output, size_t beat,
                               size_t bytes) {
    const size_t start = beat * 64u;
    const size_t end = bytes <= start ? start : (bytes - start < 64u ? bytes : start + 64u);
    size_t offset;
    uint32_t value;
    for (offset = start; offset + 4u <= end; offset += 4u) {
        if (!read32(provider, (uint16_t)(CYT_RX_DATA_BASE + offset), &value)) {
            return false;
        }
        store_full_word_le(output + offset, value);
    }
    if (offset < end) {
        if (!read32(provider, (uint16_t)(CYT_RX_DATA_BASE + offset), &value)) {
            return false;
        }
        store_word_le(output + offset, end - offset, value);
    }
    return true;
}

/* Writes the 16 data words of transmit beat `beat` in offset order: the bytes of the
 * `length`-byte packet, a final partial word padded with zero bytes, and zero words past
 * the packet end. */
static bool send_beat_words(cyt_provider *provider, const uint8_t *input, size_t beat,
                            size_t length) {
    const size_t start = beat * 64u;
    const size_t stop = start + 64u;
    const size_t end = length <= start ? start : (length - start < 64u ? length : stop);
    size_t offset;
    for (offset = start; offset + 4u <= end; offset += 4u) {
        if (!write32(provider, (uint16_t)(CYT_TX_DATA_BASE + offset),
                     load_full_word_le(input + offset))) {
            return false;
        }
    }
    if (offset < end) {
        if (!write32(provider, (uint16_t)(CYT_TX_DATA_BASE + offset),
                     load_word_le(input + offset, end - offset))) {
            return false;
        }
        offset += 4u;
    }
    for (; offset < stop; offset += 4u) {
        if (!write32(provider, (uint16_t)(CYT_TX_DATA_BASE + offset), 0u)) {
            return false;
        }
    }
    return true;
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
    uint32_t index;

    if (firmware == (const void *)0 || provider == (void *)0 ||
        identity == (void *)0 || !transport_installed ||
        firmware->runtime_abi == 0u || firmware->firmware_abi == 0u) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }

    singleton.transport = installed_transport;
    singleton.opened = false;
    singleton.prestaged = false;
    singleton.prestage_due = false;
    singleton.last_status_valid = false;
    singleton.binding_generation = 0u;
    if (!read32(&singleton, CYT_REG_MAGIC, &magic) ||
        !read32(&singleton, CYT_REG_VERSION, &version) ||
        !read32(&singleton, CYT_REG_STREAM_SHAPE, &stream_shape) ||
        !read32(&singleton, CYT_REG_QUEUE_SHAPE, &queue_shape)) {
        return CYT_PROVIDER_BUS_ERROR;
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
        return CYT_PROVIDER_BUS_ERROR;
    }
    for (index = 0u; index < CYT_PROVIDER_IMAGE_WORDS; ++index) {
        if (!write32(&singleton, (uint16_t)(CYT_REG_IDENTITY_BASE + index * 4u),
                     firmware->image_identity[index])) {
            return CYT_PROVIDER_BUS_ERROR;
        }
    }
    if (!write32(&singleton, CYT_REG_IDENTITY_COMMIT, CYT_PROVIDER_IDENTITY_COMMIT)) {
        return CYT_PROVIDER_BUS_ERROR;
    }
    if (read_last_result(&singleton) != CYT_PROVIDER_OK ||
        !read32(&singleton, CYT_REG_ENDPOINT_GENERATION, &endpoint_generation) ||
        endpoint_generation == 0u) {
        return CYT_PROVIDER_ABI_MISMATCH;
    }
    if (!write32(&singleton, CYT_REG_FIRMWARE_STATE, 1u)) {
        return CYT_PROVIDER_BUS_ERROR;
    }

    singleton.endpoint_generation = endpoint_generation;
    singleton.maximum_packet_beats = (uint16_t)((stream_shape >> 16u) & UINT32_C(0xff));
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
    cancel_prestage(provider);
    if (!read32(provider, CYT_REG_STATUS, &status) ||
        !read32(provider, CYT_REG_ACTIVE_GENERATION, &generation)) {
        return CYT_PROVIDER_BUS_ERROR;
    }
    if ((status & CYT_STATUS_ABORTED) != 0u) {
        return CYT_PROVIDER_RECOVERY_REQUIRED;
    }
    if ((status & CYT_STATUS_SELECTED) == 0u || generation == 0u) {
        return CYT_PROVIDER_UNBOUND;
    }
    if (!write32(provider, CYT_REG_COMMAND_GENERATION, generation)) {
        return CYT_PROVIDER_BUS_ERROR;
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
    return CYT_PROVIDER_OK;
}

enum cyt_provider_result cyt_provider_read_status(
    cyt_provider *provider,
    struct cyt_provider_status *status) {
    uint32_t raw;
    if (CYT_PROVIDER_QUIET_FILL && provider != (void *)0 && status != (void *)0 &&
        provider->opened && provider->prestaged && provider->last_status_valid &&
        provider->transport.fill_advance(provider->transport.context, false)) {
        *status = provider->last_status;
        return CYT_PROVIDER_OK;
    }
    if (provider == (void *)0 || status == (void *)0 || !provider->opened ||
        !read32(provider, CYT_REG_STATUS, &raw) ||
        !read32(provider, CYT_REG_ENDPOINT_GENERATION, &status->endpoint_generation) ||
        !read32(provider, CYT_REG_ACTIVE_GENERATION, &status->binding_generation) ||
        !read32(provider, CYT_REG_FAULT, &status->fault_code)) {
        return provider == (void *)0 || status == (void *)0 ? CYT_PROVIDER_INVALID_ARGUMENT
                                                            : CYT_PROVIDER_BUS_ERROR;
    }
    status->available = (raw & CYT_STATUS_AVAILABLE) != 0u;
    status->healthy = (raw & CYT_STATUS_HEALTHY) != 0u;
    status->selected = (raw & CYT_STATUS_SELECTED) != 0u;
    status->generation_acknowledged = (raw & CYT_STATUS_GENERATION_ACK) != 0u;
    status->quiesce_requested = (raw & CYT_STATUS_QUIESCE_REQUEST) != 0u;
    status->quiesce_acknowledged = (raw & CYT_STATUS_QUIESCE_ACK) != 0u;
    status->idle = (raw & CYT_STATUS_IDLE) != 0u;
    status->aborted = (raw & CYT_STATUS_ABORTED) != 0u;
    provider->last_status = *status;
    provider->last_status_valid = true;
    return CYT_PROVIDER_OK;
}

/* Reads the head packet as two blocks: the RX attribute words and the RX data window,
 * which holds the packet bytes contiguously from its base. */
static enum cyt_provider_result receive_blocks(
    cyt_provider *provider,
    uint8_t *output,
    uint32_t bytes,
    uint32_t beats,
    struct cyt_provider_packet_metadata *metadata) {
    uint32_t attributes[CYT_PROVIDER_MAX_PACKET_BEATS];
    const struct cyt_provider_block blocks[2] = {
        {CYT_RX_ATTR_BASE, (uint16_t)beats, attributes},
        {CYT_RX_DATA_BASE, (uint16_t)(bytes / 4u), (uint32_t *)(void *)output},
    };
    const uint32_t tail = bytes & ~(uint32_t)3u;
    uint32_t beat;
    if (!provider->transport.read_blocks(provider->transport.context, blocks, 2u)) {
        return CYT_PROVIDER_BUS_ERROR;
    }
    if (tail != bytes) {
        uint32_t value;
        if (!read32(provider, (uint16_t)(CYT_RX_DATA_BASE + tail), &value)) {
            return CYT_PROVIDER_BUS_ERROR;
        }
        store_word_le(output + tail, bytes - tail, value);
    }
    for (beat = 0u; beat < beats; ++beat) {
        metadata->beat_id[beat] = (uint8_t)(attributes[beat] & UINT32_C(0x3f));
        if (((attributes[beat] >> 6u) & 1u) != (beat + 1u == beats)) {
            return CYT_PROVIDER_PROTOCOL_ERROR;
        }
    }
    return CYT_PROVIDER_OK;
}

/* Pops the head packet after checking that the binding did not change during the read.
 * The rest of a pre-staged fill then runs while the request is decoded. */
static enum cyt_provider_result pop_received(
    cyt_provider *provider,
    uint32_t generation_before,
    uint32_t token) {
    uint32_t generation_after;
    enum cyt_provider_result result;
    if (!read32(provider, CYT_REG_ACTIVE_GENERATION, &generation_after) ||
        generation_after != generation_before) {
        return CYT_PROVIDER_STALE;
    }
    if (!write32(provider, CYT_REG_RX_POP, token)) {
        return CYT_PROVIDER_BUS_ERROR;
    }
    result = read_last_result(provider);
    if (provider->prestaged) {
        (void)provider->transport.fill_advance(provider->transport.context, true);
    }
    return result;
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
    uint32_t beats;
    uint32_t bytes;
    size_t beat;
    enum cyt_provider_result result;
    uint8_t *output = buffer;

    if (buffer == (void *)0 || length == (void *)0 || metadata == (void *)0) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    result = require_session(provider);
    if (result != CYT_PROVIDER_OK) {
        return result;
    }
    if (provider->prestage_due) {
        provider->prestage_due = false;
        prestage(provider, provider->prestage_token, provider->prestage_length,
                 provider->prestage_id);
    }
    if (provider->prestaged &&
        provider->transport.fill_advance(provider->transport.context, false) &&
        CYT_PROVIDER_QUIET_FILL) {
        return CYT_PROVIDER_WOULD_BLOCK;
    }
    for (;;) {
        if (!read32(provider, CYT_REG_RX_STATUS, &rx_status)) {
            return CYT_PROVIDER_BUS_ERROR;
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
        return CYT_PROVIDER_BUS_ERROR;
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
    if (block_reads(provider, output)) {
        result = receive_blocks(provider, output, bytes, beats, metadata);
        return result == CYT_PROVIDER_OK ? pop_received(provider, generation_before, token)
                                         : result;
    }
    for (beat = 0u; beat < beats; ++beat) {
        uint32_t attribute;
        if (!read32(provider, (uint16_t)(CYT_RX_ATTR_BASE + beat * 4u), &attribute)) {
            return CYT_PROVIDER_BUS_ERROR;
        }
        metadata->beat_id[beat] = (uint8_t)(attribute & UINT32_C(0x3f));
        if (((attribute >> 6u) & 1u) != (beat + 1u == beats)) {
            return CYT_PROVIDER_PROTOCOL_ERROR;
        }
        if (!receive_beat_words(provider, output, beat, bytes)) {
            return CYT_PROVIDER_BUS_ERROR;
        }
    }
    return pop_received(provider, generation_before, token);
}

/* Stages a packet as at most four blocks: the full beats straight from the buffer, the
 * zero-padded final partial beat, and the keep and attribute words. */
static enum cyt_provider_result stage_blocks(
    cyt_provider *provider,
    const uint8_t *input,
    size_t length,
    size_t beats,
    const struct cyt_provider_packet_metadata *metadata) {
    uint32_t tail[16];
    uint32_t keep[2u * CYT_PROVIDER_MAX_PACKET_BEATS];
    uint32_t attributes[CYT_PROVIDER_MAX_PACKET_BEATS];
    struct cyt_provider_block blocks[4];
    const size_t full = length / 64u;
    size_t count = 0u;
    size_t beat;
    size_t word;

    for (beat = 0u; beat < beats; ++beat) {
        const size_t remaining = length - beat * 64u;
        const uint64_t mask = remaining >= 64u ? UINT64_MAX
                                               : (UINT64_C(1) << remaining) - UINT64_C(1);
        if (metadata->beat_id[beat] >= 64u) {
            return CYT_PROVIDER_INVALID_ARGUMENT;
        }
        keep[2u * beat] = (uint32_t)mask;
        keep[2u * beat + 1u] = (uint32_t)(mask >> 32u);
        attributes[beat] = (uint32_t)metadata->beat_id[beat] |
                           (beat + 1u == beats ? UINT32_C(1) << 6u : 0u);
    }
    if (full != 0u) {
        blocks[count++] = (struct cyt_provider_block){
            CYT_TX_DATA_BASE, (uint16_t)(full * 16u), (uint32_t *)(uintptr_t)input};
    }
    if (full != beats) {
        for (word = 0u; word < 16u; ++word) {
            const size_t offset = full * 64u + word * 4u;
            const size_t available = offset < length ?
                (length - offset < 4u ? length - offset : 4u) : 0u;
            tail[word] = available == 0u ? 0u : load_word_le(input + offset, available);
        }
        blocks[count++] = (struct cyt_provider_block){
            (uint16_t)(CYT_TX_DATA_BASE + full * 64u), 16u, tail};
    }
    blocks[count++] = (struct cyt_provider_block){
        CYT_TX_KEEP_BASE, (uint16_t)(2u * beats), keep};
    blocks[count++] = (struct cyt_provider_block){
        CYT_TX_ATTR_BASE, (uint16_t)beats, attributes};
    return provider->transport.write_blocks(provider->transport.context, blocks, count)
               ? CYT_PROVIDER_OK
               : CYT_PROVIDER_BUS_ERROR;
}

/* The stream id of every beat, or 64 when the beats differ or an id is out of range. */
static uint8_t packet_id(const struct cyt_provider_packet_metadata *metadata, size_t beats) {
    size_t beat;
    for (beat = 0u; beat < beats; ++beat) {
        if (metadata->beat_id[beat] >= 64u || metadata->beat_id[beat] != metadata->beat_id[0]) {
            return 64u;
        }
    }
    return metadata->beat_id[0];
}

/* Pre-staging. A transmit stage stays open between commits, and every word of a packet
 * must be written in the stage that commits it (provider RTL), so right after a commit
 * the next stage is filled in the background with a response of the same length and
 * stream id whose data words are zero. The next send of that shape writes only its
 * nonzero words and commits with the token the provider will expect. */
static void prestage(cyt_provider *provider, uint32_t token, size_t length, uint8_t id) {
    const size_t beats = (length + 63u) / 64u;
    const size_t tail = length & 63u;
    const struct cyt_provider_fill fills[3] = {
        {CYT_TX_DATA_BASE, (uint16_t)(beats * 16u), 0u},
        {CYT_TX_KEEP_BASE, (uint16_t)(2u * (tail != 0u ? beats - 1u : beats)), UINT32_MAX},
        {CYT_TX_ATTR_BASE, (uint16_t)(beats - 1u), id},
    };
    provider->prestaged = false;
    if (provider->transport.fill_start == (void *)0 || id >= 64u ||
        !write32(provider, CYT_REG_TX_BEATS, (uint32_t)beats) ||
        !provider->transport.fill_start(provider->transport.context, fills, 3u)) {
        return;
    }
    if (tail != 0u) {
        const uint64_t keep = (UINT64_C(1) << tail) - UINT64_C(1);
        (void)write32(provider, (uint16_t)(CYT_TX_KEEP_BASE + (beats - 1u) * 8u), (uint32_t)keep);
        (void)write32(provider, (uint16_t)(CYT_TX_KEEP_BASE + (beats - 1u) * 8u + 4u),
                      (uint32_t)(keep >> 32u));
    }
    (void)write32(provider, (uint16_t)(CYT_TX_ATTR_BASE + (beats - 1u) * 4u),
                  (uint32_t)id | (UINT32_C(1) << 6u));
    provider->prestaged = true;
    provider->prestage_token = token;
    provider->prestage_length = length;
    provider->prestage_id = id;
}

/* Asks for the next stage to be pre-staged at the next receive, which runs while the
 * response travels to the host and before the next request arrives. */
static void prestage_later(cyt_provider *provider, uint32_t token, size_t length, uint8_t id) {
    provider->prestage_due = provider->transport.fill_start != (void *)0 &&
                             provider->transport.fill_advance != (void *)0 && id < 64u;
    provider->prestage_token = token;
    provider->prestage_length = length;
    provider->prestage_id = id;
}

/* Closes a pre-staged stage once its fill has finished. */
static void cancel_prestage(cyt_provider *provider) {
    uint32_t token;
    provider->prestage_due = false;
    if (!provider->prestaged) {
        return;
    }
    provider->prestaged = false;
    (void)provider->transport.fill_wait(provider->transport.context);
    if (read32(provider, CYT_REG_TX_TOKEN, &token)) {
        (void)write32(provider, CYT_REG_TX_CANCEL, token);
    }
}

#define NONZERO_BLOCKS 16u

/* Writes the runs of nonzero words of a packet (a zero word is already staged). */
static bool write_nonzero_words(cyt_provider *provider, const uint8_t *input, size_t length) {
    const uint32_t *words = (const uint32_t *)(const void *)input;
    const size_t whole = length / 4u;
    struct cyt_provider_block blocks[NONZERO_BLOCKS];
    size_t count = 0u;
    size_t word = 0u;
    while (word < whole) {
        size_t end;
        if (words[word] == 0u) {
            ++word;
            continue;
        }
        for (end = word + 1u; end < whole && words[end] != 0u; ++end) {
        }
        blocks[count++] = (struct cyt_provider_block){
            (uint16_t)(CYT_TX_DATA_BASE + word * 4u), (uint16_t)(end - word),
            (uint32_t *)(uintptr_t)&words[word]};
        word = end;
        if (count == NONZERO_BLOCKS &&
            !provider->transport.write_blocks(provider->transport.context, blocks, count)) {
            return false;
        }
        count = count == NONZERO_BLOCKS ? 0u : count;
    }
    if (count != 0u &&
        !provider->transport.write_blocks(provider->transport.context, blocks, count)) {
        return false;
    }
    if (whole * 4u != length) {
        const uint32_t value = load_word_le(input + whole * 4u, length - whole * 4u);
        if (value != 0u && !write32(provider, (uint16_t)(CYT_TX_DATA_BASE + whole * 4u), value)) {
            return false;
        }
    }
    return true;
}

/* Sends through the pre-staged stage when the packet has its shape. Returns false, with
 * the stage cancelled, when the packet does not fit it or the commit is refused (for
 * example after a binding change cleared the stage); the caller then stages in full. */
static bool send_prestaged(
    cyt_provider *provider,
    const uint8_t *input,
    size_t length,
    const struct cyt_provider_packet_metadata *metadata) {
    const uint32_t token = provider->prestage_token;
    const uint8_t id = provider->prestage_id;
    provider->prestaged = false;
    /* The background fill must finish before any word of this packet is written. */
    if (!provider->transport.fill_wait(provider->transport.context) ||
        length != provider->prestage_length ||
        packet_id(metadata, (length + 63u) / 64u) != id ||
        !write_nonzero_words(provider, input, length) ||
        !write32(provider, CYT_REG_TX_COMMIT, token) ||
        read_last_result(provider) != CYT_PROVIDER_OK) {
        provider->prestaged = true;
        cancel_prestage(provider);
        return false;
    }
    prestage_later(provider, token + 1u, length, id);
    return true;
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
    enum cyt_provider_result result;

    if (buffer == (const void *)0 || metadata == (const void *)0 || length == 0u ||
        length > CYT_PROVIDER_MAX_PACKET_BYTES || metadata->beat_count != beats) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    /* The pre-staged commit is refused unless the binding is current, so it needs no
     * session check of its own; a refusal falls back to the checked path below. */
    if (provider != (void *)0 && provider->opened && provider->prestaged &&
        block_writes(provider, input) && send_prestaged(provider, input, length, metadata)) {
        return CYT_PROVIDER_OK;
    }
    result = require_session(provider);
    if (result != CYT_PROVIDER_OK) {
        return result;
    }
    if (beats > provider->maximum_packet_beats) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    cancel_prestage(provider);
    for (;;) {
        if (!read32(provider, CYT_REG_TX_STATUS, &tx_status)) {
            return CYT_PROVIDER_BUS_ERROR;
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
        return CYT_PROVIDER_BUS_ERROR;
    }
    if (block_writes(provider, input)) {
        result = stage_blocks(provider, input, length, beats, metadata);
        if (result == CYT_PROVIDER_INVALID_ARGUMENT) {
            (void)write32(provider, CYT_REG_TX_CANCEL, token);
        }
        if (result != CYT_PROVIDER_OK) {
            return result;
        }
        if (!write32(provider, CYT_REG_TX_COMMIT, token)) {
            return CYT_PROVIDER_BUS_ERROR;
        }
        result = read_last_result(provider);
        if (result == CYT_PROVIDER_OK) {
            prestage_later(provider, token + 1u, length, packet_id(metadata, beats));
        }
        return result;
    }
    for (beat = 0u; beat < beats; ++beat) {
        uint64_t keep;
        const size_t remaining = length - beat * 64u;
        const size_t valid = remaining < 64u ? remaining : 64u;
        if (metadata->beat_id[beat] >= 64u) {
            (void)write32(provider, CYT_REG_TX_CANCEL, token);
            return CYT_PROVIDER_INVALID_ARGUMENT;
        }
        if (!send_beat_words(provider, input, beat, length)) {
            return CYT_PROVIDER_BUS_ERROR;
        }
        keep = valid == 64u ? UINT64_MAX : (UINT64_C(1) << valid) - UINT64_C(1);
        if (!write32(provider, (uint16_t)(CYT_TX_KEEP_BASE + beat * 8u), (uint32_t)keep) ||
            !write32(provider, (uint16_t)(CYT_TX_KEEP_BASE + beat * 8u + 4u),
                     (uint32_t)(keep >> 32u)) ||
            !write32(provider, (uint16_t)(CYT_TX_ATTR_BASE + beat * 4u),
                     (uint32_t)metadata->beat_id[beat] |
                     (beat + 1u == beats ? UINT32_C(1) << 6u : 0u))) {
            return CYT_PROVIDER_BUS_ERROR;
        }
    }
    if (!write32(provider, CYT_REG_TX_COMMIT, token)) {
        return CYT_PROVIDER_BUS_ERROR;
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
            return CYT_PROVIDER_BUS_ERROR;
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
        return CYT_PROVIDER_BUS_ERROR;
    }
    result = command_result(result_value);
    if (result == CYT_PROVIDER_OK && read_value != (void *)0) {
        uint32_t low;
        uint32_t high;
        if (!read32(provider, CYT_REG_MMIO_READ_LO, &low) ||
            !read32(provider, CYT_REG_MMIO_READ_HI, &high)) {
            return CYT_PROVIDER_BUS_ERROR;
        }
        *read_value = (uint64_t)low | ((uint64_t)high << 32u);
    }
    if (!write32(provider, CYT_REG_MMIO_ACK, token)) {
        return CYT_PROVIDER_BUS_ERROR;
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
        return CYT_PROVIDER_BUS_ERROR;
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
        return CYT_PROVIDER_BUS_ERROR;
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
               : CYT_PROVIDER_BUS_ERROR;
}

enum cyt_provider_result cyt_provider_ack_quiesce(cyt_provider *provider) {
    enum cyt_provider_result result = require_session(provider);
    if (result != CYT_PROVIDER_OK && result != CYT_PROVIDER_QUIESCING) {
        return result;
    }
    /* An open transmit stage blocks the acknowledgement. */
    cancel_prestage(provider);
    if (!write32(provider, CYT_REG_QUIESCE_ACK, provider->binding_generation)) {
        return CYT_PROVIDER_BUS_ERROR;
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
               : CYT_PROVIDER_BUS_ERROR;
}
