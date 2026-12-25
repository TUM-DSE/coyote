#include "provider.h"
#include "provider_internal.h"
#include "provider_protocol.h"

#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define MOCK_REGISTER_WORDS (UINT32_C(0x5000) / sizeof(uint32_t))
#define MOCK_STATUS (CYT_STATUS_AVAILABLE | CYT_STATUS_HEALTHY | \
                     CYT_STATUS_SELECTED | CYT_STATUS_GENERATION_ACK)
#define MOCK_BEATS 64u
#define MOCK_WORDS_PER_BEAT 16u
#define MOCK_KEEP_WORDS 2u
#define RESPONSE_BYTES 3566u
#define RESPONSE_ID UINT8_C(17)

typedef struct {
    uint8_t bytes[MOCK_BEATS][64];
    uint8_t id[MOCK_BEATS];
    bool last[MOCK_BEATS];
    uint64_t keep[MOCK_BEATS];
    uint32_t beats;
} wire_capture;

/* A provider model with the transmit stage and receive occupancy semantics of the
 * provider RTL: stage writes fill per-lane state, and commit materializes the beats.
 * Stage defaults supply unwritten lanes, keep words and attributes. */
typedef struct {
    uint32_t registers[MOCK_REGISTER_WORDS];
    uint32_t stream_shape;
    uint32_t queue_shape;
    uint32_t endpoint_generation;
    uint32_t last_command;
    uint32_t writes;
    uint32_t transmit_writes;
    uint32_t features;

    uint32_t stage_beats;
    bool stage_defaults;
    uint8_t stage_default_id;
    uint32_t stage_data[MOCK_BEATS][MOCK_WORDS_PER_BEAT];
    bool stage_data_written[MOCK_BEATS][MOCK_WORDS_PER_BEAT];
    uint32_t stage_keep[MOCK_BEATS][MOCK_KEEP_WORDS];
    bool stage_keep_written[MOCK_BEATS][MOCK_KEEP_WORDS];
    uint8_t stage_id[MOCK_BEATS];
    bool stage_last[MOCK_BEATS];
    bool stage_attr_written[MOCK_BEATS];
    wire_capture wire;

    uint32_t rx_beats;
    uint32_t rx_bytes;
    uint32_t rx_data[MOCK_BEATS][MOCK_WORDS_PER_BEAT];
    uint8_t rx_id[MOCK_BEATS];
    bool rx_last[MOCK_BEATS];
    uint32_t rx_data_reads;

    /* Packet mover, as the provider RTL: an arm allows one push of the queued
     * packet, a doorbell pulls and commits, and both publish into memory. */
    uint32_t reads;
    bool rx_present;
    bool mover_armed;
    uint32_t mover_rx_address;
    uint32_t mover_rx_capacity;
    uint32_t mover_rx_descriptor;
    uint32_t mover_tx_address;
    uint32_t mover_tx_completion;
    uint32_t mover_tx_result;
    uint32_t mover_arms;
    uint32_t rx_token;
    uint32_t tx_token;
    bool hold_pull;
    bool held_pull;
    bool refuse_pull;

    /* A nonzero fault code clears STATUS.HEALTHY, as in the provider RTL. */
    uint32_t fault_code;
    uint32_t fault_reads;

    /* failed reads: the next fail_reads reads of fail_offset fail with fail_error */
    uint32_t fail_reads;
    uint16_t fail_offset;
    enum cyt_provider_result fail_error;
    enum cyt_provider_result last_error;
    uint32_t reads_of_fail_offset;
} mock_provider;

/* Bus addresses for host memory: a mapping keeps the 4 KB page offset, so the
 * alignment the firmware checks is the host alignment. */
#define BUS_REGIONS 8u
static struct {
    uintptr_t host;
    size_t bytes;
    uint32_t bus;
} bus_regions[BUS_REGIONS];
static uint32_t bus_regions_used;
static const void *unmapped_buffer;

static uint32_t mock_bus_address(void *context, const volatile void *local, size_t bytes) {
    const uintptr_t host = (uintptr_t)local;
    uint32_t index;
    (void)context;
    if (local == unmapped_buffer) {
        return 0u;
    }
    for (index = 0u; index < bus_regions_used; ++index) {
        if (host >= bus_regions[index].host &&
            host + bytes <= bus_regions[index].host + bus_regions[index].bytes) {
            return bus_regions[index].bus + (uint32_t)(host - bus_regions[index].host);
        }
    }
    assert(bus_regions_used < BUS_REGIONS);
    bus_regions[bus_regions_used].host = host;
    bus_regions[bus_regions_used].bytes = bytes;
    bus_regions[bus_regions_used].bus =
        UINT32_C(0xffe00000) + bus_regions_used * UINT32_C(0x2000) + (uint32_t)(host & 0xfffu);
    return bus_regions[bus_regions_used++].bus;
}

static uint8_t *bus_host(uint32_t bus, size_t bytes) {
    uint32_t index;
    for (index = 0u; index < bus_regions_used; ++index) {
        if (bus >= bus_regions[index].bus &&
            bus + bytes <= bus_regions[index].bus + bus_regions[index].bytes) {
            return (uint8_t *)(bus_regions[index].host + (bus - bus_regions[index].bus));
        }
    }
    assert(!"mover address outside the mapped buffers");
    return NULL;
}

static uint32_t memory_barriers;

static void mock_memory_barrier(void *context) {
    (void)context;
    ++memory_barriers;
}

static void store_le32(uint8_t *bytes, uint32_t value) {
    bytes[0] = (uint8_t)value;
    bytes[1] = (uint8_t)(value >> 8u);
    bytes[2] = (uint8_t)(value >> 16u);
    bytes[3] = (uint8_t)(value >> 24u);
}

