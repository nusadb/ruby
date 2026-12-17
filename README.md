# nusadb — Ruby driver for NusaDB

A pure-Ruby client (standard library only) that speaks the Nusa Wire Protocol
(`PROTOCOL_VERSION 1.4`) directly over a socket, with TLS and SCRAM-SHA-256 from Ruby's bundled
OpenSSL. Requires Ruby 2.7+. An ActiveRecord adapter is included.

## Install

```bash
gem install nusadb
```

## Usage

```ruby
require 'nusadb'

conn = NusaDB.connect(host: '127.0.0.1', port: 5678, user: 'nusa-root', database: 'nusadb')

conn.query('CREATE TABLE t (id INT NOT NULL, name TEXT)')
conn.execute('INSERT INTO t VALUES ($1, $2)', [1, 'alice'])

result = conn.query('SELECT id, name FROM t WHERE id = $1', [1])
result.each { |row| puts "#{row['id']} #{row['name']}" }   # hash per row
p result.rows                                              # [[1, "alice"]] (INT -> Integer)

conn.close
```

### Connection options

| Option | Default | |
|---|---|---|
| `host`, `port` | `127.0.0.1`, `5678` | An IPv6 address works with or without `[...]`. |
| `user`, `password`, `database` | `nusa-root`, `nusa-root`, `nusadb` | |
| `connect_timeout` | `10` | Seconds for connecting, TLS and login together. |
| `timeout` | none | Seconds a statement may run; a longer one is cancelled and raises `57014`. |
| `tls` | `false` | `true` encrypts and verifies the server's certificate; `'skip-verify'` encrypts without verifying. |
| `tls_ca` | system CAs | PEM file of the CA that signed the server's certificate. |
| `tls_server_name` | `host` | The name the certificate must carry. |
| `tls_cert`, `tls_key` | none | A client certificate, for a server started with `--tls-client-ca`. |

TLS is TLS 1.3, which is what the server speaks. Unknown options raise `ArgumentError`.

### Errors

Every error is a `NusaDB::NusaError` with `sql_state`, the 5-character SQLSTATE: the server's own
code for an error it reports, and for the driver's own errors:

| SQLSTATE | |
|---|---|
| `08001` | Could not connect, or TLS failed. |
| `08003` | The connection is closed. |
| `08006` | The connection was lost, or a response was left unread (a `Timeout.timeout` in the middle of a query, say). The connection is closed: what was left of that response could otherwise reach the next query. |
| `08P01` | The server sent something that is not valid protocol. |
| `22021` | The SQL text or a parameter is not valid UTF-8. |
| `25P02` | `commit` of a transaction in which a statement failed: the server rolled it back. |
| `28000` | Login failed. |
| `42804` | A parameter cannot be sent as the type its placeholder needs. |
| `57014` | The statement was cancelled. |
| `0A000` | `COPY` through `query` (use `copy_in`/`copy_out`). |

### Values

Each cell decodes to the natural Ruby type for its column type: `BOOL` → `true`/`false`, `INT` →
`Integer`, `FLOAT` → `Float` (including `Infinity` and `NaN`), `NUMERIC` → `BigDecimal`, `DATE` →
`Date`, `TIMESTAMP` and `TIMESTAMPTZ` → `Time`, `JSON` → the parsed value, `ARRAY` → `Array` (elements
stay strings), `BYTEA` → a binary `String`. `TEXT`, `UUID`, `TIME` and `INTERVAL` stay UTF-8 strings.
A value that does not parse as its type comes back as its text.

### Parameters

Placeholders are positional **`$1`, `$2`, …**; pass values as the second argument. Each value is
sent as the type the server needs at its placeholder, so a value reaches the column unchanged:

| Ruby value | Sent as |
|---|---|
| `nil` | `NULL` |
| `String`, `Symbol` | text (`'007'` stays `'007'` in a `TEXT` column); a binary (`ASCII-8BIT`) `String` goes as bytes |
| `true`, `false` | `BOOL` |
| `Integer` | `INT`; past 64 bits, `NUMERIC` |
| `Float` | `FLOAT`, without losing digits |
| `BigDecimal` | `NUMERIC` |
| `Time`, `DateTime` | `TIMESTAMPTZ`, or the date/time type of the column |
| `Date` | `DATE` |
| `Hash` | `JSON` |
| `Array` | an array, a `VECTOR`, or `JSON`, as the column needs |

### Several statements

`query` without parameters may hold several statements. Each one that returns rows gives a
`Result`; they are chained through `Result#next_result`.

```ruby
first = conn.query('SELECT 1 AS a; SELECT 2 AS b')
first.rows               # [[1]]
first.next_result.rows   # [[2]]
```

### Prepared statements

```ruby
stmt = conn.prepare('INSERT INTO t VALUES ($1, $2)')
stmt.execute([1, 'a'])
stmt.execute([2, 'b'])
stmt.close
```

`close` frees the statement on the server, along with the connection's next request; so does
garbage collection of a statement that was not closed. `query` with parameters keeps the last 64
statements it prepared.

### Batch (bulk insert/update)

`conn.execute_many(sql, param_sets)` runs one statement once per parameter set, reusing a single
prepared statement, and returns an array of per-set affected-row counts. This is one round trip per
set.

```ruby
counts = conn.execute_many('INSERT INTO t VALUES ($1, $2)', [[1, 'a'], [2, 'b'], [3, 'c']])
```

### Bulk load / export (`COPY`)

