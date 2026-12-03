#!/usr/bin/env bash
#
# Regression check: once the broker has cancelled the consumer on a reply
# queue, a query sent after that still gets its reply.
#
#   run.sh <kamailio image> <lavinmq|rabbitmq>
#
# Starts a broker, a responder (responder.py) and Kamailio (kamailio.cfg) on
# a network of their own. Kamailio has 2 connections of 4 channels, and its
# reply queues are shared by both connections: channel 1 of each consumes
# the queue named ...<P.PID.1>. A replacement channel has a queue of its
# own, ...<P.PID.TID.ID>. The check, after 40 queries that must all be
# answered:
#
#   A. the broker deletes the shared reply queue ...1>, which cancels the
#      consumers on it and leaves their channels open. 2 s later, 80 queries
#   B. the broker deletes a replacement channel's own queue. 2 s later, 80
#      queries
#   C. while queries run, the broker deletes every reply queue at once.
#      the queries go on after it
#   D. 2 s later, 80 queries
#
# In A, B and D every query must be answered, and none may name a reply
# queue that no longer exists. In C a query in flight on a queue as it is
# deleted may be lost, one for each queue at most. Throughout, the module
# must not lose a connection to the broker. Exit 0 when all of that holds.
#
# RESPONDER_IMAGE: an image with python3 and pika. Without it, one is built
# from python:3.12-slim.

set -euo pipefail

IMAGE=${1:?kamailio image}
BROKER=${2:?lavinmq or rabbitmq}
HERE=$(cd "$(dirname "$0")" && pwd)
NET=kzcancel-$$
OUT=$(mktemp -d)
chmod 777 "$OUT"
KAM=kzc-kam-$$
BRK=kzc-broker-$$
RSP=kzc-resp-$$

cleanup() {
	docker logs "$KAM" > "$OUT/kamailio.log" 2>&1 || true
	docker logs "$BRK" > "$OUT/broker.log" 2>&1 || true
	docker rm -f "$KAM" "$RSP" "$BRK" > /dev/null 2>&1 || true
	docker network rm "$NET" > /dev/null 2>&1 || true
	echo "logs in $OUT"
}
trap cleanup EXIT

case "$BROKER" in
lavinmq)
	BROKER_IMAGE=${BROKER_IMAGE:-cloudamqp/lavinmq:2.9.3}
	ctl() { docker exec "$BRK" lavinmqctl "$@"; }
	broker_ready() { ctl status > /dev/null 2>&1; }
	# lavinmqctl does not list consumers, and the image has no HTTP client:
	# the HTTP API is called from the responder's container
	api() {
		docker exec -i "$RSP" python3 - "$@" <<'PY'
import base64, sys, urllib.request
method, path = sys.argv[1], sys.argv[2]
auth = "Basic " + base64.b64encode(b"guest:guest").decode()
req = urllib.request.Request("http://broker:15672/api" + path, method=method,
                             headers={"Authorization": auth})
print(urllib.request.urlopen(req).read().decode())
PY
	}
	queues() {
		api GET /queues | python3 -c '
import json, sys
for q in json.load(sys.stdin):
    print(q["name"], q.get("consumers", 0), sep="\t")'
	}
	connections() {
		api GET /connections | python3 -c '
import json, sys
for c in json.load(sys.stdin):
    print(c["name"])' | sort
	}
	delete_queue() {
		api DELETE "/queues/%2F/$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1")" > /dev/null
	}
	;;
rabbitmq)
	BROKER_IMAGE=${BROKER_IMAGE:-rabbitmq:4}
	# as the broker's own user: as root the CLI cannot read its cookie
	ctl() { docker exec -u rabbitmq "$BRK" rabbitmqctl "$@"; }
	broker_ready() { docker exec -u rabbitmq "$BRK" rabbitmq-diagnostics -q check_running > /dev/null 2>&1; }
	queues() { ctl -q list_queues name consumers --no-table-headers; }
	connections() { ctl -q list_connections name --no-table-headers | sort; }
	delete_queue() { ctl -q delete_queue "$1" > /dev/null; }
	;;
*)
	echo "broker: lavinmq or rabbitmq" >&2
	exit 2
	;;
esac

if [ -z "${RESPONDER_IMAGE:-}" ]; then
	RESPONDER_IMAGE=kzcancel-responder
	printf 'FROM python:3.12-slim\nRUN pip install --no-cache-dir pika==1.3.2\n' \
		| docker build -q -t "$RESPONDER_IMAGE" - > /dev/null
fi