static void mover_push(mock_provider *mock) {
    uint8_t *descriptor;
    uint32_t beat;
    if (!mock->mover_armed || !mock->rx_present) {
        return;
    }
    mock->mover_armed = false;
    descriptor = bus_host(mock->mover_rx_descriptor, CYT_MOVER_DESCRIPTOR_BYTES);
    store_le32(descriptor + 4u, mock->rx_bytes | (mock->rx_beats << 16u) |
               (mock->rx_bytes > mock->mover_rx_capacity ? CYT_MOVER_RX_TOO_LARGE : 0u));
    store_le32(descriptor + 8u, 7u);
    if (mock->rx_bytes <= mock->mover_rx_capacity) {
        uint8_t *buffer = bus_host(mock->mover_rx_address, mock->rx_bytes);
        uint32_t offset;
        for (offset = 0u; offset < mock->rx_bytes; ++offset) {
            const uint32_t word = mock->rx_data[offset / 64u][(offset % 64u) / 4u];
            buffer[offset] = (uint8_t)(word >> ((offset % 4u) * 8u));
        }
        for (beat = 0u; beat < mock->rx_beats; ++beat) {
            descriptor[16u + beat] = (uint8_t)(mock->rx_id[beat] | (mock->rx_last[beat] << 6u));
        }
        if ((mock->features & CYT_PROVIDER_FEATURE_MOVER_RX_SUMMARY) != 0u) {
            /* As the mover: bit b for a nonzero byte of beat b below the packet length. */
            uint32_t summary = 0u;
            for (offset = 0u; offset < mock->rx_bytes && offset < 32u * 64u; ++offset) {
                if (buffer[offset] != 0u) {
                    summary |= UINT32_C(1) << (offset / 64u);
                }
            }
            store_le32(descriptor + 12u, summary);
        }
        mock->rx_present = false;
    }
    store_le32(descriptor, ++mock->rx_token);
}

static void mover_pull(mock_provider *mock, uint32_t value) {
    const uint32_t bytes = value & 0x1fffu;
    const uint32_t data_beats = value >> 24u;
    const uint8_t *source = bus_host(mock->mover_tx_address, bytes);
    uint32_t beat;
    uint32_t byte_index;
    mock->wire.beats = (bytes + 63u) / 64u;
    for (beat = 0u; beat < mock->wire.beats; ++beat) {
        const uint32_t valid = bytes - beat * 64u < 64u ? bytes - beat * 64u : 64u;
        for (byte_index = 0u; byte_index < 64u; ++byte_index) {
            mock->wire.bytes[beat][byte_index] =
                byte_index < valid && (data_beats == 0u || beat < data_beats) ?
                    source[beat * 64u + byte_index] : 0u;
        }
        mock->wire.keep[beat] = valid == 64u ? UINT64_MAX : (UINT64_C(1) << valid) - 1u;
        mock->wire.id[beat] = (uint8_t)((value >> 16u) & 0x3fu);
        mock->wire.last[beat] = beat + 1u == mock->wire.beats;
    }
    store_le32(bus_host(mock->mover_tx_completion, 4u),
               CYT_MOVER_TX_DONE | (mock->tx_token++ << 8u));
}

static bool mock_read32(void *context, uint16_t offset, uint32_t *value) {
    mock_provider *mock = context;
    ++mock->reads;
    if (offset == mock->fail_offset) {
        ++mock->reads_of_fail_offset;
        if (mock->fail_reads != 0u) {
            --mock->fail_reads;
            mock->last_error = mock->fail_error;
            return false;
        }
    }
    switch (offset) {
    case CYT_REG_MOVER_STATUS:
        *value = (mock->mover_tx_result << 24u) | (UINT32_C(4) << 8u) |
                 (mock->held_pull ? UINT32_C(8) : 0u) | (mock->mover_armed ? 1u : 0u);
        return true;
    case CYT_REG_MAGIC:
        *value = CYT_PROVIDER_MAGIC;
        return true;
    case CYT_REG_VERSION:
        *value = CYT_PROVIDER_VERSION;
        return true;
    case CYT_REG_STREAM_SHAPE:
        *value = mock->stream_shape;
        return true;
    case CYT_REG_QUEUE_SHAPE:
        *value = mock->queue_shape;
        return true;
    case CYT_REG_PROVIDER_FEATURES:
        *value = mock->features;
        return true;
    case CYT_REG_STATUS:
        *value = mock->fault_code != 0u ? MOCK_STATUS & ~CYT_STATUS_HEALTHY : MOCK_STATUS;
        return true;
    case CYT_REG_FAULT:
        ++mock->fault_reads;
        *value = mock->fault_code;
        return true;
    case CYT_REG_ACTIVE_GENERATION:
        *value = 7;
        return true;
    case CYT_REG_ENDPOINT_GENERATION:
        *value = mock->endpoint_generation;
        return true;
    case CYT_REG_LAST_COMMAND:
        *value = mock->last_command;
        return true;
    case CYT_REG_TX_STATUS:
        *value = 0;
        return true;
    case CYT_REG_TX_TOKEN:
        *value = 1;
        return true;
    case CYT_REG_RX_STATUS:
        *value = 0;
        return true;
    case CYT_REG_RX_TOKEN:
        *value = 1;
        return true;
    case CYT_REG_RX_GENERATION:
        *value = 7;
        return true;
    case CYT_REG_RX_BEATS:
        *value = mock->rx_beats;
        return true;
    case CYT_REG_RX_BYTES:
        *value = mock->rx_bytes;
        return true;
    case CYT_REG_RX_NONZERO_BEATS_LO:
    case CYT_REG_RX_NONZERO_BEATS_HI: {
        uint32_t word = 0u;
        uint32_t index;
        for (index = 0u; index < 32u; ++index) {
            const uint32_t beat = index + (offset == CYT_REG_RX_NONZERO_BEATS_HI ? 32u : 0u);
            size_t lane;
            bool occupied = false;
            if (beat >= mock->rx_beats) {
                continue;
            }
            for (lane = 0u; lane < MOCK_WORDS_PER_BEAT; ++lane) {
                occupied = occupied || mock->rx_data[beat][lane] != 0u;
            }
            if (occupied) {
                word |= UINT32_C(1) << index;
            }
        }
        *value = word;
        return true;
    }
    default:
        if (offset >= CYT_RX_DATA_BASE && offset < CYT_RX_DATA_BASE + UINT16_C(0x1000)) {
            const uint32_t index = (offset - CYT_RX_DATA_BASE) / 4u;
            ++mock->rx_data_reads;
            *value = mock->rx_data[index / MOCK_WORDS_PER_BEAT][index % MOCK_WORDS_PER_BEAT];
            return true;
        }
        if (offset >= CYT_RX_ATTR_BASE && offset < CYT_RX_ATTR_BASE + UINT16_C(0x100)) {
            const uint32_t beat = (offset - CYT_RX_ATTR_BASE) / 4u;
            *value = (uint32_t)mock->rx_id[beat] | ((uint32_t)mock->rx_last[beat] << 6u);
            return true;
        }
        if ((offset & 3u) != 0u || offset / 4u >= MOCK_REGISTER_WORDS) {
            return false;
        }
        *value = mock->registers[offset / 4u];
        return true;
    }
}

