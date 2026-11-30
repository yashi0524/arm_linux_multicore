#!/usr/bin/env python3
"""uart_console.py — run an FVP command and use its UART0 in this terminal.

Starts the model (its stdout/stderr go to --log, which also gets
everything the UART sends), waits for the UART's telnet port, then relays
this terminal to it in raw mode, so each key is sent as you press it.
Used by `make run-base-shell`.

    script/uart_console.py --log build/run_base_shell.log -- FVP_Base_RevC-2xAEMvA <args>

Keys: Ctrl-] quits (stops the model). Everything else, including Ctrl-C
and ESC, goes to the UART; Ctrl-C also prints a reminder that Ctrl-]
quits (at most once every 5 s). The console also exits when the model
does (e.g. on a shutdown_tag).

Why a separate connection at all: the model never reads its stdin, so the
terminal that runs it can't type into the UART (doc/how_to_debug.md).
"""
import argparse
import os
import re
import select
import signal
import socket
import subprocess
import sys
import termios
import time
import tty

QUIT = 0x1d  # Ctrl-]
CTRL_C = 0x03
REMINDER = b"\r\n[uart_console: Ctrl-C was sent to the UART. Ctrl-] quits.]\r\n"
REMINDER_GAP = 5.0  # seconds: don't repeat the reminder more often than this


LISTEN_RE = re.compile(rb"terminal_0: Listening for serial connection on port (\d+)")


def wait_for_port(proc, log, host, port, timeout):
    """Connect once the model is listening, and return (socket, port).

    With port=None, the port is read from the model's own
    "terminal_0: Listening for serial connection on port N" line: if 5000
    is taken (e.g. another model is still running), the FVP picks another
    port, and connecting to 5000 would reach the wrong model.
    The port accepts one connection only, so this is the one we keep."""
    t0 = time.time()
    while time.time() - t0 < timeout:
        if proc.poll() is not None:
            sys.exit(f"model exited (status {proc.returncode}) before its UART port opened; see {log}")
        if port is None:
            with open(log, "rb") as f:
                m = LISTEN_RE.search(f.read())
            if not m:
                time.sleep(0.1)
                continue
            port = int(m.group(1))
        try:
            return socket.create_connection((host, port), timeout=1), port
        except OSError:
            time.sleep(0.1)
    sys.exit(f"UART port {port if port else '(not announced yet)'} didn't open within {timeout} s; see {log}")


def relay(sock, proc):
    fd_in, fd_out = sys.stdin.fileno(), sys.stdout.fileno()
    sock.setblocking(False)
    last_reminder = 0.0
    while True:
        r, _, _ = select.select([fd_in, sock], [], [], 0.5)
        if proc.poll() is not None:
            return "model exited"
        if sock in r:
            try:
                data = sock.recv(65536)
            except BlockingIOError:
                continue
            if not data:
                return "UART connection closed"
            os.write(fd_out, data)
        if fd_in in r:
            data = os.read(fd_in, 1024)
            if not data or QUIT in data:
                return "Ctrl-]"
            sock.sendall(data)
            # Ctrl-C is passed through (it works in the Linux shell), but at
            # the UEFI Shell it does nothing visible, so say how to quit.
            if CTRL_C in data and time.time() - last_reminder >= REMINDER_GAP:
                last_reminder = time.time()
                os.write(fd_out, REMINDER)


def stop(proc):
    if proc.poll() is not None:
        return
    proc.send_signal(signal.SIGINT)  # what Ctrl-C in its terminal would do
    try:
        proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--log", required=True, help="file for the model's stdout/stderr")
    ap.add_argument("--host", default="localhost")
    ap.add_argument("--port", type=int, default=None,
                    help="UART0 telnet port (default: read from the model's log, normally 5000)")
    ap.add_argument("--timeout", type=float, default=60, help="seconds to wait for the port")
    ap.add_argument("cmd", nargs=argparse.REMAINDER, help="-- then the model command line")
    a = ap.parse_args()
    cmd = a.cmd[1:] if a.cmd[:1] == ["--"] else a.cmd
    if not cmd:
        ap.error("no model command given")
    if not sys.stdin.isatty():
        sys.exit("uart_console.py needs an interactive terminal")

    log = open(a.log, "wb")
    # stdin: a pipe kept open (never written), so the model never sees EOF,
    # as script/1_run_base_ftrace.sh does. start_new_session: the model
    # doesn't get this terminal's signals; stop() signals it explicitly.
    proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=log, stderr=subprocess.STDOUT,
                            start_new_session=True)
    print(f"model started (pid {proc.pid}); full log: {a.log}", flush=True)
    sock, port = wait_for_port(proc, a.log, a.host, a.port, a.timeout)
    print(f"connected to UART0 on port {port}. Ctrl-] quits and stops the model.\r", flush=True)

    fd = sys.stdin.fileno()
    saved = termios.tcgetattr(fd)
    try:
        tty.setraw(fd)
        # keep output processing (\n -> \r\n) so lines that end in a bare
        # \n don't staircase; input stays raw.
        attrs = termios.tcgetattr(fd)
        attrs[1] |= termios.OPOST | termios.ONLCR
        termios.tcsetattr(fd, termios.TCSANOW, attrs)
        why = relay(sock, proc)
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, saved)
        sock.close()
        stop(proc)
    print(f"\n{why}; model stopped (status {proc.returncode}). Full log: {a.log}")


if __name__ == "__main__":
    main()