kamcmd() { docker exec "$KAM" kamcmd -s unixs:/run/kamailio/kamailio_ctl "$@"; }
shv() { kamcmd pv.shvGet "$1" | sed -n 's/.*value: *\(-\{0,1\}[0-9][0-9]*\).*/\1/p' | head -1; }
kzstat() { kamcmd stats.get_statistics kazoo: | sed -n "s/^kazoo:$1 = *//p"; }

wait_for() {
	local what=$1 tries=$2
	shift 2
	for _ in $(seq "$tries"); do
		if "$@"; then return 0; fi
		sleep 1
	done
	echo "timed out waiting for $what" >&2
	return 1
}

counter() { shv "$1" || true; }

# need_int <what> <value>: stops the run unless value is a number. an empty
# or garbled counter would make every comparison below an error, which an
# if reads as no failure. it is called in the script's own shell: an exit
# in a command substitution would only leave that
need_int() {
	case "$2" in
	'' | *[!0-9]*)
		echo "FAIL: could not read $1 from Kamailio (got '$2')"
		exit 1
		;;
	esac
}

# n queries, sent one at a time by Kamailio's timer
start_queries() {
	kamcmd pv.shvSet ok int 0 > /dev/null
	kamcmd pv.shvSet fail int 0 > /dev/null
	kamcmd pv.shvSet budget int "$1" > /dev/null
}

# waits for the n queries started to be done; prints "ok fail"
wait_queries() {
	local n=$1 ok fail
	for _ in $(seq $((n * 2 + 30))); do
		ok=$(counter ok)
		fail=$(counter fail)
		if [ $((ok + fail)) -ge "$n" ]; then
			break
		fi
		sleep 0.5
	done
	echo "$ok $fail"
}

reply_queues() { queues | awk -F'\t' '$1 ~ /</'; }

reply_queues_up() {
	# 4 reply queues, each consumed by both connections
	[ "$(reply_queues | awk -F'\t' '$2 == 2' | wc -l)" -eq 4 ]
}

# the Server-IDs queries named since server-ids was emptied, with how
# many named each, for the queues that no longer exist: replies to those
# are lost. a queue a reconnect declared again is not one of them
lost_names() {
	queues | cut -f1 | sort -u > "$OUT/queues.now"
	{ grep -v '^$' "$OUT/server-ids" || true; } | sort | uniq -c | while read -r n q; do
		grep -qxF "$q" "$OUT/queues.now" || echo "$n $q"
	done
}

result=0

# judge <what> <queries> <answered> <failed> <failures allowed>
judge() {
	local what=$1 n=$2 ok=$3 fail=$4 allowed=$5 lost named
	need_int "the queries answered" "$ok"
	need_int "the queries failed" "$fail"
	lost=$(lost_names)
	named=$(printf '%s\n' "$lost" | awk 'NF {s += $1} END {print s + 0}')
	echo "$what: $ok answered, $fail failed of $n"
	if [ -n "$lost" ]; then
		printf '%s\n' "$lost" | awk 'NF {print "        " $1 " named " $2 ", which no longer exists"}'
	fi
	if [ $((ok + fail)) -ne "$n" ]; then
		echo "FAIL: only $((ok + fail)) of $n queries were done"
		result=1
	fi
	if [ "$fail" -gt "$allowed" ]; then
		echo "FAIL: $fail queries got no reply, $allowed allowed"
		result=1
	fi
	if [ "$named" -gt "$allowed" ]; then
		echo "FAIL: $named queries named a reply queue that no longer exists, $allowed allowed"
		result=1
	fi
}

docker network create "$NET" > /dev/null

if [ "$BROKER" = rabbitmq ]; then
	# RabbitMQ 4 refuses the module's transient, non-exclusive reply queues
	# unless this is set
	printf 'deprecated_features.permit.transient_nonexcl_queues = true\n' > "$OUT/kzcancel.conf"
	docker run -d --name "$BRK" --network "$NET" --network-alias broker \
		-v "$OUT/kzcancel.conf:/etc/rabbitmq/conf.d/90-kzcancel.conf:ro" \
		"$BROKER_IMAGE" > /dev/null
else
	docker run -d --name "$BRK" --network "$NET" --network-alias broker "$BROKER_IMAGE" > /dev/null
fi
wait_for "the broker" 90 broker_ready

# made here, so that it is this user's and this script can empty it: the
# responder, root in its container on a rootful Docker host, would make it
# root's and 0644. it appends, so it may run as anybody
: > "$OUT/server-ids"
chmod 666 "$OUT/server-ids"
docker run -d --name "$RSP" --network "$NET" -v "$HERE/responder.py:/responder.py:ro" -v "$OUT:/out" \
	--entrypoint python3 "$RESPONDER_IMAGE" /responder.py broker > /dev/null
