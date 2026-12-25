#ifndef COYOTE_R5_PROVIDER_H
#define COYOTE_R5_PROVIDER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define CYT_PROVIDER_IMAGE_WORDS 8u
#define CYT_PROVIDER_MAX_PACKET_BYTES 4096u
#define CYT_PROVIDER_MAX_PACKET_BEATS 64u

typedef struct cyt_provider cyt_provider;

struct cyt_provider_firmware_identity {
    uint16_t runtime_abi;
    uint16_t firmware_abi;
    uint32_t image_identity[CYT_PROVIDER_IMAGE_WORDS];
};

struct cyt_provider_identity {
    uint32_t protocol_version;
    uint16_t stream_abi;
    uint16_t mmio_abi;
    uint16_t receive_depth;
    uint16_t transmit_depth;
    uint16_t max_packet_beats;
    uint16_t data_words_per_beat;
    uint32_t endpoint_generation;
};

struct cyt_provider_status {
    uint32_t endpoint_generation;
    uint32_t binding_generation;
    uint32_t fault_code;
    bool available;
    bool healthy;
    bool selected;
    bool generation_acknowledged;
    bool quiesce_requested;
    bool quiesce_acknowledged;
    bool idle;
    bool aborted;
};

struct cyt_provider_packet_metadata {
    size_t beat_count;
    uint8_t beat_id[CYT_PROVIDER_MAX_PACKET_BEATS];
};

struct cyt_provider_wait {
    uint32_t polls_left;
};

enum cyt_provider_result {
    CYT_PROVIDER_OK = 0,
    CYT_PROVIDER_WOULD_BLOCK,
    CYT_PROVIDER_TIMEOUT,
    CYT_PROVIDER_INVALID_ARGUMENT,
    CYT_PROVIDER_NOT_PRESENT,
    CYT_PROVIDER_ABI_MISMATCH,
    CYT_PROVIDER_BUFFER_TOO_SMALL,
    CYT_PROVIDER_UNBOUND,
    CYT_PROVIDER_QUIESCING,
    CYT_PROVIDER_FAULTED,
    CYT_PROVIDER_STALE,
    CYT_PROVIDER_SLVERR,
    CYT_PROVIDER_DECERR,
    CYT_PROVIDER_PROTOCOL_ERROR,
    CYT_PROVIDER_BUS_ERROR,
    CYT_PROVIDER_RECOVERY_REQUIRED,
};

enum cyt_provider_result cyt_provider_open(
    const struct cyt_provider_firmware_identity *firmware,
    cyt_provider **provider,
    struct cyt_provider_identity *identity);

enum cyt_provider_result cyt_provider_refresh_binding(cyt_provider *provider);

enum cyt_provider_result cyt_provider_read_status(
    cyt_provider *provider,
    struct cyt_provider_status *status);

enum cyt_provider_result cyt_provider_receive(
    cyt_provider *provider,
    void *buffer,
    size_t capacity,
    size_t *length,
    struct cyt_provider_packet_metadata *metadata,
    struct cyt_provider_wait *wait);

/* Provider status, receive queue state and the last command result, read as one block
 * of consecutive registers. */
struct cyt_provider_status_block {
    struct cyt_provider_status status;
    bool receive_pending;
    uint32_t last_command;
    uint32_t last_token;
};

enum cyt_provider_result cyt_provider_read_status_block(
    cyt_provider *provider,
    struct cyt_provider_status_block *block);

/* Whole data words `first` to `first + words - 1` of the head packet. They lie at byte
 * offset 4 * first in the packet and in the receive buffer. */
struct cyt_provider_word_range {
    uint16_t first;
    uint16_t words;
};

#define CYT_PROVIDER_RECEIVE_RANGES 3u

/* The head packet of the receive queue, read part by part. `expected_size` is false when
 * a receive started with cyt_provider_receive_expect found a packet of another size. The
 * fields after it are private to the provider. */
struct cyt_provider_receive {
    uint32_t token;
    uint32_t generation;
    uint32_t beats;
    uint32_t bytes;
    bool expected_size;
    uint8_t *buffer;
    size_t range_count;
    struct cyt_provider_word_range ranges[CYT_PROVIDER_RECEIVE_RANGES];
    bool started;
    bool head_pending;
    /* A word range read of cyt_provider_receive_words_start. */
    bool words_pending;
    uint8_t *words_buffer;
    struct cyt_provider_word_range words_range;
    _Alignas(8) uint32_t head[4];
    uint32_t attributes[CYT_PROVIDER_MAX_PACKET_BEATS];
};

