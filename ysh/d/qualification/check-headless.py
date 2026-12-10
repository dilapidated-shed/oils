#!/usr/bin/env python3
"""Exercise the FANOS server through paired Unix sockets and real descriptors."""

import argparse
import array
from contextlib import contextmanager
from pathlib import Path
import socket
import subprocess
import tempfile


@contextmanager
def server(binary, *flags):
    client, server_socket = socket.socketpair()
    with client, server_socket, tempfile.TemporaryFile() as diagnostic:
        client.settimeout(5)
        child = subprocess.Popen(
            [binary, "--headless", *flags],
            stdin=server_socket, stdout=server_socket, stderr=diagnostic,
        )
        server_socket.close()
        try:
            yield client, child
        except BaseException:
            child.kill()
            child.wait()
            diagnostic.seek(0)
            print(diagnostic.read().decode("utf-8", errors="replace"))
            raise
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()


def request(client, message, descriptors=()):
    client.sendall(b"%d:" % len(message))
    if descriptors:
        rights = [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", descriptors))]
        written = client.sendmsg([message], rights)
        message = message[written:]
    client.sendall(message + b",")
    return response(client)


def response(client):
    length = unframed(client, b":")
    if length is None:
        return None
    assert length.isdigit(), length
    # File wrapper may read ahead. Each request receives exactly one netstring,
    # and the client sends requests serially, so no bytes can be lost.
    with client.makefile("rb") as wire:
        payload = wire.read(int(length))
        assert len(payload) == int(length), payload
        assert wire.read(1) == b","
    return payload


def unframed(client, separator):
    data = bytearray()
    while True:
        byte = client.recv(1)
        if byte == separator:
            return bytes(data)
        if not byte:
            assert not data, data
            return None
        data += byte


def as_bytes(stream):
    stream.seek(0)
    data = stream.read()
    stream.seek(0)
    stream.truncate()
    return data


def paired_contract(binary):
    with tempfile.TemporaryDirectory() as work:
        rc = Path(work) / "rc.grease"
        rc.write_text("var startup = 'ready'\n")
        with server(binary, "--rcfile", str(rc), "--rcdir", work + "/absent") as (client, child):
            with (tempfile.TemporaryFile() as input_stream,
                  tempfile.TemporaryFile() as output,
                  tempfile.TemporaryFile() as error):
                input_stream.write(b"incoming\nexternal\n")
                input_stream.seek(0)
                descriptors = [input_stream.fileno(), output.fileno(), error.fileno()]

                def evaluate(source, stdout=b"", stderr=b"", reply=b"OK "):
                    assert request(client, b"EVAL " + source, descriptors) == reply, source
                    actual, diagnostic = as_bytes(output), as_bytes(error)
                    assert actual == stdout, (source, actual, stdout, diagnostic)
                    if stderr:
                        assert stderr in diagnostic, (source, diagnostic)
                    else:
                        assert not diagnostic, (source, diagnostic)

                assert request(client, b"GETPID") == b"OK %d" % child.pid
                assert request(client, b"PARSE echo untouched") == b"OK TODO:PARSE"
                evaluate(b"echo $startup; var count = 41", b"ready\n")
                evaluate(b"setvar count += 1; echo $count", b"42\n")
                evaluate(b"read --raw-line; echo $_reply; cat", b"incoming\nexternal\n")
                evaluate(b"echo first\necho second\n", b"first\nsecond\n")
                evaluate(b"sh -c 'echo child-out; echo child-error >&2'", b"child-out\n", b"child-error\n")
                evaluate(b"return 7; echo unreachable")
                evaluate(b"# no commands")
                evaluate(b"var =", stderr=b"var")
                evaluate(b"echo unreachable; echo >", stderr=b"Invalid token after redirect operator")
                evaluate(b"echo $?", b"7\n")
                evaluate(b"echo earlier\necho >", b"earlier\n", stderr=b"Invalid token after redirect operator")
                evaluate(b"return 7")
                evaluate(b"echo $?", b"7\n")
                evaluate(b"false\necho unreachable", stderr=b"Command failed with status 1")
                evaluate(b"echo $?", b"1\n")
                evaluate(b"exit 23", reply=None)
                assert child.wait(timeout=5) == 23

    with server(binary, "--norc") as (client, child):
        client.shutdown(socket.SHUT_WR)
        assert response(client) is None
        assert child.wait(timeout=5) == 0

    rejected = [
        (b"?", b"ERROR Expected netstring length"),
        (b"3;", b"ERROR Expected : after netstring length"),
        (b"2:XY.", b"ERROR Expected ,"),
        (b"3", b"ERROR Unexpected EOF"),
        (b"7:UNKNOWN,", b"ERROR Invalid command 'UNKNOWN'"),
        (b"4:EVAL,", b"ERROR Expected 3 file descriptors"),
    ]
    for query, expected in rejected:
        with server(binary, "--norc") as (client, child):
            client.sendall(query)
            client.shutdown(socket.SHUT_WR)
            assert response(client) == expected, query
            assert child.wait(timeout=5) == 1


def native_descriptor_contract(binary):
    # A request spanning multiple reads may carry the descriptors only once.
    with server(binary, "--norc") as (client, child):
        with (tempfile.TemporaryFile() as input_stream,
              tempfile.TemporaryFile() as output,
              tempfile.TemporaryFile() as error):
            descriptors = [input_stream.fileno(), output.fileno(), error.fileno()]
            assert request(client, b"GETPID") == b"OK %d" % child.pid
            own_descriptors = Path(f"/proc/{child.pid}/fd")
            before = sorted(own_descriptors.iterdir())
            large_request = b"EVAL echo fragmented #" + b"x" * 20000
            assert request(client, large_request, descriptors) == b"OK "
            assert as_bytes(output) == b"fragmented\n"
            assert not as_bytes(error)
            # Accept the installed example client's descriptors on GETPID
            # without retaining any of them for later requests.
            assert request(client, b"GETPID", descriptors) == b"OK %d" % child.pid
            assert request(client, b"GETPID") == b"OK %d" % child.pid
            assert sorted(own_descriptors.iterdir()) == before
            assert request(client, b"EVAL echo wrong", descriptors[:2]) == b"ERROR Expected 3 file descriptors"
            assert child.wait(timeout=5) == 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("native", type=Path)
    parser.add_argument("--reference", type=Path, default=Path("bin/ysh"))
    args = parser.parse_args()
    paired_contract(args.reference.resolve())
    paired_contract(args.native.resolve())
    native_descriptor_contract(args.native.resolve())
    print("headless FANOS: paired control frames, state and stdio, native descriptor lifetime passed")


if __name__ == "__main__":
    main()
