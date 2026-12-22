//! zigggwavvv - A Zig library for reading and writing WAV audio files
//!
//! This library provides functionality to parse and generate WAV (Waveform Audio File Format)
//! files using the RIFF container format. It supports both PCM and IEEE float audio formats
//! with various bit depths (8, 16, 24, 32, and 64-bit).
//!
//! The library provides flexible type support for audio sample processing, allowing you to
//! choose the sample precision (f32, f64, f80, or f128) based on your needs.
//!
//! ## Main Features
//! - Read WAV files with `Wave(T).read()` method
//! - Write WAV files with `wave.write()` method
//! - Support for PCM format (8, 16, 24, 32-bit)
//! - Support for IEEE float format (32, 64-bit)
//! - Reading of WAVE_FORMAT_EXTENSIBLE `fmt ` chunks whose sub-format is PCM or IEEE float
//! - Flexible sample type support (f32, f64, f80, f128)
//! - Optional fact and PEAK chunk generation for writing
//!
//! ## Example Usage
//! `read` takes a `*std.Io.Reader`. This example reads from bytes that are already in
//! memory; a file reader works as well (see the README).
//! ```zig
//! var reader = std.Io.Reader.fixed(bytes);
//! const wave = try Wave(f128).read(allocator, &reader);
//! defer wave.deinit(allocator);
//! // Process wave.samples...
//! ```
//!
//! `write` takes a `*std.Io.Writer`. This example writes to memory; a file writer works as
//! well, as long as you `flush` it (see the README).
//! ```zig
//! var samples = [_]f64{ 0.0, 0.5, -0.5 };
//! const wave = Wave(f64).init(.{
//!     .format_code = .pcm,
//!     .sample_rate = 44100,
//!     .channels = 1,
//!     .bits = 16,
//!     .samples = &samples,
//! });
//! var out = std.Io.Writer.Allocating.init(allocator);
//! defer out.deinit();
//! try wave.write(&out.writer, .{ .allocator = allocator });
//! // The WAV file is in out.writer.buffered()
//! ```

const std = @import("std");
const riff = @import("riff");

/// Base header size in bytes of a standard WAV PCM file:
/// RIFF header (12 bytes) + fmt chunk (24 bytes) + data chunk header (8 bytes) = 44 bytes.
pub const WAV_BASE_HEADER_SIZE: usize = 44;

/// Total size in bytes of a WAV `fact` chunk:
/// chunk ID (4 bytes) + chunk size (4 bytes) + sample length uint32 (4 bytes) = 12 bytes.
pub const WAV_FACT_CHUNK_SIZE: usize = 12;

/// Header size in bytes of a WAV `PEAK` chunk before per-channel peak records:
/// chunk ID (4 bytes) + chunk size (4 bytes) + version uint32 (4 bytes) + timestamp uint32 (4 bytes) = 16 bytes.
pub const WAV_PEAK_CHUNK_HEADER_SIZE: usize = 16;

/// Size in bytes of a single channel peak record in a WAV `PEAK` chunk:
/// peak value f32 (4 bytes) + position uint32 (4 bytes) = 8 bytes.
pub const WAV_PEAK_POINT_SIZE_PER_CHANNEL: usize = 8;

/// Audio encoding format
pub const FormatCode = enum(u16) {
    /// Integer PCM (format tag 1), with 8, 16, 24 or 32 bits per sample
    pcm = 1,
    /// IEEE float (format tag 3), with 32 or 64 bits per sample
    ieee_float = 3,
    /// Any other format tag. `read` never returns a `Wave` with such a code (it fails with
    /// `UnsupportedFormatCode`), and `write` rejects it with `UnsupportedFormatCode`
    _,
};