static void commit_stage(mock_provider *mock) {
    uint32_t beat;
    size_t lane;
    size_t word;
    bool complete = mock->stage_beats != 0u && mock->stage_beats <= MOCK_BEATS;

    for (beat = 0u; complete && beat < mock->stage_beats; ++beat) {
        for (lane = 0u; lane < MOCK_WORDS_PER_BEAT; ++lane) {
            if (!mock->stage_data_written[beat][lane]) {
                complete = mock->stage_defaults;
            }
        }
        for (word = 0u; word < MOCK_KEEP_WORDS; ++word) {
            if (!mock->stage_keep_written[beat][word]) {
                complete = mock->stage_defaults;
            }
        }
        if (!mock->stage_attr_written[beat]) {
            complete = mock->stage_defaults;
        }
    }
    if (!complete) {
        /* RESULT_INCOMPLETE in the provider RTL. */
        mock->last_command = UINT32_C(8);
    } else {
        for (beat = 0u; beat < mock->stage_beats; ++beat) {
            uint64_t keep = 0u;
            for (lane = 0u; lane < MOCK_WORDS_PER_BEAT; ++lane) {
                const uint32_t value = mock->stage_data_written[beat][lane] ?
                    mock->stage_data[beat][lane] : 0u;
                size_t byte_index;
                for (byte_index = 0u; byte_index < 4u; ++byte_index) {
                    mock->wire.bytes[beat][lane * 4u + byte_index] =
                        (uint8_t)(value >> (byte_index * 8u));
                }
            }
            for (word = 0u; word < MOCK_KEEP_WORDS; ++word) {
                const uint32_t value = mock->stage_keep_written[beat][word] ?
                    mock->stage_keep[beat][word] : UINT32_C(0xffffffff);
                keep |= (uint64_t)value << (word * 32u);
            }
            mock->wire.keep[beat] = keep;
            mock->wire.id[beat] = mock->stage_attr_written[beat] ?
                mock->stage_id[beat] : mock->stage_default_id;
            mock->wire.last[beat] = mock->stage_attr_written[beat] ?
                mock->stage_last[beat] : (beat + 1u == mock->stage_beats);
        }
        mock->wire.beats = mock->stage_beats;
        mock->last_command = CYT_COMMAND_OK;
    }
    memset(mock->stage_data_written, 0, sizeof(mock->stage_data_written));
    memset(mock->stage_keep_written, 0, sizeof(mock->stage_keep_written));
    memset(mock->stage_attr_written, 0, sizeof(mock->stage_attr_written));
    mock->stage_beats = 0u;
    mock->stage_defaults = false;
}

static bool mock_write32(void *context, uint16_t offset, uint32_t value) {
    mock_provider *mock = context;
    uint32_t index;
    if ((offset & 3u) != 0u || offset / 4u >= MOCK_REGISTER_WORDS) {
        return false;
    }
    ++mock->writes;
    mock->registers[offset / 4u] = value;
    if ((offset >= CYT_TX_DATA_BASE && offset < CYT_TX_DATA_BASE + UINT16_C(0x1000)) ||
        (offset >= CYT_TX_KEEP_BASE && offset < CYT_TX_KEEP_BASE + UINT16_C(0x0200)) ||
        (offset >= CYT_TX_ATTR_BASE && offset < CYT_TX_ATTR_BASE + UINT16_C(0x0100))) {
        ++mock->transmit_writes;
    }
    if (offset >= CYT_TX_DATA_BASE && offset < CYT_TX_DATA_BASE + UINT16_C(0x1000)) {
        index = (offset - CYT_TX_DATA_BASE) / 4u;
        mock->stage_data[index / MOCK_WORDS_PER_BEAT][index % MOCK_WORDS_PER_BEAT] = value;
        mock->stage_data_written[index / MOCK_WORDS_PER_BEAT][index % MOCK_WORDS_PER_BEAT] = true;
    } else if (offset >= CYT_TX_KEEP_BASE && offset < CYT_TX_KEEP_BASE + UINT16_C(0x0200)) {
        index = (offset - CYT_TX_KEEP_BASE) / 4u;
        mock->stage_keep[index / MOCK_KEEP_WORDS][index % MOCK_KEEP_WORDS] = value;
        mock->stage_keep_written[index / MOCK_KEEP_WORDS][index % MOCK_KEEP_WORDS] = true;
    } else if (offset >= CYT_TX_ATTR_BASE && offset < CYT_TX_ATTR_BASE + UINT16_C(0x0100)) {
        index = (offset - CYT_TX_ATTR_BASE) / 4u;
        mock->stage_id[index] = (uint8_t)(value & 0x3fu);
        mock->stage_last[index] = ((value >> 6u) & 1u) != 0u;
        mock->stage_attr_written[index] = true;
    } else if (offset == CYT_REG_TX_BEATS) {
        mock->stage_beats = value;
    } else if (offset == CYT_REG_TX_DEFAULTS) {
        mock->stage_defaults = (value & CYT_TX_DEFAULTS_ENABLE) != 0u;
        mock->stage_default_id = (uint8_t)(value & 0x3fu);
    }
    if (offset == CYT_REG_MOVER_RX_ADDRESS) {
        mock->mover_rx_address = value;
    } else if (offset == CYT_REG_MOVER_RX_CAPACITY) {
        mock->mover_rx_capacity = value;
    } else if (offset == CYT_REG_MOVER_RX_DESCRIPTOR) {
        mock->mover_rx_descriptor = value;
    } else if (offset == CYT_REG_MOVER_TX_ADDRESS) {
        mock->mover_tx_address = value;
    } else if (offset == CYT_REG_MOVER_TX_COMPLETION) {
        mock->mover_tx_completion = value;
    } else if (offset == CYT_REG_MOVER_RX_ARM) {
        ++mock->mover_arms;
        mock->mover_armed = true;
        mock->last_command = CYT_COMMAND_OK;
        mover_push(mock);
    } else if (offset == CYT_REG_MOVER_TX_PULL) {
        if (mock->refuse_pull) {
            mock->mover_tx_result = CYT_COMMAND_STALE;
        } else if (mock->hold_pull) {
            mock->held_pull = true;
        } else {
            mover_pull(mock, value);
        }
    }
    if (offset == CYT_REG_IDENTITY_COMMIT) {
        ++mock->endpoint_generation;
        mock->last_command = CYT_COMMAND_OK;
    } else if (offset == CYT_REG_TX_COMMIT) {
        commit_stage(mock);
    } else if (offset == CYT_REG_RX_POP) {
        mock->last_command = CYT_COMMAND_OK;
    } else if (offset == CYT_REG_COMMAND_GENERATION) {
        mock->registers[CYT_REG_COMMAND_GENERATION / 4u] = value;
    } else if (offset == CYT_REG_TX_CANCEL) {
        mock->last_command = CYT_COMMAND_OK;
    }
    return true;
}

