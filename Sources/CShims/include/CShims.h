#ifndef CSHIMS_H
#define CSHIMS_H
#include <zlib.h>

#ifdef __linux__
#include <pty.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>

/// ioctl(2) is variadic, which Swift can't call. The request numbers are the kernel's, spelled out so that
/// building needs no kernel headers.

/// FICLONE: makes `dst` share `src`'s blocks (a reflink, on Btrfs, XFS and bcachefs). 0, or -1 with errno set.
static inline int cshims_ficlone(int dst, int src) { return ioctl(dst, 0x40049409 /* FICLONE */, src); }

/// KVM_CHECK_EXTENSION on /dev/kvm: > 0 when the capability is there.
static inline int cshims_kvm_check_extension(int kvm, int capability) { return ioctl(kvm, 0xAE03, capability); }

/// `name` gets the slave's path (glibc writes it with ptsname_r: 1024 bytes are plenty).
/// Swift can't touch C's `stdout` under strict concurrency checking.
static inline void cshims_line_buffer_stdout(void) { setvbuf(stdout, NULL, _IOLBF, 0); }

static inline int cshims_openpty(int *master, int *slave, char *name) { return openpty(master, slave, name, NULL, NULL); }

/// Inflates raw DEFLATE (no zlib header), as qcow2 stores compressed clusters, into at most `dstLen` bytes.
/// Returns the bytes written, or -1.
static inline long cshims_inflate_raw(const unsigned char *src, unsigned long srcLen, unsigned char *dst, unsigned long dstLen) {
    z_stream stream;
    memset(&stream, 0, sizeof stream);
    if (inflateInit2(&stream, -15) != Z_OK) return -1;
    stream.next_in = (Bytef *)src;
    stream.avail_in = (uInt)srcLen;
    stream.next_out = dst;
    stream.avail_out = (uInt)dstLen;
    int result = inflate(&stream, Z_FINISH);
    long written = (long)(dstLen - stream.avail_out);
    inflateEnd(&stream);
    // A full cluster stops with output to spare in the input (qcow2 pads to a sector): not an error.
    return result == Z_STREAM_END || (stream.avail_out == 0 && (result == Z_OK || result == Z_BUF_ERROR)) ? written : -1;
}
#endif
#endif
