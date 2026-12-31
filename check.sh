#!/usr/bin/env bash
# Runs the relay against PostgreSQL and Redis in Docker, with a target server
# that can fail, and checks what senders, targets and the owner see.
#
#   ./check.sh [POSTGRES_PACKAGE REDIS_PACKAGE]
#
# The arguments replace the two client packages named in plenty.toml. Needs
# Docker, curl and Python 3. PLENTY names the compiler (default: plenty).
set -euo pipefail

POSTGRES_IMAGE=postgres:19.0-alpine3.25
REDIS_IMAGE=redis:8.12.2-alpine3.23

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
containers=()
relay=
targets=

finish() {
    [ -z "$relay" ] || kill -KILL "$relay" 2>/dev/null || true
    [ -z "$targets" ] || kill -KILL "$targets" 2>/dev/null || true
    [ "${#containers[@]}" -eq 0 ] || docker rm --force --volumes "${containers[@]}" >/dev/null
    rm -rf "$work"
}
trap finish EXIT

# expect NAME WANTED ACTUAL
expect() {
    if [ "$2" != "$3" ]; then
        printf '%s: expected %q, got %q\n' "$1" "$2" "$3" >&2
        cat "$work/errors" >&2 || true
        exit 1
    fi
    echo "ok: $1"
}

# wait_for COMMAND...
wait_for() {
    local tries=0
    until "$@" >/dev/null 2>&1; do
        tries=$((tries + 1))
        [ "$tries" -lt 300 ] || { echo "gave up: $*" >&2; cat "$work/errors" >&2; exit 1; }
        sleep 0.1
    done
}

free_port() {
    python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}

sql() {
    docker exec --interactive "$database" psql --quiet --username relay --tuples-only --no-align --set ON_ERROR_STOP=1 "$@"
}

# send CURL_ARGUMENT...: the status; the body goes to $work/body
send() {
    curl --silent --max-time 15 --write-out '%{http_code}' --output "$work/body" "$@"
}

# admin METHOD PATH [BODY]
admin() {
    send --request "$1" --header "Authorization: Bearer $RELAY_ADMIN_TOKEN" "http://127.0.0.1:$RELAY_PORT$2" ${3:+--data "$3"}
}

field() {
    python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$work/body" "$1"
}

sign() {
    python3 -c 'import hmac, sys; print("sha256=" + hmac.new(bytes.fromhex(sys.argv[1]), sys.argv[2].encode(), "sha256").hexdigest())' "$1" "$2"
}

# post ENDPOINT SECRET KEY BODY
post() {
    send --header "Relay-Signature: $(sign "$2" "$4")" --header "Idempotency-Key: $3" \
        --header 'Content-Type: application/json' --data-binary "$4" "http://127.0.0.1:$RELAY_PORT/hooks/$1"
}

# states EVENT: "path state attempts" for each target
states() {
    admin GET "/events/$1" >/dev/null
    python3 - "$work/body" <<'END'
import json, sys
found = json.load(open(sys.argv[1]))["deliveries"]
print(", ".join(f"{d['url'].rsplit('/', 1)[1]} {d['state']} {d['attempts']}" for d in found))
END
}

settled() {
    [ "$(sql --command "select count(*) from deliveries where state not in ('delivered', 'dead')")" = 0 ]
}

add_endpoint() {
    expect "add endpoint $1" 201 "$(admin POST /endpoints "{\"name\": \"$1\"}")"
    secret=$(field secret)
}

add_target() {
    expect "add target $2 to $1" 201 "$(admin POST "/endpoints/$1/targets" "{\"url\": \"http://127.0.0.1:$target_port/$2\"}")"
}

cp -r "$here/plenty.toml" "$here/src" "$work/"
postgres=$(cd "${1:-$here/../postgres}" && pwd)
redis=$(cd "${2:-$here/../redis}" && pwd)
sed -i "s#^postgres = .*#postgres = { path = \"$postgres\" }#; s#^redis = .*#redis = { path = \"$redis\" }#" "$work/plenty.toml"
(cd "$work" && "${PLENTY:-plenty}" build)

# Docker picks a new port after a restart unless the port is named.
RELAY_DATABASE_PORT=$(free_port)
database=$(docker run --detach --publish "127.0.0.1:$RELAY_DATABASE_PORT:5432" --env POSTGRES_USER=relay \
    --env POSTGRES_PASSWORD=plenty-test "$POSTGRES_IMAGE")