static enum cyt_provider_result mock_read_error(void *context) {
    mock_provider *mock = context;
    return mock->last_error;
}

static void initialize_mock(mock_provider *mock, uint8_t receive_depth,
                            uint8_t transmit_depth, uint8_t stream_max_beats,
                            uint8_t queue_max_beats, uint32_t features) {
    struct cyt_provider_transport transport = {0};
    memset(mock, 0, sizeof(*mock));
    mock->fail_offset = UINT16_C(0xffff);
    mock->stream_shape = (UINT32_C(6) << 24u) |
                         (uint32_t)stream_max_beats << 16u |
                         (UINT32_C(16) << 8u) | UINT32_C(64);
    mock->queue_shape = (UINT32_C(16) << 24u) |
                        (uint32_t)transmit_depth << 16u |
                        (uint32_t)receive_depth << 8u | queue_max_beats;
    mock->features = features;
    transport.context = mock;
    transport.read32 = mock_read32;
    transport.write32 = mock_write32;
    if ((features & CYT_PROVIDER_FEATURE_MOVER) != 0u) {
        transport.bus_address = mock_bus_address;
        transport.memory_barrier = mock_memory_barrier;
    }
    cyt_provider_install_transport(&transport);
}

static cyt_provider *open_provider(mock_provider *mock,
                                   struct cyt_provider_identity *identity) {
    static const struct cyt_provider_firmware_identity firmware = {
        .runtime_abi = 1,
        .firmware_abi = 1,
        .image_identity = {1, 2, 3, 4, 5, 6, 7, 8},
    };
    cyt_provider *provider = NULL;
    assert(cyt_provider_open(&firmware, &provider, identity) == CYT_PROVIDER_OK);
    assert(provider != NULL);
    assert(cyt_provider_refresh_binding(provider) == CYT_PROVIDER_OK);
    (void)mock;
    return provider;
}

static void test_default_capacity(void) {
    mock_provider mock;
    struct cyt_provider_identity identity;
    initialize_mock(&mock, 4, 4, 64, 64, 0u);
    (void)open_provider(&mock, &identity);
    assert(identity.receive_depth == 4);
    assert(identity.transmit_depth == 4);
    assert(identity.max_packet_beats == 64);
}

static void test_negotiated_two_by_four(void) {
    mock_provider mock;
    struct cyt_provider_identity identity;
    struct cyt_provider_packet_metadata metadata;
    uint8_t packet[4u * 64u] = {0};
    uint8_t too_large[4u * 64u + 1u] = {0};
    uint32_t writes_before_rejection;
    uint32_t tx_writes_before_rejection;
    cyt_provider *provider;

    initialize_mock(&mock, 2, 2, 4, 4, 0u);
    provider = open_provider(&mock, &identity);
    assert(identity.receive_depth == 2);
    assert(identity.transmit_depth == 2);
    assert(identity.max_packet_beats == 4);

    memset(&metadata, 0, sizeof(metadata));
    metadata.beat_count = 4;
    assert(cyt_provider_send(provider, packet, sizeof(packet), &metadata, NULL) ==
           CYT_PROVIDER_OK);
    assert(mock.transmit_writes != 0);

    metadata.beat_count = 5;
    writes_before_rejection = mock.writes;
    tx_writes_before_rejection = mock.transmit_writes;
    assert(cyt_provider_send(provider, too_large, sizeof(too_large), &metadata, NULL) ==
           CYT_PROVIDER_INVALID_ARGUMENT);
    assert(mock.writes == writes_before_rejection);
    assert(mock.transmit_writes == tx_writes_before_rejection);
}

static void test_incoherent_shape_rejected_before_publication(void) {
    mock_provider mock;
    struct cyt_provider_identity identity;
    static const struct cyt_provider_firmware_identity firmware = {
        .runtime_abi = 1,
        .firmware_abi = 1,
        .image_identity = {1, 2, 3, 4, 5, 6, 7, 8},
    };
    cyt_provider *provider = NULL;

    initialize_mock(&mock, 2, 2, 4, 3, 0u);
    assert(cyt_provider_open(&firmware, &provider, &identity) ==
           CYT_PROVIDER_ABI_MISMATCH);
    assert(provider == NULL);
    assert(mock.writes == 0);
}

/* A response-shaped packet: three leading beats and the final beat carry data, the
 * others are zero, and every fifth word of a data beat is zero. */
static void fill_response(uint8_t *packet) {
    size_t offset;
    memset(packet, 0, RESPONSE_BYTES);
    for (offset = 0u; offset < RESPONSE_BYTES; offset += 4u) {
        const size_t beat = offset / 64u;
        const size_t word = (offset % 64u) / 4u;
        uint32_t value;
        if (beat >= 3u && beat != 55u) {
            continue;
        }
        if (word % 5u == 3u) {
            continue;
        }
        value = (uint32_t)(beat << 24u) | (uint32_t)(word << 8u) | UINT32_C(0xc0de);
        packet[offset] = (uint8_t)value;
        packet[offset + 1u] = (uint8_t)(value >> 8u);
        packet[offset + 2u] = (uint8_t)(value >> 16u);
        packet[offset + 3u] = (uint8_t)(value >> 24u);
    }
}

static void send_response(uint32_t features, const uint8_t *packet, wire_capture *wire,
                          uint32_t *transmit_writes) {
    static mock_provider mock;
    struct cyt_provider_identity identity;
    struct cyt_provider_packet_metadata metadata;
    cyt_provider *provider;
    size_t beat;

    initialize_mock(&mock, 4, 4, 64, 64, features);
    provider = open_provider(&mock, &identity);
    memset(&metadata, 0, sizeof(metadata));
    metadata.beat_count = (RESPONSE_BYTES + 63u) / 64u;
    for (beat = 0u; beat < metadata.beat_count; ++beat) {
        metadata.beat_id[beat] = RESPONSE_ID;
    }
    assert(cyt_provider_send(provider, packet, RESPONSE_BYTES, &metadata, NULL) ==
           CYT_PROVIDER_OK);
    *wire = mock.wire;
    *transmit_writes = mock.transmit_writes;
}