/// WAV structure representing audio properties and samples of type T
pub fn Wave(comptime T: type) type {
    if (@typeInfo(T) != .float)
        @compileError("Wave(T) requires a floating point type, found " ++ @typeName(T));

    // f16 cannot represent every 16-bit PCM code
    if (@typeInfo(T).float.bits < 32)
        @compileError("Wave(T) requires a floating point type with at least 32 bits (f32, f64, f80 or f128), found " ++ @typeName(T));

    return struct {
        const Self = @This();

        /// The type in which integer PCM is normalized: T itself when it has at least 64 bits,
        /// otherwise f64, which represents every `maxInt(iN)` up to i32 exactly
        const Wide = if (@typeInfo(T).float.bits >= 64) T else f64;

        /// The format of the samples in a file: PCM or IEEE float
        format_code: FormatCode,
        /// Frames per second (Hz)
        sample_rate: u32,
        /// The number of channels
        channels: u16,
        /// The width of one sample in a file, in bits (the container width): 8, 16, 24 or 32 for
        /// PCM, and 32 or 64 for IEEE float. `samples` always holds values of type `T`
        bits: u16,
        /// The samples of all channels, interleaved: frame by frame, with one sample per channel in
        /// each frame. Integer PCM is normalized to `-1.0..1.0`, and IEEE float keeps its values.
        /// The length is a multiple of `channels`
        samples: []const T,

        /// Deinitializes the Wave structure and frees the allocated samples memory
        pub fn deinit(self: Self, allocator: std.mem.Allocator) void {
            allocator.free(self.samples);
        }

        /// Errors returned by `read`: the errors of the streaming RIFF reader of riff_zig
        /// (`riff.stream.Error` and `riff.stream.AccessError`), allocation failures, and the
        /// errors that only this library produces. riff_zig may add members to its error sets
        /// in minor releases, so keep an `else` prong in a `switch` over this set.
        pub const ReadError = riff.stream.Error || riff.stream.AccessError || std.mem.Allocator.Error || error{
            UnsupportedFormatCode,
            UnsupportedBits,
        };

        /// Errors returned by `write`: the errors of `riff.write` of riff_zig (which include
        /// `std.Io.Writer.Error`), the error of building a chunk identifier, allocation failures,
        /// and the errors that only this library produces. riff_zig may add members to its error
        /// sets in minor releases, so keep an `else` prong in a `switch` over this set.
        pub const WriteError = riff.WriteError || riff.FourCC.NewError || std.mem.Allocator.Error || error{
            InvalidChannels,
            InvalidSampleRate,
            InvalidSampleCount,
            SizeOverflow,
            UnsupportedFormatCode,
            UnsupportedBits,
            NonFiniteSample,
        };

        /// The size in bytes of a chunk header (four-character code and size)
        const chunk_header_bytes: usize = 8;

        /// The size in bytes of the payload of the PEAK chunk: a version and a timestamp, then a value and a position per channel
        fn peakPayloadSize(channels: u16) usize {
            return (WAV_PEAK_CHUNK_HEADER_SIZE - chunk_header_bytes) + @as(usize, channels) * WAV_PEAK_POINT_SIZE_PER_CHANNEL;
        }

        /// The bytes the RIFF chunk holds besides the payload of the data chunk: the `WAVE` tag, the fmt chunk,
        /// the optional fact and PEAK chunks, and the header of the data chunk
        fn riffOverheadBytes(channels: u16, use_fact: bool, use_peak: bool) usize {
            // The RIFF size field does not count the header of the RIFF chunk itself
            var bytes: usize = WAV_BASE_HEADER_SIZE - chunk_header_bytes;
            if (use_fact)
                bytes += WAV_FACT_CHUNK_SIZE;
            if (use_peak)
                bytes += WAV_PEAK_CHUNK_HEADER_SIZE + @as(usize, channels) * WAV_PEAK_POINT_SIZE_PER_CHANNEL;
            return bytes;
        }

        /// Whether the data chunk, padded to an even length, and the other chunks (`overhead` bytes) fit within
        /// the 32-bit size field of the RIFF chunk
        fn fitsInRiffSize(data_bytes: usize, overhead: usize) bool {
            const padded = std.math.add(usize, data_bytes, data_bytes & 1) catch return false;
            return padded <= std.math.maxInt(u32) - overhead;
        }

        /// The most samples `read` allocates before it has read any data. A larger data chunk
        /// grows the buffer as the data arrives, so a header cannot make `read` allocate more
        /// than the stream holds
        const max_initial_samples: usize = 1 << 16;

        /// The fields of a `Wave(T)`, as taken by `init`
        pub const InitOptions = struct {
            /// The format of the samples in a file: PCM or IEEE float
            format_code: FormatCode,
            /// Frames per second (Hz)
            sample_rate: u32,
            /// The number of channels
            channels: u16,
            /// The width of one sample in a file, in bits (see `Wave.bits`)
            bits: u16,
            /// The samples of all channels, interleaved (see `Wave.samples`). They are not copied
            samples: []const T,
        };

        /// Creates a `Wave(T)` from `options`.
        ///
        /// This only copies the fields: it neither validates them nor copies `samples`. `read`
        /// and `write` check the format, the channel count and the sample count. Call `deinit`
        /// only when `samples` was allocated with the allocator passed to it, as `read` does.
        pub fn init(options: InitOptions) Self {
            return .{
                .format_code = options.format_code,
                .sample_rate = options.sample_rate,
                .channels = options.channels,
                .bits = options.bits,
                .samples = options.samples,
            };
        }

        /// Reads a WAV file from the provided reader and returns a Wave structure.
        ///
        /// This function parses the RIFF/WAVE file format and extracts audio data,
        /// converting samples to normalized values of the specified type T. Supports PCM
        /// and IEEE float formats with 8, 16, 24, 32, and 64-bit sample depths. A
        /// WAVE_FORMAT_EXTENSIBLE fmt chunk is accepted when its sub-format is PCM or IEEE
        /// float; `format_code` of the result is then that sub-format.
        ///
        /// The sample data type is the type parameter T of `Wave(T)` (e.g., f32, f64, f80, f128).
        ///
        /// The data chunk must hold a whole number of frames (one sample per channel); a
        /// short trailing frame is rejected as `InvalidFormat` rather than dropped. The fmt
        /// chunk's `block_align` and `byte_rate` fields are not validated against `channels`
        /// and `bits`: they are not used to decode the data chunk, and some encoders get them
        /// wrong, so a mismatch there does not by itself make a file unreadable. This means that
        /// `read` accepts a file whose frame (`channels` times the bytes of a sample) is larger
        /// than the `u16` of `block_align`, for example 20000 channels of 32-bit samples, and
        /// that `write` returns `SizeOverflow` for the result.
        ///
        /// A fmt chunk smaller than 16 bytes is rejected as `InvalidFormat` before its format
        /// code is looked at, so it is not reported as `UnsupportedFormatCode` even when the
        /// format is one that is not supported. A file that breaks more than one rule gets the
        /// error of the first check that fails: an unsupported format code, then an unsupported
        /// bit depth, and only then zero channels or a zero sample rate (`InvalidFormat`).
        ///
        /// Chunks after the data chunk, such as a `LIST` chunk with metadata, are skipped,
        /// and bytes after the RIFF chunk are ignored. The sizes of the RIFF chunk and of the
        /// data chunk must match the stream: a file that was cut short, a RIFF size that is
        /// too small, or the placeholder size `0xFFFFFFFF` that streaming encoders write
        /// when they cannot know the size in advance fails with `SizeMismatch`.
        ///
        /// PCM samples are divided by the largest positive value of their integer format, so
        /// the lowest code (`-32768` in 16-bit PCM, the byte `0` in 8-bit PCM, and likewise
        /// for 24 and 32 bits) decodes to a value slightly below `-1.0`, for example
        /// `-32768 / 32767`. `write` clamps to `+-maxInt` and never produces that code, so a
        /// file that contains it is written back with the next higher code.
        ///
        /// IEEE float samples are converted to `T` as they are, so reading into a type narrower
        /// than the file loses information: with `Wave(f32)`, a 64-bit float sample is rounded
        /// to the nearest `f32`, a finite value beyond the `f32` range (about `3.4e38`) becomes
        /// an infinity, and a value of at most half the smallest `f32` subnormal (2^-150) becomes
        /// `0`, while a larger tiny value is rounded to that subnormal.
        /// `read` reports none of these as an error. Use `Wave(f64)` or a wider type to keep
        /// the samples of a 64-bit float file.
        ///
        /// Of a WAVE_FORMAT_EXTENSIBLE fmt chunk, `read` uses the sub-format and ignores the
        /// valid bits per sample and the channel mask: samples are decoded by the size of
        /// the container (`bits`), and the channel mask is not returned, so writing the
        /// result back gives a plain, non-extensible fmt chunk.
        ///
        /// Parameters:
        ///   - allocator: Memory allocator for sample data
        ///   - reader: Reader interface providing the WAV file data
        ///
        /// Returns:
        ///   - Wave(T) structure containing the parsed audio data with samples of type T
        ///
        /// Errors (see `ReadError`):
        ///   - OutOfMemory: Allocation failed
        ///   - InvalidFormat: Not a valid WAVE file
        ///   - SizeMismatch: A chunk size does not match the file size
        ///   - NestingTooDeep: Containers are nested deeper than riff_zig allows
        ///   - ReadFailed: The reader failed
        ///   - UnsupportedFormatCode: Audio format not supported
        ///   - UnsupportedBits: Bit depth not supported
        ///   - AlreadyBorrowed, NoPayload: A wrong use of riff_zig's iterator (the members of
        ///     `riff.stream.AccessError`), not a problem in the file. They do not occur when `read` is
        ///     used as documented
        pub fn read(allocator: std.mem.Allocator, reader: *std.Io.Reader) ReadError!Self {
            var it = riff.stream.Iterator.init(reader, .{});

            // The root container must be a RIFF WAVE
            const top_event = (try it.next()) orelse return error.InvalidFormat;
            switch (top_event) {
                .begin_container => |c| {
                    if (c.kind != .riff or !std.mem.eql(u8, &c.four_cc.inner, "WAVE"))
                        return error.InvalidFormat;
                },
                else => return error.InvalidFormat,
            }

            var format_code: FormatCode = undefined;
            var sample_rate: u32 = undefined;
            var channels: u16 = undefined;
            var bits: u16 = undefined;
            var samples: []T = undefined;
            var fmt_read = false;
            var data_read = false;
            errdefer if (data_read) allocator.free(samples);

            while (try it.next()) |ev| {
                switch (ev) {
                    .chunk => |c| {
                        // Only consider chunks at depth 1 (direct children of RIFF WAVE)
                        if (it.depth != 1) continue;

                        const id = c.four_cc.inner;
                        if (std.mem.eql(u8, &id, "fmt ")) {
                            // A WAV file has exactly one fmt chunk. A later one would change the
                            // format after the samples were decoded with the earlier one
                            if (fmt_read)
                                return error.InvalidFormat;

                            if (c.size < 16)
                                return error.InvalidFormat;

                            var sub_buf: [64]u8 = undefined;
                            const data_reader = try it.dataReader(&sub_buf);

                            var fmt_buf: [64]u8 = undefined;
                            const to_read = @min(c.size, fmt_buf.len);
                            data_reader.readSliceAll(fmt_buf[0..to_read]) catch |err| return switch (err) {
                                error.EndOfStream => error.SizeMismatch,
                                error.ReadFailed => error.ReadFailed,
                            };
                            const fmt_data = fmt_buf[0..to_read];

                            const tag = std.mem.readInt(u16, fmt_data[0..2], .little);
                            format_code = if (tag == wave_format_extensible)
                                try extensibleFormatCode(fmt_data)
                            else
                                @fromBackingInt(tag);
                            channels = std.mem.readInt(u16, fmt_data[2..4], .little);
                            sample_rate = std.mem.readInt(u32, fmt_data[4..8], .little);
                            bits = std.mem.readInt(u16, fmt_data[14..16], .little);
                            fmt_read = true;

                            // We only support PCM and IEEE Float
                            if (format_code != .pcm and format_code != .ieee_float)
                                return error.UnsupportedFormatCode;

                            // We only support some combinations of bit depth and format code
                            try checkSupported(bits, format_code);

                            // A file without channels or without a sample rate is not a usable WAV file
                            if (channels == 0 or sample_rate == 0)
                                return error.InvalidFormat;
                        } else if (std.mem.eql(u8, &id, "data")) {
                            // The fmt chunk must precede the data chunk
                            if (!fmt_read)
                                return error.InvalidFormat;

                            // A WAV file has exactly one data chunk
                            if (data_read)
                                return error.InvalidFormat;

                            const bytes_per_sample: usize = switch (bits) {
                                8 => 1,
                                16 => 2,
                                24 => 3,
                                32 => 4,
                                64 => 8,
                                else => unreachable,
                            };

                            const frame_size = bytes_per_sample * channels;
                            if (c.size % frame_size != 0)
                                return error.InvalidFormat;

                            // The size comes from the file header, so it is not trusted: start with a
                            // bounded buffer and grow it only as the data actually arrives
                            const samples_count = c.size / bytes_per_sample;
                            var samples_list: []T = try allocator.alloc(T, @min(samples_count, max_initial_samples));
                            errdefer allocator.free(samples_list);

                            if (samples_count > 0) {
                                var sub_buf: [1024]u8 = undefined;
                                const data_reader = try it.dataReader(&sub_buf);

                                var block_buf: [4096]u8 = undefined;
                                const block_samples = block_buf.len / bytes_per_sample;

                                var samples_decoded: usize = 0;
                                while (samples_decoded < samples_count) {
                                    const samples_to_read = @min(block_samples, samples_count - samples_decoded);
                                    if (samples_decoded + samples_to_read > samples_list.len) {
                                        const grown = @min(samples_count, @max(samples_list.len * 2, samples_decoded + samples_to_read));
                                        samples_list = try allocator.realloc(samples_list, grown);
                                    }
                                    const bytes_to_read = samples_to_read * bytes_per_sample;
                                    const chunk_bytes = block_buf[0..bytes_to_read];
                                    data_reader.readSliceAll(chunk_bytes) catch |err| return switch (err) {
                                        error.EndOfStream => error.SizeMismatch,
                                        error.ReadFailed => error.ReadFailed,
                                    };
                                    for (0..samples_to_read) |i| {
                                        samples_list[samples_decoded + i] = decodeSample(bits, format_code, chunk_bytes, i);
                                    }
                                    samples_decoded += samples_to_read;
                                }
                            }

                            samples = samples_list;
                            data_read = true;
                        }
                    },
                    .begin_container, .end_container => {},
                }
            }

            if (!fmt_read or !data_read)
                return error.InvalidFormat;

            return Wave(T).init(.{
                .format_code = format_code,
                .sample_rate = sample_rate,
                .channels = channels,
                .bits = bits,
                .samples = samples,
            });
        }

        /// Checks that (bits, format_code) is a combination that `read` and `write` support:
        /// 8, 16 and 24 bits as PCM, 32 bits as PCM or IEEE float, and 64 bits as IEEE float.
        /// `decodeSample` and `encodeSample` rely on this check.
        fn checkSupported(bits: u16, format_code: FormatCode) error{ UnsupportedBits, UnsupportedFormatCode }!void {
            switch (bits) {
                8, 16, 24 => if (format_code != .pcm) return error.UnsupportedFormatCode,
                32 => if (format_code != .pcm and format_code != .ieee_float) return error.UnsupportedFormatCode,
                64 => if (format_code != .ieee_float) return error.UnsupportedFormatCode,
                else => return error.UnsupportedBits,
            }
        }

        /// Decodes the `i`-th sample of a data chunk into a normalized value of type T
        fn decodeSample(bits: u16, format_code: FormatCode, data: []const u8, i: usize) T {
            switch (bits) {
                8 => switch (format_code) {
                    .pcm => {
                        // 8-bit PCM is unsigned, with 128 as the zero level (silence)
                        const val: i16 = @as(i16, data[i]) - 128;
                        return @floatCast(@as(Wide, @floatFromInt(val)) / std.math.maxInt(i8));
                    },
                    else => unreachable, // rejected by checkSupported
                },
                16 => switch (format_code) {
                    .pcm => {
                        const bytes_number = 2; // A i16 wave data's sample takes 2
                        const val: i16 = std.mem.readInt(i16, data[i * bytes_number ..][0..bytes_number], .little);
                        return @floatCast(@as(Wide, @floatFromInt(val)) / std.math.maxInt(i16));
                    },
                    else => unreachable, // rejected by checkSupported
                },
                24 => switch (format_code) {
                    .pcm => {
                        const bytes_number = 3; // A i24 wave data's sample takes 3
                        const val: i24 = std.mem.readInt(i24, data[i * bytes_number ..][0..bytes_number], .little);
                        return @floatCast(@as(Wide, @floatFromInt(val)) / std.math.maxInt(i24));
                    },
                    else => unreachable, // rejected by checkSupported
                },
                32 => switch (format_code) {
                    .pcm => {
                        const bytes_number = 4; // A i32 wave data's sample takes 4
                        const val: i32 = std.mem.readInt(i32, data[i * bytes_number ..][0..bytes_number], .little);
                        return @floatCast(@as(Wide, @floatFromInt(val)) / std.math.maxInt(i32));
                    },
                    .ieee_float => {
                        const bytes_number = 4;
                        const val: f32 = @bitCast(std.mem.readInt(u32, data[i * bytes_number ..][0..bytes_number], .little));
                        return @as(T, val);
                    },
                    else => unreachable, // rejected by checkSupported
                },
                64 => switch (format_code) {
                    .ieee_float => {
                        const bytes_number = 8;
                        const val: f64 = @bitCast(std.mem.readInt(u64, data[i * bytes_number ..][0..bytes_number], .little));
                        return @floatCast(val);
                    },
                    else => unreachable, // rejected by checkSupported
                },
                else => unreachable,
            }
        }

        /// The format tag of a WAVE_FORMAT_EXTENSIBLE fmt chunk, whose real format is stored in a sub-format GUID
        const wave_format_extensible: u16 = 0xFFFE;

        /// The last 14 bytes of the sub-format GUIDs that wrap a plain format code (the first 2 bytes are the format code)
        const sub_format_guid_suffix = [_]u8{ 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71 };

        /// Reads the format code out of a WAVE_FORMAT_EXTENSIBLE fmt chunk.
        /// Only sub-formats that wrap a plain format code (such as PCM or IEEE float) are understood.
        fn extensibleFormatCode(data: []const u8) error{ InvalidFormat, UnsupportedFormatCode }!FormatCode {
            // 16 bytes of WAVEFORMATEX, cbSize (2), valid bits (2), channel mask (4) and the sub-format GUID (16)
            if (data.len < 40)
                return error.InvalidFormat;

            const cb_size = std.mem.readInt(u16, data[16..18], .little);
            if (cb_size < 22)
                return error.InvalidFormat;

            if (!std.mem.eql(u8, data[26..40], &sub_format_guid_suffix))
                return error.UnsupportedFormatCode;

            return @fromBackingInt(std.mem.readInt(u16, data[24..26], .little));
        }

        /// The largest positive code of PCM with `bits` bits (`maxInt(iN)`); 8-bit PCM is counted around its zero level
        fn pcmMaxCode(bits: u16) i32 {
            return switch (bits) {
                8 => std.math.maxInt(i8),
                16 => std.math.maxInt(i16),
                24 => std.math.maxInt(i24),
                32 => std.math.maxInt(i32),
                else => unreachable, // only PCM sizes are passed
            };
        }

        /// Rounds the finite sample `s` to the signed integer code of PCM with `bits` bits, in
        /// `-maxInt..maxInt`: the scaled value is clamped, then rounded with ties away from zero.
        /// 8-bit PCM is unsigned in the file, so its code here is centered on zero (add 128 to write it)
        fn pcmCode(bits: u16, s: T) i32 {
            const max: Wide = @floatFromInt(pcmMaxCode(bits));
            return @intFromFloat(@round(std.math.clamp(@as(Wide, s) * max, -max, max)));
        }

        /// Encodes one normalized sample of type T into `w` as the given (bits, format_code)
        fn encodeSample(bits: u16, format_code: FormatCode, s: T, w: *std.Io.Writer) !void {
            switch (bits) {
                8 => switch (format_code) {
                    .pcm => {
                        if (!std.math.isFinite(s)) return error.NonFiniteSample;
                        // 8-bit PCM is unsigned, with 128 as the zero level (silence)
                        const centered: i16 = @intCast(pcmCode(8, s));
                        const val: u8 = @intCast(centered + 128);
                        try w.writeInt(u8, val, .little);
                    },
                    else => unreachable, // rejected by checkSupported
                },
                16 => switch (format_code) {
                    .pcm => {
                        if (!std.math.isFinite(s)) return error.NonFiniteSample;
                        const val: i16 = @intCast(pcmCode(16, s));
                        try w.writeInt(i16, val, .little);
                    },
                    else => unreachable, // rejected by checkSupported
                },
                24 => switch (format_code) {
                    .pcm => {
                        if (!std.math.isFinite(s)) return error.NonFiniteSample;
                        const val: i24 = @intCast(pcmCode(24, s));
                        try w.writeInt(i24, val, .little);
                    },
                    else => unreachable, // rejected by checkSupported
                },
                32 => switch (format_code) {
                    .pcm => {
                        if (!std.math.isFinite(s)) return error.NonFiniteSample;
                        const val: i32 = pcmCode(32, s);
                        try w.writeInt(i32, val, .little);
                    },
                    .ieee_float => {
                        const val: f32 = @floatCast(s);
                        try w.writeInt(u32, @bitCast(val), .little);
                    },
                    else => unreachable, // rejected by checkSupported
                },
                64 => switch (format_code) {
                    .ieee_float => {
                        const val: f64 = @floatCast(s);
                        try w.writeInt(u64, @bitCast(val), .little);
                    },
                    else => unreachable, // rejected by checkSupported
                },
                else => unreachable, // rejected by checkSupported
            }
        }

        /// Encodes the 16-byte payload of the fmt chunk directly into a stack buffer without heap allocation.
        fn writeFmtBytes(self: Self, block_align: u16, bytes_per_sec: u32) [16]u8 {
            var buf: [16]u8 = undefined;
            std.mem.writeInt(u16, buf[0..2], @backingInt(self.format_code), .little);
            std.mem.writeInt(u16, buf[2..4], self.channels, .little);
            std.mem.writeInt(u32, buf[4..8], self.sample_rate, .little);
            std.mem.writeInt(u32, buf[8..12], bytes_per_sec, .little);
            std.mem.writeInt(u16, buf[12..14], block_align, .little);
            std.mem.writeInt(u16, buf[14..16], self.bits, .little);
            return buf;
        }

        /// Encodes the 4-byte payload of the fact chunk directly into a stack buffer without heap allocation.
        fn writeFactBytes(frame_count: u32) [4]u8 {
            var buf: [4]u8 = undefined;
            std.mem.writeInt(u32, buf[0..4], frame_count, .little);
            return buf;
        }

        /// Builds the payload of the PEAK chunk in a single allocation. The caller owns the returned slice.
        fn peakPayload(self: Self, allocator: std.mem.Allocator, timestamp: u32) ![]u8 {
            const peak_size = peakPayloadSize(self.channels);
            const buf = try allocator.alloc(u8, peak_size);
            errdefer allocator.free(buf);

            // Version (usually 1)
            std.mem.writeInt(u32, buf[0..4], 1, .little);
            // Timestamp: seconds since 1970-01-01 (Unix time), as given by `WriteOptions.peak_timestamp`
            std.mem.writeInt(u32, buf[4..8], timestamp, .little);

            // Calculate peak for each channel
            for (0..self.channels) |ch| {
                var max_val: f32 = 0;
                var max_pos: u32 = 0;

                if (self.format_code == .pcm) {
                    // The peak of what is written: the integer codes that go into the data chunk, so the
                    // value and the position agree with the file. `write` rejects a non-finite sample of
                    // PCM, and it stays out of the peak here
                    var max_code: u32 = 0;
                    var i: usize = ch;
                    while (i < self.samples.len) : (i += self.channels) {
                        if (!std.math.isFinite(self.samples[i])) continue;
                        const code: u32 = @abs(pcmCode(self.bits, self.samples[i]));
                        if (code > max_code) {
                            max_code = code;
                            max_pos = @intCast(i / self.channels);
                        }
                    }
                    max_val = @floatCast(@as(Wide, @floatFromInt(max_code)) / @as(Wide, @floatFromInt(pcmMaxCode(self.bits))));
                } else switch (self.bits) {
                    // The peak of what is written: each sample is compared in the width of the format,
                    // so the position names the first frame that holds the largest written sample. Only
                    // the chosen magnitude is narrowed to the f32 of the PEAK chunk
                    inline 32, 64 => |bits| {
                        const F = if (bits == 32) f32 else f64;
                        var max_mag: F = 0;
                        var i: usize = ch;
                        while (i < self.samples.len) : (i += self.channels) {
                            // NaN compares false and stays out of the peak
                            const mag = @abs(@as(F, @floatCast(self.samples[i])));
                            if (mag > max_mag) {
                                max_mag = mag;
                                max_pos = @intCast(i / self.channels);
                            }
                        }
                        max_val = @floatCast(max_mag);
                    },
                    else => unreachable, // rejected by checkSupported
                }

                const offset = 8 + ch * 8;
                // The peak is stored as a little-endian f32, whatever the byte order of the target
                std.mem.writeInt(u32, buf[offset..][0..4], @bitCast(max_val), .little);
                std.mem.writeInt(u32, buf[offset + 4 ..][0..4], max_pos, .little);
            }

            return buf;
        }

        /// Builds the payload of the data chunk. The caller owns the returned slice.
        fn dataPayload(self: Self, allocator: std.mem.Allocator, data_bytes: usize) ![]u8 {
            // The exact size is already known, so allocate it once and encode the samples into it
            // through a fixed writer, which neither grows nor shrinks (and copies) the buffer
            const payload = try allocator.alloc(u8, data_bytes);
            errdefer allocator.free(payload);
            var w = std.Io.Writer.fixed(payload);

            for (self.samples) |s|
                try encodeSample(self.bits, self.format_code, s, &w);

            std.debug.assert(w.end == payload.len);
            return payload;
        }

        /// Options for writing WAV files
        pub const WriteOptions = struct {
            /// Memory allocator for temporary buffers during writing
            allocator: std.mem.Allocator,
            /// Whether to include a 'fact' chunk in the output. `true` and `false` force it. With the
            /// default `null`, the chunk is written for the formats other than PCM (IEEE float) and
            /// left out for PCM. The 1991 specification requires it for compressed formats and not
            /// for PCM, and a later document requires it for all new formats, which includes IEEE
            /// float; libsndfile also writes it for IEEE float
            use_fact: ?bool = null,
            /// Include 'PEAK' chunk containing peak amplitude information
            use_peak: bool = false,
            /// Timestamp for the PEAK chunk: the time at which the peak data was made, in seconds
            /// since 1970-01-01 (Unix time). It is only used with `use_peak`. A reader may compare
            /// it with the modification date of the file and rescan the file if they differ, so
            /// pass the current time when you write a new file. The default `0` (the date
            /// 1970-01-01) never matches, so such a reader would rescan the file; the peak values
            /// themselves stay correct.
            ///
            /// This library defines a fixed value as acceptable when the output has to be
            /// reproducible. That is the maintainer's own decision, made for the build-time
            /// cache of haruki7049/lightmix, and it does not come from the specification, so do
            /// not take it as authoritative
            peak_timestamp: u32 = 0,
        };

        /// Writes a Wave structure to a WAV file format.
        ///
        /// This function converts the normalized samples of type T back to the format specified
        /// by the Wave structure's fields (format_code, bits, channels, sample_rate) and
        /// writes a complete RIFF/WAVE file with appropriate chunks (fmt, data, and
        /// optionally fact and PEAK chunks).
        ///
        /// PCM formats (8, 16, 24 and 32-bit) normalize a sample `s` in `-1.0..1.0` to the
        /// full integer range symmetrically: `+1.0` and `-1.0` both round-trip exactly, at
        /// the cost of the very bottom of the signed range (e.g. `i16`'s `minInt`) never
        /// being produced by `write` (8-bit PCM is unsigned, with 128 as the zero level). The
        /// scaled value is rounded to the nearest integer, with ties away from zero, so the
        /// error of a sample is at most half a step of the integer format. Samples outside
        /// `-1.0..1.0` are clamped, and the PEAK chunk of a PCM file describes the integer codes
        /// that are written (the clamped and rounded samples, at most `1.0`); IEEE float formats keep the real values.
        /// For PCM, `NaN` and infinite samples are rejected rather than silently clamped. IEEE float
        /// formats (32 and 64-bit) convert each sample to the width of the format: it is
        /// rounded to `f32` or `f64` (exact when `T` has that width), and a finite value
        /// beyond the range of that width becomes an infinity. `NaN` stays `NaN` and
        /// infinities round-trip as-is; a signaling `NaN` may be quieted (its quiet bit set)
        /// when `T` is wider than `f32`, so its bits are not promised to survive. The PEAK chunk stores its values as `f32`, so a peak beyond the
        /// `f32` range is an infinity there as well.
        ///
        /// For each channel the PEAK chunk holds the magnitude (the absolute value) of the
        /// largest sample, so the value is never negative, and the number of the first frame
        /// in which that magnitude occurs, among the samples as they are written: an IEEE float
        /// sample is compared in the width of the format (`f32` or `f64`). For PCM the magnitude is that of the code in the data
        /// chunk, divided by the largest code, so a sample of `0.5` in 8-bit PCM (the code 64)
        /// gives `64 / 127`, and of two samples that are written as the same code the first
        /// frame counts. The specification of the chunk calls the value "the
        /// signed peak value" and does not say whether the sign of the sample is kept. This
        /// library writes the magnitude, as libsndfile does, so that its files agree with those
        /// of that widely used implementation. The specification is at
        /// http://shoko.calarts.edu/~tre/PeakChunk.html (no longer online; a copy is kept at
        /// https://web.archive.org/web/20060501212456/http://shoko.calarts.edu:80/~tre/PeakChunk.html).
        /// If it turns out to require the sign, following it will be a change of behavior.
        ///
        /// The fmt chunk is always the plain 16-byte form, also for more than two channels and
        /// for 24- and 32-bit samples: `write` never writes a WAVE_FORMAT_EXTENSIBLE fmt chunk,
        /// so the channel mask and the valid bits per sample are not written. The block align
        /// (`channels` times the bytes of a sample) is stored in a `u16`, so a `Wave(T)` with
        /// more channels than that allows is rejected with `SizeOverflow`, even if `read`
        /// produced it.
        ///
        /// The payload of the data chunk is built in memory before it is written, so `write`
        /// allocates about as many bytes as the data chunk has, in addition to the samples that
        /// the caller holds.
        ///
        /// `write` only borrows `self.samples` and never mutates them. Callers holding
        /// `[]const T` can write without copying or casting.
        ///
        /// Parameters:
        ///   - self: The Wave(T) structure containing the audio data to write
        ///   - writer: Writer interface where the WAV file will be written
        ///   - options: WriteOptions specifying allocator and optional chunks
        ///
        /// Errors (see `WriteError`):
        ///   - OutOfMemory: Allocation failed
        ///   - InvalidFormat: A chunk identifier could not be built
        ///   - InvalidChannels: The number of channels is 0
        ///   - InvalidSampleRate: The sample rate is 0. The WAVE format does not name a lowest valid
        ///     rate, but a rate of 0 leaves the duration and the byte rate undefined, so `read`
        ///     rejects such a file too
        ///   - InvalidSampleCount: The number of samples is not a multiple of the number of channels
        ///   - SizeOverflow: A size (block align, byte rate, frame count, or the size of the RIFF chunk with
        ///     its data, fmt, fact and PEAK chunks) does not fit its RIFF field
        ///   - UnsupportedFormatCode: Audio format not supported for writing
        ///   - UnsupportedBits: Bit depth not supported for writing
        ///   - NonFiniteSample: A sample is NaN or infinite and the target format is PCM
        ///   - WriteFailed: The writer failed
        ///   - PayloadTooLarge: `riff.write` found a size that does not fit its 32-bit field. `write` checks
        ///     the sizes first, so it reports `SizeOverflow` for the sizes it knows
        ///   - NestingTooDeep, OddContainerSize, ReservedFourCC: `riff.write` rejected the chunks that `write`
        ///     built. They do not occur for the chunks `write` builds
        pub fn write(
            self: Self,
            writer: *std.Io.Writer,
            options: WriteOptions,
        ) WriteError!void {
            if (self.channels == 0)
                return error.InvalidChannels;

            // The documentation of WAVEFORMATEX defines the sample rate as the frequency at which each
            // channel is played or recorded and gives no lowest value, but a rate of 0 leaves the
            // duration and the byte rate undefined. `read` rejects a file with a zero sample rate, so
            // `write` must not produce one
            if (self.sample_rate == 0)
                return error.InvalidSampleRate;

            if (self.samples.len % self.channels != 0)
                return error.InvalidSampleCount;

            // Validate the format before writing anything, so that it is rejected even when there are no samples
            try checkSupported(self.bits, self.format_code);

            const bits_per_sample: u16 = self.bits;
            const bytes_per_sample: u16 = bits_per_sample / 8;

            // The sizes below are stored in 16- and 32-bit fields, so reject values that do not fit
            const block_align = std.math.mul(u16, self.channels, bytes_per_sample) catch return error.SizeOverflow;
            const bytes_per_sec = std.math.mul(u32, self.sample_rate, block_align) catch return error.SizeOverflow;
            const data_bytes = std.math.mul(usize, self.samples.len, bytes_per_sample) catch return error.SizeOverflow;
            const use_fact = options.use_fact orelse (self.format_code != .pcm);
            if (!fitsInRiffSize(data_bytes, riffOverheadBytes(self.channels, use_fact, options.use_peak)))
                return error.SizeOverflow;
            const frame_count = std.math.cast(u32, self.samples.len / self.channels) orelse return error.SizeOverflow;

            var chunks: [4]riff.Chunk = undefined;
            var chunk_count: usize = 0;

            const fmt_bytes = self.writeFmtBytes(block_align, bytes_per_sec);
            chunks[chunk_count] = .{ .chunk = .{
                .four_cc = try riff.FourCC.new("fmt "),
                .data = &fmt_bytes,
            } };
            chunk_count += 1;

            var fact_bytes: [4]u8 = undefined;
            if (use_fact) {
                fact_bytes = writeFactBytes(frame_count);
                chunks[chunk_count] = .{ .chunk = .{
                    .four_cc = try riff.FourCC.new("fact"),
                    .data = &fact_bytes,
                } };
                chunk_count += 1;
            }

            var peak_data: ?[]u8 = null;
            defer if (peak_data) |p| options.allocator.free(p);
            if (options.use_peak) {
                peak_data = try self.peakPayload(options.allocator, options.peak_timestamp);
                chunks[chunk_count] = .{ .chunk = .{
                    .four_cc = try riff.FourCC.new("PEAK"),
                    .data = peak_data.?,
                } };
                chunk_count += 1;
            }

            const data_payload = try self.dataPayload(options.allocator, data_bytes);
            defer options.allocator.free(data_payload);
            chunks[chunk_count] = .{ .chunk = .{
                .four_cc = try riff.FourCC.new("data"),
                .data = data_payload,
            } };
            chunk_count += 1;

            const wave_riff = riff.Chunk{ .riff = .{
                .four_cc = try riff.FourCC.new("WAVE"),
                .chunks = chunks[0..chunk_count],
            } };

            try riff.write(wave_riff, writer);
        }

        /// A WAV asset together with the values `read` must return and the options `write` must use to reproduce it
        const WavCase = struct {
            asset: []const u8,
            format_code: FormatCode,
            bits: u16,
            samples: []const T,
            use_fact: bool,
            use_peak: bool,
            peak_timestamp: u32 = 0,
        };

        const wav_cases = [_]WavCase{
            .{
                .asset = @embedFile("./assets/8bit_pcm.wav"),
                .format_code = .pcm,
                .bits = 8,
                .samples = &[_]T{
                    -0.007874015748031496062992125984251968503937007,
                    0.047244094488188976377952755905511811023622047,
                    0.094488188976377952755905511811023622047244094,
                    0.149606299212598425196850393700787401574803149,
                    0.196850393700787401574803149606299212598425196,
                    0.244094488188976377952755905511811023622047244,
                    0.291338582677165354330708661417322834645669291,
                    0.338582677165354330708661417322834645669291338,
                    0.385826771653543307086614173228346456692913385,
                    0.425196850393700787401574803149606299212598425,
                },
                .use_fact = false,
                .use_peak = false,
            },
            .{
                .asset = @embedFile("./assets/16bit_pcm.wav"),
                .format_code = .pcm,
                .bits = 16,
                .samples = &[_]T{
                    0.000030518509475997192297128208258308664,
                    0.05005035554063539536729026154362621,
                    0.10010071108127079073458052308725242,
                    0.14954069643238624225592822046571245,
                    0.19855342265083773308511612292855616,
                    0.24668111209448530533768730735190894,
                    0.2938322092349009674367503891109958,
                    0.3399456770531327249977111117893002,
                    0.3845942564165166173284096804712058,
                    0.42780846583452864162114322336497085,
                },
                .use_fact = false,
                .use_peak = false,
            },
            .{
                .asset = @embedFile("./assets/24bit_pcm.wav"),
                .format_code = .pcm,
                .bits = 24,
                .samples = &[_]T{
                    0,
                    0.050118690743290274535450283938680163,
                    0.1000403285074625620201303982890127,
                    0.1495694100343477766928406587649177,
                    0.19851007443786554787940357677979192,
                    0.24667170604130101696264946015470744,
                    0.2938635699586355636877493486105619,
                    0.3399014878155574578711340273778471,
                    0.38460354621452644044476037559036917,
                    0.4277952227348354738754598945927494,
                },
                .use_fact = false,
                .use_peak = false,
            },
            .{
                .asset = @embedFile("./assets/32bit_pcm.wav"),
                .format_code = .pcm,
                .bits = 32,
                .samples = &[_]T{
                    0,
                    0.050118658714982987714457785577726453,
                    0.10004042093643938234841422287207759,
                    0.14956915385535413113206351694281378,
                    0.1985102743834770630968162152435706,
                    0.2466715277389956301725449181033973,
                    0.29386368407582104395880412494708046,
                    0.33990132824513191741198856263048415,
                    0.38460361975459550495939119949908516,
                    0.427794963320621737893960316616092,
                },
                .use_fact = false,
                .use_peak = false,
            },
            .{
                .asset = @embedFile("./assets/32bit_ieee_float.wav"),
                .format_code = .ieee_float,
                .bits = 32,
                .samples = &[_]T{
                    0,
                    0.0501186586916446685791015625,
                    0.10004042088985443115234375,
                    0.14956915378570556640625,
                    0.19851027429103851318359375,
                    0.2466715276241302490234375,
                    0.2938636839389801025390625,
                    0.33990132808685302734375,
                    0.38460361957550048828125,
                    0.4277949631214141845703125,
                },
                .use_fact = true,
                .use_peak = true,
                .peak_timestamp = 0x695DE0F8,
            },
            .{
                .asset = @embedFile("./assets/64bit_ieee_float.wav"),
                .format_code = .ieee_float,
                .bits = 64,
                .samples = &[_]T{
                    0,
                    0.0501186586916446685791015625,
                    0.10004042088985443115234375,
                    0.14956915378570556640625,
                    0.19851027429103851318359375,
                    0.2466715276241302490234375,
                    0.2938636839389801025390625,
                    0.33990132808685302734375,
                    0.38460361957550048828125,
                    0.4277949631214141845703125,
                },
                .use_fact = true,
                .use_peak = true,
                .peak_timestamp = 0x695DE11A,
            },
        };

        test "read every asset" {
            const allocator = std.testing.allocator;

            for (wav_cases) |c| {
                var reader = std.Io.Reader.fixed(c.asset);
                const result: Wave(T) = try Wave(T).read(allocator, &reader);
                defer result.deinit(allocator);

                try std.testing.expectEqual(c.format_code, result.format_code);
                try std.testing.expectEqual(44100, result.sample_rate);
                try std.testing.expectEqual(1, result.channels);
                try std.testing.expectEqual(c.bits, result.bits);
                try std.testing.expectEqualSlices(T, c.samples, result.samples);
            }
        }

        test "write every asset" {
            const allocator = std.testing.allocator;

            for (wav_cases) |c| {
                const result: Wave(T) = Wave(T).init(.{
                    .format_code = c.format_code,
                    .sample_rate = 44100,
                    .channels = 1,
                    .bits = c.bits,
                    .samples = c.samples,
                });

                var w = std.Io.Writer.Allocating.init(allocator);
                defer w.deinit();
                try result.write(&w.writer, .{
                    .allocator = allocator,
                    .use_fact = c.use_fact,
                    .use_peak = c.use_peak,
                    .peak_timestamp = c.peak_timestamp,
                });

                try std.testing.expectEqualSlices(u8, c.asset, w.writer.buffered());
            }
        }

        test "the PEAK payload stores every field in little-endian order" {
            const allocator = std.testing.allocator;

            // Channel 0 holds 0.25 and -0.5 (peak at frame 1: -0.5 is written as the code 16384, which is 16384 / 32767), channel 1 holds -1.0 and 0.5 (peak 1.0 at frame 0)
            const samples = [_]T{ 0.25, -1.0, -0.5, 0.5 };
            const wave = Wave(T).init(.{
                .format_code = .pcm,
                .sample_rate = 44100,
                .channels = 2,
                .bits = 16,
                .samples = &samples,
            });

            const payload = try wave.peakPayload(allocator, 0x01020304);
            defer allocator.free(payload);

            try std.testing.expectEqualSlices(u8, &[_]u8{
                1, 0, 0, 0, // version
                4, 3, 2, 1, // timestamp 0x01020304
                0x00, 0x01, 0x00, 0x3F, 1, 0, 0, 0, // channel 0: 16384 / 32767 as f32 (0x3F000100), frame 1
                0x00, 0x00, 0x80, 0x3F, 0, 0, 0, 0, // channel 1: 1.0f32 (0x3F800000), frame 0
            }, payload);
        }

        test "the PEAK chunk holds the magnitude and the first frame of the largest sample" {
            const allocator = std.testing.allocator;

            // The largest magnitude, 0.5, occurs in frames 0 (negative), 2 and 3; the first one counts
            const samples = [_]T{ -0.5, 0.25, 0.5, -0.5 };
            const wave = Wave(T).init(.{
                .format_code = .ieee_float,
                .sample_rate = 44100,
                .channels = 1,
                .bits = 32,
                .samples = &samples,
            });

            const payload = try wave.peakPayload(allocator, 0);
            defer allocator.free(payload);

            try std.testing.expectEqual(@as(f32, 0.5), @as(f32, @bitCast(std.mem.readInt(u32, payload[8..12], .little))));
            try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, payload[12..16], .little));
        }

        test "the PEAK chunk of PCM describes the clamped samples that are written" {
            const allocator = std.testing.allocator;

            // Channel 0 holds 0.5 and 2.0 (written as 0.5 and 1.0), channel 1 holds -3.0 and 0.25
            // (written as -1.0 and 0.25)
            const samples = [_]T{ 0.5, -3.0, 2.0, 0.25 };

            const Case = struct { format_code: FormatCode, bits: u16, peak0: f32, pos0: u32, peak1: f32, pos1: u32 };
            const cases = [_]Case{
                // PCM data is clamped to +-1.0, so the peak cannot be larger
                .{ .format_code = .pcm, .bits = 8, .peak0 = 1.0, .pos0 = 1, .peak1 = 1.0, .pos1 = 0 },
                .{ .format_code = .pcm, .bits = 16, .peak0 = 1.0, .pos0 = 1, .peak1 = 1.0, .pos1 = 0 },
                .{ .format_code = .pcm, .bits = 32, .peak0 = 1.0, .pos0 = 1, .peak1 = 1.0, .pos1 = 0 },
                // IEEE float data is stored as it is, so the peak is the real value
                .{ .format_code = .ieee_float, .bits = 32, .peak0 = 2.0, .pos0 = 1, .peak1 = 3.0, .pos1 = 0 },
                .{ .format_code = .ieee_float, .bits = 64, .peak0 = 2.0, .pos0 = 1, .peak1 = 3.0, .pos1 = 0 },
            };

            for (cases) |c| {
                const wave = Wave(T).init(.{
                    .format_code = c.format_code,
                    .sample_rate = 44100,
                    .channels = 2,
                    .bits = c.bits,
                    .samples = &samples,
                });

                const payload = try wave.peakPayload(allocator, 0);
                defer allocator.free(payload);

                // Version and timestamp (8 bytes), then a value and a position for each channel
                try std.testing.expectEqual(c.peak0, @as(f32, @bitCast(std.mem.readInt(u32, payload[8..12], .little))));
                try std.testing.expectEqual(c.pos0, std.mem.readInt(u32, payload[12..16], .little));
                try std.testing.expectEqual(c.peak1, @as(f32, @bitCast(std.mem.readInt(u32, payload[16..20], .little))));
                try std.testing.expectEqual(c.pos1, std.mem.readInt(u32, payload[20..24], .little));
            }
        }

        test "write and read multichannel samples" {
            const allocator = std.testing.allocator;

            var samples = [_]T{ 0, 0.5, 0.25, -0.5 };
            const wave = Wave(T).init(.{
                .format_code = .pcm,
                .sample_rate = 44100,
                .channels = 2,
                .bits = 16,
                .samples = &samples,
            });

            var w = std.Io.Writer.Allocating.init(allocator);
            defer w.deinit();
            try wave.write(&w.writer, .{
                .allocator = allocator,
                .use_fact = true,
                .use_peak = true,
            });

            // RIFF header (12) + fmt (24) + fact (12) + PEAK (8 + 8 + 8 * 2 channels) + data (8 + 8)
            try std.testing.expectEqual(96, w.writer.buffered().len);

            var reader = std.Io.Reader.fixed(w.writer.buffered());
            const result = try Wave(T).read(allocator, &reader);
            defer result.deinit(allocator);

            try std.testing.expectEqual(2, result.channels);
            try std.testing.expectEqual(samples.len, result.samples.len);
            for (samples, result.samples) |expected, actual| {
                try std.testing.expectApproxEqAbs(expected, actual, 1.0 / 32767.0);
            }
        }

        test "write and read multichannel samples at every PCM bit depth" {
            const allocator = std.testing.allocator;

            const Case = struct { bits: u16, tolerance: T };
            const cases = [_]Case{
                .{ .bits = 8, .tolerance = 1.0 / 127.0 },
                .{ .bits = 16, .tolerance = 1.0 / 32767.0 },
                .{ .bits = 24, .tolerance = 1.0 / 8388607.0 },
                .{ .bits = 32, .tolerance = 1.0 / 2147483647.0 },
            };

            // 3 channels and 3 frames: the data chunk is of odd size for 8 and 24 bits, so it is padded
            const samples = [_]T{ 0, 0.5, -0.5, 0.25, -0.25, 1, -1, 0.125, -0.125 };

            for (cases) |c| {
                const wave = Wave(T).init(.{
                    .format_code = .pcm,
                    .sample_rate = 44100,
                    .channels = 3,
                    .bits = c.bits,
                    .samples = &samples,
                });

                var w = std.Io.Writer.Allocating.init(allocator);
                defer w.deinit();
                try wave.write(&w.writer, .{ .allocator = allocator });

                var reader = std.Io.Reader.fixed(w.writer.buffered());
                const result = try Wave(T).read(allocator, &reader);
                defer result.deinit(allocator);

                try std.testing.expectEqual(3, result.channels);
                try std.testing.expectEqual(c.bits, result.bits);
                try std.testing.expectEqual(samples.len, result.samples.len);
                for (samples, result.samples) |expected, actual| {
                    try std.testing.expectApproxEqAbs(expected, actual, c.tolerance);
                }
            }
        }

        test "write and read empty samples" {
            const allocator = std.testing.allocator;

            var samples = [_]T{};
            const wave = Wave(T).init(.{
                .format_code = .pcm,
                .sample_rate = 44100,
                .channels = 1,
                .bits = 16,
                .samples = &samples,
            });

            var w = std.Io.Writer.Allocating.init(allocator);
            defer w.deinit();
            try wave.write(&w.writer, .{ .allocator = allocator });

            var reader = std.Io.Reader.fixed(w.writer.buffered());
            const result = try Wave(T).read(allocator, &reader);
            defer result.deinit(allocator);

            try std.testing.expectEqual(0, result.samples.len);
        }

        test "write reports a writer that fails as WriteFailed" {
            const allocator = std.testing.allocator;

            var samples = [_]T{ 0.0, 0.5, -0.5, 0.25 };
            const wave = Wave(T).init(.{
                .format_code = .pcm,
                .sample_rate = 44100,
                .channels = 1,
                .bits = 16,
                .samples = &samples,
            });

            // The file needs 44 + 8 bytes; a writer with room for 10 fails while riff_zig writes
            var buffer: [10]u8 = undefined;
            var w = std.Io.Writer.fixed(&buffer);
            try std.testing.expectError(error.WriteFailed, wave.write(&w, .{ .allocator = allocator }));
        }

        test "write fails with a zero sample rate" {
            const allocator = std.testing.allocator;

            // With and without samples, and with the optional chunks: the check comes before anything is written
            var samples = [_]T{ 0.5, -0.5 };
            const sample_sets = [_][]const T{ &samples, &[_]T{} };
            for (sample_sets) |set| {
                const wave = Wave(T).init(.{
                    .format_code = .pcm,
                    .sample_rate = 0,
                    .channels = 1,
                    .bits = 16,
                    .samples = set,
                });

                var w = std.Io.Writer.Allocating.init(allocator);
                defer w.deinit();
                try std.testing.expectError(error.InvalidSampleRate, wave.write(&w.writer, .{
                    .allocator = allocator,
                    .use_fact = true,
                    .use_peak = true,
                }));
                try std.testing.expectEqual(0, w.writer.buffered().len);
            }
        }

        test "write fails with zero channels" {
            const allocator = std.testing.allocator;

            var samples = [_]T{};
            const wave = Wave(T).init(.{
                .format_code = .pcm,
                .sample_rate = 44100,
                .channels = 0,
                .bits = 16,
                .samples = &samples,
            });

            var w = std.Io.Writer.Allocating.init(allocator);
            defer w.deinit();
            try std.testing.expectError(error.InvalidChannels, wave.write(&w.writer, .{
                .allocator = allocator,
                .use_fact = true,
                .use_peak = true,
            }));
        }

        test "write fails when block_align or bytes_per_sec does not fit" {
            const allocator = std.testing.allocator;

            const Case = struct { sample_rate: u32, channels: u16, bits: u16, format_code: FormatCode };
            const cases = [_]Case{
                // block_align (u16) overflows
                .{ .sample_rate = 44100, .channels = 40000, .bits = 64, .format_code = .ieee_float },
                // bytes_per_sec (u32) overflows
                .{ .sample_rate = 2_000_000_000, .channels = 1, .bits = 32, .format_code = .pcm },
            };

            for (cases) |c| {
                // The sample count must be a multiple of the channels so that InvalidSampleCount
                // does not shadow the SizeOverflow this test checks for
                const samples = try allocator.alloc(T, c.channels);
                defer allocator.free(samples);
                @memset(samples, 0.1);

                const wave = Wave(T).init(.{
                    .format_code = c.format_code,
                    .sample_rate = c.sample_rate,
                    .channels = c.channels,
                    .bits = c.bits,
                    .samples = samples,
                });

                var w = std.Io.Writer.Allocating.init(allocator);
                defer w.deinit();
                try std.testing.expectError(error.SizeOverflow, wave.write(&w.writer, .{ .allocator = allocator }));
            }
        }

        test "the RIFF size field is the overhead plus the padded data chunk" {
            const allocator = std.testing.allocator;

            const Case = struct { channels: u16, bits: u16, frames: usize, use_fact: bool, use_peak: bool };
            const cases = [_]Case{
                .{ .channels = 1, .bits = 16, .frames = 3, .use_fact = false, .use_peak = false },
                .{ .channels = 1, .bits = 16, .frames = 3, .use_fact = true, .use_peak = false },
                .{ .channels = 2, .bits = 24, .frames = 5, .use_fact = false, .use_peak = true },
                // An odd data chunk is padded to an even length
                .{ .channels = 1, .bits = 8, .frames = 5, .use_fact = true, .use_peak = true },
                .{ .channels = 7, .bits = 32, .frames = 2, .use_fact = true, .use_peak = true },
            };

            for (cases) |c| {
                const samples = try allocator.alloc(T, c.frames * c.channels);
                defer allocator.free(samples);
                @memset(samples, 0.25);

                const wave = Wave(T).init(.{
                    .format_code = .pcm,
                    .sample_rate = 44100,
                    .channels = c.channels,
                    .bits = c.bits,
                    .samples = samples,
                });

                var w = std.Io.Writer.Allocating.init(allocator);
                defer w.deinit();
                try wave.write(&w.writer, .{ .allocator = allocator, .use_fact = c.use_fact, .use_peak = c.use_peak });

                const data_bytes = samples.len * (c.bits / 8);
                const expected = riffOverheadBytes(c.channels, c.use_fact, c.use_peak) + data_bytes + (data_bytes & 1);
                const written = w.writer.buffered();
                try std.testing.expectEqual(expected, @as(usize, std.mem.readInt(u32, written[4..8], .little)));
                // The RIFF size does not count the 8 bytes of the RIFF header
                try std.testing.expectEqual(written.len - 8, expected);
            }
        }

        test "a data chunk fits in the RIFF size field only together with the other chunks" {
            const limit = std.math.maxInt(u32);

            // With `overhead` bytes of other chunks, an even data chunk may be `limit - overhead` bytes long
            try std.testing.expect(fitsInRiffSize(limit - 101, 100));
            try std.testing.expect(!fitsInRiffSize(limit - 99, 100));
            // An odd data chunk takes one more byte for its padding
            try std.testing.expect(fitsInRiffSize(limit - 102, 100));
            try std.testing.expect(!fitsInRiffSize(limit - 100, 100));
            // Sizes near the largest usize cannot overflow the check itself
            try std.testing.expect(!fitsInRiffSize(std.math.maxInt(usize), 100));
        }

        test "write rejects a data chunk that leaves no room for a large PEAK chunk" {
            // A data chunk of 4294960000 bytes fits the RIFF size on its own, but not together with the
            // PEAK chunk of 1000 channels (8016 bytes). The samples are never read, so the slice only needs a length
            const channels = 1000;
            const frames = 2_147_480;
            const samples_ptr: [*]const T = @ptrFromInt(@alignOf(T));
            const samples = samples_ptr[0 .. channels * frames];

            const wave = Wave(T).init(.{
                .format_code = .pcm,
                .sample_rate = 44100,
                .channels = channels,
                .bits = 16,
                .samples = samples,
            });

            // The size check must fail before anything is allocated
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
            var buffer: [64]u8 = undefined;
            var w = std.Io.Writer.fixed(&buffer);
            try std.testing.expectError(error.SizeOverflow, wave.write(&w, .{ .allocator = failing.allocator(), .use_peak = true }));
        }

        test "write accepts values close to the limits" {
            const allocator = std.testing.allocator;

            var samples = [_]T{0.1};
            const wave = Wave(T).init(.{
                .format_code = .pcm,
                .sample_rate = 1_000_000_000,
                .channels = 1,
                .bits = 32,
                .samples = &samples,
            });

            var w = std.Io.Writer.Allocating.init(allocator);
            defer w.deinit();
            try wave.write(&w.writer, .{ .allocator = allocator, .use_fact = true });
        }

        test "write fails when the sample count is not a multiple of the channels" {
            const allocator = std.testing.allocator;

            var samples = [_]T{ 0.1, 0.2, 0.3 };
            const wave = Wave(T).init(.{
                .format_code = .pcm,
                .sample_rate = 44100,
                .channels = 2,
                .bits = 16,
                .samples = &samples,
            });

            var w = std.Io.Writer.Allocating.init(allocator);
            defer w.deinit();
            try std.testing.expectError(error.InvalidSampleCount, wave.write(&w.writer, .{
                .allocator = allocator,
                .use_fact = true,
            }));
            try std.testing.expectEqual(0, w.writer.buffered().len);
        }

        test "write fails with unsupported bits or format code even without samples" {
            const allocator = std.testing.allocator;

            const cases = [_]struct { FormatCode, u16, anyerror }{
                .{ .pcm, 12, error.UnsupportedBits },
                .{ .pcm, 64, error.UnsupportedFormatCode },
                .{ .ieee_float, 16, error.UnsupportedFormatCode },
                .{ @fromBackingInt(2), 16, error.UnsupportedFormatCode },
            };

            for (cases) |case| {
                var samples = [_]T{};
                const wave = Wave(T).init(.{
                    .format_code = case[0],
                    .sample_rate = 44100,
                    .channels = 1,
                    .bits = case[1],
                    .samples = &samples,
                });

                var w = std.Io.Writer.Allocating.init(allocator);
                defer w.deinit();
                try std.testing.expectError(case[2], wave.write(&w.writer, .{ .allocator = allocator }));
            }
        }

        fn testWriteOnce(allocator: std.mem.Allocator) !void {
            var samples = [_]T{ 0, 0.25, 0.5, 0.75 };
            const wave = Wave(T).init(.{
                .format_code = .pcm,
                .sample_rate = 44100,
                .channels = 2,
                .bits = 16,
                .samples = &samples,
            });

            var w = std.Io.Writer.Allocating.init(allocator);
            defer w.deinit();
            // std.Io.Writer.Allocating reports an allocation failure as WriteFailed
            wave.write(&w.writer, .{
                .allocator = allocator,
                .use_fact = true,
                .use_peak = true,
            }) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
        }

        test "write does not leak when an allocation fails" {
            try std.testing.checkAllAllocationFailures(std.testing.allocator, testWriteOnce, .{});
        }

        fn testReadOnce(allocator: std.mem.Allocator, bytes: []const u8) !void {
            var reader = std.Io.Reader.fixed(bytes);
            const result = try Wave(T).read(allocator, &reader);
            result.deinit(allocator);
        }

        /// A mono 16-bit file with `count` samples, in a buffer that the caller frees
        fn testReadFile(allocator: std.mem.Allocator, count: usize) ![]u8 {
            const samples = try allocator.alloc(T, count);
            defer allocator.free(samples);
            @memset(samples, 0.25);

            const wave = Wave(T).init(.{
                .format_code = .pcm,
                .sample_rate = 44100,
                .channels = 1,
                .bits = 16,
                .samples = samples,
            });
            var w = std.Io.Writer.Allocating.init(allocator);
            errdefer w.deinit();
            try wave.write(&w.writer, .{ .allocator = allocator });
            return w.toOwnedSlice();
        }

        test "read does not leak when an allocation fails" {
            const allocator = std.testing.allocator;

            // `checkAllAllocationFailures` makes each `alloc` of `read` fail in turn. A growth that
            // `remap` can do in place is not an `alloc`, so the growth has its own test below
            const bytes = try testReadFile(allocator, 100);
            defer allocator.free(bytes);
            try std.testing.checkAllAllocationFailures(allocator, testReadOnce, .{bytes});
        }

        test "read frees its buffer when it cannot grow it" {
            const allocator = std.testing.allocator;

            // More than twice `max_initial_samples`, so that the buffer has to grow twice
            const bytes = try testReadFile(allocator, max_initial_samples * 2 + 100);
            defer allocator.free(bytes);

            // Fail every in-place growth (`remap`), and then the second or the third `alloc`: the
            // first or the second growth, which falls back to an `alloc`. The testing allocator
            // reports a leak at the end of the test if `read` does not free the buffer it holds
            for ([_]usize{ 1, 2 }) |fail_index| {
                var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index, .resize_fail_index = 0 });
                var reader = std.Io.Reader.fixed(bytes);
                try std.testing.expectError(error.OutOfMemory, Wave(T).read(failing.allocator(), &reader));
            }
        }

        test "write encodes 8bit pcm as unsigned with 128 as silence" {
            const allocator = std.testing.allocator;

            var samples = [_]T{ -1, -0.5, 0, 0.5, 1 };
            const wave = Wave(T).init(.{
                .format_code = .pcm,
                .sample_rate = 44100,
                .channels = 1,
                .bits = 8,
                .samples = &samples,
            });

            var w = std.Io.Writer.Allocating.init(allocator);
            defer w.deinit();
            try wave.write(&w.writer, .{ .allocator = allocator });

            // RIFF header (12) + fmt chunk (24) + data chunk header (8); the data chunk is then padded to an even length
            const data_offset = 44;
            // -0.5 and 0.5 scale to -63.5 and 63.5, which round away from zero to -64 and 64
            try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 64, 128, 192, 255 }, w.writer.buffered()[data_offset .. data_offset + samples.len]);
        }

        test "write rounds PCM samples to the nearest integer" {
            const allocator = std.testing.allocator;

            const Case = struct { bits: u16, max: Wide };
            const cases = [_]Case{
                .{ .bits = 8, .max = 127 },
                .{ .bits = 16, .max = 32767 },
                .{ .bits = 24, .max = 8388607 },
                .{ .bits = 32, .max = 2147483647 },
            };

            // Scaled values that lie below and above the middle of two integers, on both sides of zero,
            // and the integers they must be rounded to (truncation would give 100, 100, -100, -100)
            const scaled = [_]T{ 100.4, 100.6, -100.4, -100.6 };
            const expected = [_]i32{ 100, 101, -100, -101 };

            for (cases) |c| {
                var samples: [scaled.len]T = undefined;
                for (&samples, scaled) |*s, v| s.* = @floatCast(@as(Wide, v) / c.max);

                const wave = Wave(T).init(.{
                    .format_code = .pcm,
                    .sample_rate = 44100,
                    .channels = 1,
                    .bits = c.bits,
                    .samples = &samples,
                });

                var w = std.Io.Writer.Allocating.init(allocator);
                defer w.deinit();
                try wave.write(&w.writer, .{ .allocator = allocator });

                // RIFF header (12) + fmt chunk (24) + data chunk header (8)
                const data = w.writer.buffered()[44..];
                for (expected, 0..) |code, i| {
                    const written: i32 = switch (c.bits) {
                        8 => @as(i32, data[i]) - 128,
                        16 => std.mem.readInt(i16, data[i * 2 ..][0..2], .little),
                        24 => std.mem.readInt(i24, data[i * 3 ..][0..3], .little),
                        32 => std.mem.readInt(i32, data[i * 4 ..][0..4], .little),
                        else => unreachable,
                    };
                    try std.testing.expectEqual(code, written);
                }
            }
        }

        test "write then read round-trips every supported format" {
            const allocator = std.testing.allocator;

            const cases = [_]struct { format_code: FormatCode, bits: u16, tolerance: T }{
                .{ .format_code = .pcm, .bits = 8, .tolerance = 1.0 / 127.0 },
                .{ .format_code = .pcm, .bits = 16, .tolerance = 1.0 / 32767.0 },
                .{ .format_code = .pcm, .bits = 24, .tolerance = 1.0 / 8388607.0 },
                .{ .format_code = .pcm, .bits = 32, .tolerance = 1.0 / 2147483647.0 },
                .{ .format_code = .ieee_float, .bits = 32, .tolerance = 0 },
                .{ .format_code = .ieee_float, .bits = 64, .tolerance = 0 },
            };

            var samples = [_]T{ -1, -0.5, 0, 0.25, 0.5, 0.75, 1 };

            for (cases) |case| {
                const wave = Wave(T).init(.{
                    .format_code = case.format_code,
                    .sample_rate = 44100,
                    .channels = 1,
                    .bits = case.bits,
                    .samples = &samples,
                });

                var w = std.Io.Writer.Allocating.init(allocator);
                defer w.deinit();
                try wave.write(&w.writer, .{ .allocator = allocator });

                var reader = std.Io.Reader.fixed(w.writer.buffered());
                const result = try Wave(T).read(allocator, &reader);
                defer result.deinit(allocator);

                try std.testing.expectEqual(case.format_code, result.format_code);
                try std.testing.expectEqual(case.bits, result.bits);
                try std.testing.expectEqual(@as(u32, 44100), result.sample_rate);
                try std.testing.expectEqual(@as(u16, 1), result.channels);
                try std.testing.expectEqual(samples.len, result.samples.len);
                for (samples, result.samples) |expected, actual| {
                    try std.testing.expectApproxEqAbs(expected, actual, case.tolerance);
                }
            }
        }

        test "read decodes the lowest PCM code below -1.0 and write gives the next higher code" {
            const allocator = std.testing.allocator;

            const Case = struct { bits: u16, lowest: []const u8, written: []const u8 };
            const cases = [_]Case{
                .{ .bits = 8, .lowest = &.{0x00}, .written = &.{0x01} },
                .{ .bits = 16, .lowest = &.{ 0x00, 0x80 }, .written = &.{ 0x01, 0x80 } },
                .{ .bits = 24, .lowest = &.{ 0x00, 0x00, 0x80 }, .written = &.{ 0x01, 0x00, 0x80 } },
                .{ .bits = 32, .lowest = &.{ 0x00, 0x00, 0x00, 0x80 }, .written = &.{ 0x01, 0x00, 0x00, 0x80 } },
            };

            for (cases) |c| {
                // PCM, mono, 44100Hz
                const bytes_per_sample: u32 = c.bits / 8;
                var fmt_payload = [_]u8{ 1, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
                std.mem.writeInt(u32, fmt_payload[4..8], 44100, .little);
                std.mem.writeInt(u32, fmt_payload[8..12], 44100 * bytes_per_sample, .little);
                std.mem.writeInt(u16, fmt_payload[12..14], @intCast(bytes_per_sample), .little);
                std.mem.writeInt(u16, fmt_payload[14..16], c.bits, .little);

                const chunks = [_]riff.Chunk{
                    try testChunk("fmt ", &fmt_payload),
                    try testChunk("data", c.lowest),
                };
                const bytes = try testBuildWave(allocator, &chunks);
                defer allocator.free(bytes);

                var reader = std.Io.Reader.fixed(bytes);
                const result = try Wave(T).read(allocator, &reader);
                defer result.deinit(allocator);

                // Below -1.0, but only by one step of the format. f32 has a 24-bit mantissa,
                // so the step of 32-bit PCM is lost and the value rounds to -1.0
                try std.testing.expectEqual(1, result.samples.len);
                if (@typeInfo(T).float.bits < 64 and c.bits == 32) {
                    try std.testing.expectEqual(-1.0, result.samples[0]);
                } else {
                    try std.testing.expect(result.samples[0] < -1.0);
                }
                try std.testing.expect(result.samples[0] > -1.01);

                var w = std.Io.Writer.Allocating.init(allocator);
                defer w.deinit();
                try result.write(&w.writer, .{ .allocator = allocator });

                // RIFF header (12) + fmt chunk (24) + data chunk header (8)
                const data_offset = 44;
                try std.testing.expectEqualSlices(u8, c.written, w.writer.buffered()[data_offset .. data_offset + c.written.len]);
            }
        }

        test "write rejects NaN and infinite samples for PCM formats" {
            const allocator = std.testing.allocator;

            const bits_cases = [_]u16{ 8, 16, 24, 32 };
            const value_cases = [_]T{ std.math.nan(T), std.math.inf(T), -std.math.inf(T) };

            for (bits_cases) |bits| {
                for (value_cases) |v| {
                    var samples = [_]T{v};
                    const wave = Wave(T).init(.{
                        .format_code = .pcm,
                        .sample_rate = 44100,
                        .channels = 1,
                        .bits = bits,
                        .samples = &samples,
                    });

                    var w = std.Io.Writer.Allocating.init(allocator);
                    defer w.deinit();
                    try std.testing.expectError(error.NonFiniteSample, wave.write(&w.writer, .{ .allocator = allocator }));
                }
            }
        }

        test "write converts IEEE float samples to the width of the format" {
            const allocator = std.testing.allocator;

            // 32-bit float: rounded to f32, and a finite value beyond the f32 range becomes an infinity
            {
                const samples = [_]T{ 0.1, 1e300, -1e300, 0.5 };
                const wave = Wave(T).init(.{
                    .format_code = .ieee_float,
                    .sample_rate = 44100,
                    .channels = 1,
                    .bits = 32,
                    .samples = &samples,
                });

                var w = std.Io.Writer.Allocating.init(allocator);
                defer w.deinit();
                try wave.write(&w.writer, .{ .allocator = allocator, .use_fact = false });

                // RIFF header (12) + fmt chunk (24) + data chunk header (8)
                const data = w.writer.buffered()[44..];
                const expected = [_]f32{ 0.1, std.math.inf(f32), -std.math.inf(f32), 0.5 };
                for (expected, 0..) |e, i| {
                    const written: f32 = @bitCast(std.mem.readInt(u32, data[i * 4 ..][0..4], .little));
                    try std.testing.expectEqual(e, written);
                }
            }

            // 64-bit float from a type wider than f64: a finite value beyond the f64 range becomes an infinity
            if (@typeInfo(T).float.bits > 64) {
                const samples = [_]T{ 1e400, -1e400, 0.5 };
                const wave = Wave(T).init(.{
                    .format_code = .ieee_float,
                    .sample_rate = 44100,
                    .channels = 1,
                    .bits = 64,
                    .samples = &samples,
                });

                var w = std.Io.Writer.Allocating.init(allocator);
                defer w.deinit();
                try wave.write(&w.writer, .{ .allocator = allocator, .use_fact = false });

                const data = w.writer.buffered()[44..];
                const expected = [_]f64{ std.math.inf(f64), -std.math.inf(f64), 0.5 };
                for (expected, 0..) |e, i| {
                    const written: f64 = @bitCast(std.mem.readInt(u64, data[i * 8 ..][0..8], .little));
                    try std.testing.expectEqual(e, written);
                }
            }
        }

        test "write preserves NaN and infinite samples for IEEE float formats" {
            const allocator = std.testing.allocator;

            var samples = [_]T{ std.math.nan(T), std.math.inf(T), -std.math.inf(T) };
            const wave = Wave(T).init(.{
                .format_code = .ieee_float,
                .sample_rate = 44100,
                .channels = 1,
                .bits = 64,
                .samples = &samples,
            });

            var w = std.Io.Writer.Allocating.init(allocator);
            defer w.deinit();
            try wave.write(&w.writer, .{ .allocator = allocator });

            var reader = std.Io.Reader.fixed(w.writer.buffered());
            const result = try Wave(T).read(allocator, &reader);
            defer result.deinit(allocator);

            try std.testing.expect(std.math.isNan(result.samples[0]));
            try std.testing.expectEqual(std.math.inf(T), result.samples[1]);
            try std.testing.expectEqual(-std.math.inf(T), result.samples[2]);
        }

        fn testChunk(id: []const u8, data: []const u8) !riff.Chunk {
            return .{ .chunk = .{ .four_cc = try riff.FourCC.new(id), .data = data } };
        }

        fn testBuildWave(allocator: std.mem.Allocator, chunks: []const riff.Chunk) ![]u8 {
            const root = riff.Chunk{ .riff = .{ .four_cc = try riff.FourCC.new("WAVE"), .chunks = chunks } };
            var w = std.Io.Writer.Allocating.init(allocator);
            errdefer w.deinit();
            try riff.write(root, &w.writer);
            return w.toOwnedSlice();
        }

        // 16bit PCM, mono, 44100Hz
        const test_fmt_payload = [_]u8{ 1, 0, 1, 0, 0x44, 0xAC, 0, 0, 0x88, 0x58, 0x01, 0, 2, 0, 16, 0 };
        // Two 16bit samples: 0 and 32767
        const test_data_payload = [_]u8{ 0, 0, 0xFF, 0x7F };

        test "read ignores a LIST chunk" {
            const allocator = std.testing.allocator;

            const list_children = [_]riff.Chunk{try testChunk("ISFT", "zigggwavvv\x00")};
            const chunks = [_]riff.Chunk{
                try testChunk("fmt ", &test_fmt_payload),
                .{ .list = .{ .four_cc = try riff.FourCC.new("INFO"), .chunks = &list_children } },
                try testChunk("data", &test_data_payload),
            };
            const bytes = try testBuildWave(allocator, &chunks);
            defer allocator.free(bytes);

            var reader = std.Io.Reader.fixed(bytes);
            const result = try Wave(T).read(allocator, &reader);
            defer result.deinit(allocator);

            try std.testing.expectEqualSlices(T, &[_]T{ 0, 1 }, result.samples);
        }

        test "read fails without a fmt chunk" {
            const allocator = std.testing.allocator;

            const chunks = [_]riff.Chunk{try testChunk("data", &test_data_payload)};
            const bytes = try testBuildWave(allocator, &chunks);
            defer allocator.free(bytes);

            var reader = std.Io.Reader.fixed(bytes);
            try std.testing.expectError(error.InvalidFormat, Wave(T).read(allocator, &reader));
        }

        test "read fails without a data chunk" {
            const allocator = std.testing.allocator;

            const chunks = [_]riff.Chunk{try testChunk("fmt ", &test_fmt_payload)};
            const bytes = try testBuildWave(allocator, &chunks);
            defer allocator.free(bytes);

            var reader = std.Io.Reader.fixed(bytes);
            try std.testing.expectError(error.InvalidFormat, Wave(T).read(allocator, &reader));
        }

        test "read fails when the data chunk precedes the fmt chunk" {
            const allocator = std.testing.allocator;

            const chunks = [_]riff.Chunk{
                try testChunk("data", &test_data_payload),
                try testChunk("fmt ", &test_fmt_payload),
            };
            const bytes = try testBuildWave(allocator, &chunks);
            defer allocator.free(bytes);

            var reader = std.Io.Reader.fixed(bytes);
            try std.testing.expectError(error.InvalidFormat, Wave(T).read(allocator, &reader));
        }

        test "read fails with a fmt chunk shorter than 16 bytes" {
            const allocator = std.testing.allocator;

            const chunks = [_]riff.Chunk{
                try testChunk("fmt ", test_fmt_payload[0..8]),
                try testChunk("data", &test_data_payload),
            };
            const bytes = try testBuildWave(allocator, &chunks);
            defer allocator.free(bytes);

            var reader = std.Io.Reader.fixed(bytes);
            try std.testing.expectError(error.InvalidFormat, Wave(T).read(allocator, &reader));
        }

        test "read fails with a truncated file" {
            const allocator = std.testing.allocator;

            const wavedata = @embedFile("./assets/16bit_pcm.wav");
            var reader = std.Io.Reader.fixed(wavedata[0 .. wavedata.len - 4]);
            if (Wave(T).read(allocator, &reader)) |result| {
                result.deinit(allocator);
                return error.TestUnexpectedResult;
            } else |_| {}
        }

        test "read skips chunks after the data chunk and bytes after the RIFF chunk" {
            const allocator = std.testing.allocator;

            const list_children = [_]riff.Chunk{try testChunk("ISFT", "zigggwavvv\x00")};
            const tails = [_]riff.Chunk{
                .{ .list = .{ .four_cc = try riff.FourCC.new("INFO"), .chunks = &list_children } },
                try testChunk("fact", "\x02\x00\x00\x00"),
                try testChunk("junk", "abcd"),
                // A chunk of odd size is padded to an even length
                try testChunk("junk", "abc"),
            };

            for (tails) |tail| {
                const chunks = [_]riff.Chunk{
                    try testChunk("fmt ", &test_fmt_payload),
                    try testChunk("data", &test_data_payload),
                    tail,
                };
                const bytes = try testBuildWave(allocator, &chunks);
                defer allocator.free(bytes);

                var reader = std.Io.Reader.fixed(bytes);
                const result = try Wave(T).read(allocator, &reader);
                defer result.deinit(allocator);
                try std.testing.expectEqualSlices(T, &[_]T{ 0, 1 }, result.samples);

                // Bytes after the RIFF chunk are ignored
                const with_trailer = try std.mem.concat(allocator, u8, &.{ bytes, "xxxxx" });
                defer allocator.free(with_trailer);

                var trailer_reader = std.Io.Reader.fixed(with_trailer);
                const trailer_result = try Wave(T).read(allocator, &trailer_reader);
                defer trailer_result.deinit(allocator);
                try std.testing.expectEqualSlices(T, &[_]T{ 0, 1 }, trailer_result.samples);
            }
        }

        test "read fails with a RIFF or data size that does not match the stream" {
            const allocator = std.testing.allocator;

            const chunks = [_]riff.Chunk{
                try testChunk("fmt ", &test_fmt_payload),
                try testChunk("data", &test_data_payload),
            };
            const valid = try testBuildWave(allocator, &chunks);
            defer allocator.free(valid);

            // The RIFF header is 12 bytes and the fmt chunk 24, so the data chunk size is at offset 40
            const riff_size = std.mem.readInt(u32, valid[4..8], .little);
            const Case = struct { riff_size: u32, data_size: ?u32 };
            const cases = [_]Case{
                // A RIFF chunk longer than the stream, as in a file that was cut short
                .{ .riff_size = riff_size + 100, .data_size = null },
                // A RIFF chunk shorter than its content
                .{ .riff_size = riff_size - 4, .data_size = null },
                // The placeholder that streaming encoders write when they cannot know the size in advance
                .{ .riff_size = 0xFFFFFFFF, .data_size = 0xFFFFFFFF },
            };

            for (cases) |c| {
                const bytes = try allocator.dupe(u8, valid);
                defer allocator.free(bytes);
                std.mem.writeInt(u32, bytes[4..8], c.riff_size, .little);
                if (c.data_size) |size|
                    std.mem.writeInt(u32, bytes[40..44], size, .little);

                var reader = std.Io.Reader.fixed(bytes);
                try std.testing.expectError(error.SizeMismatch, Wave(T).read(allocator, &reader));
            }
        }

        test "ReadError and WriteError include the errors of riff_zig" {
            // These arrays only compile if every listed error is a member of the set
            const read_errors = [_]ReadError{
                error.InvalidFormat,
                error.SizeMismatch,
                error.ReadFailed,
                error.NestingTooDeep,
                error.AlreadyBorrowed,
                error.NoPayload,
                error.OutOfMemory,
                error.UnsupportedFormatCode,
                error.UnsupportedBits,
            };
            const write_errors = [_]WriteError{
                error.WriteFailed,
                error.PayloadTooLarge,
                error.NestingTooDeep,
                error.OddContainerSize,
                error.ReservedFourCC,
                error.InvalidFormat,
                error.OutOfMemory,
                error.InvalidChannels,
                error.InvalidSampleCount,
                error.SizeOverflow,
                error.UnsupportedFormatCode,
                error.UnsupportedBits,
                error.NonFiniteSample,
            };
            try std.testing.expectEqual(9, read_errors.len);
            try std.testing.expectEqual(13, write_errors.len);
        }

        test "read reports containers nested too deeply as NestingTooDeep" {
            const allocator = std.testing.allocator;

            // LIST chunks nested one in the other, inside the RIFF chunk, deeper than riff_zig allows
            var payload: std.ArrayList(u8) = .empty;
            defer payload.deinit(allocator);
            for (0..riff.max_nesting_depth + 2) |_| {
                var wrapped: std.ArrayList(u8) = .empty;
                errdefer wrapped.deinit(allocator);
                try wrapped.appendSlice(allocator, "LIST");
                try wrapped.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(4 + payload.items.len))));
                try wrapped.appendSlice(allocator, "INFO");
                try wrapped.appendSlice(allocator, payload.items);
                payload.deinit(allocator);
                payload = wrapped;
            }

            var file: std.ArrayList(u8) = .empty;
            defer file.deinit(allocator);
            try file.appendSlice(allocator, "RIFF");
            try file.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(4 + payload.items.len))));
            try file.appendSlice(allocator, "WAVE");
            try file.appendSlice(allocator, payload.items);

            var reader = std.Io.Reader.fixed(file.items);
            try std.testing.expectError(error.NestingTooDeep, Wave(T).read(allocator, &reader));
        }

        test "read fails with multiple data chunks" {
            const allocator = std.testing.allocator;

            const chunks = [_]riff.Chunk{
                try testChunk("fmt ", &test_fmt_payload),
                try testChunk("data", &test_data_payload),
                try testChunk("data", &test_data_payload),
            };
            const bytes = try testBuildWave(allocator, &chunks);
            defer allocator.free(bytes);

            var reader = std.Io.Reader.fixed(bytes);
            try std.testing.expectError(error.InvalidFormat, Wave(T).read(allocator, &reader));
        }

        test "read fails with more than one fmt chunk" {
            const allocator = std.testing.allocator;

            // 8bit PCM, stereo, 44100Hz: a different format from `test_fmt_payload`
            const other_fmt_payload = [_]u8{ 1, 0, 2, 0, 0x44, 0xAC, 0, 0, 0x88, 0x58, 0x01, 0, 2, 0, 8, 0 };

            const cases = [_][]const riff.Chunk{
                // A second fmt chunk after the data chunk
                &.{
                    try testChunk("fmt ", &test_fmt_payload),
                    try testChunk("data", &test_data_payload),
                    try testChunk("fmt ", &other_fmt_payload),
                },
                // A second fmt chunk before the data chunk
                &.{
                    try testChunk("fmt ", &test_fmt_payload),
                    try testChunk("fmt ", &other_fmt_payload),
                    try testChunk("data", &test_data_payload),
                },
                // Even a copy of the first fmt chunk is rejected
                &.{
                    try testChunk("fmt ", &test_fmt_payload),
                    try testChunk("fmt ", &test_fmt_payload),
                    try testChunk("data", &test_data_payload),
                },
            };

            for (cases) |chunks| {
                const bytes = try testBuildWave(allocator, chunks);
                defer allocator.free(bytes);

                var reader = std.Io.Reader.fixed(bytes);
                try std.testing.expectError(error.InvalidFormat, Wave(T).read(allocator, &reader));
            }
        }

        test "read fails with zero channels or a zero sample rate" {
            const allocator = std.testing.allocator;

            const Patch = struct { offset: usize, len: usize };
            const patches = [_]Patch{
                .{ .offset = 2, .len = 2 }, // channels
                .{ .offset = 4, .len = 4 }, // sample_rate
            };

            for (patches) |p| {
                var fmt_payload = test_fmt_payload;
                @memset(fmt_payload[p.offset .. p.offset + p.len], 0);

                const chunks = [_]riff.Chunk{
                    try testChunk("fmt ", &fmt_payload),
                    try testChunk("data", &test_data_payload),
                };
                const bytes = try testBuildWave(allocator, &chunks);
                defer allocator.free(bytes);

                var reader = std.Io.Reader.fixed(bytes);
                try std.testing.expectError(error.InvalidFormat, Wave(T).read(allocator, &reader));
            }
        }

        test "read fails when the data chunk does not hold a whole number of frames" {
            const allocator = std.testing.allocator;

            // 2 channels, 16 bits => 4 bytes per frame; 6 bytes of data is 1.5 frames
            var fmt_payload = test_fmt_payload;
            std.mem.writeInt(u16, fmt_payload[2..4], 2, .little);
            const data_payload = [_]u8{ 0, 0, 0xFF, 0x7F, 0, 0 };

            const chunks = [_]riff.Chunk{
                try testChunk("fmt ", &fmt_payload),
                try testChunk("data", &data_payload),
            };
            const bytes = try testBuildWave(allocator, &chunks);
            defer allocator.free(bytes);

            var reader = std.Io.Reader.fixed(bytes);
            try std.testing.expectError(error.InvalidFormat, Wave(T).read(allocator, &reader));
        }

        test "read tolerates a fmt chunk whose block_align or byte_rate do not match channels and bits" {
            const allocator = std.testing.allocator;

            const Patch = struct { offset: usize, len: usize };
            const patches = [_]Patch{
                .{ .offset = 8, .len = 4 }, // byte_rate
                .{ .offset = 12, .len = 2 }, // block_align
            };

            for (patches) |p| {
                var fmt_payload = test_fmt_payload;
                @memset(fmt_payload[p.offset .. p.offset + p.len], 0xFF);

                const chunks = [_]riff.Chunk{
                    try testChunk("fmt ", &fmt_payload),
                    try testChunk("data", &test_data_payload),
                };
                const bytes = try testBuildWave(allocator, &chunks);
                defer allocator.free(bytes);

                var reader = std.Io.Reader.fixed(bytes);
                const result = try Wave(T).read(allocator, &reader);
                defer result.deinit(allocator);

                try std.testing.expectEqual(1, result.channels);
                try std.testing.expectEqual(16, result.bits);
            }
        }

        /// A 40 byte WAVE_FORMAT_EXTENSIBLE fmt chunk for mono 44100Hz with the given bits and sub-format code
        fn extensibleFmtPayload(bits: u16, sub_format: u16) [40]u8 {
            var p: [40]u8 = @splat(0);
            std.mem.writeInt(u16, p[0..2], 0xFFFE, .little);
            std.mem.writeInt(u16, p[2..4], 1, .little);
            std.mem.writeInt(u32, p[4..8], 44100, .little);
            std.mem.writeInt(u32, p[8..12], @as(u32, 44100) * (bits / 8), .little);
            std.mem.writeInt(u16, p[12..14], bits / 8, .little);
            std.mem.writeInt(u16, p[14..16], bits, .little);
            std.mem.writeInt(u16, p[16..18], 22, .little); // cbSize
            std.mem.writeInt(u16, p[18..20], bits, .little); // valid bits
            std.mem.writeInt(u32, p[20..24], 4, .little); // channel mask (front center)
            std.mem.writeInt(u16, p[24..26], sub_format, .little);
            @memcpy(p[26..40], &[_]u8{ 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71 });
            return p;
        }

        test "read accepts a WAVE_FORMAT_EXTENSIBLE fmt chunk with a PCM sub-format" {
            const allocator = std.testing.allocator;

            const fmt_payload = extensibleFmtPayload(16, 1);
            const chunks = [_]riff.Chunk{
                try testChunk("fmt ", &fmt_payload),
                try testChunk("data", &test_data_payload),
            };
            const bytes = try testBuildWave(allocator, &chunks);
            defer allocator.free(bytes);

            var reader = std.Io.Reader.fixed(bytes);
            const result = try Wave(T).read(allocator, &reader);
            defer result.deinit(allocator);

            try std.testing.expectEqual(.pcm, result.format_code);
            try std.testing.expectEqual(44100, result.sample_rate);
            try std.testing.expectEqual(1, result.channels);
            try std.testing.expectEqual(16, result.bits);

            // The samples are the same as the ones of the plain PCM fmt chunk
            const plain_chunks = [_]riff.Chunk{
                try testChunk("fmt ", &test_fmt_payload),
                try testChunk("data", &test_data_payload),
            };
            const plain_bytes = try testBuildWave(allocator, &plain_chunks);
            defer allocator.free(plain_bytes);
            var plain_reader = std.Io.Reader.fixed(plain_bytes);
            const plain = try Wave(T).read(allocator, &plain_reader);
            defer plain.deinit(allocator);
            try std.testing.expectEqualSlices(T, plain.samples, result.samples);
        }

        test "read accepts a WAVE_FORMAT_EXTENSIBLE fmt chunk with an IEEE float sub-format" {
            const allocator = std.testing.allocator;

            const fmt_payload = extensibleFmtPayload(32, 3);
            const float_data = std.mem.toBytes(@as(f32, 0.5));
            const chunks = [_]riff.Chunk{
                try testChunk("fmt ", &fmt_payload),
                try testChunk("data", &float_data),
            };
            const bytes = try testBuildWave(allocator, &chunks);
            defer allocator.free(bytes);

            var reader = std.Io.Reader.fixed(bytes);
            const result = try Wave(T).read(allocator, &reader);
            defer result.deinit(allocator);

            try std.testing.expectEqual(.ieee_float, result.format_code);
            try std.testing.expectEqual(32, result.bits);
            try std.testing.expectEqualSlices(T, &[_]T{0.5}, result.samples);
        }

        test "read ignores the valid bits and the channel mask of a WAVE_FORMAT_EXTENSIBLE fmt chunk" {
            const allocator = std.testing.allocator;

            // 16-bit container that declares 12 valid bits, and a channel mask of 6 speakers for 1 channel
            var fmt_payload = extensibleFmtPayload(16, 1);
            std.mem.writeInt(u16, fmt_payload[18..20], 12, .little);
            std.mem.writeInt(u32, fmt_payload[20..24], 0x3F, .little);

            const chunks = [_]riff.Chunk{
                try testChunk("fmt ", &fmt_payload),
                try testChunk("data", &test_data_payload),
            };
            const bytes = try testBuildWave(allocator, &chunks);
            defer allocator.free(bytes);

            var reader = std.Io.Reader.fixed(bytes);
            const result = try Wave(T).read(allocator, &reader);
            defer result.deinit(allocator);

            // The samples are decoded by the size of the container, and the fmt fields come from the header
            try std.testing.expectEqual(.pcm, result.format_code);
            try std.testing.expectEqual(1, result.channels);
            try std.testing.expectEqual(16, result.bits);
            try std.testing.expectEqualSlices(T, &[_]T{ 0, 1 }, result.samples);
        }

        test "read rejects invalid WAVE_FORMAT_EXTENSIBLE fmt chunks" {
            const allocator = std.testing.allocator;

            // Too short to hold the extension
            {
                const fmt_payload = extensibleFmtPayload(16, 1);
                const chunks = [_]riff.Chunk{
                    try testChunk("fmt ", fmt_payload[0..24]),
                    try testChunk("data", &test_data_payload),
                };
                const bytes = try testBuildWave(allocator, &chunks);
                defer allocator.free(bytes);
                var reader = std.Io.Reader.fixed(bytes);
                try std.testing.expectError(error.InvalidFormat, Wave(T).read(allocator, &reader));
            }

            // cbSize is smaller than the extension
            {
                var fmt_payload = extensibleFmtPayload(16, 1);
                std.mem.writeInt(u16, fmt_payload[16..18], 0, .little);
                const chunks = [_]riff.Chunk{
                    try testChunk("fmt ", &fmt_payload),
                    try testChunk("data", &test_data_payload),
                };
                const bytes = try testBuildWave(allocator, &chunks);
                defer allocator.free(bytes);
                var reader = std.Io.Reader.fixed(bytes);
                try std.testing.expectError(error.InvalidFormat, Wave(T).read(allocator, &reader));
            }

            // The GUID is not a wrapped format code
            {
                var fmt_payload = extensibleFmtPayload(16, 1);
                fmt_payload[30] = 0xFF;
                const chunks = [_]riff.Chunk{
                    try testChunk("fmt ", &fmt_payload),
                    try testChunk("data", &test_data_payload),
                };
                const bytes = try testBuildWave(allocator, &chunks);
                defer allocator.free(bytes);
                var reader = std.Io.Reader.fixed(bytes);
                try std.testing.expectError(error.UnsupportedFormatCode, Wave(T).read(allocator, &reader));
            }

            // A sub-format that is not supported
            {
                const fmt_payload = extensibleFmtPayload(16, 2);
                const chunks = [_]riff.Chunk{
                    try testChunk("fmt ", &fmt_payload),
                    try testChunk("data", &test_data_payload),
                };
                const bytes = try testBuildWave(allocator, &chunks);
                defer allocator.free(bytes);
                var reader = std.Io.Reader.fixed(bytes);
                try std.testing.expectError(error.UnsupportedFormatCode, Wave(T).read(allocator, &reader));
            }
        }

        test "read rejects unsupported combinations of bits and format code in the fmt chunk" {
            const allocator = std.testing.allocator;

            const Case = struct { format_code: u16, bits: u16, expected: anyerror };
            const cases = [_]Case{
                .{ .format_code = 1, .bits = 64, .expected = error.UnsupportedFormatCode }, // 64bit PCM
                .{ .format_code = 3, .bits = 16, .expected = error.UnsupportedFormatCode }, // 16bit IEEE float
                .{ .format_code = 1, .bits = 12, .expected = error.UnsupportedBits },
            };

            for (cases) |c| {
                var fmt_payload = test_fmt_payload;
                std.mem.writeInt(u16, fmt_payload[0..2], c.format_code, .little);
                std.mem.writeInt(u16, fmt_payload[14..16], c.bits, .little);

                // Without a data chunk, so that the error can only come from the fmt chunk
                const chunks = [_]riff.Chunk{try testChunk("fmt ", &fmt_payload)};
                const bytes = try testBuildWave(allocator, &chunks);
                defer allocator.free(bytes);

                var reader = std.Io.Reader.fixed(bytes);
                try std.testing.expectError(c.expected, Wave(T).read(allocator, &reader));
            }
        }

        // The tests below pin down how `read` behaves with a `*std.Io.Reader`.

        test "read fails on an empty reader" {
            const allocator = std.testing.allocator;

            var reader = std.Io.Reader.fixed("");
            try std.testing.expectError(error.InvalidFormat, Wave(T).read(allocator, &reader));
        }

        test "read does not allocate the declared data size before reading it" {
            const allocator = std.testing.allocator;

            const chunks = [_]riff.Chunk{
                try testChunk("fmt ", &test_fmt_payload),
                try testChunk("data", &test_data_payload),
            };
            const bytes = try testBuildWave(allocator, &chunks);
            defer allocator.free(bytes);

            // Declare a data chunk of about 4 GiB, and a RIFF size that fits it, that the stream does not hold.
            // The RIFF header is 12 bytes and the fmt chunk 24, so the data chunk size is at offset 40
            std.mem.writeInt(u32, bytes[4..8], 0xFFFFFFF0, .little);
            std.mem.writeInt(u32, bytes[40..44], 0xFFFFFF00, .little);

            // 4 MiB is room for the bounded first allocation of any T, and far less than the declared size
            const buffer = try allocator.alloc(u8, 4 << 20);
            defer allocator.free(buffer);
            var fba = std.heap.FixedBufferAllocator.init(buffer);

            var reader = std.Io.Reader.fixed(bytes);
            try std.testing.expectError(error.SizeMismatch, Wave(T).read(fba.allocator(), &reader));
        }

        test "read grows the sample buffer for a data chunk larger than the first allocation" {
            const allocator = std.testing.allocator;

            // More than two times the first allocation, so the buffer grows more than once
            const count = max_initial_samples * 2 + 1234;
            const samples = try allocator.alloc(T, count);
            defer allocator.free(samples);
            for (samples, 0..) |*s, i| {
                s.* = @as(T, @floatFromInt(@as(i32, @intCast(i % 2001)) - 1000)) / 1000;
            }

            const wave = Wave(T).init(.{
                .format_code = .pcm,
                .sample_rate = 44100,
                .channels = 1,
                .bits = 16,
                .samples = samples,
            });
            var w = std.Io.Writer.Allocating.init(allocator);
            defer w.deinit();
            try wave.write(&w.writer, .{ .allocator = allocator });

            var reader = std.Io.Reader.fixed(w.writer.buffered());
            const result = try Wave(T).read(allocator, &reader);
            defer result.deinit(allocator);

            try std.testing.expectEqual(count, result.samples.len);
            for (samples, result.samples) |expected, actual| {
                try std.testing.expectApproxEqAbs(expected, actual, 1e-4);
            }
        }

        test "read from a file reader works directly with a small buffer" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;

            const wavedata = @embedFile("./assets/16bit_pcm.wav");

            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "input.wav", .data = wavedata });

            const file = try tmp.dir.openFile(io, "input.wav", .{});
            defer file.close(io);

            var buffer: [256]u8 = undefined;
            var file_reader = file.reader(io, &buffer);

            const result = try Wave(T).read(allocator, &file_reader.interface);
            defer result.deinit(allocator);

            try std.testing.expectEqual(16, result.bits);
        }

        test "read and write perform minimal allocations" {
            const CountAlloc = struct {
                child: std.mem.Allocator,
                allocs: usize = 0,

                fn allocator(self: *@This()) std.mem.Allocator {
                    return .{
                        .ptr = self,
                        .vtable = &.{
                            .alloc = alloc,
                            .resize = resize,
                            .remap = remap,
                            .free = free,
                        },
                    };
                }

                fn alloc(ctx: *anyopaque, len: usize, ptr_align: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    self.allocs += 1;
                    return self.child.vtable.alloc(self.child.ptr, len, ptr_align, ret_addr);
                }

                fn resize(ctx: *anyopaque, buf: []u8, buf_align: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    return self.child.vtable.resize(self.child.ptr, buf, buf_align, new_len, ret_addr);
                }

                fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    return self.child.vtable.remap(self.child.ptr, memory, alignment, new_len, ret_addr);
                }

                fn free(ctx: *anyopaque, buf: []u8, buf_align: std.mem.Alignment, ret_addr: usize) void {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    self.child.vtable.free(self.child.ptr, buf, buf_align, ret_addr);
                }
            };

            var counter = CountAlloc{ .child = std.testing.allocator };
            const ca = counter.allocator();

            // 1. read should perform exactly 1 allocation (the returned samples slice)
            const wavedata = @embedFile("./assets/16bit_pcm.wav");
            var reader = std.Io.Reader.fixed(wavedata);
            const read_result = try Wave(T).read(ca, &reader);
            defer read_result.deinit(ca);

            try std.testing.expectEqual(1, counter.allocs);

            // 2. write should perform exactly 1 allocation (the data chunk payload)
            counter.allocs = 0;
            var out_buf: [1024]u8 = undefined;
            var w = std.Io.Writer.fixed(&out_buf);
            try read_result.write(&w, .{ .allocator = ca });

            try std.testing.expectEqual(1, counter.allocs);
        }

        test "write pads a data chunk of odd size and read accepts it" {
            const allocator = std.testing.allocator;

            // 5 samples of 8 bits and 3 samples of 24 bits give data chunks of 5 and 9 bytes
            const Case = struct { bits: u16, count: usize, tolerance: T };
            const cases = [_]Case{
                .{ .bits = 8, .count = 5, .tolerance = 1.0 / 127.0 },
                .{ .bits = 24, .count = 3, .tolerance = 1.0 / 8388607.0 },
            };

            for (cases) |c| {
                var samples: [5]T = undefined;
                for (samples[0..c.count], 0..) |*s, i| s.* = @as(T, @floatFromInt(i)) / 10 - 0.2;

                const wave = Wave(T).init(.{
                    .format_code = .pcm,
                    .sample_rate = 44100,
                    .channels = 1,
                    .bits = c.bits,
                    .samples = samples[0..c.count],
                });

                var w = std.Io.Writer.Allocating.init(allocator);
                defer w.deinit();
                try wave.write(&w.writer, .{ .allocator = allocator });
                const written = w.writer.buffered();

                // RIFF header (12) + fmt chunk (24) + data chunk header (8), then the data and one pad byte
                const data_bytes = c.count * (c.bits / 8);
                try std.testing.expectEqual(1, data_bytes % 2);
                try std.testing.expectEqual(data_bytes, std.mem.readInt(u32, written[40..44], .little));
                try std.testing.expectEqual(44 + data_bytes + 1, written.len);
                try std.testing.expectEqual(@as(u8, 0), written[written.len - 1]);
                try std.testing.expectEqual(written.len - 8, std.mem.readInt(u32, written[4..8], .little));

                var reader = std.Io.Reader.fixed(written);
                const result = try Wave(T).read(allocator, &reader);
                defer result.deinit(allocator);

                try std.testing.expectEqual(c.count, result.samples.len);
                for (samples[0..c.count], result.samples) |expected, actual| {
                    try std.testing.expectApproxEqAbs(expected, actual, c.tolerance);
                }
            }
        }

        test "write puts the fmt, fact, PEAK and data chunks in order for several channels" {
            const allocator = std.testing.allocator;

            // 3 channels, 2 frames
            var samples = [_]T{ 0.1, -0.2, 0.3, -0.4, 0.5, -0.6 };
            const wave = Wave(T).init(.{
                .format_code = .pcm,
                .sample_rate = 44100,
                .channels = 3,
                .bits = 16,
                .samples = &samples,
            });

            var w = std.Io.Writer.Allocating.init(allocator);
            defer w.deinit();
            try wave.write(&w.writer, .{ .allocator = allocator, .use_fact = true, .use_peak = true });
            const written = w.writer.buffered();

            const Expected = struct { id: []const u8, size: u32 };
            const expected = [_]Expected{
                .{ .id = "fmt ", .size = 16 },
                .{ .id = "fact", .size = 4 },
                // A version and a timestamp, then a value and a position for each of the 3 channels
                .{ .id = "PEAK", .size = 8 + 3 * 8 },
                .{ .id = "data", .size = 12 },
            };

            // Walk the chunks after the 12-byte RIFF header
            var offset: usize = 12;
            for (expected) |e| {
                try std.testing.expectEqualStrings(e.id, written[offset..][0..4]);
                const size = std.mem.readInt(u32, written[offset + 4 ..][0..4], .little);
                try std.testing.expectEqual(e.size, size);
                offset += 8 + size + (size & 1);
            }
            try std.testing.expectEqual(written.len, offset);
        }

        test "the PEAK chunk ignores NaN and reports an infinity" {
            const allocator = std.testing.allocator;

            const nan = std.math.nan(T);
            const inf = std.math.inf(T);
            const Case = struct { samples: [3]T, value: f32, position: u32 };
            const cases = [_]Case{
                // NaN never compares greater than the current peak, so it is skipped
                .{ .samples = .{ 0.5, nan, -2.0 }, .value = 2.0, .position = 2 },
                .{ .samples = .{ nan, nan, nan }, .value = 0.0, .position = 0 },
                .{ .samples = .{ 0.5, inf, -2.0 }, .value = std.math.inf(f32), .position = 1 },
            };

            for (cases) |c| {
                // IEEE float samples keep NaN and infinities, so `write` accepts them together with `use_peak`
                const wave = Wave(T).init(.{
                    .format_code = .ieee_float,
                    .sample_rate = 44100,
                    .channels = 1,
                    .bits = 64,
                    .samples = &c.samples,
                });

                const payload = try wave.peakPayload(allocator, 0);
                defer allocator.free(payload);

                const value: f32 = @bitCast(std.mem.readInt(u32, payload[8..12], .little));
                try std.testing.expectEqual(c.value, value);
                try std.testing.expectEqual(c.position, std.mem.readInt(u32, payload[12..16], .little));
            }
        }

        test "read accepts a fmt chunk larger than its fixed buffers" {
            const allocator = std.testing.allocator;

            // The fmt payload buffers of `read` hold 64 bytes; the rest of the chunk must be skipped.
            // 65 is odd, so the chunk is padded as well
            const sizes = [_]usize{ 65, 100 };
            for (sizes) |size| {
                var fmt_payload: [100]u8 = @splat(0);
                @memcpy(fmt_payload[0..test_fmt_payload.len], &test_fmt_payload);

                const chunks = [_]riff.Chunk{
                    try testChunk("fmt ", fmt_payload[0..size]),
                    try testChunk("data", &test_data_payload),
                };
                const bytes = try testBuildWave(allocator, &chunks);
                defer allocator.free(bytes);

                var reader = std.Io.Reader.fixed(bytes);
                const result = try Wave(T).read(allocator, &reader);
                defer result.deinit(allocator);

                try std.testing.expectEqual(16, result.bits);
                try std.testing.expectEqualSlices(T, &[_]T{ 0, 1 }, result.samples);
            }
        }

        test "write accepts read-only samples slice without copying" {
            const allocator = std.testing.allocator;
            const const_samples: []const T = &[_]T{ 0.0, 0.5, -0.5, 0.25 };
            const wave = Wave(T).init(.{
                .format_code = .pcm,
                .sample_rate = 44100,
                .channels = 2,
                .bits = 16,
                .samples = const_samples,
            });

            var out_buf: [1024]u8 = undefined;
            var w = std.Io.Writer.fixed(&out_buf);
            try wave.write(&w, .{ .allocator = allocator });
            try std.testing.expect(w.end > 0);
        }
    };
}

