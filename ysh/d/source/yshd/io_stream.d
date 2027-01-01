module yshd.io_stream;

import std.stdio : File;
import std.conv : to;
import std.exception : ErrnoException;
import std.string : toStringz;
import core.stdc.errno : errno, EINTR, EAGAIN, EBADF;
import core.stdc.string : strerror;
import core.sys.posix.unistd : read;

/// Open or create without truncating, including a FIFO opened for both ends.
File openReadWriteRedirect(string path) {
    import std.conv : octal;
    import core.sys.posix.fcntl : open, O_CREAT, O_RDWR;
    import core.sys.posix.sys.types : mode_t;
    import core.sys.posix.unistd : close;
    auto descriptor = open(path.toStringz(), O_CREAT | O_RDWR, cast(mode_t)octal!666);
    if (descriptor < 0) throw new ErrnoException("read/write redirect: " ~ path);
    scope (failure) close(descriptor);
    File result;
    result.fdopen(descriptor, "r+");
    return result;
}

/// Open a plain output redirect with noclobber enabled.
File openNoclobberOutput(string path) {
    import std.conv : octal;
    import core.stdc.errno : EEXIST;
    import core.sys.posix.fcntl : open, O_CREAT, O_EXCL, O_WRONLY;
    import core.sys.posix.sys.stat : stat, fstat, stat_t, S_ISREG;
    import core.sys.posix.sys.types : mode_t;
    import core.sys.posix.unistd : close;

    auto name = path.toStringz();
    stat_t target;
    bool exists = stat(name, &target) == 0;
    if (exists && S_ISREG(target.st_mode))
        throw new ErrnoException("noclobber: " ~ path, EEXIST);

    // Create a missing path atomically. Open a special file without O_TRUNC
    // and verify the opened descriptor in case the path changed since stat.
    auto flags = O_WRONLY | (exists ? 0 : O_CREAT | O_EXCL);
    auto fd = open(name, flags, cast(mode_t)octal!666);
    if (fd < 0) throw new ErrnoException("noclobber: " ~ path);
    scope (failure) close(fd);
    if (exists) {
        if (fstat(fd, &target) < 0) throw new ErrnoException("noclobber: " ~ path);
        if (S_ISREG(target.st_mode))
            throw new ErrnoException("noclobber: " ~ path, EEXIST);
    }
    File output;
    output.fdopen(fd, "w");
    return output;
}

class StreamReadError : Exception {
    this(int error) { super(to!string(strerror(error))); }
}

/// A positive OSH read timeout covers the entire record, including retries
/// after traps. Never take over the shell's alarm or change shared fd flags.
struct ReadDeadline {
    import core.time : MonoTime;
    private MonoTime start;
    private double seconds;
    bool timedOut;

    this(double timeout) {
        start = MonoTime.currTime;
        seconds = timeout;
    }

    private bool waitForInput(int fd, void delegate() onInterrupt) {
        import core.sys.posix.poll : poll, pollfd, POLLIN, POLLNVAL;
        import std.math : ceil;
        if (fd < 0) throw new StreamReadError(EBADF); // poll ignores negative fds
        pollfd descriptor;
        descriptor.fd = fd;
        descriptor.events = POLLIN;
        while (true) {
            auto elapsed = (MonoTime.currTime.ticks - start.ticks) / cast(double)MonoTime.ticksPerSecond;
            auto remaining = (seconds - elapsed) * 1000;
            if (remaining <= 0) {
                timedOut = true;
                return false;
            }
            // Round up submillisecond waits and split very long waits.
            int delay = remaining >= int.max ? int.max : cast(int)ceil(remaining);
            int ready = poll(&descriptor, 1, delay);
            if (ready < 0) {
                if (errno != EINTR) throw new StreamReadError(errno);
                if (onInterrupt !is null) onInterrupt();
                continue;
            }
            if (!ready) continue;
            if (descriptor.revents & POLLNVAL) throw new StreamReadError(EBADF);
            return true; // read() distinguishes data, errors, and EOF on hangup
        }
    }
}

