-- The schema of the last-resort off-site backup (offsite.sh). Idempotent: the
-- push applies it before every upload. Every value in it is ciphertext or a fact about ciphertext; the item names are the declared
-- names of the module, not secrets.
--
--   offsite_blob      one row per distinct item content, content-addressed by its dedup tag (HMAC-SHA256 of the plaintext under a key
--                     that never leaves the server). data is the age ciphertext (zstd -19 inside) as bytea; the server itself guarantees that
--                     sha256 and size describe exactly the bytes it holds (CHECK constraints), so a transfer that changed a byte fails.
--   offsite_set       one row per day: the set of that day's run, with the host and the age recipient it was encrypted to.
--   offsite_set_item  the set's references: (day, item) -> tag, with the source's time. A set costs only these rows when no item changed.
set client_min_messages = warning; -- the "already exists, skipping" notices of every run
create table if not exists offsite_blob (
  tag       bytea primary key check (octet_length(tag) = 32),
  sha256    bytea not null check (octet_length(sha256) = 32),
  size      integer not null check (size > 0),
  data      bytea not null,
  stored_at timestamptz not null default now(),
  constraint offsite_blob_sha256 check (sha256 = sha256(data)),
  constraint offsite_blob_size check (size = octet_length(data))
);
-- The ciphertext is incompressible: store it out of line without a compression attempt.
alter table offsite_blob alter column data set storage external;

create table if not exists offsite_set (
  day       date primary key,
  taken_at  timestamptz not null default now(),
  host      text not null check (host ~ '^[a-z0-9.-]+$'),
  recipient text not null check (recipient ~ '^age1[0-9a-z]{58}$'),
  items     integer not null check (items > 0),
  notes     text[] not null default '{}' -- what the monthly check must report: failed items, a missing copy, a header without its disk
);
alter table offsite_set add column if not exists notes text[] not null default '{}'; -- sets stored before the notes column existed

create table if not exists offsite_set_item (
  day  date not null references offsite_set (day) on delete cascade,
  item text not null check (item ~ '^[a-z0-9-]+$'),
  tag  bytea not null references offsite_blob (tag),
  source_time timestamptz, -- the source file's mtime where there is one (dumps, snapshot, the laptop's copy): the check's age limits
  primary key (day, item)
);
create index if not exists offsite_set_item_tag on offsite_set_item (tag);