test "Each Wave's child type of samples' array" {
    _ = Wave(f128);
    _ = Wave(f80);
    _ = Wave(f64);
    _ = Wave(f32);
}

test "WAV header size constants" {
    try std.testing.expectEqual(44, WAV_BASE_HEADER_SIZE);
    try std.testing.expectEqual(12, WAV_FACT_CHUNK_SIZE);
    try std.testing.expectEqual(16, WAV_PEAK_CHUNK_HEADER_SIZE);
    try std.testing.expectEqual(8, WAV_PEAK_POINT_SIZE_PER_CHANNEL);
}

test "f32 round-trips every 8- and 16-bit PCM code and 24-bit PCM codes exactly" {
    const W = Wave(f32);
    const Case = struct { bits: u16, step: u32 };
    // Every code for 8 and 16 bits, and every 257th code (plus both ends) for 24 bits
    const cases = [_]Case{ .{ .bits = 8, .step = 1 }, .{ .bits = 16, .step = 1 }, .{ .bits = 24, .step = 257 } };

    for (cases) |c| {
        const bytes_per_sample = c.bits / 8;
        const count: u32 = @as(u32, 1) << @intCast(c.bits);
        var code: u32 = 0;
        while (code < count) : (code = if (code == count - 1) count else @min(code + c.step, count - 1)) {
            var in: [4]u8 = undefined;
            std.mem.writeInt(u32, &in, code, .little);

            const sample = W.decodeSample(c.bits, .pcm, in[0..bytes_per_sample], 0);

            var out: [4]u8 = undefined;
            var w = std.Io.Writer.fixed(&out);
            try W.encodeSample(c.bits, .pcm, sample, &w);

            // The lowest code (below -1.0) is written as the next higher code
            const lowest: u32 = if (c.bits == 8) 0 else count / 2;
            const expected: u32 = if (code == lowest) code + 1 else code;
            var expected_bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &expected_bytes, expected, .little);
            try std.testing.expectEqualSlices(u8, expected_bytes[0..bytes_per_sample], w.buffered());
        }
    }
}

