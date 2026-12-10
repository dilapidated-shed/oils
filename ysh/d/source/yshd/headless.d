module yshd.headless;

import core.stdc.errno : errno, EINTR;
import core.stdc.stdio : clearerr, fflush;
import core.sys.posix.fcntl : fcntl, F_DUPFD, F_SETFD, FD_CLOEXEC;
import core.sys.posix.sys.socket : CMSG_DATA, CMSG_FIRSTHDR, CMSG_LEN, CMSG_NXTHDR,
    CMSG_SPACE, cmsghdr, iovec, msghdr, recvmsg, send, MSG_CTRUNC, SCM_RIGHTS, SOL_SOCKET;
import socket = core.sys.posix.sys.socket;
import core.sys.posix.unistd : close, dup2, getpid, read;
import std.array : appender;
import std.conv : to;
import std.exception : ErrnoException;
import std.stdio : stdin, stdout, stderr;
import std.string : indexOf;

import yshd.help_resources : resourcePathRepr;
import yshd.state : DescriptorScope, Memory;

private class ProtocolError : Exception {
    this(string message) { super(message); }
}

private enum evalDescriptorCount = 3;

private void closeOnExec(int descriptor) {
    if (fcntl(descriptor, F_SETFD, FD_CLOEXEC) < 0)
        throw new ErrnoException("FANOS: setting close-on-exec");
}

private bool bindDescriptor(int source, int destination) {
    while (dup2(source, destination) < 0) {
        if (errno != EINTR) return false;
    }
    return true;
}

private void log(Memory mem, string message) {
    mem.diagnostic("[FANOS] " ~ message);
}

private bool readByte(out char result) {
    while (true) {
        auto count = read(0, &result, 1);
        if (count >= 0) return count == 1;
        if (errno != EINTR) throw new ErrnoException("FANOS: reading control socket");
    }
}

// SCM_RIGHTS accompanies the payload, not the netstring length or separator.
// Collect the descriptors even when the message will be rejected so the caller
// can close them on every path. The kernel closes descriptors lost to truncation.
private void receiveDescriptors(ref msghdr message, ref int[] descriptors) {
    for (auto control = CMSG_FIRSTHDR(&message); control !is null;
            control = CMSG_NXTHDR(&message, control)) {
        if (control.cmsg_level != SOL_SOCKET || control.cmsg_type != SCM_RIGHTS)
            continue;
        auto bytes = control.cmsg_len - CMSG_LEN(0);
        auto received = cast(int*)CMSG_DATA(control);
        descriptors ~= received[0 .. bytes / int.sizeof];
    }
    if ((message.msg_flags & MSG_CTRUNC) || descriptors.length > evalDescriptorCount)
        throw new ProtocolError("Expected 3 file descriptors");
}

private bool receiveMessage(out string payload, ref int[] descriptors) {
    size_t size;
    char character;
    if (!readByte(character)) return false;
    if (character < '0' || character > '9') throw new ProtocolError("Expected netstring length");
    for (int digits; character >= '0' && character <= '9'; ++digits) {
        if (digits == 9) throw new ProtocolError("Expected : after netstring length");
        size = size * 10 + (character - '0');
        if (!readByte(character)) throw new ProtocolError("Unexpected EOF");
    }
    if (character != ':') throw new ProtocolError("Expected : after netstring length");

    auto contents = appender!string();
    char[16384] buffer;
    union ControlBuffer {
        ubyte[CMSG_SPACE(evalDescriptorCount * int.sizeof)] bytes;
        cmsghdr alignment;
    }
    while (size != 0) {
        ControlBuffer control;
        iovec field;
        field.iov_base = buffer.ptr;
        field.iov_len = size < buffer.length ? size : buffer.length;
        msghdr message;
        message.msg_iov = &field;
        message.msg_iovlen = 1;
        message.msg_control = control.bytes.ptr;
        message.msg_controllen = control.bytes.length;
        auto count = recvmsg(0, &message, 0);
        if (count < 0) {
            if (errno == EINTR) continue;
            throw new ErrnoException("FANOS: receiving payload");
        }
        if (count == 0) throw new ProtocolError("Unexpected EOF");
        receiveDescriptors(message, descriptors);
        contents.put(buffer[0 .. count]);
        size -= count;
    }
    if (!readByte(character)) throw new ProtocolError("Unexpected EOF");
    if (character != ',') throw new ProtocolError("Expected ,");
    payload = contents.data;
    return true;
}

