#!/usr/bin/env python3
"""Waits until one alert of one host arrives in the queue of this fixture.

    python3 wait_for_alert.py --queue-url URL --host NAME --state firing
    python3 wait_for_alert.py --queue-url URL --host NAME --state resolved

Prints every message that it reads and removes it from the queue, so a later
run does not see it again. Exits with 0 when the alert came, and with 1 when
the time is up. Needs the AWS CLI.
"""

import argparse
import json
import subprocess
import sys
import time


def parse_args():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--queue-url", required=True, help="the queue_url output")
    p.add_argument("--host", required=True, help="host label of the node, one of the node_hosts of the cluster")
    p.add_argument("--state", required=True, choices=["firing", "resolved"])
    p.add_argument("--alert", default="QuasarDB node down", help="title of the alert rule (default: %(default)s)")
    p.add_argument("--timeout", type=int, default=600, help="seconds to wait (default: %(default)s)")
    return p.parse_args()


def sqs(queue_url, *args):
    r = subprocess.run(
        ["aws", "sqs", *args, "--queue-url", queue_url, "--output", "json"],
        stdout=subprocess.PIPE,
        text=True,
        check=True,
    )
    return json.loads(r.stdout) if r.stdout.strip() else {}


def receive(queue_url):
    """The SNS notifications that wait in the queue, after at most 20 seconds."""
    for m in sqs(queue_url, "receive-message", "--wait-time-seconds", "20").get("Messages", []):
        yield json.loads(m["Body"])
        sqs(queue_url, "delete-message", "--receipt-handle", m["ReceiptHandle"])


def is_wanted(notification, args):
    """A message of Grafana lists the firing alerts, then under **Resolved**
    the resolved ones, each with its labels. All are alerts of one rule."""
    firing, _, resolved = notification["Message"].partition("**Resolved**")
    section = firing if args.state == "firing" else resolved
    lines = [line.strip(" -") for line in section.splitlines()]
    return f"alertname = {args.alert}" in lines and f"instance = {args.host}" in lines


def main():
    args = parse_args()
    deadline = time.monotonic() + args.timeout
    while time.monotonic() < deadline:
        found = False
        for n in receive(args.queue_url):
            print(f"{n['Timestamp']}  {n.get('Subject')}\n{n['Message']}\n", flush=True)
            found = found or is_wanted(n, args)
        if found:
            return 0
    print(f"no {args.state} message for {args.host} within {args.timeout}s", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
