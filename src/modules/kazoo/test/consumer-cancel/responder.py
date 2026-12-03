"""Answer the queries kamailio.cfg sends, on the queue their Server-ID names.

Every query's Server-ID is written to /out/server-ids, one line each, so
run.sh can tell which reply queue each query named.
"""

import json
import sys
import time

import pika

BROKER = sys.argv[1] if len(sys.argv) > 1 else "broker"


def connect():
    params = pika.ConnectionParameters(host=BROKER, heartbeat=30)
    while True:
        try:
            return pika.BlockingConnection(params)
        except pika.exceptions.AMQPConnectionError:
            time.sleep(1)


def main():
    conn = connect()
    ch = conn.channel()
    # the module declares callmgr and targeted; declaring them here as well
    # lets the responder start first
    ch.exchange_declare("callmgr", "topic")
    ch.exchange_declare("targeted", "direct")
    q = ch.queue_declare("kzcancel.responder", auto_delete=True).method.queue
    ch.queue_bind(q, "callmgr", "kzcancel.query")
    seen = open("/out/server-ids", "a", buffering=1)

    def on_query(channel, method, props, body):
        query = json.loads(body)
        server_id = query.get("Server-ID", "")
        seen.write(server_id + "\n")
        reply = {
            "Event-Category": "kzcancel",
            "Event-Name": "reply",
            "Msg-ID": query.get("Msg-ID"),
        }
        channel.basic_publish(
            "targeted",
            server_id,
            json.dumps(reply),
            pika.BasicProperties(content_type="application/json",
                                 message_id=query.get("Msg-ID")),
        )

    ch.basic_consume(q, on_query, auto_ack=True)
    print("responder ready", flush=True)
    ch.start_consuming()


if __name__ == "__main__":
    main()