test "f32 encodes the bounds of 32-bit PCM and saturates without overflowing" {
    const W = Wave(f32);
    const Case = struct { sample: f32, code: i32 };
    const cases = [_]Case{
        .{ .sample = 1.0, .code = std.math.maxInt(i32) },
        .{ .sample = -1.0, .code = -std.math.maxInt(i32) },
        .{ .sample = 2.0, .code = std.math.maxInt(i32) },
        .{ .sample = -2.0, .code = -std.math.maxInt(i32) },
        .{ .sample = std.math.floatMax(f32), .code = std.math.maxInt(i32) },
        .{ .sample = -std.math.floatMax(f32), .code = -std.math.maxInt(i32) },
        .{ .sample = 0.0, .code = 0 },
    };

    for (cases) |c| {
        var out: [4]u8 = undefined;
        var w = std.Io.Writer.fixed(&out);
        try W.encodeSample(32, .pcm, c.sample, &w);
        try std.testing.expectEqual(c.code, std.mem.readInt(i32, &out, .little));
    }

    // maxInt(i32) and -maxInt(i32) read back as 1.0 and -1.0
    for ([_]i32{ std.math.maxInt(i32), -std.math.maxInt(i32) }, [_]f32{ 1.0, -1.0 }) |code, expected| {
        var in: [4]u8 = undefined;
        std.mem.writeInt(i32, &in, code, .little);
        try std.testing.expectEqual(expected, W.decodeSample(32, .pcm, &in, 0));
    }
}

