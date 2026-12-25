#include "provider_internal.h"
#include "provider_protocol.h"

struct cyt_provider {
    struct cyt_provider_transport transport;
    uint32_t endpoint_generation;
    uint32_t binding_generation;
    uint16_t maximum_packet_beats;
    bool opened;
};

static struct cyt_provider singleton;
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

/* Pops the head packet after checking that the binding did not change during the read. */
static enum cyt_provider_result pop_received(
    cyt_provider *provider,
    uint32_t generation_before,
    uint32_t token) {
    uint32_t generation_after;
    if (!read32(provider, CYT_REG_ACTIVE_GENERATION, &generation_after) ||
        generation_after != generation_before) {
        return CYT_PROVIDER_STALE;
    }
    if (!write32(provider, CYT_REG_RX_POP, token)) {
        return CYT_PROVIDER_BUS_ERROR;
    }
    return read_last_result(provider);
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

/* Reads `words` consecutive registers, as one block on a transport that has it. */
static bool read_registers(cyt_provider *provider, uint16_t offset, size_t words,
                           uint32_t *values) {
    size_t index;
    if (provider->transport.read_registers != (void *)0) {
        return provider->transport.read_registers(provider->transport.context, offset, words,
                                                  values);
    }
    for (index = 0u; index < words; ++index) {
        if (!read32(provider, (uint16_t)(offset + index * 4u), &values[index])) {
            return false;
        }
    }
    return true;
}

_Static_assert(CYT_REG_ACTIVE_GENERATION == CYT_REG_STATUS + 4u &&
                   CYT_REG_ENDPOINT_GENERATION == CYT_REG_STATUS + 8u &&
                   CYT_REG_COMMAND_GENERATION == CYT_REG_STATUS + 12u &&
                   CYT_REG_LAST_COMMAND == CYT_REG_STATUS + 16u &&
                   CYT_REG_LAST_TOKEN == CYT_REG_STATUS + 20u &&
                   CYT_REG_FAULT == CYT_REG_STATUS + 24u &&
                   CYT_REG_FAULT_DETAIL == CYT_REG_STATUS + 28u,
               "the status block is eight consecutive readable registers");
_Static_assert(CYT_REG_RX_TOKEN == CYT_REG_RX_STATUS + 4u &&
                   CYT_REG_RX_GENERATION == CYT_REG_RX_STATUS + 8u &&
                   CYT_REG_RX_BEATS == CYT_REG_RX_STATUS + 12u &&
                   CYT_REG_RX_BYTES == CYT_REG_RX_STATUS + 16u,
               "the receive head block is five consecutive readable registers");

enum cyt_provider_result cyt_provider_read_status_block(
    cyt_provider *provider,
    struct cyt_provider_status_block *block) {
    uint32_t values[8];
    uint32_t raw;
    if (provider == (void *)0 || block == (void *)0 || !provider->opened) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    if (!read_registers(provider, CYT_REG_STATUS, 8u, values)) {
        return CYT_PROVIDER_BUS_ERROR;
    }
    raw = values[0];
    block->status.binding_generation = values[1];
    block->status.endpoint_generation = values[2];
    block->status.fault_code = values[6];
    block->status.available = (raw & CYT_STATUS_AVAILABLE) != 0u;
    block->status.healthy = (raw & CYT_STATUS_HEALTHY) != 0u;
    block->status.selected = (raw & CYT_STATUS_SELECTED) != 0u;
    block->status.generation_acknowledged = (raw & CYT_STATUS_GENERATION_ACK) != 0u;
    block->status.quiesce_requested = (raw & CYT_STATUS_QUIESCE_REQUEST) != 0u;
    block->status.quiesce_acknowledged = (raw & CYT_STATUS_QUIESCE_ACK) != 0u;
    block->status.idle = (raw & CYT_STATUS_IDLE) != 0u;
    block->status.aborted = (raw & CYT_STATUS_ABORTED) != 0u;
    block->receive_pending = (raw & CYT_STATUS_RX_EMPTY) == 0u;
    block->last_command = values[4];
    block->last_token = values[5];
    return CYT_PROVIDER_OK;
}

/* Checks the head registers RX_STATUS, RX_TOKEN, RX_GENERATION, RX_BEATS, RX_BYTES. */
static enum cyt_provider_result accept_head(const cyt_provider *provider,
                                            struct cyt_provider_receive *receive,
                                            const uint32_t values[5]) {
    if ((values[0] & CYT_RX_EMPTY) != 0u) {
        return CYT_PROVIDER_WOULD_BLOCK;
    }
    receive->token = values[1];
    receive->generation = values[2];
    receive->beats = values[3];
    receive->bytes = values[4];
    if (receive->generation != provider->binding_generation || receive->beats == 0u ||
        receive->beats > provider->maximum_packet_beats ||
        receive->beats > CYT_PROVIDER_MAX_PACKET_BEATS || receive->bytes == 0u ||
        receive->bytes > CYT_PROVIDER_MAX_PACKET_BYTES ||
        receive->bytes > receive->beats * 64u) {
        return CYT_PROVIDER_PROTOCOL_ERROR;
    }
    return CYT_PROVIDER_OK;
}

enum cyt_provider_result cyt_provider_receive_head(
    cyt_provider *provider,
    struct cyt_provider_receive *receive) {
    uint32_t values[5];
    if (provider == (void *)0 || receive == (void *)0 || !provider->opened) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    receive->buffer = (void *)0;
    receive->range_count = 0u;
    receive->started = false;
    receive->words_pending = false;
    receive->head_pending = false;
    receive->expected_size = true;
    if (!read_registers(provider, CYT_REG_RX_STATUS, 5u, values)) {
        return CYT_PROVIDER_BUS_ERROR;
    }
    return accept_head(provider, receive, values);
}

enum cyt_provider_result cyt_provider_receive_expect(
    cyt_provider *provider,
    struct cyt_provider_receive *receive,
    uint32_t bytes) {
    if (provider == (void *)0 || receive == (void *)0 || !provider->opened || bytes == 0u ||
        bytes > CYT_PROVIDER_MAX_PACKET_BYTES ||
        (bytes + 63u) / 64u > provider->maximum_packet_beats) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    receive->buffer = (void *)0;
    receive->range_count = 0u;
    receive->started = false;
    receive->words_pending = false;
    receive->head_pending = true;
    receive->expected_size = true;
    receive->token = 0u;
    receive->generation = 0u;
    receive->beats = (bytes + 63u) / 64u;
    receive->bytes = bytes;
    return CYT_PROVIDER_OK;
}

static bool receive_range_valid(const struct cyt_provider_receive *receive,
                                struct cyt_provider_word_range range) {
    return range.words != 0u && (uint32_t)range.first + range.words <= receive->bytes / 4u;
}

enum cyt_provider_result cyt_provider_receive_words(
    cyt_provider *provider,
    const struct cyt_provider_receive *receive,
    void *buffer,
    struct cyt_provider_word_range range) {
    uint8_t *output = buffer;
    if (provider == (void *)0 || receive == (const void *)0 || output == (void *)0 ||
        !provider->opened || ((uintptr_t)output & 3u) != 0u ||
        !receive_range_valid(receive, range)) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    return read_registers(provider, (uint16_t)(CYT_RX_DATA_BASE + range.first * 4u), range.words,
                          (uint32_t *)(void *)(output + range.first * 4u))
               ? CYT_PROVIDER_OK
               : CYT_PROVIDER_BUS_ERROR;
}

/* The blocks of a started receive: its data ranges, then the beat attributes. */
static size_t receive_blocks_of(const struct cyt_provider_receive *receive,
                                struct cyt_provider_block *blocks) {
    size_t index;
    for (index = 0u; index < receive->range_count; ++index) {
        const struct cyt_provider_word_range range = receive->ranges[index];
        blocks[index] = (struct cyt_provider_block){
            (uint16_t)(CYT_RX_DATA_BASE + range.first * 4u), range.words,
            (uint32_t *)(void *)(receive->buffer + range.first * 4u)};
    }
    /* An even word count: the attribute words past the last beat read as zero, so a DMA
     * moves the block in whole 64-bit beats and no attribute word is a single access. */
    blocks[index++] = (struct cyt_provider_block){
        CYT_RX_ATTR_BASE, (uint16_t)((receive->beats + 1u) & ~1u),
        (uint32_t *)(uintptr_t)receive->attributes};
    if (receive->head_pending) {
        /* RX_STATUS to RX_BEATS: whole 64-bit beats of readable registers. RX_BYTES shares
         * its beat with RX_POP, which is not readable, so finish reads it singly. */
        blocks[index++] = (struct cyt_provider_block){
            CYT_REG_RX_STATUS, 4u, (uint32_t *)(uintptr_t)receive->head};
    }
    return index;
}

static bool asynchronous_reads(const cyt_provider *provider) {
    return provider->transport.start_read_blocks != (void *)0 &&
           provider->transport.finish_read_blocks != (void *)0;
}

/* A transport with finish_read_blocks but no start_read_blocks reads the receive's blocks
 * synchronously with it at finish. */
static bool finish_only_reads(const cyt_provider *provider) {
    return provider->transport.start_read_blocks == (void *)0 &&
           provider->transport.finish_read_blocks != (void *)0;
}

enum cyt_provider_result cyt_provider_receive_start(
    cyt_provider *provider,
    struct cyt_provider_receive *receive,
    void *buffer,
    const struct cyt_provider_word_range *ranges,
    size_t count) {
    struct cyt_provider_block blocks[CYT_PROVIDER_RECEIVE_RANGES + 2u];
    size_t index;
    if (provider == (void *)0 || receive == (void *)0 || buffer == (void *)0 ||
        (ranges == (const void *)0 && count != 0u) || !provider->opened ||
        receive->started ||
        count > CYT_PROVIDER_RECEIVE_RANGES - (receive->head_pending ? 1u : 0u) ||
        ((uintptr_t)buffer & 3u) != 0u) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    for (index = 0u; index < count; ++index) {
        if (!receive_range_valid(receive, ranges[index]) || (ranges[index].first & 1u) != 0u) {
            return CYT_PROVIDER_INVALID_ARGUMENT;
        }
        receive->ranges[index] = ranges[index];
    }
    receive->buffer = buffer;
    receive->range_count = count;
    count = receive_blocks_of(receive, blocks);
    if (asynchronous_reads(provider) &&
        !provider->transport.start_read_blocks(provider->transport.context, blocks, count)) {
        return CYT_PROVIDER_BUS_ERROR;
    }
    receive->started = true;
    return CYT_PROVIDER_OK;
}

enum cyt_provider_result cyt_provider_receive_finish(
    cyt_provider *provider,
    struct cyt_provider_receive *receive,
    struct cyt_provider_packet_metadata *metadata) {
    struct cyt_provider_block blocks[CYT_PROVIDER_RECEIVE_RANGES + 2u];
    size_t count;
    size_t block;
    uint32_t beat;
    bool copied = true;
    const uint32_t expected_beats = receive != (void *)0 ? receive->beats : 0u;
    const uint32_t expected_bytes = receive != (void *)0 ? receive->bytes : 0u;
    if (provider == (void *)0 || receive == (void *)0 || metadata == (void *)0 ||
        !provider->opened || !receive->started) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    count = receive_blocks_of(receive, blocks);
    receive->started = false;
    if (asynchronous_reads(provider) || finish_only_reads(provider)) {
        copied = provider->transport.finish_read_blocks(provider->transport.context, blocks,
                                                        count);
    } else if (provider->transport.read_blocks != (void *)0) {
        copied = provider->transport.read_blocks(provider->transport.context, blocks, count);
    } else {
        for (block = 0u; copied && block < count; ++block) {
            size_t word;
            for (word = 0u; copied && word < blocks[block].words; ++word) {
                copied = read32(provider, (uint16_t)(blocks[block].offset + word * 4u),
                                &blocks[block].data[word]);
            }
        }
    }
    if (!copied) {
        return CYT_PROVIDER_BUS_ERROR;
    }
    if (receive->head_pending) {
        uint32_t values[5];
        enum cyt_provider_result result;
        for (block = 0u; block < 4u; ++block) {
            values[block] = receive->head[block];
        }
        if (!read32(provider, CYT_REG_RX_BYTES, &values[4])) {
            return CYT_PROVIDER_BUS_ERROR;
        }
        receive->head_pending = false;
        result = accept_head(provider, receive, values);
        if (result != CYT_PROVIDER_OK) {
            return result;
        }
        receive->expected_size =
            receive->beats == expected_beats && receive->bytes == expected_bytes;
        if (!receive->expected_size) {
            return CYT_PROVIDER_OK;
        }
    }
    metadata->beat_count = receive->beats;
    for (beat = 0u; beat < receive->beats; ++beat) {
        metadata->beat_id[beat] = (uint8_t)(receive->attributes[beat] & UINT32_C(0x3f));
        if (((receive->attributes[beat] >> 6u) & 1u) != (beat + 1u == receive->beats)) {
            return CYT_PROVIDER_PROTOCOL_ERROR;
        }
    }
    return CYT_PROVIDER_OK;
}

static struct cyt_provider_block receive_words_block(const struct cyt_provider_receive *receive) {
    return (struct cyt_provider_block){
        (uint16_t)(CYT_RX_DATA_BASE + receive->words_range.first * 4u),
        receive->words_range.words,
        (uint32_t *)(void *)(receive->words_buffer + receive->words_range.first * 4u)};
}

enum cyt_provider_result cyt_provider_receive_words_start(
    cyt_provider *provider,
    struct cyt_provider_receive *receive,
    void *buffer,
    struct cyt_provider_word_range range) {
    struct cyt_provider_block block;
    if (provider == (void *)0 || receive == (void *)0 || buffer == (void *)0 ||
        !provider->opened || receive->words_pending || receive->head_pending ||
        ((uintptr_t)buffer & 3u) != 0u || !receive_range_valid(receive, range) ||
        (range.first & 1u) != 0u) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    receive->words_buffer = buffer;
    receive->words_range = range;
    block = receive_words_block(receive);
    if (provider->transport.start_read_words != (void *)0 &&
        provider->transport.finish_read_words != (void *)0 &&
        !provider->transport.start_read_words(provider->transport.context, &block)) {
        return CYT_PROVIDER_BUS_ERROR;
    }
    receive->words_pending = true;
    return CYT_PROVIDER_OK;
}

enum cyt_provider_result cyt_provider_receive_words_finish(
    cyt_provider *provider,
    struct cyt_provider_receive *receive) {
    struct cyt_provider_block block;
    bool copied;
    if (provider == (void *)0 || receive == (void *)0 || !provider->opened ||
        !receive->words_pending) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    block = receive_words_block(receive);
    receive->words_pending = false;
    if (provider->transport.start_read_words != (void *)0 &&
        provider->transport.finish_read_words != (void *)0) {
        copied = provider->transport.finish_read_words(provider->transport.context, &block);
    } else {
        copied = read_registers(provider, block.offset, block.words, block.data);
    }
    return copied ? CYT_PROVIDER_OK : CYT_PROVIDER_BUS_ERROR;
}

enum cyt_provider_result cyt_provider_receive_pop(
    cyt_provider *provider,
    const struct cyt_provider_receive *receive) {
    if (provider == (void *)0 || receive == (const void *)0 || !provider->opened ||
        receive->started || receive->head_pending || receive->words_pending) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    return write32(provider, CYT_REG_RX_POP, receive->token) ? CYT_PROVIDER_OK
                                                             : CYT_PROVIDER_BUS_ERROR;
}

enum cyt_provider_result cyt_provider_receive_popped(
    const struct cyt_provider_status_block *block,
    const struct cyt_provider_receive *receive) {
    if (block == (const void *)0 || receive == (const void *)0) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    if (((block->last_command >> 8u) & UINT32_C(0xff)) != CYT_OPCODE_RX_POP ||
        block->last_token != receive->token) {
        return CYT_PROVIDER_PROTOCOL_ERROR;
    }
    return command_result(block->last_command);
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

/* Stages the packet and returns the transmit token; the commit is separate. */
enum cyt_provider_result cyt_provider_send_stage(
    cyt_provider *provider,
    const void *buffer,
    size_t length,
    const struct cyt_provider_packet_metadata *metadata,
    struct cyt_provider_wait *wait,
    uint32_t *token_out) {
    const uint8_t *input = buffer;
    const size_t beats = (length + 63u) / 64u;
    uint32_t tx_status;
    uint32_t token;
    size_t beat;
    enum cyt_provider_result result;

    if (buffer == (const void *)0 || metadata == (const void *)0 || token_out == (void *)0 ||
        length == 0u || length > CYT_PROVIDER_MAX_PACKET_BYTES || metadata->beat_count != beats) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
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
        *token_out = token;
        return CYT_PROVIDER_OK;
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
    *token_out = token;
    return CYT_PROVIDER_OK;
}

enum cyt_provider_result cyt_provider_send_commit(cyt_provider *provider, uint32_t token) {
    if (provider == (void *)0 || !provider->opened) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    if (!write32(provider, CYT_REG_TX_COMMIT, token)) {
        return CYT_PROVIDER_BUS_ERROR;
    }
    return read_last_result(provider);
}

enum cyt_provider_result cyt_provider_send_cancel(cyt_provider *provider, uint32_t token) {
    if (provider == (void *)0 || !provider->opened) {
        return CYT_PROVIDER_INVALID_ARGUMENT;
    }
    return write32(provider, CYT_REG_TX_CANCEL, token) ? CYT_PROVIDER_OK
                                                       : CYT_PROVIDER_BUS_ERROR;
}

enum cyt_provider_result cyt_provider_send(
    cyt_provider *provider,
    const void *buffer,
    size_t length,
    const struct cyt_provider_packet_metadata *metadata,
    struct cyt_provider_wait *wait) {
    uint32_t token;
    const enum cyt_provider_result result =
        cyt_provider_send_stage(provider, buffer, length, metadata, wait, &token);
    return result == CYT_PROVIDER_OK ? cyt_provider_send_commit(provider, token) : result;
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