static void test_tx_defaults_match_full_writes(void) {
    static uint8_t packet[RESPONSE_BYTES];
    static wire_capture full;
    static wire_capture defaults;
    uint32_t full_writes;
    uint32_t default_writes;
    size_t beat;
    size_t byte;

    fill_response(packet);
    send_response(0u, packet, &full, &full_writes);
    send_response(CYT_PROVIDER_FEATURE_PRESENT | CYT_PROVIDER_FEATURE_TX_DEFAULTS,
                  packet, &defaults, &default_writes);

    assert(full.beats == 56u && defaults.beats == 56u);
    for (beat = 0u; beat < 56u; ++beat) {
        const size_t remaining = RESPONSE_BYTES - beat * 64u;
        const size_t valid = remaining < 64u ? remaining : 64u;
        const uint64_t keep = valid == 64u ? UINT64_MAX : (UINT64_C(1) << valid) - 1u;
        for (byte = 0u; byte < 64u; ++byte) {
            const size_t offset = beat * 64u + byte;
            const uint8_t expected = offset < RESPONSE_BYTES ? packet[offset] : 0u;
            assert(full.bytes[beat][byte] == expected);
            assert(defaults.bytes[beat][byte] == expected);
        }
        assert(full.keep[beat] == keep && defaults.keep[beat] == keep);
        assert(full.id[beat] == RESPONSE_ID && defaults.id[beat] == RESPONSE_ID);
        assert(full.last[beat] == (beat == 55u) && defaults.last[beat] == (beat == 55u));
    }
    assert(default_writes * 4u < full_writes);
    printf("tx-defaults writes %u (full writes %u)\n", (unsigned)default_writes,
           (unsigned)full_writes);
}

/* A request-shaped packet: 13 beats, the first two carry data and the rest are zero
 * padding, as a fixed-length request is sent. */
static void load_request(mock_provider *mock) {
    size_t beat;
    size_t word;
    mock->rx_beats = 13u;
    mock->rx_bytes = 808u;
    for (beat = 0u; beat < 13u; ++beat) {
        mock->rx_id[beat] = 9u;
        mock->rx_last[beat] = beat == 12u;
        for (word = 0u; word < 16u; ++word) {
            mock->rx_data[beat][word] = beat < 2u ? (uint32_t)(beat * 16u + word + 1u) : 0u;
        }
    }
}

static void test_rx_occupancy_matches_full_reads(void) {
    static mock_provider mock;
    static uint8_t full[808];
    static uint8_t occupied[808];
    struct cyt_provider_identity identity;
    struct cyt_provider_packet_metadata metadata;
    cyt_provider *provider;
    size_t length;
    uint32_t reads_full;
    uint32_t reads_occupied;

    initialize_mock(&mock, 4, 4, 64, 64, 0u);
    load_request(&mock);
    provider = open_provider(&mock, &identity);
    assert(cyt_provider_receive(provider, full, sizeof(full), &length, &metadata, NULL) ==
           CYT_PROVIDER_OK);
    assert(length == 808u && metadata.beat_count == 13u);
    reads_full = mock.rx_data_reads;

    initialize_mock(&mock, 4, 4, 64, 64, CYT_PROVIDER_FEATURE_PRESENT |
                                             CYT_PROVIDER_FEATURE_RX_NONZERO_BEATS);
    load_request(&mock);
    provider = open_provider(&mock, &identity);
    memset(occupied, 0xa5, sizeof(occupied));
    assert(cyt_provider_receive(provider, occupied, sizeof(occupied), &length, &metadata, NULL) ==
           CYT_PROVIDER_OK);
    assert(length == 808u && metadata.beat_count == 13u);
    reads_occupied = mock.rx_data_reads;

    assert(memcmp(full, occupied, 808u) == 0);
    assert(reads_full == 202u);
    assert(reads_occupied == 32u);
    printf("rx-occupancy data reads %u (full reads %u)\n", (unsigned)reads_occupied,
           (unsigned)reads_full);
}

#define MOVER_FEATURES (CYT_PROVIDER_FEATURE_PRESENT | CYT_PROVIDER_FEATURE_TX_DEFAULTS | \
                        CYT_PROVIDER_FEATURE_RX_NONZERO_BEATS | CYT_PROVIDER_FEATURE_MOVER)

static uint8_t mover_buffer[4096] __attribute__((aligned(64)));

/* A pushed request equals the register path's, and the receive that returns it makes
 * no provider access: the arm happens in the receive that found nothing. */
static void test_mover_receive_matches_register_path(void) {
    static mock_provider mock;
    static uint8_t reference[808];
    struct cyt_provider_identity identity;
    struct cyt_provider_packet_metadata metadata;
    struct cyt_provider_wait wait = {.polls_left = 0u};
    cyt_provider *provider;
    size_t length;
    uint32_t reads;
    uint32_t writes;
    size_t beat;
    int round;

    initialize_mock(&mock, 4, 4, 64, 64, 0u);
    load_request(&mock);
    provider = open_provider(&mock, &identity);
    assert(cyt_provider_receive(provider, reference, sizeof(reference), &length, &metadata,
                                NULL) == CYT_PROVIDER_OK);

    initialize_mock(&mock, 4, 4, 64, 64, MOVER_FEATURES);
    provider = open_provider(&mock, &identity);
    assert(mock.mover_rx_descriptor != 0u && mock.mover_tx_completion != 0u);
    for (round = 0; round < 3; ++round) {
        memset(mover_buffer, 0xa5, sizeof(mover_buffer));
        assert(cyt_provider_receive(provider, mover_buffer, 832u, &length, &metadata, &wait) ==
               CYT_PROVIDER_WOULD_BLOCK);
        assert(mock.mover_arms == (uint32_t)round + 1u);
        assert(cyt_provider_receive(provider, mover_buffer, 832u, &length, &metadata, &wait) ==
               CYT_PROVIDER_WOULD_BLOCK);
        assert(mock.mover_arms == (uint32_t)round + 1u);
        load_request(&mock);
        mock.rx_present = true;
        mover_push(&mock);
        reads = mock.reads;
        writes = mock.writes;
        assert(cyt_provider_receive(provider, mover_buffer, 832u, &length, &metadata, &wait) ==
               CYT_PROVIDER_OK);
        assert(mock.reads == reads && mock.writes == writes);
        assert(length == 808u && metadata.beat_count == 13u);
        assert(memcmp(mover_buffer, reference, 808u) == 0);
        assert(mover_buffer[808] == 0xa5);
        for (beat = 0u; beat < 13u; ++beat) {
            assert(metadata.beat_id[beat] == 9u);
        }
    }
    printf("mover receive: 0 provider accesses (arm in the waiting receive)\n");
}

/* A pulled response leaves the provider as the register path's; the send posts the
 * doorbell without reading the provider. */
