"""Stop Python networking before a dependency can resolve or contact a host."""
import json
import os
import socket
import sys
from threading import Lock
import traceback


def install(*, jsonl):
    for key in tuple(os.environ):
        if key.lower().endswith("_proxy"):
            del os.environ[key]
    for key in ("HF_HUB_OFFLINE", "TRANSFORMERS_OFFLINE", "HF_HUB_DISABLE_TELEMETRY",
                "ORT_DISABLE_TELEMETRY", "PIP_DISABLE_PIP_VERSION_CHECK"):
        os.environ[key] = "1"

    reporting = Lock()

    def deny(event, destination):
        # A dependency may catch exceptions or make requests on a background thread.
        # Write to the original protocol pipe even when its stdout is redirected.
        with reporting:
            try:
                stack = traceback.extract_stack()[:-1]
                caller = next((frame for frame in reversed(stack) if frame.filename != __file__), stack[-1])
                origin = next((frame for frame in stack if "/site-packages/" in frame.filename), caller)
                name = origin.filename.rsplit("/site-packages/", 1)[-1]
                if name == origin.filename:
                    name = name.rsplit("/", 1)[-1]
                detail = dict(code="ANALYSIS_NETWORK_FORBIDDEN",
                              message=f"转写不能联网。{name}:{origin.lineno}"
                                      f" 试图连接（{event}，{destination!r}）。")
                result = dict(kind="error", **detail) if jsonl else dict(error=detail)
                traceback.print_list(stack, file=sys.__stderr__)
                sys.__stderr__.flush()
                print(json.dumps(result, ensure_ascii=False), file=sys.__stdout__, flush=True)
            finally:
                os._exit(1)

    def audit(event, args):
        if event in ("socket.connect", "socket.sendto", "socket.sendmsg", "socket.bind"):
            if args[0].family in (socket.AF_INET, socket.AF_INET6):
                deny(event, args[1])
        elif event in ("socket.getaddrinfo", "socket.getnameinfo", "socket.gethostbyname", "socket.gethostbyaddr"):
            deny(event, args[:2] if event == "socket.getaddrinfo" else args[0])

    # CPython can resolve a hostname while converting the address inside connect,
    # before emitting the audit event. Catch the public calls before that lookup.
    def guard_connect(connect):
        def guarded(sock, address):
            if sock.family in (socket.AF_INET, socket.AF_INET6):
                deny(f"socket.{connect.__name__}", address)
            return connect(sock, address)
        return guarded

    def create_connection(address, *args, **kwargs):
        deny("socket.create_connection", address)

    sys.addaudithook(audit)
    socket.socket.connect = guard_connect(socket.socket.connect)
    socket.socket.connect_ex = guard_connect(socket.socket.connect_ex)
    socket.create_connection = create_connection
