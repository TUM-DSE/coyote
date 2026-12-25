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

typedef struct {
    uint32_t registers[MOCK_REGISTER_WORDS];
    uint32_t stream_shape;
    uint32_t queue_shape;
    uint32_t endpoint_generation;
    uint32_t last_command;
    uint32_t writes;
    uint32_t transmit_writes;
    uint32_t rx_data_reads;
    uint32_t rx_data_read_end;
    uint32_t write_log[2048];
    uint32_t write_log_length;
} mock_provider;

static bool mock_read32(void *context, uint16_t offset, uint32_t *value) {
    mock_provider *mock = context;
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
    default:
        if ((offset & 3u) != 0u || offset / 4u >= MOCK_REGISTER_WORDS) {
            return false;
        }
        if (offset >= CYT_RX_DATA_BASE && offset < CYT_RX_DATA_BASE + UINT16_C(0x1000)) {
            ++mock->rx_data_reads;
            if (offset + 4u - CYT_RX_DATA_BASE > mock->rx_data_read_end) {
                mock->rx_data_read_end = offset + 4u - CYT_RX_DATA_BASE;
            }
        }
        *value = mock->registers[offset / 4u];
        return true;
    }
}

static bool mock_write32(void *context, uint16_t offset, uint32_t value) {
    mock_provider *mock = context;
    if ((offset & 3u) != 0u || offset / 4u >= MOCK_REGISTER_WORDS) {
        return false;
    }
    ++mock->writes;
    if (mock->write_log_length < sizeof(mock->write_log) / sizeof(mock->write_log[0])) {
        mock->write_log[mock->write_log_length++] = offset;
    }
    mock->registers[offset / 4u] = value;
    if ((offset >= CYT_TX_DATA_BASE && offset < CYT_TX_DATA_BASE + UINT16_C(0x1000)) ||
        (offset >= CYT_TX_KEEP_BASE && offset < CYT_TX_KEEP_BASE + UINT16_C(0x0200)) ||
        (offset >= CYT_TX_ATTR_BASE && offset < CYT_TX_ATTR_BASE + UINT16_C(0x0100))) {
        ++mock->transmit_writes;
    }
    if (offset == CYT_REG_IDENTITY_COMMIT) {
        ++mock->endpoint_generation;
        mock->last_command = CYT_COMMAND_OK;
    } else if (offset == CYT_REG_TX_COMMIT) {
        mock->last_command = CYT_COMMAND_OK;
    } else if (offset == CYT_REG_COMMAND_GENERATION) {
        mock->registers[CYT_REG_COMMAND_GENERATION / 4u] = value;
    }
    return true;
}

static void initialize_mock(mock_provider *mock, uint8_t receive_depth,
                            uint8_t transmit_depth, uint8_t stream_max_beats,
                            uint8_t queue_max_beats) {
    struct cyt_provider_transport transport = {0};
    memset(mock, 0, sizeof(*mock));
    mock->stream_shape = (UINT32_C(6) << 24u) |
                         (uint32_t)stream_max_beats << 16u |
                         (UINT32_C(16) << 8u) | UINT32_C(64);
    mock->queue_shape = (UINT32_C(16) << 24u) |
                        (uint32_t)transmit_depth << 16u |
                        (uint32_t)receive_depth << 8u | queue_max_beats;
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
    initialize_mock(&mock, 4, 4, 64, 64);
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

    initialize_mock(&mock, 2, 2, 4, 4);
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

    initialize_mock(&mock, 2, 2, 4, 3);
    assert(cyt_provider_open(&firmware, &provider, &identity) ==
           CYT_PROVIDER_ABI_MISMATCH);
    assert(provider == NULL);
    assert(mock.writes == 0);
}

static uint32_t le_word(const uint8_t *bytes, size_t available) {
    uint32_t value = 0u;
    size_t index;
    for (index = 0u; index < 4u && index < available; ++index) {
        value |= (uint32_t)bytes[index] << (8u * index);
    }
    return value;
}

/* Send: every data word of every beat carries the packet bytes little-endian, the final
 * partial word and the words past the packet end are zero-padded, and per beat the 16 data
 * words, the two keep words and the attribute word are written in that order. Checked for
 * every length up to four beats, the R5 service record lengths, and unaligned buffers. */