static void test_mover_send_matches_register_path(void) {
    static mock_provider mock;
    static wire_capture reference;
    struct cyt_provider_identity identity;
    struct cyt_provider_packet_metadata metadata;
    struct cyt_provider_wait wait = {.polls_left = 4u};
    cyt_provider *provider;
    uint32_t reference_writes;
    uint32_t reads;
    uint32_t writes;
    size_t beat;
    int round;

    fill_response(mover_buffer);
    send_response(0u, mover_buffer, &reference, &reference_writes);

    initialize_mock(&mock, 4, 4, 64, 64, MOVER_FEATURES);
    provider = open_provider(&mock, &identity);
    memset(&metadata, 0, sizeof(metadata));
    metadata.beat_count = 56u;
    for (beat = 0u; beat < 56u; ++beat) {
        metadata.beat_id[beat] = RESPONSE_ID;
    }
    for (round = 0; round < 3; ++round) {
        memset(&mock.wire, 0, sizeof(mock.wire));
        reads = mock.reads;
        writes = mock.writes;
        assert(cyt_provider_send(provider, mover_buffer, RESPONSE_BYTES, &metadata, &wait) ==
               CYT_PROVIDER_OK);
        assert(mock.reads == reads);
        assert(mock.writes - writes == (round == 0 ? 2u : 1u));
        assert(memcmp(&mock.wire, &reference, sizeof(reference)) == 0);
    }
    printf("mover send: %u provider write, no read (register path %u writes)\n",
           (unsigned)(mock.writes - writes), (unsigned)reference_writes);
}

/* The next send waits for the previous pull's completion; a refused doorbell is
 * reported by the next send through the mover status. */
static void test_mover_send_completion(void) {
    static mock_provider mock;
    struct cyt_provider_identity identity;
    struct cyt_provider_packet_metadata metadata = {.beat_count = 2u, .beat_id = {3, 3}};
    struct cyt_provider_wait wait = {.polls_left = 3u};
    cyt_provider *provider;

    initialize_mock(&mock, 4, 4, 64, 64, MOVER_FEATURES);
    provider = open_provider(&mock, &identity);
    memset(mover_buffer, 0x11, 92u);
    mock.hold_pull = true;
    assert(cyt_provider_send(provider, mover_buffer, 92u, &metadata, &wait) == CYT_PROVIDER_OK);
    assert(cyt_provider_send(provider, mover_buffer, 92u, &metadata, &wait) ==
           CYT_PROVIDER_TIMEOUT);
    mock.hold_pull = false;
    mock.held_pull = false;
    mover_pull(&mock, 92u | (3u << 16u));
    wait.polls_left = 3u;
    assert(cyt_provider_send(provider, mover_buffer, 92u, &metadata, &wait) == CYT_PROVIDER_OK);
    assert(mock.wire.beats == 2u && mock.wire.keep[1] == (UINT64_C(1) << 28u) - 1u);

    mock.refuse_pull = true;
    assert(cyt_provider_send(provider, mover_buffer, 92u, &metadata, &wait) == CYT_PROVIDER_OK);
    wait.polls_left = 3u;
    assert(cyt_provider_send(provider, mover_buffer, 92u, &metadata, &wait) ==
           CYT_PROVIDER_STALE);
    mock.refuse_pull = false;
    mock.mover_tx_result = 0u;
    wait.polls_left = 3u;
    assert(cyt_provider_send(provider, mover_buffer, 92u, &metadata, &wait) == CYT_PROVIDER_OK);

    /* Beats with different identities take the register path. */
    metadata.beat_id[1] = 4u;
    mock.transmit_writes = 0u;
    wait.polls_left = 3u;
    assert(cyt_provider_send(provider, mover_buffer, 92u, &metadata, &wait) == CYT_PROVIDER_OK);
    assert(mock.transmit_writes != 0u && mock.wire.id[1] == 4u);
}

/* send_complete waits for the outstanding pull and returns its result; the buffer
 * read by the pull is the one at the doorbell only if it is unchanged until then. */
static void test_mover_send_complete(void) {
    static mock_provider mock;
    struct cyt_provider_identity identity;
    struct cyt_provider_packet_metadata metadata = {.beat_count = 2u, .beat_id = {3, 3}};
    struct cyt_provider_wait wait = {.polls_left = 3u};
    cyt_provider *provider;

    initialize_mock(&mock, 4, 4, 64, 64, MOVER_FEATURES);
    provider = open_provider(&mock, &identity);
    assert(cyt_provider_send_complete(provider, &wait) == CYT_PROVIDER_OK);
    memset(mover_buffer, 0x11, 92u);
    mock.hold_pull = true;
    assert(cyt_provider_send(provider, mover_buffer, 92u, &metadata, &wait) == CYT_PROVIDER_OK);
    assert(cyt_provider_send_complete(provider, &wait) == CYT_PROVIDER_TIMEOUT);
    mock.hold_pull = false;
    mock.held_pull = false;
    mover_pull(&mock, 92u | (3u << 16u));
    wait.polls_left = 3u;
    assert(cyt_provider_send_complete(provider, &wait) == CYT_PROVIDER_OK);
    assert(mock.wire.beats == 2u && mock.wire.bytes[1][27] == 0x11u);
    memset(mover_buffer, 0, 92u);
    assert(cyt_provider_send_complete(provider, &wait) == CYT_PROVIDER_OK);

    mock.refuse_pull = true;
    assert(cyt_provider_send(provider, mover_buffer, 92u, &metadata, &wait) == CYT_PROVIDER_OK);
    wait.polls_left = 3u;
    assert(cyt_provider_send_complete(provider, &wait) == CYT_PROVIDER_STALE);
    assert(cyt_provider_send_complete(provider, &wait) == CYT_PROVIDER_OK);
    mock.refuse_pull = false;
    mock.mover_tx_result = 0u;
    printf("mover send_complete: waits for the pull, then returns its result once\n");
}

/* send_prefix: with the short pull only the data beats are read and the rest of the
 * packet is zero; without it the whole buffer is sent. */
