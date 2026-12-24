"""The Mac app's bridge: one JSON line per command and event, without a viewer."""
import io
import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "mac"))
from bridge import Bridge, with_book_names  # noqa: E402


class FakeController:
    def __init__(self, events=()):
        self.calls, self.events = [], list(events)

    def poll_events(self):
        events, self.events = self.events, []
        return events

    def close(self, timeout):
        self.calls.append(("close",))
        return True

    def __getattr__(self, name):
        return lambda *args, **kwargs: self.calls.append((name, args, kwargs))


def run(lines, events=()):
    controller, wire = FakeController(events), io.StringIO()
    Bridge(controller, wire).run([json.dumps(line) if isinstance(line, dict) else line for line in lines])
    return controller, [json.loads(line) for line in wire.getvalue().splitlines()]


class BridgeTests(unittest.TestCase):
    def test_commands_reach_the_core_and_end_of_input_closes_it(self):
        controller, events = run([
            {"cmd": "start", "pdf": True, "epub": False, "output": "/o", "captures": "/c"},
            {"cmd": "set_features", "pdf": False, "epub": True}, {"cmd": "stop"},
        ])
        self.assertEqual(controller.calls, [
            ("start", (True, False), {"output_dir": "/o", "capture_dir": "/c"}),
            ("set_features", (False, True), {}), ("stop", (), {}), ("close",)])
        self.assertEqual((events[0]["type"], events[-1]), ("ready", {"type": "bye", "clean": True}))

    def test_a_bad_command_is_reported_and_the_next_one_still_works(self):
        controller, events = run(["not json", "[]", {"cmd": "fly"}, {"cmd": "start"}, {"cmd": "stop"}])
        self.assertEqual(sum(e["type"] == "command_error" for e in events), 4)
        self.assertIn(("stop", (), {}), controller.calls)

    def test_a_pdf_that_cannot_be_bound_is_answered_with_an_error(self):
        _, events = run([{"cmd": "bind_pdf", "path": "/nowhere", "output": "/nowhere/book.pdf"}])
        self.assertEqual([(e["type"], e.get("level")) for e in events], [("ready", None), ("log", "ERROR"), ("bye", None)])

    def test_cover_is_sent_once_until_it_changes(self):
        def shot(data):
            return {"type": "structure", "snapshot": {"capture_dir": "/a", "cover": {"status": "ok", "preview": data}}}
        _, events = run([], [shot(b"1"), shot(b"1"), shot(b"2")])
        covers = [e["snapshot"]["cover"] for e in events if e["type"] == "structure"]
        self.assertEqual([c["preview"] for c in covers], ["MQ==", None, "Mg=="])
        self.assertTrue(covers[1]["unchanged"])


class BookNameTests(unittest.TestCase):
    def attach(self, broken=False):
        """The core's connection with a second script beside it; returns what the app was told."""
        test, told = self, []

        class Script:
            def __init__(self, source):
                test.assertIn("PDFViewer", source)

            def on(self, _, handler):
                self.handler = handler

            def load(self):
                if broken:
                    raise RuntimeError("no")

        class Transport:
            def attach(self, *args, **kwargs):
                self.session = type("Session", (), {"create_script": staticmethod(Script)})()
                return {"answer": args}

        transport = with_book_names(Transport, told.append)()
        self.assertEqual(transport.attach(1, 2), {"answer": (1, 2)})
        return transport, told

    def test_the_viewers_title_and_author_reach_the_app(self):
        transport, told = self.attach()
        say = transport.book_script.handler
        say({"type": "send", "payload": {"event": "book_ready"}}, None)
        say({"type": "send", "payload": {"event": "book", "title": "가", "author": None}}, None)
        self.assertEqual(told, [{"type": "book", "title": "가", "author": ""}])

    def test_a_failing_title_script_leaves_the_connection_alone(self):
        _, told = self.attach(broken=True)
        self.assertEqual([(e["type"], e["level"]) for e in told], [("log", "WARNING")])
        transport, told = self.attach()
        transport.book_script.handler({"type": "error", "description": "x"}, None)
        transport.book_script.handler({"type": "send", "payload": {"event": "book_error", "message": "y"}}, None)
        self.assertEqual([e["message"][-1] for e in told], ["x", "y"])


if __name__ == "__main__":
    unittest.main()