test "f64, f80 and f128 normalize integer PCM exactly as in T itself" {
    inline for (.{ f64, f80, f128 }) |T| {
        const W = Wave(T);
        try std.testing.expect(W.Wide == T);

        const samples = [_]T{ 0.0, 0.1, -0.1, 0.5, -0.5, 1.0 / 3.0, -1.0 / 3.0, 0.999999, -0.999999, 1.0, -1.0, 1.5, -1.5 };
        inline for (.{ i8, i16, i24, i32 }) |I| {
            const bits = @typeInfo(I).int.bits;
            for (samples) |s| {
                // The normalization as it was done in T before the introduction of Wide
                const expected: I = @intFromFloat(@round(std.math.clamp(s * std.math.maxInt(I), -std.math.maxInt(I), std.math.maxInt(I))));

                var out: [4]u8 = undefined;
                var w = std.Io.Writer.fixed(&out);
                try W.encodeSample(bits, .pcm, s, &w);
                const written: I = if (bits == 8)
                    @intCast(@as(i16, out[0]) - 128)
                else
                    std.mem.readInt(I, out[0 .. bits / 8], .little);
                try std.testing.expectEqual(expected, written);

                const decoded = W.decodeSample(bits, .pcm, w.buffered(), 0);
                try std.testing.expectEqual(@as(T, @floatFromInt(written)) / std.math.maxInt(I), decoded);
            }
        }
    }
}