wait_for "the responder" 30 sh -c "docker logs $RSP 2>&1 | grep -q 'responder ready'"

docker run -d --name "$KAM" --platform linux/amd64 --network "$NET" \
	-v "$HERE/kamailio.cfg:/cfg/kamailio.cfg:ro" \
	--entrypoint kamailio "$IMAGE" -DD -E -f /cfg/kamailio.cfg > /dev/null
wait_for "Kamailio's reply queues" 90 reply_queues_up

echo "== $IMAGE against $BROKER_IMAGE"

start_queries 40
read -r ok fail <<< "$(wait_queries 40)"
need_int "the queries answered" "$ok"
need_int "the queries failed" "$fail"
echo "before: $ok answered, $fail failed of 40"
if [ "$ok" -ne 40 ]; then
	echo "FAIL: queries failed before anything was done to the broker"
	exit 1
fi
connections > "$OUT/connections.before"

# A: the shared queue of channel 1
target=$(reply_queues | awk -F'\t' '$1 ~ /<[0-9]+\.[0-9]+\.1>$/ {print $1; exit}')
if [ -z "$target" ]; then
	echo "FAIL: no reply queue for channel 1 among:"
	reply_queues | sed 's/^/        /'
	exit 1
fi
echo "A. deleting the shared reply queue $target"
delete_queue "$target"
sleep 2
: > "$OUT/server-ids"
start_queries 80
read -r ok fail <<< "$(wait_queries 80)"
judge "   after" 80 "$ok" "$fail" 0

# B: a replacement channel's own queue, which has no other consumer
target=$(reply_queues | awk -F'\t' '$1 ~ /<[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+>$/ && $2 == 1 {print $1; exit}')
if [ -z "$target" ]; then
	echo "FAIL: B. no replacement channel's queue to delete"
	result=1
else
	echo "B. deleting the replacement channel's queue $target"
	delete_queue "$target"
	sleep 2
	: > "$OUT/server-ids"
	start_queries 80
	read -r ok fail <<< "$(wait_queries 80)"
	judge "   after" 80 "$ok" "$fail" 0
fi

# C: every reply queue, at once, while queries run. queries go one at a
# time, so a query can be lost only as its queue is deleted under it
targets=$(reply_queues | cut -f1)
count=$(printf '%s\n' "$targets" | grep -c . || true)
if [ "$count" -eq 0 ]; then
	echo "FAIL: C. no reply queue to delete"
	result=1
else
	start_queries 600
	sleep 0.5
	echo "C. deleting all $count reply queues while queries run"
	pids=()
	while IFS= read -r q; do
		delete_queue "$q" &
		pids+=("$!")
	done <<< "$targets"
	# wait with no arguments returns 0 whatever the deletions returned
	undeleted=0
	for pid in "${pids[@]}"; do
		wait "$pid" || undeleted=$((undeleted + 1))
	done
	# from here on, a query naming a deleted queue was sent after the broker
	# had deleted it
	: > "$OUT/server-ids"
	if [ "$undeleted" -gt 0 ]; then
		echo "FAIL: C. the broker did not delete $undeleted of the $count reply queues"
		result=1
	fi
	left=$(counter budget)
	need_int "the queries left" "$left"
	if [ "$left" -eq 0 ]; then
		echo "FAIL: the queries were done before the queues were deleted: C did not test anything"
		result=1
	fi
	read -r ok fail <<< "$(wait_queries 600)"
	judge "   during" 600 "$ok" "$fail" "$count"
fi

# D: everything replaced
sleep 2
: > "$OUT/server-ids"
start_queries 80
read -r ok fail <<< "$(wait_queries 80)"
judge "D. after" 80 "$ok" "$fail" 0

connections > "$OUT/connections.after"
if ! cmp -s "$OUT/connections.before" "$OUT/connections.after"; then
	echo "FAIL: the broker's connections changed: a cancellation cost a connection"
	diff "$OUT/connections.before" "$OUT/connections.after" | sed 's/^/        /' || true
	result=1
fi

echo "kazoo:consumers-cancelled $(kzstat consumers-cancelled || true), kazoo:channels-closed $(kzstat channels-closed || true)"
echo "reply queues now:"
reply_queues | awk -F'\t' '{print "        " $1 " (" $2 " consumers)"}'
echo "Kamailio's log about it:"
docker logs "$KAM" 2>&1 | grep -oE "(on_repair|run_thread|onError)\(\) : [^[:cntrl:]]*" \
	| sed 's/^/        /' | tail -12 || echo "        (nothing)"

if [ "$result" -eq 0 ]; then
	echo "PASS"
fi
exit "$result"
