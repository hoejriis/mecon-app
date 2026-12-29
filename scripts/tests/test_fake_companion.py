"""scripts/fake_companion.py: framing, pairing replies, contacts, send and acknowledgement, injection."""

import hashlib
import json
import os
import socket
import struct
import sys
import tempfile
import threading
import time
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import fake_companion as fake  # noqa: E402


class Framing(unittest.TestCase):
    def test_round_trip_in_pieces_and_after_junk(self):
        payloads = [b"\x01\x03", b"", bytes(fake.MAX_FRAME_BYTES)]
        stream = b"junk" + b"".join(fake.frame(p, fake.FROM_APP) for p in payloads)
        decoder = fake.FrameDecoder()
        out = []
        for index in range(len(stream)):
            out += decoder.feed(stream[index : index + 1])
        self.assertEqual(out, payloads)

    def test_a_stray_delimiter_does_not_stall_the_next_frame(self):
        decoder = fake.FrameDecoder()
        stream = b"<" + fake.frame(b"\x01\x03", fake.FROM_APP)
        self.assertEqual(decoder.feed(stream), [b"\x01\x03"])
        self.assertEqual(decoder.buffer, b"")

    def test_a_length_over_the_cap_is_discarded_up_to_the_next_frame(self):
        decoder = fake.FrameDecoder()
        over = struct.pack("<BH", fake.FROM_APP, fake.MAX_FRAME_BYTES + 1)
        self.assertEqual(decoder.feed(over + bytes(1000)), [])
        self.assertEqual(decoder.buffer, b"")
        self.assertEqual(decoder.feed(over + b"junk" + fake.frame(b"ok", fake.FROM_APP)), [b"ok"])

    def test_header_is_delimiter_and_little_endian_length(self):
        self.assertEqual(fake.frame(bytes(258))[:3], b">\x02\x01")