`copy_in` / `copy_out` drive the `COPY` sub-protocol — one round trip for the whole dataset. Data
is in the server's text format (tab-delimited fields, `\N` for SQL `NULL`, one row per line); you
write the `COPY` statement with any `WITH (...)` options.

```ruby
require 'stringio'

# Bulk load from an IO (responds to #read) or a String.
loaded = conn.copy_in('COPY t (id, name) FROM STDIN', StringIO.new("1\talice\n2\t\\N\n"))

# Bulk export into an IO (responds to #write).
sink = StringIO.new
exported = conn.copy_out('COPY t TO STDOUT', sink)
```

A `COPY` the server refuses raises, and the connection stays usable. When the sink of `copy_out`
raises, the rest of the export is still read, and then its error is raised.

### Transactions

```ruby
conn.begin_transaction
conn.execute('INSERT INTO t VALUES ($1, $2)', [3, 'c'])
conn.commit                # or conn.rollback
conn.transaction_status    # :idle, :in_transaction or :failed
```

Once a statement in a transaction fails, the server rolls the whole transaction back on `COMMIT`.
`commit` raises `25P02` then, so a transaction that saved nothing is never taken as saved.
`SAVEPOINT`, `ROLLBACK TO SAVEPOINT` and `RELEASE SAVEPOINT` are sent as queries.

### Cancelling

`conn.cancel` asks the server, over a connection of its own, to stop the statement `conn` is running;
that statement then raises `57014`. It is safe to call from another thread. With the `timeout`
option the driver does this itself.

### Authentication

For a server started with `--auth-user USER:PASSWORD`, pass `password:`; the driver runs
SCRAM-SHA-256 and verifies the server's signature.

### Notifications (LISTEN/NOTIFY)

`listen(channel)` subscribes the connection; a `notify(channel, payload)` from any connection on the
same database is then delivered asynchronously. `poll(timeout)` waits for the next one (seconds;
`nil` blocks), or `notifications` drains those buffered during other queries:

```ruby
conn.listen('orders')
# ... elsewhere: other.notify('orders', '42')
note = conn.poll(5)   # => NusaDB::Notification(pid, channel, payload), or nil on timeout
puts "#{note.channel} #{note.payload}"
conn.unlisten('orders')
```

## ActiveRecord

The adapter in `lib/active_record/connection_adapters/nusadb_adapter.rb` supports ActiveRecord 7.0
to 8.1:

```ruby
require "active_record/connection_adapters/nusadb_adapter"

ActiveRecord::Base.establish_connection(
  adapter: "nusadb", host: "127.0.0.1", port: 5678, username: "nusa-root", database: "nusadb")
```

or in `database.yml`:

```yaml
production:
  adapter: nusadb
  host: db.example.com
  username: app
  password: <%= ENV["DB_PASSWORD"] %>
  database: nusadb
  tls: true
  tls_ca: /etc/ssl/nusadb-ca.pem
```

The connection options above (`tls`, `tls_ca`, `tls_cert`, `tls_key`, `tls_server_name`,
`connect_timeout`, `timeout`) are passed through.

What it supports:

- Migrations: `create_table` with the default numbered `id` (`BIGINT GENERATED BY DEFAULT AS
  IDENTITY`), `references` and `add_foreign_key`/`remove_foreign_key`, indexes (unique, partial and
  ordered), `rename_table`, `rename_column`, `change_column`, `change_column_default`,
  `change_column_null`, `drop_table` (with `force: :cascade`).
- Column types: `string` (with `limit`), `text`, `integer`, `bigint`, `float`, `decimal`, `boolean`,
  `date`, `time`, `datetime`, `json`, `binary` and `uuid`.
- The schema dump (`db/schema.rb`): columns, defaults, indexes and foreign keys, and loading it
  again.
- `insert_all`, `upsert_all` (`on_duplicate: :skip` / update, `unique_by`) and `RETURNING`.
- Transactions and nested `transaction(requires_new: true)` blocks as savepoints. A transaction
  whose statement failed raises on commit (`ActiveRecord::TransactionRollbackError`), also when the
  application rescued the error, so it never reports rows as saved that are not.
- Errors as their ActiveRecord classes: `RecordNotUnique`, `NotNullViolation`,
  `InvalidForeignKey`, `ValueTooLong`, `RangeError`, `SerializationFailure`, `Deadlocked`,
  `LockWaitTimeout`, `QueryCanceled`, and `ConnectionFailed` (`ConnectionNotEstablished` on 7.0)
  for a lost connection, which ActiveRecord replaces when it next verifies the connection.

Values are inlined (`prepared_statements` off), so the server sees plain SQL.

Limits that come from the server:

- An index cannot be renamed, so `rename_index` raises, and renaming a table or column keeps its
  indexes' names. `remove_index` still finds them by column.
- The schema dump does not keep an index's sort order or `WHERE` clause; the server does not report
  them.
- A `string` column without `limit` is stored, and dumped, as `text`.

## Test

```bash
NUSADB_SERVER_BIN=/path/to/nusadb-server ruby test/test.rb
NUSADB_SERVER_BIN=/path/to/nusadb-server ruby test/test_activerecord.rb   # needs activerecord
```

The tests boot a real server on a free port. Instead of `NUSADB_SERVER_BIN`, they also find a
`nusadb-server` built in the engine workspace (`CARGO_TARGET_DIR`), or run one from a docker image
named by `NUSADB_SERVER_IMAGE`. The certificates for the TLS tests are made by the test on every
run; none is kept in the repository.

## License

Apache-2.0.