test "Wave(f32) reads 64-bit float samples rounded to f32, with out-of-range values as infinity or zero" {
    const allocator = std.testing.allocator;

    // 1e300 is beyond the f32 range, 1e-310 is below the smallest f32 subnormal
    // 2^-150 is half the smallest f32 subnormal (a tie, which rounds to zero); a value just above it rounds up to that subnormal
    var samples = [_]f64{ 0.1, 1e300, -1e300, 1e-310, -1e-310, 0x1p-150, -0x1p-150, 0x1.8p-150, -0x1.8p-150 };
    const wave = Wave(f64).init(.{
        .format_code = .ieee_float,
        .sample_rate = 44100,
        .channels = 1,
        .bits = 64,
        .samples = &samples,
    });

    var w = std.Io.Writer.Allocating.init(allocator);
    defer w.deinit();
    try wave.write(&w.writer, .{ .allocator = allocator });

    var reader = std.Io.Reader.fixed(w.writer.buffered());
    const result = try Wave(f32).read(allocator, &reader);
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(f32, 0.1), result.samples[0]);
    try std.testing.expectEqual(std.math.inf(f32), result.samples[1]);
    try std.testing.expectEqual(-std.math.inf(f32), result.samples[2]);
    try std.testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(result.samples[3])));
    try std.testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(result.samples[4])));
    try std.testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(result.samples[5])));
    try std.testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(result.samples[6])));
    try std.testing.expectEqual(@as(u32, 1), @as(u32, @bitCast(result.samples[7])));
    try std.testing.expectEqual(@as(u32, 0x8000_0001), @as(u32, @bitCast(result.samples[8])));
}