private void sendMessage(string payload) {
    static if (__traits(compiles, socket.MSG_NOSIGNAL)) enum sendFlags = socket.MSG_NOSIGNAL;
    else enum sendFlags = 0;
    auto pending = to!string(payload.length) ~ ":" ~ payload ~ ",";
    while (pending.length) {
        auto count = send(1, pending.ptr, pending.length, sendFlags);
        if (count < 0) {
            if (errno == EINTR) continue;
            throw new ErrnoException("FANOS: writing control socket");
        }
        pending = pending[count .. $];
    }
}

private void evaluateWithDescriptors(Memory mem, int[] descriptors,
        string source, scope void delegate(string) evaluate) {
    int[evalDescriptorCount] saved = -1;
    auto streams = new DescriptorScope(mem);
    scope (exit) {
        streams.finish();
        foreach (descriptor, original; saved) {
            if (original < 0) continue;
            bindDescriptor(original, cast(int)descriptor);
            close(original);
        }
        clearerr(stdin.getFP());
        clearerr(stdout.getFP());
        clearerr(stderr.getFP());
    }
    stdout.flush();
    stderr.flush();
    foreach (descriptor; 0 .. evalDescriptorCount) {
        streams.save(descriptor);
        saved[descriptor] = fcntl(descriptor, F_DUPFD, 100);
        if (saved[descriptor] < 0) throw new ErrnoException("FANOS: saving standard descriptor");
        closeOnExec(saved[descriptor]);
    }
    foreach (descriptor, received; descriptors)
        if (!bindDescriptor(received, cast(int)descriptor))
            throw new ErrnoException("FANOS: binding standard descriptor");
    mem.inputFile = stdin;
    mem.outputFile = stdout;
    mem.errorFile = stderr;

    // Even exit and parse failures unwind before the control socket is used.
    // Flush these actual stdio streams while the request still owns them.
    scope (exit) {
        fflush(stdout.getFP());
        fflush(stderr.getFP());
    }
    evaluate(source);
}

/// core/main_loop.py:Headless serves the persistent shell over a Unix socket
/// supplied by the caller on stdin and stdout. Commands never own the server's
/// control descriptors and use the request's SCM_RIGHTS for their stdio.
int runHeadless(Memory mem, scope void delegate(string) evaluate) {
    log(mem, "Connect stdin and stdout to one end of socketpair() and send control messages.  " ~
        "osh writes debug messages (like this one) to stderr.");
    try {
        while (true) {
            string reply;
            if (!serveRequest(mem, evaluate, reply)) return 0;
            sendMessage("OK " ~ reply);
        }
    } catch (ProtocolError error) {
        sendMessage("ERROR " ~ error.msg);
        return 1;
    }
}

private bool serveRequest(Memory mem, scope void delegate(string) evaluate, out string reply) {
    int[] descriptors;
    scope (exit) foreach (descriptor; descriptors) close(descriptor);
    string payload;
    try {
        if (!receiveMessage(payload, descriptors)) {
            log(mem, "EOF received");
            return false;
        }
    } catch (ProtocolError error) {
        log(mem, "protocol error: " ~ error.msg);
        throw error;
    }
    foreach (descriptor; descriptors) closeOnExec(descriptor);
    log(mem, "received blob " ~ resourcePathRepr(payload));
    auto separator = payload.indexOf(' ');
    auto command = separator < 0 ? payload : payload[0 .. separator];
    switch (command) {
    case "GETPID":
        reply = to!string(getpid());
        break;
    case "EVAL":
        if (descriptors.length != evalDescriptorCount)
            throw new ProtocolError("Expected 3 file descriptors");
        foreach (descriptor; descriptors) log(mem, "received descriptor " ~ to!string(descriptor));
        evaluateWithDescriptors(mem, descriptors, separator < 0 ? null : payload[separator + 1 .. $], evaluate);
        break;
    case "PARSE":
        reply = "TODO:PARSE";
        break;
    default:
        auto message = "Invalid command " ~ resourcePathRepr(command);
        log(mem, message);
        throw new ProtocolError(message);
    }
    return true;
}