/* Partial receive. The packet's data words may be read in any order, any number of times,
 * or not at all, until the packet is popped. The caller has just read the status
 * (cyt_provider_read_status_block) and found the binding current and a packet pending.
 *
 * cyt_provider_receive_head reads the head packet's token, generation, beat and byte
 * counts as one register block (WOULD_BLOCK if the queue is empty).
 * cyt_provider_receive_words reads whole words synchronously into `buffer`.
 * cyt_provider_receive_start starts reading up to CYT_PROVIDER_RECEIVE_RANGES ranges and
 * the beat attributes, possibly asynchronously; `buffer` (4-byte aligned) and the ranges'
 * words are undefined until cyt_provider_receive_finish returns OK, which also fills
 * `metadata`. Ranges given to start begin at an even word.
 * cyt_provider_receive_pop pops the packet with a posted write. Its result is in the next
 * status block: cyt_provider_receive_popped.
 *
 * cyt_provider_receive_expect replaces cyt_provider_receive_head when the caller expects a
 * packet of `bytes` bytes: no register is read, ranges are checked against that size, and
 * start reads the head registers with the other words. Finish then checks the head as
 * cyt_provider_receive_head does and sets token, generation, beats and bytes; if the packet
 * has another size, it returns OK with `expected_size` false and leaves `metadata` alone,
 * and the words read so far are not the packet's. With one data range or two (start
 * then also reads the head registers). */
enum cyt_provider_result cyt_provider_receive_head(
    cyt_provider *provider,
    struct cyt_provider_receive *receive);

enum cyt_provider_result cyt_provider_receive_expect(
    cyt_provider *provider,
    struct cyt_provider_receive *receive,
    uint32_t bytes);

enum cyt_provider_result cyt_provider_receive_words(
    cyt_provider *provider,
    const struct cyt_provider_receive *receive,
    void *buffer,
    struct cyt_provider_word_range range);

enum cyt_provider_result cyt_provider_receive_start(
    cyt_provider *provider,
    struct cyt_provider_receive *receive,
    void *buffer,
    const struct cyt_provider_word_range *ranges,
    size_t count);

enum cyt_provider_result cyt_provider_receive_finish(
    cyt_provider *provider,
    struct cyt_provider_receive *receive,
    struct cyt_provider_packet_metadata *metadata);

/* An asynchronous read of one word range of the head packet, apart from the blocks of
 * cyt_provider_receive_start and from a send (which it may overlap): after
 * cyt_provider_receive_words_start the range's words in `buffer` (at byte 4 * first) are
 * undefined until cyt_provider_receive_words_finish returns OK. The range begins at an even
 * word. One such read at a time; the packet cannot be popped while it is pending. A
 * transport without asynchronous word reads reads the range at finish. */
enum cyt_provider_result cyt_provider_receive_words_start(
    cyt_provider *provider,
    struct cyt_provider_receive *receive,
    void *buffer,
    struct cyt_provider_word_range range);

enum cyt_provider_result cyt_provider_receive_words_finish(
    cyt_provider *provider,
    struct cyt_provider_receive *receive);

enum cyt_provider_result cyt_provider_receive_pop(
    cyt_provider *provider,
    const struct cyt_provider_receive *receive);

enum cyt_provider_result cyt_provider_receive_popped(
    const struct cyt_provider_status_block *block,
    const struct cyt_provider_receive *receive);

enum cyt_provider_result cyt_provider_send(
    cyt_provider *provider,
    const void *buffer,
    size_t length,
    const struct cyt_provider_packet_metadata *metadata,
    struct cyt_provider_wait *wait);

/* cyt_provider_send in two parts: cyt_provider_send_stage writes the packet into the
 * transmit stage and returns its token, cyt_provider_send_commit publishes it, and
 * cyt_provider_send_cancel discards it (for example to stage another packet instead).
 * Nothing is visible to the consumer before the commit. */
enum cyt_provider_result cyt_provider_send_stage(
    cyt_provider *provider,
    const void *buffer,
    size_t length,
    const struct cyt_provider_packet_metadata *metadata,
    struct cyt_provider_wait *wait,
    uint32_t *token);

enum cyt_provider_result cyt_provider_send_commit(cyt_provider *provider, uint32_t token);

enum cyt_provider_result cyt_provider_send_cancel(cyt_provider *provider, uint32_t token);

enum cyt_provider_result cyt_provider_app_read64(
    cyt_provider *provider,
    uint16_t application_offset,
    uint64_t *value,
    struct cyt_provider_wait *wait);

enum cyt_provider_result cyt_provider_app_write64(
    cyt_provider *provider,
    uint16_t application_offset,
    uint64_t value,
    uint8_t byte_strobe,
    struct cyt_provider_wait *wait);

enum cyt_provider_result cyt_provider_set_idle(cyt_provider *provider, bool idle);
enum cyt_provider_result cyt_provider_ack_quiesce(cyt_provider *provider);
enum cyt_provider_result cyt_provider_report_fault(
    cyt_provider *provider,
    uint16_t code,
    uint16_t detail);

#endif
