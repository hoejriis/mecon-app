#!/usr/bin/env python3
"""A fake MeshCore companion on TCP, for the app's `--wifi-connect` launch argument.

It speaks enough of the companion frame protocol for the app to pair, sync a contact list and one
channel, send a message and get its acknowledgement, and receive direct and channel messages that
you inject. Nothing is transmitted anywhere. Frame layouts follow MeshCore/Sources/MeshCore
(WiFiFrameCodec, PacketBuilder, PacketParser).

    scripts/fake_companion.py --port 5000 --control-port 5001 [--command-file FILE]

Commands are one JSON object per line, on the control port or appended to the command file:

    {"cmd": "direct", "from": "Bob", "text": "hello"}
    {"cmd": "channel", "channel": 0, "from": "Bob", "text": "hello all"}
    {"cmd": "status"}

The first stdout line is `listening <port> <control port>` (port 0 picks a free one). Every
command from the app and every injection is logged to stderr, without message text.
"""

import argparse
import hashlib
import json
import os
import socket
import socketserver
import struct
import sys
import threading
import time

FROM_APP = 0x3C  # '<'
TO_APP = 0x3E  # '>'

# Command codes (PacketCodes.swift, CommandCode).
APP_START = 0x01
SEND_MESSAGE = 0x02
SEND_CHANNEL_MESSAGE = 0x03
GET_CONTACTS = 0x04
GET_TIME = 0x05
SET_TIME = 0x06
GET_MESSAGE = 0x0A
GET_BATTERY = 0x14
DEVICE_QUERY = 0x16
GET_CONTACT_BY_KEY = 0x1E
GET_CHANNEL = 0x1F
SET_FLOOD_SCOPE = 0x36
GET_AUTO_ADD_CONFIG = 0x3B

# Response codes (ResponseCode).
OK = 0x00
ERROR = 0x01
CONTACT_START = 0x02
CONTACT = 0x03
CONTACT_END = 0x04
SELF_INFO = 0x05
MESSAGE_SENT = 0x06
CURRENT_TIME = 0x09
NO_MORE_MESSAGES = 0x0A
BATTERY = 0x0C
DEVICE_INFO = 0x0D
DIRECT_MESSAGE_V3 = 0x10
CHANNEL_MESSAGE_V3 = 0x11
CHANNEL_INFO = 0x12
AUTO_ADD_CONFIG = 0x19
ACK = 0x82
MESSAGES_WAITING = 0x83

UNSUPPORTED_COMMAND = 1
NOT_FOUND = 2

FIRMWARE_VERSION = 9
MAX_CHANNELS = 8
# The largest frame payload of the protocol (PacketBuilder.maxFrameSize).
MAX_FRAME_BYTES = 176
# The longest message body (ProtocolLimits.maxMessageLength); either incoming frame still fits.
MAX_TEXT_BYTES = 160
# A deliberately non-public placeholder, so nothing copied from here lands on a public channel.
RADIO_KHZ = 869525
RADIO_BANDWIDTH_HZ = 125000
RADIO_SPREADING_FACTOR = 9
RADIO_CODING_RATE = 5
DEVICE_NAME = "Fake Companion"
CHANNEL_NAME = "Fake Channel"
CHANNEL_SECRET = hashlib.sha256(b"fake companion channel").digest()[:16]
CONTACT_NAMES = ("Alice", "Bob")


def public_key(name):
    """A stable, meaningless 32-byte key for a fake node."""
    return hashlib.sha256(("fake companion " + name).encode("utf-8")).digest()


def fixed(text, size):
    """`text` as a null-padded field of `size` bytes, always null-terminated."""
    return text.encode("utf-8")[: size - 1].ljust(size, b"\0")


def frame(payload, delimiter=TO_APP):
    return struct.pack("<BH", delimiter, len(payload)) + payload