/// builtin/read_osh.py:ReadLineSlowly must leave following bytes on the
/// descriptor for a subsequent external command. Stdio read-ahead cannot do
/// that. Preserve arbitrary bytes and remove only the newline delimiter.
string readRawLine(File input, out bool endOfInput, bool withEol = false,
        void delegate() onInterrupt = null) {
    string result;
    char character;
    while (true) {
        auto count = read(input.fileno(), &character, 1);
        if (count < 0) {
            if (errno == EINTR) { if (onInterrupt !is null) onInterrupt(); continue; }
            throw new StreamReadError(errno);
        }
        if (!count) { endOfInput = result.length == 0; break; }
        if (character == '\n') { if (withEol) result ~= character; break; }
        result ~= character;
    }
    return result;
}

/// ReadAll / _ReadN use the same descriptor boundary and retry EINTR.
string readInputBytes(File input, long count = -1, void delegate() onInterrupt = null) {
    return readInputFd(input.fileno(), count, onInterrupt);
}

/// The caller owns fd; never make an intermediate stdio stream that can close it.
string readInputFd(int fd, long count = -1, void delegate() onInterrupt = null,
        ReadDeadline* deadline = null) {
    string result;
    char[4096] buffer;
    while (count != 0) {
        auto size = count < 0 || count > buffer.length ? buffer.length : cast(size_t)count;
        if (deadline !is null && !deadline.waitForInput(fd, onInterrupt)) break;
        auto received = read(fd, buffer.ptr, size);
        if (received < 0) {
            if (deadline !is null && errno == EAGAIN) continue;
            if (errno == EINTR) { if (onInterrupt !is null) onInterrupt(); continue; }
            throw new StreamReadError(errno);
        }
        if (!received) break;
        result ~= buffer[0 .. cast(size_t)received];
        if (count > 0) count -= received;
    }
    return result;
}


/// Read the OSH read builtin's delimiter without buffering past the byte.
/// An EOF is reported even when a partial value was obtained, unlike
/// readRawLine's EOF convention for YSH's --raw-line.
string readDelimited(File input, ubyte delimiter, out bool eof,
        bool allowEscape = false, long maxCharacters = -1) {
    return readDelimitedFd(input.fileno(), delimiter, eof, allowEscape, maxCharacters);
}

/// Direct OSH descriptor reads preserve -u ownership and delimiter boundaries.
string readDelimitedFd(int fd, ubyte delimiter, out bool eof,
        bool allowEscape = false, long maxCharacters = -1,
        void delegate() onInterrupt = null, ReadDeadline* deadline = null) {
    eof = false;
    string result;
    bool escaped;
    long charactersRead;
    char character;
    while (maxCharacters < 0 || charactersRead < maxCharacters) {
        if (deadline !is null && !deadline.waitForInput(fd, onInterrupt)) break;
        auto count = read(fd, &character, 1);
        if (count < 0) {
            if (deadline !is null && errno == EAGAIN) continue;
            if (errno == EINTR) { if (onInterrupt !is null) onInterrupt(); continue; }
            throw new StreamReadError(errno);
        }
        if (!count) { eof = true; break; }
        if (escaped) {
            escaped = false;
            // OSH read without -r discards a backslash-newline pair.
            if (character == '\n') continue;
            result ~= '\\';
            result ~= character;
        } else if (allowEscape && character == '\\') {
            escaped = true;
            // The reference does not count an escape introducer against -n;
            // only the escaped character counts, unless it is a newline.
            continue;
        } else if (cast(ubyte)character == delimiter) {
            break;
        } else if (character != '\0') {
            // The original _ReadPortion ignores NUL except as a delimiter.
            result ~= character;
        }
        ++charactersRead;
    }
    return result;
}


unittest {
    auto input = File.tmpfile();
    input.write("first\r\nlast\0byte");
    input.rewind();
    bool end;
    assert(readRawLine(input, end) == "first\r" && !end);
    // A descriptor reader must still see the first following byte: this
    // catches accidental stdio read-ahead in readRawLine.
    assert(readInputBytes(input, 1) == "l");
    assert(readRawLine(input, end) == "ast\0byte" && !end);
    assert(readRawLine(input, end) == "" && end);
    input.rewind();
    assert(readInputBytes(input, 3) == "fir");
    assert(readInputBytes(input) == "st\r\nlast\0byte");
}
