#!/usr/bin/env bash
#
# Regression check for deliveries whose payload has a field of the wrong
# type: a string field the listener reads (Event-Category, Event-Name,
# Server-ID, Msg-ID, Call-ID, Node) holding a number, a null, an object or
# an array. Taking a string out of such a field throws, and nothing between
# the broker's message callback and that call caught it: one delivery ended
# the AMQP manager process, and Kamailio with it ("exited by a signal 6").
#
#   run.sh <kamailio image> [<case> ...]
#
# Starts a broker and Kamailio (kamailio.cfg: one listener on the kzbad
# exchange) on a network of their own, and publishes through the broker's
# HTTP API. For each case, all of them unless some are named:
#
#   1. one bad delivery
#   2. one good delivery, which must be handled
#   3. the bad one must have been logged as dropped
#
# then checks that Kamailio is still running. Exit 0 when all of that holds.
#
# The cases:
#   event-category  "Event-Category": 1          (an event)
#   event-name      "Event-Name": null           (an event)
#   server-id       "Server-ID": 5               (an event)
#   msg-id          "Msg-ID": {}                 (an event)
#   call-id         "Call-ID": 7                 (an event)
#   node            "Node": 3, stamped in the future, so the clock warning
#                   names its Node               (an event)
#   transaction     a "tm://" Msg-ID with "Call-ID": [1]
#                                                (a reply to a transaction)
#   relay           "Call-ID": false on the relay exchange
#                                                (a relayed frame)

set -euo pipefail

IMAGE=${1:?kamailio image}
shift
CASES=${*:-event-category event-name server-id msg-id call-id node transaction relay}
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

# the broker's HTTP API, from a container on the network. "publish" reads
# one "exchange<TAB>routing-key<TAB>properties<TAB>payload" per line; "ready"
# waits for the queue's consumer; "relay-key" prints the routing key that
# reaches this Kamailio through the relay exchange
cat > "$OUT/api.py" <<'PY'
import base64, json, sys, time, urllib.request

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

if sys.argv[1] == "ready":
    wait(lambda: call("GET", "/queues/%2F/kzbad-events").get("consumers", 0) > 0)
elif sys.argv[1] == "relay-key":
    print(wait(lambda: [b["routing_key"] for b in call("GET", "/exchanges/%2F/relay/bindings/source")][0]))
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
count() { grep -c -- "$1" "$OUT/kamailio.now" || true; }

# wait until the log has $2 lines with $1, or Kamailio is gone
wait_for() {
	for _ in $(seq 20); do
		snapshot
		[ "$(count "$1")" -ge "$2" ] && return 0
		running || return 1
		sleep 0.5
	done
	return 1
}

EVENT='"Event-Category" : "kzbad", "Event-Name" : "update"'
# far in the future, in microseconds as the module stamps its own
FUTURE='{"timestamp" : 4000000000000000000}'

# bad <case>: exchange, routing key, properties and payload of its delivery
bad() {
	case $1 in
	event-category) printf 'kzbad\tkzbad.%s\t{}\t{"Event-Category" : 1, "Event-Name" : "update"}\n' "$1" ;;
	event-name) printf 'kzbad\tkzbad.%s\t{}\t{"Event-Category" : "kzbad", "Event-Name" : null}\n' "$1" ;;
	server-id) printf 'kzbad\tkzbad.%s\t{}\t{%s, "Server-ID" : 5}\n' "$1" "$EVENT" ;;
	msg-id) printf 'kzbad\tkzbad.%s\t{}\t{%s, "Msg-ID" : {}}\n' "$1" "$EVENT" ;;
	call-id) printf 'kzbad\tkzbad.%s\t{}\t{%s, "Call-ID" : 7}\n' "$1" "$EVENT" ;;
	node) printf 'kzbad\tkzbad.%s\t%s\t{%s, "Node" : 3}\n' "$1" "$FUTURE" "$EVENT" ;;
	transaction) printf 'kzbad\tkzbad.%s\t{}\t{%s, "Msg-ID" : "tm://1:1/0:0/kzbad", "Call-ID" : [1]}\n' "$1" "$EVENT" ;;
	relay) printf 'relay\t%s\t{"headers" : {"relay-id" : "kzbad"}}\t{"Payload" : {}, "Call-ID" : false}\n' "$RELAY_KEY" ;;
	*)
		echo "no case $1" >&2
		exit 2
		;;
	esac
}

# what the module logs for a dropped delivery of <case>
dropped() {
	case $1 in
	relay) echo "dropping a delivery from relay ($RELAY_KEY)" ;;
	*) echo "dropping a delivery from kzbad (kzbad.$1)" ;;
	esac
}

good() { printf 'kzbad\tkzbad.good\t{}\t{"Event-Category" : "kzbad", "Event-Name" : "good", "Seq" : "%s"}\n' "$1"; }

docker network create "$NET" > /dev/null
docker run -d --name "$BRK" --network "$NET" --network-alias broker "$BROKER_IMAGE" > /dev/null
for _ in $(seq 60); do
	docker exec "$BRK" lavinmqctl status > /dev/null 2>&1 && break
	sleep 1
done
docker run -d --name "$KAM" --platform linux/amd64 --network "$NET" \
	-v "$HERE/kamailio.cfg:/cfg/kamailio.cfg:ro" \
	--entrypoint kamailio "$IMAGE" -DD -E -f /cfg/kamailio.cfg > /dev/null
if ! api ready; then
	echo "Kamailio did not start consuming" >&2
	docker logs "$KAM" 2>&1 | tail -30 >&2
	exit 1
fi
RELAY_KEY=
if [[ " $CASES " == *" relay "* ]]; then
	RELAY_KEY=$(api relay-key)
fi

# the good path works before anything bad is sent
good before | api publish
if wait_for "kzbad good seq=before" 1; then
	pass "a good delivery is handled"
else
	fail "a good delivery was not handled before any bad one"
fi

for c in $CASES; do
	if ! running; then
		fail "$c: not tried, Kamailio is gone"
		continue
	fi
	{
		bad "$c"
		good "$c"
	} | api publish
	if wait_for "kzbad good seq=$c\$" 1; then
		pass "$c: the good delivery after it is handled"
	else
		fail "$c: the good delivery after it was not handled"
	fi
	if [ "$(count "$(dropped "$c")")" -ge 1 ]; then
		pass "$c: logged as dropped"
	else
		fail "$c: not logged as dropped"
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
