#!/usr/bin/env bash
#
# Regression check for JSON of the wrong type, from the broker, a script or a
# websocket client: a string field the module reads (Event-Category,
# Event-Name, Server-ID, Msg-ID, Call-ID, Node, request_id) holding a number,
# a null, an object, an array or a boolean, or a payload that is not an
# object at all. Taking a string out of such a field, or setting a field of
# such a payload, throws, and nothing caught it: one message ended the AMQP
# manager process, and Kamailio with it ("exited by a signal 6").
#
#   run.sh <kamailio image> [<case> ...]
#
# Starts a broker and Kamailio (kamailio.cfg: one listener on the kzbad
# exchange, the relay listener, websocket on port 8080) on a network of
# their own, and publishes through the broker's HTTP API. For each case, all
# of them unless some are named:
#
#   1. one bad message
#   2. one good delivery, which must be handled
#   3. the bad message must have been logged as what the module did with it
#
# then checks that Kamailio is still running. Exit 0 when all of that holds.
#
# Deliveries, dropped:
#   event-category      "Event-Category": 1
#   event-name          "Event-Name": null
#   server-id           "Server-ID": 5
#   msg-id              "Msg-ID": {}
#   call-id             "Call-ID": 7
#   node                "Node": 3, stamped in the future, so the clock
#                       warning names its Node
#   transaction         a "tm://" reply with "Call-ID": [1]
#   relay-call-id       a frame on the relay exchange with "Call-ID": false
# Script publishes (kazoo_publish from the event route):
#   publish-msg-id      "Msg-ID": 5: published without a message id; the
#                       copy that comes back is dropped, which shows it went out
#   publish-not-object  a payload of [1]: refused
# Websocket frames (to the relay):
#   relay-request-id    "request_id": 1: relayed without a Msg-ID
#   relay-not-object    a frame of [2]: refused

set -euo pipefail

IMAGE=${1:?kamailio image}
shift
CASES=${*:-event-category event-name server-id msg-id call-id node transaction relay-call-id publish-msg-id publish-not-object relay-request-id relay-not-object}
HERE=$(cd "$(dirname "$0")" && pwd)
BROKER_IMAGE=${BROKER_IMAGE:-cloudamqp/lavinmq:2.9.3}
PYTHON_IMAGE=${PYTHON_IMAGE:-python:3.12-slim}
NET=kzbad-$$
KAM=kzb-kam-$$
BRK=kzb-broker-$$
OUT=$(mktemp -d)
FAILED=0

cleanup() {
	docker logs "$KAM" > "$OUT/kamailio.log" 2>&1 || true
	docker rm -f "$KAM" "$BRK" > /dev/null 2>&1 || true
	docker network rm "$NET" > /dev/null 2>&1 || true
	echo "logs in $OUT"
}
trap cleanup EXIT

pass() { echo "ok   $*"; }
fail() {
	echo "FAIL $*"
	FAILED=1
}

# from a container on the network. "publish" reads one
# "exchange<TAB>routing-key<TAB>properties<TAB>payload" per line and sends
# each through the broker's HTTP API; "ready" waits for the queue's
# consumer; "relay-key" prints the routing key that reaches this Kamailio
# through the relay exchange; "ws <frame>" sends one text frame to
# Kamailio's websocket
cat > "$OUT/api.py" <<'PY'
import base64, json, os, socket, sys, time, urllib.request

API = "http://broker:15672/api"
AUTH = {"Authorization": "Basic " + base64.b64encode(b"guest:guest").decode(),
        "Content-Type": "application/json"}

def call(method, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(API + path, data=data, headers=AUTH, method=method)
    return json.loads(urllib.request.urlopen(request, timeout=10).read().decode() or "null")

def wait(found):
    for _ in range(120):
        try:
            value = found()
            if value:
                return value
        except Exception:
            pass
        time.sleep(1)
    sys.exit(1)

def ws(frame):
    s = socket.create_connection(("kam", 8080), timeout=10)
    key = base64.b64encode(os.urandom(16)).decode()
    s.sendall(("GET / HTTP/1.1\r\nHost: kam:8080\r\nUpgrade: websocket\r\n"
               "Connection: Upgrade\r\nSec-WebSocket-Key: " + key + "\r\n"
               "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: sip\r\n\r\n").encode())
    reply = s.recv(4096)
    if b" 101 " not in reply.split(b"\r\n")[0]:
        sys.exit("no websocket: " + reply.decode(errors="replace"))
    data = frame.encode()
    mask = os.urandom(4)
    s.sendall(bytes([0x81, 0x80 | len(data)]) + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))
    time.sleep(1)
    s.close()

if sys.argv[1] == "ready":
    wait(lambda: call("GET", "/queues/%2F/kzbad-events").get("consumers", 0) > 0)
elif sys.argv[1] == "relay-key":
    print(wait(lambda: [b["routing_key"] for b in call("GET", "/exchanges/%2F/relay/bindings/source")][0]))
elif sys.argv[1] == "ws":
    ws(sys.argv[2])
else:
    for line in sys.stdin:
        exchange, routing_key, properties, payload = line.rstrip("\n").split("\t", 3)
        properties = json.loads(properties)
        properties.setdefault("content_type", "application/json")
        routed = call("POST", "/exchanges/%2F/" + exchange + "/publish",
                      {"routing_key": routing_key, "payload": payload,
                       "payload_encoding": "string", "properties": properties})
        if not routed.get("routed"):
            sys.exit("not routed: " + exchange + " " + routing_key)
