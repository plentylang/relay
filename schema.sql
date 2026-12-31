create table endpoints (
    name text primary key,
    secret bytea not null
);

create table targets (
    id uuid primary key,
    endpoint text not null references endpoints,
    url text not null,
    unique (endpoint, url)
);

create table events (
    id uuid primary key,
    endpoint text not null references endpoints,
    -- Chosen by the sender. A repeated request has the same key.
    key text not null,
    content_type text not null,
    body bytea not null,
    received_at timestamptz not null default now(),
    unique (endpoint, key)
);

create table deliveries (
    event uuid not null references events,
    target uuid not null references targets,
    state text not null default 'waiting' check (state in ('waiting', 'delivered', 'dead')),
    attempts integer not null default 0,
    -- When to try next. A worker that takes a delivery moves this past the
    -- longest attempt, so a delivery whose worker died is tried again.
    due_at timestamptz not null default now(),
    last_status integer,
    last_error text,
    primary key (event, target)
);

create index deliveries_due on deliveries (due_at) where state = 'waiting';
