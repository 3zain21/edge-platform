"""Reads branch events from Kafka and stores them in PostgreSQL (table branch_events)."""
import json
import os
import signal
import time

import psycopg2
from confluent_kafka import Consumer, KafkaError
from prometheus_client import Counter, start_http_server

BOOTSTRAP = os.environ.get("KAFKA_BOOTSTRAP", "kafka.edge.svc.cluster.local:9092")
TOPIC = os.environ.get("KAFKA_TOPIC", "branch-events")
GROUP = os.environ.get("KAFKA_GROUP", "event-consumer")
DB = dict(
    host=os.environ.get("DB_HOST", "postgres.edge.svc.cluster.local"),
    dbname=os.environ.get("DB_NAME", "events"),
    user=os.environ.get("DB_USER", "events"),
    password=os.environ["DB_PASSWORD"],                         # from a Kubernetes Secret
)
METRICS_PORT = int(os.environ.get("METRICS_PORT", "8000"))

EVENTS = Counter("branch_events_total", "Events stored in PostgreSQL", ["branch"])

SCHEMA = """
CREATE TABLE IF NOT EXISTS branch_events (
    id          BIGSERIAL PRIMARY KEY,
    branch      TEXT        NOT NULL,
    camera      TEXT        NOT NULL,
    type        TEXT        NOT NULL,
    event_time  TIMESTAMPTZ,
    received_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    payload     JSONB       NOT NULL
);
CREATE INDEX IF NOT EXISTS branch_events_branch_time ON branch_events (branch, received_at);
"""


def connect_db():
    """Wait for PostgreSQL (it may start after us) and create the table."""
    while True:
        try:
            conn = psycopg2.connect(**DB)
            with conn, conn.cursor() as cur:
                cur.execute(SCHEMA)
            return conn
        except psycopg2.OperationalError as exc:
            print(f"database not ready: {exc}", flush=True)
            time.sleep(5)


def store(conn, raw: bytes) -> bool:
    """Insert one message. Returns False for a message that is not a valid event."""
    try:
        event = json.loads(raw)
        branch, camera, etype = event["branch"], event["camera"], event["type"]
    except (ValueError, KeyError, TypeError):
        print(f"skipping invalid message: {raw[:200]!r}", flush=True)
        return False
    with conn, conn.cursor() as cur:                            # one transaction per event
        cur.execute(
            "INSERT INTO branch_events (branch, camera, type, event_time, payload) "
            "VALUES (%s, %s, %s, %s, %s)",
            (branch, camera, etype, event.get("ts"), json.dumps(event)),
        )
    EVENTS.labels(branch=branch).inc()
    return True


def main() -> None:
    start_http_server(METRICS_PORT)
    conn = connect_db()
    consumer = Consumer({
        "bootstrap.servers": BOOTSTRAP,
        "group.id": GROUP,
        "auto.offset.reset": "earliest",
        "enable.auto.commit": False,        # commit only after the row is in the database
    })
    consumer.subscribe([TOPIC])
    running = True

    def stop(*_):
        nonlocal running
        running = False

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)

    print(f"consuming {TOPIC} from {BOOTSTRAP}", flush=True)
    while running:
        msg = consumer.poll(1.0)
        if msg is None:
            continue
        if msg.error():
            # The topic is created by the first producer message; until then this is normal
            if msg.error().code() != KafkaError.UNKNOWN_TOPIC_OR_PART:
                print(f"kafka error: {msg.error()}", flush=True)
            continue
        while running:                      # retry the same message until the database accepts it
            try:
                store(conn, msg.value())
                break
            except psycopg2.Error as exc:
                print(f"database error, reconnecting: {exc}", flush=True)
                time.sleep(3)
                conn = connect_db()
        consumer.commit(message=msg)
    consumer.close()
    conn.close()


if __name__ == "__main__":
    main()