static void test_mover_send_prefix(void) {
    static mock_provider mock;
    struct cyt_provider_identity identity;
    struct cyt_provider_packet_metadata metadata = {.beat_count = 56u};
    struct cyt_provider_wait wait = {.polls_left = 3u};
    cyt_provider *provider;
    uint32_t beat;
    uint32_t index;

    for (beat = 0u; beat < 56u; ++beat) {
        metadata.beat_id[beat] = 5u;
    }
    for (index = 0u; index < 3566u; ++index) {
        mover_buffer[index] = index < 150u ? (uint8_t)(index + 1u) : 0u;
    }
    initialize_mock(&mock, 4, 4, 64, 64, MOVER_FEATURES | CYT_PROVIDER_FEATURE_MOVER_SHORT_PULL);
    provider = open_provider(&mock, &identity);
    mock.transmit_writes = 0u;
    assert(cyt_provider_send_prefix(provider, mover_buffer, 3566u, 150u, &metadata, &wait) ==
           CYT_PROVIDER_OK);
    assert(mock.transmit_writes == 0u && mock.wire.beats == 56u);
    assert(mock.wire.bytes[2][21] == 150u && mock.wire.last[55] &&
           mock.wire.keep[55] == (UINT64_C(1) << 46u) - 1u);
    /* Bytes past the data beats are not read. */
    mover_buffer[200] = 0xeeu;
    wait.polls_left = 3u;
    assert(cyt_provider_send_prefix(provider, mover_buffer, 3566u, 150u, &metadata, &wait) ==
           CYT_PROVIDER_OK);
    assert(mock.wire.bytes[3][8] == 0u);
    mover_buffer[200] = 0u;
    assert(cyt_provider_send_complete(provider, &wait) == CYT_PROVIDER_OK);

    initialize_mock(&mock, 4, 4, 64, 64, MOVER_FEATURES);
    provider = open_provider(&mock, &identity);
    wait.polls_left = 3u;
    assert(cyt_provider_send_prefix(provider, mover_buffer, 3566u, 150u, &metadata, &wait) ==
           CYT_PROVIDER_OK);
    assert(mock.wire.beats == 56u && mock.wire.bytes[2][21] == 150u);
    printf("mover send_prefix: short pull of 3 of 56 beats, full send without the feature\n");
}

/* Oversize requests, unreachable buffers and rebinding. */
static void test_mover_receive_edges(void) {
    static mock_provider mock;
    static uint8_t unmapped[832];
    struct cyt_provider_identity identity;
    struct cyt_provider_packet_metadata metadata;
    struct cyt_provider_wait wait = {.polls_left = 0u};
    cyt_provider *provider;
    size_t length = 0u;
    uint32_t arms;

    initialize_mock(&mock, 4, 4, 64, 64, MOVER_FEATURES);
    provider = open_provider(&mock, &identity);
    load_request(&mock);
    mock.rx_present = true;
    memset(mover_buffer, 0xa5, sizeof(mover_buffer));
    assert(cyt_provider_receive(provider, mover_buffer, 256u, &length, &metadata, &wait) ==
           CYT_PROVIDER_BUFFER_TOO_SMALL);
    assert(length == 808u && mover_buffer[0] == 0xa5 && mock.rx_present);
    assert(cyt_provider_receive(provider, mover_buffer, 832u, &length, &metadata, &wait) ==
           CYT_PROVIDER_OK);
    assert(length == 808u && !mock.rx_present);

    assert(cyt_provider_receive(provider, mover_buffer, 832u, &length, &metadata, &wait) ==
           CYT_PROVIDER_WOULD_BLOCK);
    arms = mock.mover_arms;
    assert(cyt_provider_refresh_binding(provider) == CYT_PROVIDER_OK);
    assert(cyt_provider_receive(provider, mover_buffer, 832u, &length, &metadata, &wait) ==
           CYT_PROVIDER_WOULD_BLOCK);
    assert(mock.mover_arms == arms + 1u);
    mock.mover_armed = false;
    assert(cyt_provider_refresh_binding(provider) == CYT_PROVIDER_OK);

    /* A packet of whole attribute words (4 beats, last in the fourth byte). */
    assert(cyt_provider_receive(provider, mover_buffer, 832u, &length, &metadata, &wait) ==
           CYT_PROVIDER_WOULD_BLOCK);
    load_request(&mock);
    mock.rx_beats = 4u;
    mock.rx_bytes = 256u;
    mock.rx_last[12] = false;
    mock.rx_last[3] = true;
    mock.rx_present = true;
    mover_push(&mock);
    assert(cyt_provider_receive(provider, mover_buffer, 832u, &length, &metadata, &wait) ==
           CYT_PROVIDER_OK);
    assert(length == 256u && metadata.beat_count == 4u && metadata.beat_id[3] == 9u);

    /* A last flag on another beat than the final one is a protocol error. */
    assert(cyt_provider_receive(provider, mover_buffer, 832u, &length, &metadata, &wait) ==
           CYT_PROVIDER_WOULD_BLOCK);
    load_request(&mock);
    mock.rx_last[12] = false;
    mock.rx_last[8] = true;
    mock.rx_present = true;
    mover_push(&mock);
    assert(cyt_provider_receive(provider, mover_buffer, 832u, &length, &metadata, &wait) ==
           CYT_PROVIDER_PROTOCOL_ERROR);

    unmapped_buffer = unmapped;
    load_request(&mock);
    mock.rx_data_reads = 0u;
    assert(cyt_provider_receive(provider, unmapped, sizeof(unmapped), &length, &metadata,
                                &wait) == CYT_PROVIDER_OK);
    assert(length == 808u && mock.rx_data_reads != 0u);
    unmapped_buffer = NULL;
}

/* The fault code is read only when STATUS is not healthy: a healthy provider's code is
 * zero. */
static void test_status_reads_fault_only_when_unhealthy(void) {
    mock_provider mock;
    struct cyt_provider_identity identity;
    struct cyt_provider_status status;
    cyt_provider *provider;
    uint32_t reads;

    initialize_mock(&mock, 4, 4, 64, 64, 0u);
    provider = open_provider(&mock, &identity);
    reads = mock.reads;
    memset(&status, 0xa5, sizeof(status));
    assert(cyt_provider_read_status(provider, &status) == CYT_PROVIDER_OK);
    assert(status.healthy && status.fault_code == 0u);
    assert(mock.fault_reads == 0u && mock.reads - reads == 3u);

    mock.fault_code = UINT32_C(0x00030001);
    reads = mock.reads;
    assert(cyt_provider_read_status(provider, &status) == CYT_PROVIDER_OK);
    assert(!status.healthy && status.fault_code == UINT32_C(0x00030001));
    assert(mock.fault_reads == 1u && mock.reads - reads == 4u);
    puts("status: 3 reads when healthy, 4 with the fault code when not");
}

/* STATUS alone reports the binding: one read, and the generations equal the registers
 * the full status read returns while the provider is healthy, selected and acknowledged. */
