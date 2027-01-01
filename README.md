# relay

A webhook relay, written in [Plenty](https://github.com/plentylang/plenty). It
accepts signed events over HTTP, stores them in PostgreSQL, and posts each one
to every target of its endpoint until the target answers with a 2xx status.
Redis counts events for a limit per endpoint and minute.

It is a trial of Plenty's actor HTTP server with the
[`postgres`](https://github.com/plentylang/postgres) and
[`redis`](https://github.com/plentylang/redis) packages in one service.

## Run it

The relay finds the two packages in checkouts beside its own:

```sh
git clone https://github.com/plentylang/postgres.git
git clone https://github.com/plentylang/redis.git
git clone https://github.com/plentylang/relay.git
cd relay
```

It needs parts of `std` that Plenty 0.9.20 does not have. Until the release
that does, build the compiler from a revision of Plenty that contains
`stdlib/std/net/transport.plenty` and `stdlib/std/net/pool.plenty`.

With PostgreSQL and Redis running, create the tables and start the relay:

```sh
psql --username relay < schema.sql
RELAY_ADMIN_TOKEN=... RELAY_DATABASE_PASSWORD=... plenty run
```

| Variable | Default | Meaning |
|---|---|---|
| `RELAY_ADMIN_TOKEN` | none | Bearer token of the owner, at least 16 bytes |
| `RELAY_PORT` | 8080 | Port on 127.0.0.1 |
| `RELAY_DATABASE_HOST`, `_PORT`, `_PASSWORD` | 127.0.0.1, 5432, none | PostgreSQL; user and database are `relay` |
| `RELAY_REDIS_HOST`, `_PORT` | 127.0.0.1, 6379 | Redis |
| `RELAY_MAX_ATTEMPTS` | 10 | Attempts before a delivery is `dead` |
| `RELAY_FIRST_WAIT_MS` | 1000 | Wait after the first failure; it doubles, up to an hour |
| `RELAY_EVENTS_PER_MINUTE` | 600 | Limit for each endpoint |

## Interface

| Request | Body | Answer |
|---|---|---|
| `POST /endpoints` | `{"name": "orders"}` | 201 with the endpoint's secret, shown only here |
| `POST /endpoints/{endpoint}/targets` | `{"url": "http://…"}` | 201 |
| `GET /events/{id}` | | 200 with the state of each delivery |
| `POST /hooks/{endpoint}` | the event | 202 if new, 200 if repeated, both with its id |

The first three need `Authorization: Bearer TOKEN`. A sender adds two headers:

- `Relay-Signature`: `sha256=` and the HMAC-SHA256 of the body in hexadecimal.
  The key is the bytes that the hexadecimal secret stands for.
- `Idempotency-Key`: 1 to 200 bytes. Repeating a request with its key stores
  nothing twice; another body under the same key gets 409.

Targets get the body with its `Content-Type`, a `Relay-Signature` made the same
way, and `Relay-Event`, the id.

## What it promises

- An event answered with 202 is stored with its deliveries in one transaction.
- Delivery is at least once and in no particular order. A target sees an event
  twice if the relay stops between the answer and recording it, so targets
  should remember `Relay-Event`.
- A delivery whose relay was killed is tried again after 60 seconds.
- If PostgreSQL is lost or too slow while it adds an endpoint, the answer is
  500. The endpoint may then exist, but nobody knows its secret. Use another
  name.
- Several relays can share one database.
- Without Redis, events are accepted without a limit. Without PostgreSQL,
  senders get 503 and should try again.

## Limits

- Targets are `http` only, and so is the relay; put a TLS proxy in front.
- The owner may name any host as a target, including internal ones. Anyone with
  the admin token can therefore make the relay post to your network.
- Secrets are stored as they are, since signing needs them.
- Events are never deleted.

## Check it

`plenty test` tests the signature. `./check.sh` builds the relay, runs it with
PostgreSQL and Redis in Docker and a target server that fails on purpose, and
stops, pauses, restarts and kills the parts.

## Licence

Either of the [MIT licence](LICENSE-MIT) or the
[Apache License, Version 2.0](LICENSE-APACHE), at your option.