containers+=("$database")
cache=$(docker run --detach --publish 127.0.0.1::6379 "$REDIS_IMAGE")
containers+=("$cache")
wait_for docker exec "$database" pg_isready --quiet --host 127.0.0.1
wait_for docker exec "$cache" redis-cli ping
sql < "$here/schema.sql"

# The targets: /good answers 204, /flaky fails twice for each event, /broken
# always fails, /moved redirects to /good. Each request is a line of JSON.
cat > "$work/targets.py" <<'END'
import collections, http.server, json, sys

seen = collections.Counter()

class Target(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        event = self.headers["Relay-Event"]
        seen[self.path, event] += 1
        status = {"/good": 204, "/broken": 500, "/moved": 302}.get(self.path)
        if status is None:
            status = 500 if seen[self.path, event] <= 2 else 200
        with open(sys.argv[1], "a") as log:
            print(json.dumps([self.path, event, self.headers["Relay-Signature"], self.headers["Content-Type"], body.decode()]), file=log)
        self.send_response(status)
        if status == 302:
            self.send_header("Location", "/good")
        if status != 204:
            self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *_):
        pass

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Target)
print(server.server_port, flush=True)
server.serve_forever()
END
touch "$work/received" "$work/errors"
python3 "$work/targets.py" "$work/received" > "$work/port" &
targets=$!
wait_for test -s "$work/port"
target_port=$(cat "$work/port")

RELAY_REDIS_PORT=$(docker port "$cache" 6379/tcp | sed 's/.*://')
RELAY_PORT=$(free_port)
export RELAY_DATABASE_PORT RELAY_REDIS_PORT RELAY_PORT RELAY_DATABASE_PASSWORD=plenty-test
export RELAY_ADMIN_TOKEN=an-admin-token-for-the-check
export RELAY_MAX_ATTEMPTS=3 RELAY_FIRST_WAIT_MS=100 RELAY_EVENTS_PER_MINUTE=20
start() {
    "$work/target/optimized/relay" > "$work/output" 2>> "$work/errors" &
    relay=$!
    wait_for curl --silent "http://127.0.0.1:$RELAY_PORT/none"
}
start

expect "no admin token" 401 "$(send --request POST "http://127.0.0.1:$RELAY_PORT/endpoints" --data '{"name": "x"}')"
add_endpoint orders
orders=$secret
expect "a name taken" 409 "$(admin POST /endpoints '{"name": "orders"}')"
expect "a malformed endpoint" 400 "$(admin POST /endpoints 'nonsense')"
expect "a target of an unknown endpoint" 404 "$(admin POST /endpoints/none/targets '{"url": "http://127.0.0.1/"}')"
expect "a target that is no http URL" 400 "$(admin POST /endpoints/orders/targets '{"url": "file:///etc/passwd"}')"
for path in broken flaky good moved; do add_target orders "$path"; done

event='{"order": 1, "item": "påron"}'
expect "a wrong signature" 401 "$(post orders 00 first "$event")"
expect "an unknown endpoint" 401 "$(post nowhere "$orders" first "$event")"
expect "no Idempotency-Key" 400 "$(send --header "Relay-Signature: $(sign "$orders" "$event")" --data-binary "$event" "http://127.0.0.1:$RELAY_PORT/hooks/orders")"
expect "a new event" 202 "$(post orders "$orders" first "$event")"
id=$(field event)
expect "the same event again" 200 "$(post orders "$orders" first "$event")"
expect "the same id" "$id" "$(field event)"
expect "another event under its key" 409 "$(post orders "$orders" first '{}')"
wait_for settled
expect "deliveries" "broken dead 3, flaky delivered 3, good delivered 1, moved dead 3" "$(states "$id")"
python3 - "$work/received" "$id" "$(sign "$orders" "$event")" "$event" <<'END'
import json, sys
for line in open(sys.argv[1]):
    path, event, signature, kind, body = json.loads(line)
    assert [event, signature, kind, body] == [sys.argv[2], sys.argv[3], "application/json", sys.argv[4]], line
END
echo "ok: each request carried the event and its signature"
expect "an unknown event" 404 "$(admin GET /events/00000000-0000-0000-0000-000000000000)"