static void test_binding_status_is_one_read(void) {
    mock_provider mock;
    struct cyt_provider_identity identity;
    struct cyt_provider_status full;
    struct cyt_provider_status quick;
    cyt_provider *provider;
    uint32_t reads;

    initialize_mock(&mock, 4, 4, 64, 64, 0u);
    provider = open_provider(&mock, &identity);
    assert(cyt_provider_read_status(provider, &full) == CYT_PROVIDER_OK);
    reads = mock.reads;
    memset(&quick, 0xa5, sizeof(quick));
    assert(cyt_provider_read_binding_status(provider, &quick) == CYT_PROVIDER_OK);
    assert(mock.reads - reads == 1u);
    assert(full.healthy && full.selected && full.generation_acknowledged);
    assert(memcmp(&full, &quick, sizeof(full)) == 0);

    mock.fault_code = UINT32_C(0x00020001);
    reads = mock.reads;
    assert(cyt_provider_read_binding_status(provider, &quick) == CYT_PROVIDER_OK);
    assert(!quick.healthy && quick.fault_code == UINT32_C(0x00020001));
    assert(mock.reads - reads == 2u);
    puts("binding status: 1 read when healthy, 2 with the fault code when not");
}

/* The provider fails a read closed (SLVERR) when its transport epoch steps between the read's
 * address and data phases, as a host bind does: one such read is repeated in the new epoch. */
static void test_epoch_slverr_read_is_repeated(void) {
    mock_provider mock;
    struct cyt_provider_identity identity;
    cyt_provider *provider;
    initialize_mock(&mock, 4, 4, 64, 64, 0u);
    cyt_provider_install_transport(&(struct cyt_provider_transport){
        .context = &mock, .read32 = mock_read32, .write32 = mock_write32,
        .read_error = mock_read_error});
    provider = open_provider(&mock, &identity);

    mock.fail_offset = CYT_REG_STATUS;
    mock.fail_error = CYT_PROVIDER_SLVERR;
    mock.fail_reads = 1u;
    mock.reads_of_fail_offset = 0u;
    assert(cyt_provider_refresh_binding(provider) == CYT_PROVIDER_OK);
    assert(mock.reads_of_fail_offset == 3u); /* failed, repeated, then the acknowledgement check */

    mock.fail_reads = 2u;
    assert(cyt_provider_refresh_binding(provider) == CYT_PROVIDER_SLVERR);

    mock.fail_reads = 1u;
    mock.fail_error = CYT_PROVIDER_BUS_ERROR;
    mock.reads_of_fail_offset = 0u;
    assert(cyt_provider_refresh_binding(provider) == CYT_PROVIDER_BUS_ERROR);
    assert(mock.reads_of_fail_offset == 1u); /* not an epoch step: no repeat */
}

/* A transport without the read_error hook keeps reporting a failed read as a bus error. */
static void test_failed_read_without_hook_is_bus_error(void) {
    mock_provider mock;
    struct cyt_provider_identity identity;
    cyt_provider *provider;
    initialize_mock(&mock, 4, 4, 64, 64, 0u);
    provider = open_provider(&mock, &identity);
    mock.fail_offset = CYT_REG_STATUS;
    mock.fail_error = CYT_PROVIDER_SLVERR;
    mock.fail_reads = 1u;
    mock.reads_of_fail_offset = 0u;
    assert(cyt_provider_refresh_binding(provider) == CYT_PROVIDER_BUS_ERROR);
    assert(mock.reads_of_fail_offset == 1u);
    assert(cyt_provider_refresh_binding(provider) == CYT_PROVIDER_OK);
}

/* The mover receive summary reaches the caller only with the feature, only for the
 * packet just received. */
static void test_mover_receive_summary(void) {
    static mock_provider mock;
    struct cyt_provider_identity identity;
    struct cyt_provider_packet_metadata metadata;
    struct cyt_provider_wait wait = {.polls_left = 0u};
    cyt_provider *provider;
    size_t length;
    uint32_t summary;
    uint32_t expected = 0u;
    size_t offset;

    initialize_mock(&mock, 4, 4, 64, 64, MOVER_FEATURES);
    provider = open_provider(&mock, &identity);
    assert(cyt_provider_receive(provider, mover_buffer, 832u, &length, &metadata, &wait) ==
           CYT_PROVIDER_WOULD_BLOCK);
    load_request(&mock);
    mock.rx_present = true;
    mover_push(&mock);
    assert(cyt_provider_receive(provider, mover_buffer, 832u, &length, &metadata, &wait) ==
           CYT_PROVIDER_OK);
    assert(!cyt_provider_rx_nonzero_beats(provider, &summary));

    initialize_mock(&mock, 4, 4, 64, 64,
                    MOVER_FEATURES | CYT_PROVIDER_FEATURE_MOVER_RX_SUMMARY);
    provider = open_provider(&mock, &identity);
    assert(cyt_provider_receive(provider, mover_buffer, 832u, &length, &metadata, &wait) ==
           CYT_PROVIDER_WOULD_BLOCK);
    assert(!cyt_provider_rx_nonzero_beats(provider, &summary));
    load_request(&mock);
    mock.rx_present = true;
    mover_push(&mock);
    assert(cyt_provider_receive(provider, mover_buffer, 832u, &length, &metadata, &wait) ==
           CYT_PROVIDER_OK);
    for (offset = 0u; offset < length; ++offset) {
        if (mover_buffer[offset] != 0u) {
            expected |= UINT32_C(1) << (offset / 64u);
        }
    }
    assert(cyt_provider_rx_nonzero_beats(provider, &summary) && summary == expected);
    assert(expected != 0u && expected != (UINT32_C(1) << 13u) - 1u);
    assert(cyt_provider_receive(provider, mover_buffer, 832u, &length, &metadata, &wait) ==
           CYT_PROVIDER_WOULD_BLOCK);
    assert(!cyt_provider_rx_nonzero_beats(provider, &summary));
    printf("mover receive summary: %08x for the request, none without the feature\n",
           (unsigned)expected);
}

int main(void) {
    test_default_capacity();
    test_mover_receive_summary();
    test_epoch_slverr_read_is_repeated();
    test_failed_read_without_hook_is_bus_error();
    test_negotiated_two_by_four();
    test_incoherent_shape_rejected_before_publication();
    test_tx_defaults_match_full_writes();
    test_rx_occupancy_matches_full_reads();
    test_mover_receive_matches_register_path();
    test_mover_send_matches_register_path();
    test_mover_send_completion();
    test_mover_send_complete();
    test_mover_send_prefix();
    test_mover_receive_edges();
    test_status_reads_fault_only_when_unhealthy();
    test_binding_status_is_one_read();
    puts("firmware_provider_test: PASS");
    return 0;
}
