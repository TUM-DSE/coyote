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

    /* MMIO proxy, with the token and status semantics of the provider RTL. */
    uint32_t mmio_token;
    uint32_t mmio_completion_token;
    bool mmio_done;
    uint8_t mmio_result;
    uint8_t mmio_inject_result;
    uint32_t mmio_address;
    uint32_t mmio_write_lo;
    uint32_t mmio_write_hi;
    uint32_t mmio_operation;
    uint64_t mmio_read;
    uint64_t mmio_stored;
    uint32_t mmio_stored_address;
    uint32_t mmio_token_reads;
    uint32_t mmio_operations;
    /* failed reads: the next fail_reads reads of fail_offset fail with fail_error */
    uint32_t fail_reads;
    uint16_t fail_offset;
    enum cyt_provider_result fail_error;
    enum cyt_provider_result last_error;
    uint32_t reads_of_fail_offset;
} mock_provider;

static uint64_t mock_mmio_read_pattern(uint32_t address) {
    return ((uint64_t)(UINT32_C(0x5a5a0000) | address) << 32u) |
           (uint64_t)(address ^ UINT32_C(0xdeadbeef));
}

static bool mock_read32(void *context, uint16_t offset, uint32_t *value) {
    mock_provider *mock = context;
    if (offset == mock->fail_offset) {
        ++mock->reads_of_fail_offset;
        if (mock->fail_reads != 0u) {
            --mock->fail_reads;
            mock->last_error = mock->fail_error;
            return false;
        }
    }
    switch (offset) {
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
        *value = MOCK_STATUS;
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
    case CYT_REG_MMIO_TOKEN:
        ++mock->mmio_token_reads;
        *value = mock->mmio_token;
        return true;
    case CYT_REG_MMIO_STATUS:
        /* Busy is bit 0, done bit 1, the operation's write flag bit 2, and the result
         * code bits 6:3, as in the provider RTL. */
        *value = (mock->mmio_done ? UINT32_C(2) : 0u) |
                 ((mock->mmio_operation & 1u) != 0u ? UINT32_C(4) : 0u) |
                 ((uint32_t)(mock->mmio_result & 0xfu) << 3u);
        return true;
    case CYT_REG_MMIO_RESULT:
        *value = mock->mmio_result;
        return true;
    case CYT_REG_MMIO_READ_LO:
        *value = (uint32_t)mock->mmio_read;
        return true;
    case CYT_REG_MMIO_READ_HI:
        *value = (uint32_t)(mock->mmio_read >> 32u);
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
    } else if (offset == CYT_REG_MMIO_ADDRESS) {
        mock->mmio_address = value;
    } else if (offset == CYT_REG_MMIO_WRITE_LO) {
        mock->mmio_write_lo = value;
    } else if (offset == CYT_REG_MMIO_WRITE_HI) {
        mock->mmio_write_hi = value;
    } else if (offset == CYT_REG_MMIO_OPERATION) {
        mock->mmio_operation = value;
    } else if (offset == CYT_REG_MMIO_SUBMIT) {
        if (mock->mmio_done) {
            mock->last_command = UINT32_C(11); /* RESULT_BUSY */
        } else if (value != mock->mmio_token) {
            mock->last_command = UINT32_C(3); /* RESULT_BAD_TOKEN */
        } else {
            mock->last_command = CYT_COMMAND_OK;
            mock->mmio_done = true;
            mock->mmio_completion_token = value;
            mock->mmio_result = mock->mmio_inject_result;
            mock->mmio_inject_result = 0u;
            ++mock->mmio_operations;
            mock->mmio_read = mock_mmio_read_pattern(mock->mmio_address);
            if ((mock->mmio_operation & 1u) != 0u) {
                mock->mmio_stored = ((uint64_t)mock->mmio_write_hi << 32u) | mock->mmio_write_lo;
                mock->mmio_stored_address = mock->mmio_address;
            }
        }
    } else if (offset == CYT_REG_MMIO_ACK) {
        if (!mock->mmio_done || value != mock->mmio_completion_token) {
            mock->last_command = UINT32_C(3); /* RESULT_BAD_TOKEN */
        } else {
            mock->mmio_done = false;
            ++mock->mmio_token;
            mock->last_command = CYT_COMMAND_OK;
        }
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
    struct cyt_provider_transport transport;
    memset(&transport, 0, sizeof(transport));
    memset(mock, 0, sizeof(*mock));
    mock->fail_offset = UINT16_C(0xffff);
    mock->stream_shape = (UINT32_C(6) << 24u) |
                         (uint32_t)stream_max_beats << 16u |
                         (UINT32_C(16) << 8u) | UINT32_C(64);
    mock->queue_shape = (UINT32_C(16) << 24u) |
                        (uint32_t)transmit_depth << 16u |
                        (uint32_t)receive_depth << 8u | queue_max_beats;
    mock->features = features;
    mock->mmio_token = 1u;
    transport.context = mock;
    transport.read32 = mock_read32;
    transport.write32 = mock_write32;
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

static void test_mmio_token_cache_and_status_result(void) {
    static mock_provider mock;
    struct cyt_provider_identity identity;
    struct cyt_provider_wait wait;
    cyt_provider *provider;
    uint64_t value;
    uint32_t index;

    initialize_mock(&mock, 4, 4, 64, 64, 0u);
    provider = open_provider(&mock, &identity);

    /* The first operation reads the token; later operations use the cached value. */
    wait.polls_left = 8u;
    assert(cyt_provider_app_read64(provider, 0x10u, &value, &wait) == CYT_PROVIDER_OK);
    assert(value == mock_mmio_read_pattern(0x10u));
    assert(mock.mmio_token_reads == 1u);
    for (index = 0u; index < 5u; ++index) {
        wait.polls_left = 8u;
        assert(cyt_provider_app_read64(provider, (uint16_t)(0x20u + index * 8u), &value, &wait) ==
               CYT_PROVIDER_OK);
        assert(value == mock_mmio_read_pattern(0x20u + index * 8u));
    }
    assert(mock.mmio_token_reads == 1u);
    assert(mock.mmio_token == 7u);

    /* A write carries its data and byte strobe to the device. */
    wait.polls_left = 8u;
    assert(cyt_provider_app_write64(provider, 0x40u, UINT64_C(0x1122334455667788), 0xffu, &wait) ==
           CYT_PROVIDER_OK);
    assert(mock.mmio_stored == UINT64_C(0x1122334455667788));
    assert(mock.mmio_stored_address == 0x40u);
    assert(mock.mmio_operation == ((UINT32_C(0xff) << 1u) | 1u));
    assert(mock.mmio_token_reads == 1u);

    /* The result code from the status word reaches the caller. */
    {
        static const struct {
            uint8_t code;
            enum cyt_provider_result expected;
        } cases[] = {
            {13u, CYT_PROVIDER_TIMEOUT},
            {14u, CYT_PROVIDER_SLVERR},
            {15u, CYT_PROVIDER_DECERR},
            {12u, CYT_PROVIDER_RECOVERY_REQUIRED},
        };
        for (index = 0u; index < sizeof(cases) / sizeof(cases[0]); ++index) {
            mock.mmio_inject_result = cases[index].code;
            wait.polls_left = 8u;
            assert(cyt_provider_app_read64(provider, 0x80u, &value, &wait) == cases[index].expected);
        }
    }

    /* A token the device has advanced past is rejected at submit, which clears the cache. The
     * next operation rereads the token and succeeds. */
    mock.mmio_token += 3u;
    wait.polls_left = 8u;
    assert(cyt_provider_app_read64(provider, 0x90u, &value, &wait) != CYT_PROVIDER_OK);
    assert(mock.mmio_token_reads == 1u);
    wait.polls_left = 8u;
    assert(cyt_provider_app_read64(provider, 0x90u, &value, &wait) == CYT_PROVIDER_OK);
    assert(value == mock_mmio_read_pattern(0x90u));
    assert(mock.mmio_token_reads == 2u);
    printf("mmio token reads %u for %u operations\n", (unsigned)mock.mmio_token_reads,
           (unsigned)mock.mmio_operations);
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

int main(void) {
    test_default_capacity();
    test_epoch_slverr_read_is_repeated();
    test_failed_read_without_hook_is_bus_error();
    test_negotiated_two_by_four();
    test_incoherent_shape_rejected_before_publication();
    test_tx_defaults_match_full_writes();
    test_rx_occupancy_matches_full_reads();
    test_mmio_token_cache_and_status_result();
    puts("firmware_provider_test: PASS");
    return 0;
}