# Senders that post the same event at the same time get one event.
racers=()
for n in 1 2 3 4 5 6 7 8; do
    curl --silent --max-time 15 --output /dev/null --write-out '%{http_code}\n' \
        --header "Relay-Signature: $(sign "$orders" '{"race": 1}')" --header 'Idempotency-Key: race' \
        --data-binary '{"race": 1}' "http://127.0.0.1:$RELAY_PORT/hooks/orders" > "$work/race-$n" &
    racers+=($!)
done
wait "${racers[@]}"
expect "one of eight is new" "7 200,1 202" "$(cat "$work"/race-* | sort | uniq -c | awk '{print $1 " " $2}' | paste -sd,)"

# In any two minutes at most 40 of 45 events are allowed.
add_endpoint busy
busy=$secret
for n in $(seq 45); do post busy "$busy" "event-$n" '{}'; echo; done > "$work/limited"
expect "the limit" "202 429" "$(sort -u "$work/limited" | paste -sd' ')"

add_endpoint steady
steady=$secret
add_target steady good
docker stop --time 1 "$cache" >/dev/null
expect "an event without Redis" 202 "$(post steady "$steady" no-redis '{}')"

docker pause "$database" >/dev/null
expect "a database that does not answer" 503 "$(post steady "$steady" paused '{}')"
docker unpause "$database" >/dev/null
sleep 1
expect "the sender tries again" 202 "$(post steady "$steady" paused '{}')"
docker restart --time 5 "$database" >/dev/null
wait_for docker exec "$database" pg_isready --quiet --host 127.0.0.1
expect "after a database restart" 202 "$(post steady "$steady" restarted '{}')"
wait_for settled

# PostgreSQL ends the session of a request whose statement waits for a lock.
docker exec --detach "$database" psql --username relay --command 'begin; lock table events; select pg_sleep(60)'
wait_for sql --command "select 1 / count(*) from pg_stat_activity where wait_event = 'PgSleep'"
post steady "$steady" ended '{}' > "$work/ended" &
sender=$!
wait_for sql --command "select 1 / count(*) from pg_stat_activity where wait_event_type = 'Lock' and query ilike '%insert into events%'"
sql --command "select pg_terminate_backend(pid) from pg_stat_activity where wait_event_type = 'Lock'" >/dev/null
wait "$sender"
expect "a request whose session is ended" 503 "$(cat "$work/ended")"
sql --command "select pg_terminate_backend(pid) from pg_stat_activity where wait_event = 'PgSleep'" >/dev/null
expect "the sender tries again after that" 202 "$(post steady "$steady" ended '{}')"
wait_for settled

# PostgreSQL ends a session whose commit waits for a replica that does not
# exist. The transaction is already committed.
sql --command "alter system set synchronous_standby_names = 'nobody'" --command 'select pg_reload_conf()' >/dev/null
admin POST /endpoints '{"name": "unknown"}' > "$work/unknown" &
owner=$!
wait_for sql --command "select 1 / count(*) from pg_stat_activity where wait_event = 'SyncRep' and query = 'COMMIT'"
sql --command "select pg_terminate_backend(pid) from pg_stat_activity where wait_event = 'SyncRep'" >/dev/null
wait "$owner"
sql --command "alter system reset synchronous_standby_names" --command 'select pg_reload_conf()' >/dev/null
expect "an endpoint whose commit is not answered" "500 the endpoint may exist, without a known secret" "$(cat "$work/unknown" - "$work/body" <<< ' ' | tr -d '\n')"
expect "it exists" 409 "$(admin POST /endpoints '{"name": "unknown"}')"

# A relay that is killed leaves its deliveries to the next one.
kill -KILL "$relay"
wait "$relay" 2>/dev/null || true
sql --command "insert into events (id, endpoint, key, content_type, body) values ('00000000-0000-0000-0000-000000000001', 'steady', 'left', 'text/plain', 'left')" \
    --command "insert into deliveries (event, target) select '00000000-0000-0000-0000-000000000001', id from targets where endpoint = 'steady'"
start
wait_for settled
expect "a delivery left by a killed relay" "good delivered 1" "$(states 00000000-0000-0000-0000-000000000001)"

kill -TERM "$relay"
status=0
wait "$relay" || status=$?
relay=
expect "exit status" 0 "$status"
expect "the report" "requests:" "$(cut -d ' ' -f 1 "$work/output")"