static void check_send(size_t length, size_t misalignment) {
    static uint8_t storage[4096u + 8u];
    mock_provider mock;
    struct cyt_provider_identity identity;
    struct cyt_provider_packet_metadata metadata;
    const size_t beats = (length + 63u) / 64u;
    uint8_t *packet = storage + misalignment;
    uint32_t expected_log = 0u;
    uint32_t data_start;
    size_t beat;
    size_t word;
    size_t index;
    cyt_provider *provider;

    initialize_mock(&mock, 4, 4, 64, 64);
    provider = open_provider(&mock, &identity);
    for (index = 0u; index < length; ++index) {
        packet[index] = (uint8_t)(index * 7u + 3u);
    }
    memset(&metadata, 0, sizeof(metadata));
    metadata.beat_count = beats;
    for (beat = 0u; beat < beats; ++beat) {
        metadata.beat_id[beat] = 5u;
    }
    data_start = mock.write_log_length + 1u; /* after the TX_BEATS write */
    assert(cyt_provider_send(provider, packet, length, &metadata, NULL) == CYT_PROVIDER_OK);
    assert(mock.write_log[data_start - 1u] == CYT_REG_TX_BEATS);
    for (beat = 0u; beat < beats; ++beat) {
        const size_t remaining = length - beat * 64u;
        const size_t valid = remaining < 64u ? remaining : 64u;
        const uint64_t keep = valid == 64u ? UINT64_MAX : (UINT64_C(1) << valid) - UINT64_C(1);
        for (word = 0u; word < 16u; ++word) {
            const size_t offset = beat * 64u + word * 4u;
            const uint32_t value = offset < length ? le_word(packet + offset, length - offset) : 0u;
            assert(mock.write_log[data_start + expected_log++] == CYT_TX_DATA_BASE + offset);
            assert(mock.registers[(CYT_TX_DATA_BASE + offset) / 4u] == value);
        }
        assert(mock.write_log[data_start + expected_log++] == CYT_TX_KEEP_BASE + beat * 8u);
        assert(mock.write_log[data_start + expected_log++] == CYT_TX_KEEP_BASE + beat * 8u + 4u);
        assert(mock.write_log[data_start + expected_log++] == CYT_TX_ATTR_BASE + beat * 4u);
        assert(mock.registers[(CYT_TX_KEEP_BASE + beat * 8u) / 4u] == (uint32_t)keep);
        assert(mock.registers[(CYT_TX_KEEP_BASE + beat * 8u + 4u) / 4u] == (uint32_t)(keep >> 32u));
        assert(mock.registers[(CYT_TX_ATTR_BASE + beat * 4u) / 4u] ==
               (5u | (beat + 1u == beats ? UINT32_C(1) << 6u : 0u)));
    }
    assert(mock.write_log[data_start + expected_log] == CYT_REG_TX_COMMIT);
    assert(mock.write_log_length == data_start + expected_log + 1u);
}

/* Receive: the packet bytes land little-endian in the buffer, the buffer past the packet
 * end is untouched, and no RX data word past the packet end is read. Checked for every
 * length up to four beats, the R5 service record lengths, and unaligned buffers. */
static void check_receive(size_t length, size_t misalignment) {
    static uint8_t storage[4096u + 16u];
    mock_provider mock;
    struct cyt_provider_identity identity;
    struct cyt_provider_packet_metadata metadata;
    const size_t beats = (length + 63u) / 64u;
    uint8_t *buffer = storage + misalignment;
    size_t received = 0u;
    size_t beat;
    size_t index;
    cyt_provider *provider;

    initialize_mock(&mock, 4, 4, 64, 64);
    provider = open_provider(&mock, &identity);
    mock.registers[CYT_REG_RX_GENERATION / 4u] = 7u;
    mock.registers[CYT_REG_RX_BEATS / 4u] = (uint32_t)beats;
    mock.registers[CYT_REG_RX_BYTES / 4u] = (uint32_t)length;
    for (beat = 0u; beat < beats; ++beat) {
        mock.registers[(CYT_RX_ATTR_BASE + beat * 4u) / 4u] =
            9u | (beat + 1u == beats ? UINT32_C(1) << 6u : 0u);
    }
    for (index = 0u; index < beats * 16u; ++index) {
        mock.registers[CYT_RX_DATA_BASE / 4u + index] = UINT32_C(0x9e3779b9) * (uint32_t)(index + 1u);
    }
    memset(storage, 0xa5, sizeof(storage));
    assert(cyt_provider_receive(provider, buffer, 4096u, &received, &metadata, NULL) ==
           CYT_PROVIDER_OK);
    assert(received == length);
    assert(metadata.beat_count == beats);
    for (beat = 0u; beat < beats; ++beat) {
        assert(metadata.beat_id[beat] == 9u);
    }
    for (index = 0u; index < length; ++index) {
        const uint32_t word = mock.registers[CYT_RX_DATA_BASE / 4u + index / 4u];
        assert(buffer[index] == (uint8_t)(word >> (8u * (index % 4u))));
    }
    for (index = length; index < 4096u; ++index) {
        assert(buffer[index] == 0xa5u);
    }
    for (index = 0u; index < misalignment; ++index) {
        assert(storage[index] == 0xa5u);
    }
    assert(mock.rx_data_reads == (length + 3u) / 4u);
    assert(mock.rx_data_read_end == ((length + 3u) / 4u) * 4u);
}

static void test_packet_words(void) {
    static const size_t record_lengths[] = {112u, 128u, 808u, 1024u, 3518u, 3566u, 4096u};
    size_t length;
    size_t misalignment;
    size_t index;
    for (misalignment = 0u; misalignment < 4u; ++misalignment) {
        for (length = 1u; length <= 256u; ++length) {
            check_send(length, misalignment);
            check_receive(length, misalignment);
        }
        for (index = 0u; index < sizeof(record_lengths) / sizeof(record_lengths[0]); ++index) {
            check_send(record_lengths[index], misalignment);
            check_receive(record_lengths[index], misalignment);
        }
    }
}

int main(void) {
    test_default_capacity();
    test_negotiated_two_by_four();
    test_incoherent_shape_rejected_before_publication();
    test_packet_words();
    puts("firmware_provider_test: PASS");
    return 0;
}