class Replies(unittest.TestCase):
    def setUp(self):
        self.companion = fake.Companion(clock=lambda: 1_700_000_000)

    def one(self, command):
        replies = self.companion.replies(command)
        self.assertEqual(len(replies), 1)
        return replies[0]

    def test_pairing_gives_self_info_and_device_info(self):
        info = self.one(bytes([fake.APP_START, 3]) + b"      MCore")
        self.assertEqual(info[0], fake.SELF_INFO)
        payload = info[1:]
        self.assertGreaterEqual(len(payload), 57)
        self.assertEqual(payload[3:35], self.companion.self_key)
        self.assertEqual(struct.unpack_from("<II", payload, 47), (869525, 125000))
        self.assertEqual(payload[57:].decode(), fake.DEVICE_NAME)

        device = self.one(bytes([fake.DEVICE_QUERY, 3]))
        self.assertEqual(device[0], fake.DEVICE_INFO)
        self.assertEqual(device[1], fake.FIRMWARE_VERSION)
        # PacketSize.deviceInfoV3Full, then the client repeat byte.
        self.assertEqual(len(device) - 1, 79 + 1)

    def test_contact_list_is_framed_by_start_and_end(self):
        replies = self.companion.replies(bytes([fake.GET_CONTACTS]))
        self.assertEqual(replies[0], struct.pack("<BI", fake.CONTACT_START, 2))
        self.assertEqual(replies[-1], struct.pack("<BI", fake.CONTACT_END, 1_700_000_000))
        records = replies[1:-1]
        # PacketSize.contact is 147; the name field starts at offset 99.
        self.assertEqual([len(r) - 1 for r in records], [147, 147])
        self.assertEqual([r[100:132].rstrip(b"\0").decode() for r in records], ["Alice", "Bob"])

    def test_one_channel_is_configured(self):
        first = self.one(bytes([fake.GET_CHANNEL, 0]))
        self.assertEqual(len(first) - 1, 49)
        self.assertEqual(first[2:34].rstrip(b"\0").decode(), fake.CHANNEL_NAME)
        self.assertEqual(self.one(bytes([fake.GET_CHANNEL, 1]))[2:], bytes(48))
        self.assertEqual(self.one(bytes([fake.GET_CHANNEL, fake.MAX_CHANNELS]))[0], fake.ERROR)

    def test_send_is_accepted_then_acknowledged_with_the_apps_code(self):
        key = self.companion.contacts["Bob"]
        command = struct.pack("<BBBI", fake.SEND_MESSAGE, 0, 1, 1_700_000_001) + key[:6] + b"ping"
        sent, ack = self.companion.replies(command)
        code = hashlib.sha256(
            struct.pack("<IB", 1_700_000_001, 1) + b"ping" + self.companion.self_key
        ).digest()[:4]
        self.assertEqual(sent, bytes([fake.MESSAGE_SENT, 0]) + code + struct.pack("<I", 5000))
        self.assertEqual(ack[:5], bytes([fake.ACK]) + code)
        self.assertEqual(self.companion.sent[0]["text"], "ping")

    def test_send_to_an_unknown_contact_is_refused(self):
        command = struct.pack("<BBBI", fake.SEND_MESSAGE, 0, 0, 1) + bytes(6) + b"ping"
        self.assertEqual(self.one(command), bytes([fake.ERROR, fake.NOT_FOUND]))

    def test_injected_direct_and_channel_messages_are_fetched_in_order(self):
        self.assertEqual(self.one(bytes([fake.GET_MESSAGE])), bytes([fake.NO_MORE_MESSAGES]))
        self.companion.inject({"cmd": "direct", "from": "Alice", "text": "hi"})
        self.companion.inject({"cmd": "channel", "channel": 0, "from": "Bob", "text": "all"})
        direct = self.one(bytes([fake.GET_MESSAGE]))
        self.assertEqual(direct[0], fake.DIRECT_MESSAGE_V3)
        self.assertEqual(direct[4:10], self.companion.contacts["Alice"][:6])
        self.assertEqual(direct[16:], b"hi")
        channel = self.one(bytes([fake.GET_MESSAGE]))
        self.assertEqual(channel[0], fake.CHANNEL_MESSAGE_V3)
        self.assertEqual(channel[4], 0)
        self.assertEqual(channel[11:], b"Bob: all")
        self.assertEqual(self.one(bytes([fake.GET_MESSAGE])), bytes([fake.NO_MORE_MESSAGES]))

    def test_the_longest_message_fits_a_frame(self):
        text = "x" * fake.MAX_TEXT_BYTES
        self.companion.inject({"cmd": "direct", "text": text})
        self.companion.inject({"cmd": "channel", "text": text[len("Alice: ") :]})
        self.assertLessEqual(max(map(len, self.companion.queue)), fake.MAX_FRAME_BYTES)

    def test_unknown_command_is_an_error(self):
        self.assertEqual(self.one(b"\x7f"), bytes([fake.ERROR, fake.UNSUPPORTED_COMMAND]))