test "a signaling NaN in 32-bit float data is quieted when it passes through a wider type" {
    const allocator = std.testing.allocator;

    // A mono 32-bit float file with one signaling NaN (0x7F800001), built by hand
    var bytes: [48]u8 = undefined;
    var fw = std.Io.Writer.fixed(&bytes);
    try fw.writeAll("RIFF");
    try fw.writeInt(u32, 40, .little);
    try fw.writeAll("WAVEfmt ");
    try fw.writeInt(u32, 16, .little);
    try fw.writeAll(&[_]u8{ 3, 0, 1, 0, 0x44, 0xAC, 0, 0, 0x10, 0xB1, 2, 0, 4, 0, 32, 0 });
    try fw.writeAll("data");
    try fw.writeInt(u32, 4, .little);
    try fw.writeInt(u32, 0x7F80_0001, .little);

    var reader = std.Io.Reader.fixed(fw.buffered());
    const wave = try Wave(f64).read(allocator, &reader);
    defer wave.deinit(allocator);

    var w = std.Io.Writer.Allocating.init(allocator);
    defer w.deinit();
    try wave.write(&w.writer, .{ .allocator = allocator });

    // Still a NaN with its payload, but the quiet bit is set
    const out = w.writer.buffered();
    try std.testing.expectEqual(@as(u32, 0x7FC0_0001), std.mem.readInt(u32, out[out.len - 4 ..][0..4], .little));
}