class FrameDecoder:
    """Extracts payloads from a byte stream, skipping bytes before a delimiter.

    A header declaring more than `MAX_FRAME_BYTES` is not a frame: its delimiter is dropped and
    the next one is tried, so junk never stalls the stream or grows the buffer.
    """

    def __init__(self, delimiter=FROM_APP):
        self.delimiter = delimiter
        self.buffer = b""

    def feed(self, data):
        self.buffer += data
        frames = []
        while True:
            start = self.buffer.find(bytes([self.delimiter]))
            self.buffer = b"" if start < 0 else self.buffer[start:]
            if len(self.buffer) < 3:
                return frames
            length = struct.unpack_from("<H", self.buffer, 1)[0]
            if length > MAX_FRAME_BYTES:
                self.buffer = self.buffer[1:]
                continue
            if len(self.buffer) < 3 + length:
                return frames
            frames.append(self.buffer[3 : 3 + length])
            self.buffer = self.buffer[3 + length :]


def expected_ack(timestamp, attempt, text, sender_key):
    """The code firmware derives for a direct message (AckCodeBuilder.swift)."""
    data = struct.pack("<IB", timestamp, attempt & 0x03) + text + sender_key
    return hashlib.sha256(data).digest()[:4]


class Companion:
    """The radio's state and the reply to each command. Holds no sockets."""

    def __init__(self, clock=time.time, log=None):
        self.clock = clock
        self.log = log or (lambda line: None)
        self.self_key = public_key(DEVICE_NAME)
        self.contacts = {name: public_key(name) for name in CONTACT_NAMES}
        self.queue = []
        self.sent = []
        self.lock = threading.Lock()

    def now(self):
        return int(self.clock())

    def self_info(self):
        return (
            struct.pack("<BBbb", SELF_INFO, 1, 14, 22)
            + self.self_key
            + struct.pack(
                "<iiBBBBIIBB", 0, 0, 0, 0, 0, 0,
                RADIO_KHZ, RADIO_BANDWIDTH_HZ, RADIO_SPREADING_FACTOR, RADIO_CODING_RATE,
            )
            + DEVICE_NAME.encode("utf-8")
        )

    def device_info(self):
        return (
            struct.pack("<BBBBI", DEVICE_INFO, FIRMWARE_VERSION, 50, MAX_CHANNELS, 0)
            + fixed("fake", 12)
            + fixed(DEVICE_NAME, 40)
            + fixed("v1.0.0-fake", 20)
            + b"\0"  # client repeat off
        )

    def contact(self, name):
        return (
            struct.pack("<B", CONTACT)
            + self.contacts[name]
            + struct.pack("<BBB", 1, 0, 0xFF)  # chat node, no flags, flood path
            + bytes(64)
            + fixed(name, 32)
            + struct.pack("<IiiI", self.now() - 60, 0, 0, self.now() - 60)
        )

    def contact_list(self):
        replies = [struct.pack("<BI", CONTACT_START, len(self.contacts))]
        replies += [self.contact(name) for name in self.contacts]
        replies.append(struct.pack("<BI", CONTACT_END, self.now()))
        return replies

    def channel_info(self, index):
        configured = index == 0
        name = CHANNEL_NAME if configured else ""
        secret = CHANNEL_SECRET if configured else bytes(16)
        return struct.pack("<BB", CHANNEL_INFO, index) + fixed(name, 32) + secret

    def send_direct(self, command):
        if len(command) < 13:
            return [error(UNSUPPORTED_COMMAND)]
        text_type, attempt, timestamp = struct.unpack_from("<BBI", command, 1)
        prefix, text = command[7:13], command[13:]
        if not any(key.startswith(prefix) for key in self.contacts.values()):
            return [error(NOT_FOUND)]
        ack = expected_ack(timestamp, attempt, text, self.self_key)
        with self.lock:
            self.sent.append({"kind": "direct", "to": prefix.hex(), "text": text.decode("utf-8", "replace")})
        self.log("direct message accepted, ack " + ack.hex())
        replies = [struct.pack("<BB", MESSAGE_SENT, 0) + ack + struct.pack("<I", 5000)]
        if text_type == 0:
            replies.append(struct.pack("<B", ACK) + ack + struct.pack("<I", 420))
        return replies

    def send_channel(self, command):
        if len(command) < 7:
            return [error(UNSUPPORTED_COMMAND)]
        with self.lock:
            self.sent.append(
                {"kind": "channel", "channel": command[2], "text": command[7:].decode("utf-8", "replace")}
            )
        return [bytes([OK])]

    def replies(self, command):
        """The frames that answer one command frame from the app."""
        if not command:
            return []
        code = command[0]
        if code == APP_START:
            return [self.self_info()]
        if code == DEVICE_QUERY:
            return [self.device_info()]
        if code == GET_TIME:
            return [struct.pack("<BI", CURRENT_TIME, self.now())]
        if code in (SET_TIME, SET_FLOOD_SCOPE):
            return [bytes([OK])]
        if code == GET_CONTACTS:
            return self.contact_list()
        if code == GET_CONTACT_BY_KEY:
            for name, key in self.contacts.items():
                if command[1:33] == key:
                    return [self.contact(name)]
            return [error(NOT_FOUND)]
        if code == GET_CHANNEL and len(command) >= 2:
            if command[1] >= MAX_CHANNELS:
                return [error(NOT_FOUND)]
            return [self.channel_info(command[1])]
        if code == GET_BATTERY:
            return [struct.pack("<BHII", BATTERY, 4100, 12, 1024)]
        if code == GET_AUTO_ADD_CONFIG:
            return [struct.pack("<BBB", AUTO_ADD_CONFIG, 0, 0)]
        if code == SEND_MESSAGE:
            return self.send_direct(command)
        if code == SEND_CHANNEL_MESSAGE:
            return self.send_channel(command)
        if code == GET_MESSAGE:
            with self.lock:
                return [self.queue.pop(0) if self.queue else bytes([NO_MORE_MESSAGES])]
        self.log("unsupported command 0x%02x" % code)
        return [error(UNSUPPORTED_COMMAND)]

    def direct_message(self, sender, text):
        return (
            struct.pack("<BbBB", DIRECT_MESSAGE_V3, 24, 0, 0)
            + self.contacts[sender][:6]
            + struct.pack("<BBI", 0xFF, 0, self.now())
            + text.encode("utf-8")
        )

    def channel_message(self, channel, sender, text):
        return (
            struct.pack("<BbBBBBBI", CHANNEL_MESSAGE_V3, 24, 0, 0, channel, 0xFF, 0, self.now())
            + (sender + ": " + text).encode("utf-8")
        )

    @staticmethod
    def check_length(body):
        if len(body.encode("utf-8")) > MAX_TEXT_BYTES:
            raise ValueError("message longer than %d bytes" % MAX_TEXT_BYTES)

    def inject(self, request):
        """Queues an incoming message. Returns whether the app has something to fetch."""
        kind = request.get("cmd")
        if kind == "direct":
            sender = request.get("from", CONTACT_NAMES[0])
            if sender not in self.contacts:
                raise ValueError("unknown contact: %s" % sender)
            text = request["text"]
            self.check_length(text)
            payload = self.direct_message(sender, text)
        elif kind == "channel":
            channel = int(request.get("channel", 0))
            if not 0 <= channel < MAX_CHANNELS:
                raise ValueError("channel must be 0 to %d" % (MAX_CHANNELS - 1))
            sender, text = request.get("from", CONTACT_NAMES[0]), request["text"]
            self.check_length(sender + ": " + text)
            payload = self.channel_message(channel, sender, text)
        else:
            raise ValueError("unknown command: %s" % kind)
        with self.lock:
            self.queue.append(payload)
        self.log("queued an incoming %s message" % kind)
        return True