class Sockets(unittest.TestCase):
    def setUp(self):
        self.server = fake.Server(fake.Companion())
        self.server.start()
        self.addCleanup(self.server.stop)
        self.app = socket.create_connection(("127.0.0.1", self.server.port), timeout=5)
        self.addCleanup(self.app.close)
        self.decoder = fake.FrameDecoder(delimiter=fake.TO_APP)
        self.frames = []

    def send(self, payload):
        self.app.sendall(fake.frame(payload, fake.FROM_APP))

    def receive(self):
        while not self.frames:
            data = self.app.recv(4096)
            self.assertTrue(data, "the fake closed the connection")
            self.frames += self.decoder.feed(data)
        return self.frames.pop(0)

    def control(self, request):
        with socket.create_connection(("127.0.0.1", self.server.control_port), timeout=5) as control:
            control.sendall((json.dumps(request) + "\n").encode())
            return json.loads(control.makefile().readline())

    def test_control_port_injects_and_the_app_is_told(self):
        self.send(bytes([fake.APP_START, 3]))
        self.assertEqual(self.receive()[0], fake.SELF_INFO)
        self.assertEqual(self.control({"cmd": "direct", "text": "hi"}), {"ok": True})
        self.assertEqual(self.receive(), bytes([fake.MESSAGES_WAITING]))
        self.send(bytes([fake.GET_MESSAGE]))
        self.assertEqual(self.receive()[0], fake.DIRECT_MESSAGE_V3)
        status = self.control({"cmd": "status"})
        self.assertEqual((status["connected"], status["queued"], status["sent"]), (1, 0, []))

    def test_control_port_refuses_a_bad_command(self):
        self.assertFalse(self.control({"cmd": "direct", "from": "Nobody", "text": "hi"})["ok"])
        self.assertFalse(self.control({"cmd": "bogus"})["ok"])
        self.assertFalse(self.control(["not an object"])["ok"])

    def assert_refused_and_still_serving(self, line):
        reply = self.server.command(line)
        self.assertFalse(reply["ok"], reply)
        self.assertTrue(reply["error"])
        self.assertEqual(self.server.companion.queue, [])
        self.assertEqual(self.control({"cmd": "status"})["ok"], True)

    def test_a_channel_out_of_range_is_refused(self):
        for channel in ("256", "-1", str(fake.MAX_CHANNELS)):
            self.assert_refused_and_still_serving('{"cmd": "channel", "channel": %s, "text": "x"}' % channel)

    def test_an_infinite_channel_is_refused(self):
        self.assert_refused_and_still_serving('{"cmd": "channel", "channel": 1e999, "text": "x"}')

    def test_text_over_the_limit_is_refused(self):
        long = "x" * 70000
        self.assertFalse(self.control({"cmd": "direct", "text": long})["ok"])
        self.assert_refused_and_still_serving(json.dumps({"cmd": "direct", "text": long}))
        self.assert_refused_and_still_serving(json.dumps({"cmd": "channel", "text": long}))
        self.assert_refused_and_still_serving(json.dumps({"cmd": "channel", "from": long, "text": "x"}))

    def test_deeply_nested_json_is_refused(self):
        self.assert_refused_and_still_serving("[" * 100000)

    def follow_file(self, path):
        stop = threading.Event()
        follower = threading.Thread(target=fake.follow, args=(path, self.server, stop, 0.02))
        follower.start()
        self.addCleanup(follower.join, 5)
        self.addCleanup(stop.set)
        return follower

    def wait_for_queue(self, count):
        deadline = time.time() + 5
        while len(self.server.companion.queue) < count and time.time() < deadline:
            time.sleep(0.02)
        self.assertEqual(len(self.server.companion.queue), count)

    def test_command_file_survives_bad_commands(self):
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "commands")
            with open(path, "w") as commands:
                commands.write('{"cmd": "channel", "channel": 256, "text": "x"}\n')
                commands.write('{"cmd": "channel", "channel": 1e999, "text": "x"}\n')
                commands.write(json.dumps({"cmd": "direct", "text": "x" * 70000}) + "\n")
                commands.write('{"cmd": "direct", "text": "still here"}\n')
            follower = self.follow_file(path)
            self.wait_for_queue(1)
            self.assertTrue(follower.is_alive())

    def test_command_file_is_read_again_after_truncation(self):
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "commands")
            with open(path, "w") as commands:
                commands.write('{"cmd": "direct", "text": "a first, longer message"}\n')
            self.follow_file(path)
            self.wait_for_queue(1)
            with open(path, "w") as commands:
                commands.write('{"cmd": "direct", "text": "b"}\n')
            self.wait_for_queue(2)

    def test_command_file_injects_complete_lines(self):
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "commands")
            stop = threading.Event()
            follower = threading.Thread(target=fake.follow, args=(path, self.server, stop, 0.02))
            follower.start()
            try:
                with open(path, "w") as commands:
                    commands.write('{"cmd": "channel", "text"')
                    commands.flush()
                    time.sleep(0.1)
                    self.assertEqual(self.server.companion.queue, [])
                    commands.write(': "hi"}\n')
                deadline = time.time() + 5
                while not self.server.companion.queue and time.time() < deadline:
                    time.sleep(0.02)
                self.assertEqual(len(self.server.companion.queue), 1)
            finally:
                stop.set()
                follower.join(5)


if __name__ == "__main__":
    unittest.main()