PY
api() {
	docker run --rm -i --network "$NET" -v "$OUT/api.py:/api.py:ro" \
		"$PYTHON_IMAGE" python3 -I /api.py "$@"
}

running() { [ "$(docker inspect -f '{{.State.Running}}' "$KAM" 2> /dev/null)" = true ]; }
snapshot() { docker logs "$KAM" > "$OUT/kamailio.now" 2>&1 || true; }
count() { grep -cF -- "$1" "$OUT/kamailio.now" || true; }

# wait until the log has a line with $1 (a fixed string), or Kamailio is gone
wait_for() {
	for _ in $(seq 20); do
		snapshot
		[ "$(count "$1")" -ge 1 ] && return 0
		running || return 1
		sleep 0.5
	done
	return 1
}

EVENT='"Event-Category" : "kzbad", "Event-Name" : "update"'
# far in the future, in microseconds as the module stamps its own
FUTURE='{"timestamp" : 4000000000000000000}'

# bad <case>: send its message
bad() {
	case $1 in
	event-category) printf 'kzbad\tkzbad.%s\t{}\t{"Event-Category" : 1, "Event-Name" : "update"}\n' "$1" | api publish ;;
	event-name) printf 'kzbad\tkzbad.%s\t{}\t{"Event-Category" : "kzbad", "Event-Name" : null}\n' "$1" | api publish ;;
	server-id) printf 'kzbad\tkzbad.%s\t{}\t{%s, "Server-ID" : 5}\n' "$1" "$EVENT" | api publish ;;
	msg-id) printf 'kzbad\tkzbad.%s\t{}\t{%s, "Msg-ID" : {}}\n' "$1" "$EVENT" | api publish ;;
	call-id) printf 'kzbad\tkzbad.%s\t{}\t{%s, "Call-ID" : 7}\n' "$1" "$EVENT" | api publish ;;
	node) printf 'kzbad\tkzbad.%s\t%s\t{%s, "Node" : 3}\n' "$1" "$FUTURE" "$EVENT" | api publish ;;
	transaction) printf 'kzbad\tkzbad.%s\t{}\t{%s, "Msg-ID" : "tm://1:1/0:0/kzbad", "Call-ID" : [1]}\n' "$1" "$EVENT" | api publish ;;
	relay-call-id) printf 'relay\t%s\t{"headers" : {"relay-id" : "kzbad"}}\t{"Payload" : {}, "Call-ID" : false}\n' "$RELAY_KEY" | api publish ;;
	publish-*) printf 'kzbad\tkzbad.publish\t{}\t{"Event-Category" : "kzbad", "Event-Name" : "publish", "Case" : "%s"}\n' "$1" | api publish ;;
	relay-request-id) api ws '{"request_id" : 1, "action" : "subscribe"}' ;;
	relay-not-object) api ws '[2]' ;;
	*)
		echo "no case $1" >&2
		exit 2
		;;
	esac
}

# what the module logs for the bad message of <case>
logged() {
	case $1 in
	relay-call-id) echo "dropping a delivery from relay ($RELAY_KEY)" ;;
	publish-msg-id) echo "dropping a delivery from kzbad (kzbad.published-msg-id)" ;;
	publish-not-object) echo "not a JSON object => [1]" ;;
	relay-request-id) echo "request_id is not a string, relayed without a Msg-ID" ;;
	relay-not-object) echo "not a JSON object => [2]" ;;
	*) echo "dropping a delivery from kzbad (kzbad.$1)" ;;
	esac
}

good() {
	printf 'kzbad\tkzbad.good\t{}\t{"Event-Category" : "kzbad", "Event-Name" : "good", "Seq" : "%s"}\n' "$1" | api publish
}

docker network create "$NET" > /dev/null
docker run -d --name "$BRK" --network "$NET" --network-alias broker "$BROKER_IMAGE" > /dev/null
for _ in $(seq 60); do
	docker exec "$BRK" lavinmqctl status > /dev/null 2>&1 && break
	sleep 1
done
docker run -d --name "$KAM" --platform linux/amd64 --network "$NET" --network-alias kam \
	-v "$HERE/kamailio.cfg:/cfg/kamailio.cfg:ro" \
	--entrypoint kamailio "$IMAGE" -DD -E -f /cfg/kamailio.cfg > /dev/null
if ! api ready; then
	echo "Kamailio did not start consuming" >&2
	docker logs "$KAM" 2>&1 | tail -30 >&2
	exit 1
fi
RELAY_KEY=
if [[ " $CASES " == *" relay-call-id "* ]]; then
	RELAY_KEY=$(api relay-key)
fi

# the good path works before anything bad is sent
good before
if wait_for "kzbad good seq=before end"; then
	pass "a good delivery is handled"
else
	fail "a good delivery was not handled before any bad one"
fi

for c in $CASES; do
	if ! running; then
		fail "$c: not tried, Kamailio is gone"
		continue
	fi
	bad "$c" || true
	good "$c" || true
	if wait_for "kzbad good seq=$c end"; then
		pass "$c: the good delivery after it is handled"
	else
		fail "$c: the good delivery after it was not handled"
	fi
	if wait_for "$(logged "$c")"; then
		pass "$c: logged: $(logged "$c")"
	else
		fail "$c: not logged: $(logged "$c")"
	fi
done

sleep 1
snapshot
if running; then
	pass "Kamailio is still running"
else
	fail "Kamailio stopped: $(grep -E "terminate called|what\(\)|exited by a signal" "$OUT/kamailio.now" | tr '\n' ' ')"
fi

exit "$FAILED"