test "write puts a fact chunk in IEEE float files by default and in PCM files only on request" {
    const allocator = std.testing.allocator;

    const Case = struct { format_code: FormatCode, bits: u16, use_fact: ?bool, has_fact: bool };
    const cases = [_]Case{
        .{ .format_code = .ieee_float, .bits = 32, .use_fact = null, .has_fact = true },
        .{ .format_code = .ieee_float, .bits = 64, .use_fact = null, .has_fact = true },
        .{ .format_code = .ieee_float, .bits = 32, .use_fact = false, .has_fact = false },
        .{ .format_code = .pcm, .bits = 16, .use_fact = null, .has_fact = false },
        .{ .format_code = .pcm, .bits = 16, .use_fact = true, .has_fact = true },
    };

    for (cases) |c| {
        var samples = [_]f64{ 0.0, 0.5, -0.5 };
        const wave = Wave(f64).init(.{
            .format_code = c.format_code,
            .sample_rate = 44100,
            .channels = 1,
            .bits = c.bits,
            .samples = &samples,
        });

        var w = std.Io.Writer.Allocating.init(allocator);
        defer w.deinit();
        try wave.write(&w.writer, .{ .allocator = allocator, .use_fact = c.use_fact });

        const written = w.writer.buffered();
        // The fact chunk follows the 24 byte fmt chunk: 12 (RIFF header) + 24 = 36
        try std.testing.expectEqualStrings(if (c.has_fact) "fact" else "data", written[36..40]);
        if (c.has_fact) {
            try std.testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, written[40..44], .little));
            // The number of samples per channel
            try std.testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, written[44..48], .little));
        }
        // The RIFF size counts everything after its own header, and the file still reads back
        try std.testing.expectEqual(written.len - 8, @as(usize, std.mem.readInt(u32, written[4..8], .little)));
        var reader = std.Io.Reader.fixed(written);
        const result = try Wave(f64).read(allocator, &reader);
        defer result.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 3), result.samples.len);
    }
}

test "the PEAK chunk of PCM is taken from the integer codes that are written" {
    const allocator = std.testing.allocator;

    const Case = struct { bits: u16, samples: []const f64, value: f32, position: u32 };
    const cases = [_]Case{
        // 0.001 is written as the silent code, so the file has no peak
        .{ .bits = 8, .samples = &.{0.001}, .value = 0.0, .position = 0 },
        // 0.5 is written as the code 64, which is 64 / 127 and not 0.5
        .{ .bits = 8, .samples = &.{0.5}, .value = 64.0 / 127.0, .position = 0 },
        // Both samples are written as the code 32767, so the first frame holds the peak
        .{ .bits = 16, .samples = &.{ 0.99999, 1.0 }, .value = 1.0, .position = 0 },
        // 0.3 and -0.30002 are written as the codes 9830 and -9831, so the second frame holds the peak
        .{ .bits = 16, .samples = &.{ 0.3, -0.30002 }, .value = 9831.0 / 32767.0, .position = 1 },
        .{ .bits = 24, .samples = &.{ 0.2, -0.2 }, .value = 1677721.0 / 8388607.0, .position = 0 },
        .{ .bits = 32, .samples = &.{ 0.2, 0.2000000001 }, .value = 429496730.0 / 2147483647.0, .position = 1 },
    };

    for (cases) |c| {
        const wave = Wave(f64).init(.{
            .format_code = .pcm,
            .sample_rate = 44100,
            .channels = 1,
            .bits = c.bits,
            .samples = c.samples,
        });

        var w = std.Io.Writer.Allocating.init(allocator);
        defer w.deinit();
        try wave.write(&w.writer, .{ .allocator = allocator, .use_peak = true });

        // The file reads back as the codes that the PEAK chunk describes
        var reader = std.Io.Reader.fixed(w.writer.buffered());
        const result = try Wave(f64).read(allocator, &reader);
        defer result.deinit(allocator);
        var largest: f64 = 0;
        for (result.samples) |s| largest = @max(largest, @abs(s));
        try std.testing.expectEqual(@as(f32, @floatCast(largest)), c.value);

        const payload = try wave.peakPayload(allocator, 0);
        defer allocator.free(payload);
        try std.testing.expectEqual(c.value, @as(f32, @bitCast(std.mem.readInt(u32, payload[8..12], .little))));
        try std.testing.expectEqual(c.position, std.mem.readInt(u32, payload[12..16], .little));
    }
}

test "the PEAK position of IEEE float is chosen among the samples in the width of the format" {
    const allocator = std.testing.allocator;

    const Case = struct { bits: u16, samples: []const f64, position: u32 };
    const cases = [_]Case{
        // The samples differ below f32 precision, and a 64-bit file keeps the difference
        .{ .bits = 64, .samples = &.{ 1.0 + 1e-12, 1.0 + 2e-12 }, .position = 1 },
        .{ .bits = 64, .samples = &.{ 1.0 + 2e-12, 1.0 + 1e-12 }, .position = 0 },
        .{ .bits = 64, .samples = &.{ 1.0, -(1.0 + 1e-12) }, .position = 1 },
        // A 32-bit file writes them as the same f32, so the first frame counts
        .{ .bits = 32, .samples = &.{ 1.0 + 1e-9, 1.0 + 2e-9 }, .position = 0 },
    };

    for (cases) |c| {
        const wave = Wave(f64).init(.{
            .format_code = .ieee_float,
            .sample_rate = 44100,
            .channels = 1,
            .bits = c.bits,
            .samples = c.samples,
        });

        const payload = try wave.peakPayload(allocator, 0);
        defer allocator.free(payload);

        // The value is an f32 in either case
        try std.testing.expectEqual(@as(f32, 1.0), @as(f32, @bitCast(std.mem.readInt(u32, payload[8..12], .little))));
        try std.testing.expectEqual(c.position, std.mem.readInt(u32, payload[12..16], .little));
    }
}

/// A RIFF/WAVE file with a fmt chunk of `fmt_size` bytes (the fields of a plain fmt chunk, cut to `fmt_size`) and
/// a data chunk of `data_size` zero bytes, in a buffer that the caller frees
fn testWaveFile(allocator: std.mem.Allocator, fmt_size: u32, format_tag: u16, channels: u16, sample_rate: u32, bits: u16, data_size: u32) ![]u8 {
    var fmt: [16]u8 = undefined;
    std.mem.writeInt(u16, fmt[0..2], format_tag, .little);
    std.mem.writeInt(u16, fmt[2..4], channels, .little);
    std.mem.writeInt(u32, fmt[4..8], sample_rate, .little);
    std.mem.writeInt(u32, fmt[8..12], 0, .little); // byte rate, not validated by read
    std.mem.writeInt(u16, fmt[12..14], 0, .little); // block align, not validated by read
    std.mem.writeInt(u16, fmt[14..16], bits, .little);

    var w = std.Io.Writer.Allocating.init(allocator);
    errdefer w.deinit();
    try w.writer.writeAll("RIFF");
    try w.writer.writeInt(u32, 4 + 8 + fmt_size + 8 + data_size, .little);
    try w.writer.writeAll("WAVEfmt ");
    try w.writer.writeInt(u32, fmt_size, .little);
    try w.writer.writeAll(fmt[0..fmt_size]);
    try w.writer.writeAll("data");
    try w.writer.writeInt(u32, data_size, .little);
    try w.writer.splatByteAll(0, data_size);
    return w.toOwnedSlice();
}

test "read accepts a file whose block align does not fit in u16, and write then returns SizeOverflow" {
    const allocator = std.testing.allocator;

    // 20000 channels of 32-bit samples: a block align of 80000, and one frame of data
    const file = try testWaveFile(allocator, 16, 3, 20000, 44100, 32, 80000);
    defer allocator.free(file);

    var reader = std.Io.Reader.fixed(file);
    const wave = try Wave(f32).read(allocator, &reader);
    defer wave.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 20000), wave.channels);
    try std.testing.expectEqual(@as(usize, 20000), wave.samples.len);

    var w = std.Io.Writer.Allocating.init(allocator);
    defer w.deinit();
    try std.testing.expectError(error.SizeOverflow, wave.write(&w.writer, .{ .allocator = allocator }));
}

test "read reports InvalidFormat for a fmt chunk shorter than 16 bytes, whatever its format code" {
    const allocator = std.testing.allocator;

    // 0x0002 is a format that is not supported, and its fmt chunk of 14 bytes is a legal WAVEFORMAT
    for ([_]u16{ 0x0002, 1, 3 }) |tag| {
        const file = try testWaveFile(allocator, 14, tag, 1, 44100, 16, 2);
        defer allocator.free(file);

        var reader = std.Io.Reader.fixed(file);
        try std.testing.expectError(error.InvalidFormat, Wave(f32).read(allocator, &reader));
    }
}

test "read reports an unsupported format or bit depth before zero channels or a zero sample rate" {
    const allocator = std.testing.allocator;

    const Case = struct { tag: u16, channels: u16, sample_rate: u32, bits: u16, err: anyerror };
    const cases = [_]Case{
        // Both a format that is not supported and zero channels
        .{ .tag = 0x0002, .channels = 0, .sample_rate = 44100, .bits = 16, .err = error.UnsupportedFormatCode },
        // Both a bit depth that is not supported and a zero sample rate
        .{ .tag = 1, .channels = 1, .sample_rate = 0, .bits = 12, .err = error.UnsupportedBits },
        // Only zero channels, or only a zero sample rate
        .{ .tag = 1, .channels = 0, .sample_rate = 44100, .bits = 16, .err = error.InvalidFormat },
        .{ .tag = 1, .channels = 1, .sample_rate = 0, .bits = 16, .err = error.InvalidFormat },
    };

    for (cases) |c| {
        const file = try testWaveFile(allocator, 16, c.tag, c.channels, c.sample_rate, c.bits, 2);
        defer allocator.free(file);

        var reader = std.Io.Reader.fixed(file);
        try std.testing.expectError(c.err, Wave(f32).read(allocator, &reader));
    }
}
