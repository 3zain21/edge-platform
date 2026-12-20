"""Branch producer: sends one JSON camera event to Kafka every INTERVAL seconds."""
import json
import os
import random
import signal
import sys
import time
from datetime import datetime, timezone

from confluent_kafka import Producer

BRANCH = os.environ["BRANCH"]                                   # e.g. branch-1
BOOTSTRAP = os.environ.get("KAFKA_BOOTSTRAP", "kafka.edge.svc.cluster.local:9092")
TOPIC = os.environ.get("KAFKA_TOPIC", "branch-events")
INTERVAL = float(os.environ.get("INTERVAL_SECONDS", "10"))
EVENT_TYPES = ["person_detected", "vehicle_detected", "motion_detected", "camera_offline"]


def make_event(branch: str) -> dict:
    return {
        "branch": branch,
        "camera": f"cam-{random.randint(1, 8):02d}",
        "type": random.choice(EVENT_TYPES),
        "ts": datetime.now(timezone.utc).isoformat(),
    }


def on_delivery(err, msg):
    if err is not None:
        print(f"delivery failed: {err}", flush=True)


def main() -> None:
    producer = Producer({"bootstrap.servers": BOOTSTRAP, "client.id": f"producer-{BRANCH}"})
    running = True

    def stop(*_):
        nonlocal running
        running = False

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)

    print(f"{BRANCH}: sending to {BOOTSTRAP} topic {TOPIC} every {INTERVAL}s", flush=True)
    while running:
        event = make_event(BRANCH)
        # key = branch, so one branch's events stay ordered inside a partition
        producer.produce(TOPIC, key=BRANCH, value=json.dumps(event), on_delivery=on_delivery)
        producer.poll(0)
        print(f"sent {event}", flush=True)
        time.sleep(INTERVAL)
    producer.flush(10)
    sys.exit(0)


if __name__ == "__main__":
    main()