def error(code):
    return struct.pack("<BB", ERROR, code)


class Server:
    """The app port and the control port around one `Companion`."""

    def __init__(self, companion, host="127.0.0.1", port=0, control_port=0):
        self.companion = companion
        self.clients = {}
        self.clients_lock = threading.Lock()
        server = self

        class App(socketserver.BaseRequestHandler):
            def handle(self):
                server.serve_app(self.request)

        class Control(socketserver.StreamRequestHandler):
            def handle(self):
                for line in self.rfile:
                    if line.strip():
                        self.wfile.write((json.dumps(server.command(line)) + "\n").encode("utf-8"))

        class Threading(socketserver.ThreadingMixIn, socketserver.TCPServer):
            daemon_threads = True
            allow_reuse_address = True

        self.app = Threading((host, port), App)
        self.control = Threading((host, control_port), Control)

    @property
    def port(self):
        return self.app.server_address[1]

    @property
    def control_port(self):
        return self.control.server_address[1]

    def start(self):
        for listener in (self.app, self.control):
            threading.Thread(target=listener.serve_forever, daemon=True).start()

    def stop(self):
        for listener in (self.app, self.control):
            listener.shutdown()
            listener.server_close()
        with self.clients_lock:
            for connection in self.clients:
                try:
                    connection.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass

    def serve_app(self, connection):
        write_lock = threading.Lock()
        with self.clients_lock:
            self.clients[connection] = write_lock
        self.companion.log("app connected")
        decoder = FrameDecoder()
        try:
            while True:
                data = connection.recv(4096)
                if not data:
                    break
                for command in decoder.feed(data):
                    self.companion.log("command 0x%02x" % (command[0] if command else 0))
                    for reply in self.companion.replies(command):
                        # A radio's acknowledgement arrives after the send was accepted.
                        if reply[:1] == bytes([ACK]):
                            time.sleep(0.2)
                        with write_lock:
                            connection.sendall(frame(reply))
        except OSError:
            pass
        finally:
            with self.clients_lock:
                self.clients.pop(connection, None)
            self.companion.log("app disconnected")

    def push(self, payload):
        with self.clients_lock:
            clients = list(self.clients.items())
        for connection, write_lock in clients:
            try:
                with write_lock:
                    connection.sendall(frame(payload))
            except OSError:
                pass

    def command(self, line):
        """Runs one control command and returns the JSON reply."""
        try:
            request = json.loads(line)
            if request.get("cmd") == "status":
                with self.companion.lock:
                    sent, queued = list(self.companion.sent), len(self.companion.queue)
                with self.clients_lock:
                    connected = len(self.clients)
                return {"ok": True, "connected": connected, "sent": sent, "queued": queued}
            self.companion.inject(request)
            self.push(bytes([MESSAGES_WAITING]))
            return {"ok": True}
        except (
            ValueError, KeyError, TypeError, AttributeError, OverflowError, RecursionError, struct.error
        ) as failure:
            return {"ok": False, "error": str(failure)}


def follow(path, server, stop, interval=0.2):
    """Runs each complete line appended to `path` as a control command."""
    offset, pending = 0, b""
    while not stop.wait(interval):
        try:
            with open(path, "rb") as commands:
                if commands.seek(0, os.SEEK_END) < offset:  # truncated: start over
                    offset, pending = 0, b""
                commands.seek(offset)
                data = commands.read()
        except FileNotFoundError:
            continue
        offset += len(data)
        *lines, pending = (pending + data).split(b"\n")
        for line in lines:
            if line.strip():
                server.companion.log("command file: %s" % json.dumps(server.command(line)))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=5000)
    parser.add_argument("--control-port", type=int, default=0)
    parser.add_argument("--command-file")
    args = parser.parse_args(argv)

    companion = Companion(log=lambda line: print(line, file=sys.stderr, flush=True))
    server = Server(companion, args.host, args.port, args.control_port)
    server.start()
    print("listening %d %d" % (server.port, server.control_port), flush=True)
    stop = threading.Event()
    try:
        if args.command_file:
            follow(args.command_file, server, stop)
        else:
            stop.wait()
    except KeyboardInterrupt:
        pass
    finally:
        server.stop()
    return 0


if __name__ == "__main__":
    sys.exit(main())
