/* Host-only selection probe, linked against the installed libmpg123.
 * No third-party implementation is copied into the plugin. */
#include <mpg123.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static void require(int result, const char *operation) {
    if (result != MPG123_OK) {
        fprintf(stderr, "%s: %s\n", operation, mpg123_plain_strerror(result));
        exit(1);
    }
}
int main(int argc, char **argv) {
    if (argc != 4) { fprintf(stderr, "usage: mpg123-probe file chunk trim-tail-bytes\n"); return 2; }
    const size_t chunk = strtoul(argv[2], NULL, 10), trim = strtoul(argv[3], NULL, 10);
    if (!chunk || chunk > 65536) return 2;
    FILE *file = fopen(argv[1], "rb");
    if (!file) return 2;
    if (fseek(file, 0, SEEK_END) || ftell(file) < 0) return 2;
    size_t size = (size_t)ftell(file);
    if (trim > size || fseek(file, 0, SEEK_SET)) return 2;
    size -= trim;
    unsigned char *input = malloc(size ? size : 1);
    if (!input || fread(input, 1, size, file) != size) return 2;
    fclose(file);
    require(mpg123_init(), "init");
    int error;
    mpg123_handle *decoder = mpg123_new(NULL, &error);
    if (!decoder) return 1;
    // Preserve full decoded length like current plugin. Keep read-ahead enabled
    // so free-format detection is not inadvertently disabled.
    require(mpg123_param(decoder, MPG123_REMOVE_FLAGS, MPG123_GAPLESS, 0), "gapless");
    require(mpg123_param(decoder, MPG123_ADD_FLAGS, MPG123_NO_RESYNC, 0), "strict resync");
    require(mpg123_param(decoder, MPG123_FEEDPOOL, 1, 0), "feed pool");
    require(mpg123_param(decoder, MPG123_FEEDBUFFER, 4096, 0), "feed buffer");
    require(mpg123_format_none(decoder), "clear formats");
    const long *rates; size_t rate_count;
    mpg123_rates(&rates, &rate_count);
    for (size_t i = 0; i < rate_count; ++i)
        require(mpg123_format(decoder, rates[i], MPG123_MONO | MPG123_STEREO, MPG123_ENC_SIGNED_16), "format");
    require(mpg123_open_feed(decoder), "open feed");
    unsigned char output[16384];
    uint64_t hash = UINT64_C(14695981039346656037);
    size_t total = 0, offset = 0, first_output_at = 0;
    long rate = 0, buffered = 0, max_buffered = 0;
    int channels = 0, encoding = 0, status = MPG123_NEED_MORE, format_changes = 0;
    // Even with no input, drain once; NEED_MORE must remain distinguishable from EOF.
    do {
        size_t count = size - offset < chunk ? size - offset : chunk;
        require(mpg123_feed(decoder, input + offset, count), "feed");
        offset += count;
        require(mpg123_getstate(decoder, MPG123_BUFFERFILL, &buffered, NULL), "buffered");
        if (buffered > max_buffered) max_buffered = buffered;
        do {
            size_t written = 0;
            status = mpg123_read(decoder, output, sizeof(output), &written);
            if (status == MPG123_NEW_FORMAT) {
                require(mpg123_getformat(decoder, &rate, &channels, &encoding), "get format");
                ++format_changes;
            }
            if (written && !first_output_at) first_output_at = offset;
            total += written;
            for (size_t i = 0; i < written; ++i) hash = (hash ^ output[i]) * UINT64_C(1099511628211);
        } while (status == MPG123_OK || status == MPG123_NEW_FORMAT);
        if (status != MPG123_NEED_MORE) break;
    } while (offset < size);
    require(mpg123_getstate(decoder, MPG123_BUFFERFILL, &buffered, NULL), "final buffered");
    printf("{\"chunk\":%zu,\"trim\":%zu,\"inputBytes\":%zu,\"pcmBytes\":%zu,\"pcmHash\":\"%" PRIu64 "\","
           "\"rate\":%ld,\"channels\":%d,\"encoding\":%d,\"status\":%d,\"formatChanges\":%d,"
           "\"remainingFeedBytes\":%ld,\"maxFeedBytes\":%ld,\"firstOutputAtInputByte\":%zu}\n",
           chunk, trim, size, total, hash, rate, channels, encoding, status, format_changes, buffered, max_buffered, first_output_at);
    mpg123_delete(decoder); mpg123_exit(); free(input);
    return status == MPG123_NEED_MORE ? 0 : 1;
}
