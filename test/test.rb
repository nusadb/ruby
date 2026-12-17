# frozen_string_literal: true

# Integration tests for the NusaDB Ruby driver against a real server.
# Run: NUSADB_SERVER_BIN=/path/to/nusadb-server ruby test/test.rb

require 'fileutils'
require 'openssl'
require 'socket'
require 'tmpdir'
require_relative 'server'
require_relative '../lib/nusadb'

unless TestServer.available?
  warn "SKIP: #{TestServer.unavailable_reason}"
  exit 0
end

# Runs far longer than any test waits.
SLOW_QUERY = 'SELECT count(*) FROM generate_series(1, 1000000000) g'

def start_server(*extra, host: '127.0.0.1')
  TestServer.start(*extra, host: host)
end

def stop_server(server)
  TestServer.stop(server)
end

$passed = 0
$failed = 0

def check(name)
  yield
  $passed += 1
  puts "ok   - #{name}"
rescue StandardError => e
  $failed += 1
  puts "FAIL - #{name}\n      #{e.message}"
end

def expect(condition, what)
  raise "expectation failed: #{what}" unless condition
end

# Expect the block to raise a NusaError with this SQLSTATE.
def expect_error(sql_state)
  yield
rescue NusaDB::NusaError => e
  expect(e.sql_state == sql_state, "SQLSTATE #{e.sql_state} == #{sql_state}: #{e.message}")
else
  raise "expectation failed: SQLSTATE #{sql_state}, but nothing was raised"
end

# A CA, a server certificate for 127.0.0.1 and a client certificate, in a new directory. They are
# made on every run so that no key is kept in the repository.
def make_certificates
  dir = Dir.mktmpdir('nusadb-ruby-tls-')
  make = lambda do |name, issuer, issuer_key, serial, extensions|
    key = OpenSSL::PKey::RSA.new(2048)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = serial
    cert.subject = OpenSSL::X509::Name.parse("/CN=nusadb test #{name}")
    cert.issuer = issuer ? issuer.subject : cert.subject
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 86_400
    ef = OpenSSL::X509::ExtensionFactory.new
    ef.subject_certificate = cert
    ef.issuer_certificate = issuer || cert
    extensions.each { |oid, value, critical| cert.add_extension(ef.create_extension(oid, value, critical)) }
    cert.sign(issuer_key || key, OpenSSL::Digest.new('SHA256'))
    [cert, key]
  end
  ca, ca_key = make.call('ca', nil, nil, 1, [%w[basicConstraints CA:TRUE] + [true], %w[keyUsage keyCertSign] + [true]])
  cert, key = make.call('server', ca, ca_key, 2, [%w[basicConstraints CA:FALSE] + [false],
                                                  %w[extendedKeyUsage serverAuth] + [false],
                                                  ['subjectAltName', 'IP:127.0.0.1', false]])
  client, client_key = make.call('client', ca, ca_key, 3, [%w[basicConstraints CA:FALSE] + [false],
                                                          %w[extendedKeyUsage clientAuth] + [false]])
  files = { ca: ca.to_pem, cert: cert.to_pem, key: key.to_pem, client_cert: client.to_pem, client_key: client_key.to_pem }
  paths = { dir: dir }
  files.each do |name, pem|
    paths[name] = File.join(dir, "#{name}.pem")
    File.write(paths[name], pem)
  end
  paths
end

trust = start_server
begin
  port = trust[:port]

  check('simple query round trip') do
    conn = NusaDB.connect(port: port, user: 'u', database: 'nusadb')
    conn.query('CREATE TABLE rb_simple (id INT NOT NULL, name TEXT)')
    expect(conn.execute("INSERT INTO rb_simple VALUES (5, 'alice')") == 1, 'insert count == 1')
    result = conn.query('SELECT id, name FROM rb_simple')
    expect(result.columns == %w[id name], 'columns')
    # Protocol 1.1 typed metadata (R42-B.03): per-column type names.
    expect(result.column_types == %w[INT TEXT], 'column types')
    expect(result.rows == [[5, 'alice']], 'one row') # INT -> Integer, TEXT -> String
    expect(result.to_a == [{ 'id' => 5, 'name' => 'alice' }], 'hash rows')
    conn.close
  end

  check('copy bulk load and export') do
    require 'stringio'
    conn = NusaDB.connect(port: port, user: 'u', database: 'nusadb')
    conn.query('CREATE TABLE rb_copy (id INT NOT NULL, name TEXT, PRIMARY KEY (id))')

    # COPY FROM STDIN: tab-delimited rows, \N for NULL.
    loaded = conn.copy_in('COPY rb_copy FROM STDIN', StringIO.new("1\talice\n2\t\\N\n3\tcarol\n"))
    expect(loaded == 3, 'copy_in loaded 3 rows')

    result = conn.query('SELECT id, name FROM rb_copy ORDER BY id')
    expect(result.rows == [[1, 'alice'], [2, nil], [3, 'carol']], 'rows with NULL')

    # COPY TO STDOUT: bytes come back in the same text format.
    sink = StringIO.new
    exported = conn.copy_out('COPY rb_copy TO STDOUT', sink)
    expect(exported == 3, 'copy_out exported 3 rows')
    expect(sink.string.split("\n") == ["1\talice", "2\t\\N", "3\tcarol"], 'exported text')

    # A refused COPY raises; the connection stays usable.
    raised = false
    begin
      conn.copy_in('COPY no_such_table FROM STDIN', StringIO.new(''))
    rescue NusaDB::NusaError
      raised = true
    end
    expect(raised, 'COPY into a missing table raises')
    expect(conn.query('SELECT count(*) FROM rb_copy').rows.length == 1, 'connection usable')
    conn.close
  end

  check('bytea round trip') do
    conn = NusaDB.connect(port: port, user: 'u', database: 'nusadb')
    conn.query('CREATE TABLE bt (id INT NOT NULL, data BYTEA, PRIMARY KEY (id))')
    payload = "\xde\xad\xbe\xef\x00\x7f".b
    conn.execute('INSERT INTO bt VALUES ($1, $2)', [1, payload])
    conn.execute('INSERT INTO bt VALUES ($1, $2)', [2, ''.b])
    conn.execute('INSERT INTO bt VALUES ($1, $2)', [3, nil])
    result = conn.query('SELECT id, data FROM bt ORDER BY id')
    expect(result.rows[0][1] == payload, 'bytea round-trips losslessly')
    expect(result.rows[0][1].encoding == Encoding::BINARY, 'bytea decodes to a binary String')
    expect(result.rows[1][1] == ''.b, 'empty bytea')
    expect(result.rows[2][1].nil?, 'null bytea')
    conn.close
  end

  check('typed value decoding') do
    conn = NusaDB.connect(port: port, user: 'u', database: 'nusadb')
    conn.query('CREATE TABLE rb_typed (b BOOL, i INT, f FLOAT, n NUMERIC(10,2), ' \
               'd DATE, ts TIMESTAMP, arr INT[])')
    conn.query("INSERT INTO rb_typed VALUES (true, 42, 1.5, 12.34, DATE '2024-01-15', " \
               "TIMESTAMP '2024-01-15 10:30:00', ARRAY[1, 2, 3])")
    row = conn.query('SELECT b, i, f, n, d, ts, arr FROM rb_typed').rows[0]
    b, i, f, n, d, ts, arr = row
    expect(b == true, 'BOOL -> true')
    expect(i == 42 && i.is_a?(Integer), 'INT -> Integer 42')
    expect(f == 1.5 && f.is_a?(Float), 'FLOAT -> Float 1.5')
    expect(n == BigDecimal('12.34'), 'NUMERIC -> BigDecimal')
    expect(d.is_a?(Date), 'DATE -> Date')
    expect(ts.is_a?(Time), 'TIMESTAMP -> Time')
    expect(arr == %w[1 2 3], 'ARRAY -> Array of strings')
    conn.close
  end

  check('NULL values decode to nil') do
    conn = NusaDB.connect(port: port, user: 'u', database: 'nusadb')
    conn.query('CREATE TABLE rb_typed_null (b BOOL, i INT, d DATE, arr INT[])')
    conn.query('INSERT INTO rb_typed_null VALUES (NULL, NULL, NULL, NULL)')
    expect(conn.query('SELECT b, i, d, arr FROM rb_typed_null').rows == [[nil, nil, nil, nil]], 'all nil')
    conn.close
  end

  check('parameterised query with NULL') do
    conn = NusaDB.connect(port: port, user: 'u', database: 'nusadb')
    conn.query('CREATE TABLE rb_params (id INT NOT NULL, name TEXT)')
    conn.execute('INSERT INTO rb_params VALUES ($1, $2)', [1, 'alice'])
    conn.execute('INSERT INTO rb_params VALUES ($1, $2)', [2, nil])
    result = conn.query('SELECT id, name FROM rb_params WHERE id = $1', [2])
    expect(result.rows == [[2, nil]], 'row is [2, nil]')
    conn.close
  end

  check('prepared statement reused') do
    conn = NusaDB.connect(port: port, user: 'u', database: 'nusadb')
    conn.query('CREATE TABLE rb_prep (id INT NOT NULL)')
    stmt = conn.prepare('INSERT INTO rb_prep VALUES ($1)')
    (1..3).each { |i| stmt.execute([i]) }
    expect(conn.query('SELECT id FROM rb_prep').rows.length == 3, 'three rows')
    conn.close
  end

  check('execute_many bulk insert') do
    conn = NusaDB.connect(port: port, user: 'u', database: 'nusadb')
    conn.query('CREATE TABLE rb_batch (id INT NOT NULL, name TEXT)')
    counts = conn.execute_many('INSERT INTO rb_batch VALUES ($1, $2)', [[1, 'a'], [2, 'b'], [3, 'c']])
    expect(counts == [1, 1, 1], 'each set affected 1 row')
    expect(conn.query('SELECT count(*) FROM rb_batch').rows[0][0] == 3, 'three rows persisted')
    expect(conn.execute_many('INSERT INTO rb_batch VALUES ($1, $2)', []) == [], 'empty batch is a no-op')
    conn.close
  end

  check('query surface') do
    conn = NusaDB.connect(port: port, user: 'u', database: 'nusadb')
    conn.query('CREATE TABLE surf_a (id INT NOT NULL, grp TEXT, v INT)')
    conn.execute("INSERT INTO surf_a VALUES (1, 'a', 10)")
    conn.execute("INSERT INTO surf_a VALUES (2, 'a', 30)")
    conn.execute("INSERT INTO surf_a VALUES (3, 'b', 20)")
    conn.execute("INSERT INTO surf_a VALUES (4, 'b', 20)")
    conn.execute("INSERT INTO surf_a VALUES (5, 'a', 10)")
    conn.query('CREATE TABLE surf_b (id INT NOT NULL, a_id INT, tag TEXT)')
    conn.execute("INSERT INTO surf_b VALUES (10, 1, 'p')")
    conn.execute("INSERT INTO surf_b VALUES (11, 1, 'q')")
    conn.execute("INSERT INTO surf_b VALUES (12, 2, 'r')")

    surface = [
      ['A ORDER BY',    'SELECT id FROM surf_a ORDER BY v DESC, id', 5],
      ['B DISTINCT',    'SELECT DISTINCT v FROM surf_a ORDER BY v', 3],
      ['C DISTINCT ON', 'SELECT DISTINCT ON (grp) grp, v FROM surf_a ORDER BY grp, v', 2],
      ['D LIMIT',       'SELECT id FROM surf_a ORDER BY id LIMIT 2', 2],
      ['E OFFSET',      'SELECT id FROM surf_a ORDER BY id LIMIT 2 OFFSET 3', 2],
      ['F GROUP/HAVING', 'SELECT grp, count(*) FROM surf_a GROUP BY grp HAVING count(*) > 1 ORDER BY grp', 2],
      ['G window',      'SELECT id, row_number() OVER (PARTITION BY grp ORDER BY v) FROM surf_a ORDER BY id', 5],
      ['H CTE',         'WITH g AS (SELECT grp, count(*) c FROM surf_a GROUP BY grp) SELECT count(*) FROM g', 1],
      ['I subquery IN', 'SELECT id FROM surf_a WHERE v IN (SELECT max(v) FROM surf_a) ORDER BY id', 1],
      ['J UNION',       'SELECT id FROM surf_a WHERE id = 1 UNION SELECT id FROM surf_a WHERE id = 2', 2],
      ['K INNER JOIN',  'SELECT surf_a.grp, surf_b.tag FROM surf_a JOIN surf_b ON surf_a.id = surf_b.a_id ORDER BY surf_b.id', 3],
      ['L LEFT JOIN',   'SELECT surf_a.grp, surf_b.tag FROM surf_a LEFT JOIN surf_b ON surf_a.id = surf_b.a_id ORDER BY surf_a.id, surf_b.id', 6],
      ['M RIGHT JOIN',  'SELECT surf_a.grp, surf_b.tag FROM surf_a RIGHT JOIN surf_b ON surf_a.id = surf_b.a_id ORDER BY surf_b.id', 3],
      ['N FULL JOIN',   'SELECT surf_a.grp, surf_b.tag FROM surf_a FULL JOIN surf_b ON surf_a.id = surf_b.a_id ORDER BY surf_a.id, surf_b.id', 6],
      ['O CROSS JOIN',  'SELECT surf_a.id, surf_b.id FROM surf_a CROSS JOIN surf_b', 15],
      ['P LATERAL',     'SELECT surf_a.id, l.tag FROM surf_a JOIN LATERAL (SELECT tag FROM surf_b WHERE surf_b.a_id = surf_a.id LIMIT 1) l ON true ORDER BY surf_a.id', 2]
    ]
    surface.each do |label, sql, want|
      got = conn.query(sql).rows.length
      expect(got == want, "#{label} returns #{want} rows (got #{got})")
    end
    conn.close
  end

  check('server error surfaces and connection survives') do
    conn = NusaDB.connect(port: port, user: 'u', database: 'nusadb')
    threw = false
    begin
      conn.query('SELECT * FROM ghost')
    rescue NusaDB::NusaError => e
      threw = true
      expect(e.sql_state.length == 5, '5-char SQLSTATE')
    end
    expect(threw, 'missing table raises')
    expect(conn.query('SELECT 1').rows.length == 1, 'connection usable after error')
    conn.close
  end

  check('LISTEN/NOTIFY self-delivery') do
    conn = NusaDB.connect(port: port, user: 'u', database: 'nusadb')
    conn.listen('rb_chan')
    # Self-delivery: NOTIFY on a channel this connection listens to comes back to it.
    conn.notify('rb_chan', 'hello')
    note = conn.poll(5)
    expect(!note.nil?, 'a notification was delivered')
    expect(note.channel == 'rb_chan', 'channel is rb_chan')
    expect(note.payload == 'hello', 'payload is hello')
    # NOTIFY without a payload delivers an empty string.
    conn.notify('rb_chan')
    note2 = conn.poll(5)
    expect(!note2.nil? && note2.payload == '', 'empty payload')
    # After UNLISTEN, a further NOTIFY is not delivered (poll times out -> nil).
    conn.unlisten('rb_chan')
    conn.notify('rb_chan', 'ignored')
    expect(conn.poll(0.3).nil?, 'no notification after unlisten')
    conn.close
  end

  check('savepoint rollback and release') do
    conn = NusaDB.connect(port: port, user: 'u', database: 'nusadb')
    conn.query('CREATE TABLE rb_sp (id INT NOT NULL)')
    conn.query('BEGIN')
    conn.query('INSERT INTO rb_sp VALUES (1)')
    conn.query('SAVEPOINT sp1')
    conn.query('INSERT INTO rb_sp VALUES (2)')
    conn.query('ROLLBACK TO SAVEPOINT sp1') # undoes (2), keeps (1)
    conn.query('INSERT INTO rb_sp VALUES (3)')
    conn.query('SAVEPOINT sp2')
    conn.query('INSERT INTO rb_sp VALUES (4)')
    conn.query('RELEASE SAVEPOINT sp2') # keeps (4)
    conn.query('COMMIT')
    rows = conn.query('SELECT id FROM rb_sp ORDER BY id').rows
    expect(rows == [[1], [3], [4]], 'savepoint kept 1,3,4 (2 rolled back)')
    conn.close
  end

  check('parameters reach the column unchanged') do
    conn = NusaDB.connect(port: port, user: 'u')
    zoned = Time.new(2026, 1, 2, 3, 4, Rational(5678, 1000), '+02:00')
    # [column type, bound value, value read back]
    cases = [
      ['BIGINT', 5, 5],
      ['BIGINT', '9007199254740993', 9_007_199_254_740_993],
      ['BIGINT', 5.0, 5],
      ['NUMERIC', 2**70, BigDecimal((2**70).to_s)],
      ['FLOAT', 0.1 + 0.2, 0.1 + 0.2],
      ['FLOAT', 1.0e25, 1.0e25],
      ['FLOAT', Float::INFINITY, Float::INFINITY],
      ['FLOAT', '1.5', 1.5],
      ['NUMERIC(20,2)', '1.50', BigDecimal('1.50')],
      ['NUMERIC(20,4)', BigDecimal('1.2345'), BigDecimal('1.2345')],
      ['NUMERIC(20,2)', 1.25, BigDecimal('1.25')],
      ['TEXT', '007', '007'],
      ['TEXT', 'true', 'true'],
      ['TEXT', '1e3', '1e3'],
      ['TEXT', '', ''],
      ['TEXT', 5, '5'],
      ['TEXT', :sym, 'sym'],
      ['TEXT', "caf\u00e9".encode('ISO-8859-1'), "caf\u00e9"], # text in another encoding arrives as UTF-8
      ['BOOL', false, false],
      ['BOOL', 't', true],
      ['BYTEA', "\x00\xff'\\".b, "\x00\xff'\\".b],
      ['BYTEA', '\x00ff', "\x00\xff".b],
      ['DATE', Date.new(2026, 1, 2), Date.new(2026, 1, 2)],
      ['DATE', zoned, Date.new(2026, 1, 2)],
      ['TIME', zoned, '03:04:05.678'],
      ['TIMETZ', zoned, '03:04:05.678+02'],
      ['TIMESTAMP', zoned, Time.utc(2026, 1, 2, 3, 4, Rational(5678, 1000))],
      ['TIMESTAMPTZ', zoned, Time.utc(2026, 1, 2, 1, 4, Rational(5678, 1000))],
      ['INTERVAL', '1 day 02:00:00', '1 day 02:00:00'],
      ['UUID', '550e8400-e29b-41d4-a716-446655440000', '550e8400-e29b-41d4-a716-446655440000'],
      ['JSON', { 'a' => [1, 'b'] }, { 'a' => [1, 'b'] }],
      ['JSON', '{"a": 1}', { 'a' => 1 }],
      ['JSON', [1, 2], [1, 2]],
      ['INT[]', [1, 2, nil], ['1', '2', nil]],
      ['TEXT[]', ['a"b', 'c\\d', 'NULL', 'x,y', ''], ['a"b', 'c\\d', 'NULL', 'x,y', '']],
      ['VECTOR(3)', [1, 2.5, 3], '[1,2.5,3]'],
      ['INET', '10.0.0.1', '10.0.0.1'],
      ['BIT(3)', '101', '101'],
      ['INT4RANGE', '[1,5)', '[1,5)']
    ]
    cases.each_with_index do |(type, value, want), i|
      label = "#{type} case #{i}"
      conn.query("CREATE TABLE rb_param_#{i} (v #{type})")
      conn.query("INSERT INTO rb_param_#{i} VALUES ($1)", [value])
      got = conn.query("SELECT v FROM rb_param_#{i}").rows[0][0]
      expect(got == want && got.class == want.class, "#{label}: got #{got.inspect}")
      same = conn.query("SELECT count(*) FROM rb_param_#{i} WHERE v = $1", [value]).rows[0][0]
      expect(same == 1, "#{label}: compares equal to itself")
    end
    conn.close
  end

  check('values that cannot be bound are refused') do
    conn = NusaDB.connect(port: port, user: 'u')
    conn.query('CREATE TABLE rb_refused (t TEXT, n INT)')
    expect_error('42804') { conn.query('INSERT INTO rb_refused (t) VALUES ($1)', [['a']]) }
    expect_error('42804') { conn.query('INSERT INTO rb_refused (n) VALUES ($1)', ["\xff\x00".b]) }
    expect_error('22021') { conn.query("SELECT '\xff'".b) }
    expect(conn.query('SELECT count(*) FROM rb_refused').rows == [[0]], 'nothing was stored; still usable')
    conn.close
  end

  check('a prepared statement takes values of changing types') do
    conn = NusaDB.connect(port: port, user: 'u')
    conn.query('CREATE TABLE rb_retype (n NUMERIC, t TEXT)')
    stmt = conn.prepare('INSERT INTO rb_retype VALUES ($1, $2)')
    [[1, 'a'], [nil, nil], ['2.5', 7], [3.25, 'b'], [4, 'c']].each { |params| stmt.execute(params) }
    rows = conn.query('SELECT n, t FROM rb_retype').rows.map { |n, t| [n&.to_s('F'), t] }
    expect(rows == [['1.0', 'a'], [nil, nil], ['2.5', '7'], ['3.25', 'b'], ['4.0', 'c']], "rows #{rows.inspect}")
    expect_error('22P02') { stmt.execute(%w[abc x]) }
    expect(stmt.execute([5, 'd']).affected == 1, 'usable after an error')
    conn.close
  end

  check('several statements give several results') do
    conn = NusaDB.connect(port: port, user: 'u')
    result = conn.query('SELECT 1 AS a; SELECT 2 AS b, 3 AS c')
    expect(result.columns == %w[a] && result.rows == [[1]], 'first result')
    second = result.next_result
    expect(second && second.columns == %w[b c] && second.rows == [[2, 3]], 'second result')
    expect(second.next_result.nil?, 'no third')
    conn.close
  end

  check('COPY through the wrong method is refused') do
    require 'stringio'
    conn = NusaDB.connect(port: port, user: 'u')
    conn.query('CREATE TABLE rb_copy_misuse (id INT)')
    conn.query('INSERT INTO rb_copy_misuse VALUES (1)')
    copy_in = 'COPY rb_copy_misuse FROM STDIN'
    copy_out = 'COPY rb_copy_misuse TO STDOUT'
    [
      -> { conn.query(copy_in) },
      -> { conn.query(copy_out) },
      -> { conn.copy_in(copy_out, "2\n") },
      -> { conn.copy_out(copy_in, StringIO.new) }
    ].each do |call|
      expect_error('0A000') { call.call }
      expect(conn.query('SELECT count(*) FROM rb_copy_misuse').rows == [[1]], 'connection usable')
    end
    failing = Object.new
    def failing.write(_data)
      raise IOError, 'sink failed'
    end
    raised = begin
      conn.copy_out(copy_out, failing)
      nil
    rescue IOError => e
      e.message
    end
    expect(raised == 'sink failed', "the sink's error is raised: #{raised.inspect}")
    expect(conn.query('SELECT 7').rows == [[7]], 'connection usable')
    conn.close
  end

  check('commit of a failed transaction raises') do
    conn = NusaDB.connect(port: port, user: 'u')
    conn.query('CREATE TABLE rb_failed_tx (id INT PRIMARY KEY)')
    conn.begin_transaction
    expect(conn.transaction_status == :in_transaction, 'in a transaction')
    conn.query('INSERT INTO rb_failed_tx VALUES (1)')
    expect_error('23505') { conn.query('INSERT INTO rb_failed_tx VALUES (1)') }
    expect(conn.transaction_status == :failed, 'failed')
    expect_error('25P02') { conn.commit }
    expect(!conn.in_transaction?, 'the transaction is over')
    expect(conn.query('SELECT count(*) FROM rb_failed_tx').rows == [[0]], 'nothing was stored')
    conn.query('BEGIN')
    expect(conn.in_transaction?, 'after a plain BEGIN')
    conn.rollback
    expect(!conn.in_transaction?, 'after rollback')
    conn.close
  end

  check('an interrupted response never reaches a later query') do
    require 'timeout'
    conn = NusaDB.connect(port: port, user: 'u')
    begin
      Timeout.timeout(0.5) { conn.query(SLOW_QUERY) }
      raise 'the query was not interrupted'
    rescue Timeout::Error
      nil
    end
    expect_error('08006') { conn.query('SELECT 5') }
    expect_error('08003') { conn.query('SELECT 6') }
    expect(conn.closed?, 'the connection is closed')
  end

  check('timeout cancels the statement') do
    conn = NusaDB.connect(port: port, user: 'u', timeout: 0.5)
    started = Time.now
    expect_error('57014') { conn.query(SLOW_QUERY) }
    expect(Time.now - started < 8, 'it did not run to its end')
    expect(conn.query('SELECT 3').rows == [[3]], 'the next query gets its own result')
    conn.close
  end

  check('cancel from another thread') do
    conn = NusaDB.connect(port: port, user: 'u')
    canceller = Thread.new do
      sleep 1
      conn.cancel
    end
    expect_error('57014') { conn.query(SLOW_QUERY) }
    canceller.join
    expect(conn.query('SELECT 4').rows == [[4]], 'connection usable')
    conn.close
  end

  check('a closed connection says so') do
    conn = NusaDB.connect(port: port, user: 'u')
    stmt = conn.prepare('SELECT 1')
    conn.close
    conn.close
    expect_error('08003') { conn.query('SELECT 1') }
    expect_error('08003') { stmt.execute }
  end

  check('unused prepared statements are freed') do
    conn = NusaDB.connect(port: port, user: 'u')
    stmt = conn.prepare('SELECT 1')
    name = stmt.name
    expect(conn.run_statement(name, [], nil, []).rows == [[1]], 'the statement is there')
    stmt.close
    expect(conn.query('SELECT 8').rows == [[8]], 'the request that frees it')
    expect_error('26000') { conn.run_statement(name, [], nil, []) }
    conn.close
  end

  check('connection options are checked') do
    [{ tls: 'yes' }, { tls_ca: '/x' }, { timeout: 0 }, { connect_timeout: -1 }, { tls: true, tls_cert: '/x' }].each do |options|
      threw = begin
        NusaDB.connect(port: port, user: 'u', **options)
        false
      rescue ArgumentError
        true
      end
      expect(threw, "refused: #{options.inspect}")
    end
  end

  check('truncated messages are refused') do
    expect_error('08P01') { NusaDB::Reader.new("\x00\x00\x00\x09abc".b).str }
  end
ensure
  stop_server(trust)
end

ipv6 = begin
  TCPServer.new('::1', 0).close
  true
rescue SystemCallError, SocketError
  false
end
if ipv6
  server = start_server(host: '::1')
  begin
    check('IPv6 host') do
      ['::1', '[::1]'].each do |host|
        conn = NusaDB.connect(host: host, port: server[:port], user: 'u')
        expect(conn.query('SELECT 1').rows == [[1]], host)
        conn.close
      end
    end
  ensure
    stop_server(server)
  end
else
  puts 'skip - IPv6 host (no IPv6 here)'
end

certs = make_certificates
begin
  tls = start_server('--tls-cert', certs[:cert], '--tls-key', certs[:key], '--auth-user', 'alice:secret')
  begin
    opts = { port: tls[:port], user: 'alice', password: 'secret' }

    check('TLS with a verified certificate') do
      conn = NusaDB.connect(**opts, tls: true, tls_ca: certs[:ca])
      big = 'x' * 3_000_000
      expect(conn.query('SELECT length($1)', [big]).rows == [[3_000_000]], 'a large parameter arrives whole')
      expect(conn.query("SELECT repeat('y', 3000000)").rows[0][0] == 'y' * 3_000_000, 'a large value comes back')
      expect(conn.poll(0.2).nil?, 'polling waits and returns')
      conn.listen('tls_chan')
      conn.notify('tls_chan', 'hi')
      note = conn.poll(5)
      expect(note && note.payload == 'hi', 'a notification arrives')
      conn.close
    end

    check('TLS refuses what it cannot verify') do
      expect_error('08001') { NusaDB.connect(**opts, tls: true) }
      expect_error('08001') { NusaDB.connect(**opts, tls: true, tls_ca: certs[:ca], tls_server_name: 'other.example') }
    end

    check('TLS without verification') do
      conn = NusaDB.connect(**opts, tls: 'skip-verify')
      expect(conn.query('SELECT 1').rows == [[1]], 'query')
      conn.close
    end

    check('TLS timeout cancels over TLS') do
      conn = NusaDB.connect(**opts, tls: true, tls_ca: certs[:ca], timeout: 1.5)
      expect_error('57014') { conn.query(SLOW_QUERY) }
      expect(conn.query('SELECT 1').rows == [[1]], 'connection usable')
      conn.close
    end

    check('a plain connection to a TLS server fails in time') do
      started = Time.now
      threw = begin
        NusaDB.connect(**opts, connect_timeout: 2)
        false
      rescue NusaDB::NusaError
        true
      end
      expect(threw && Time.now - started < 5, 'refused within the connect timeout')
    end
  ensure
    stop_server(tls)
  end

  mutual = start_server('--tls-cert', certs[:cert], '--tls-key', certs[:key], '--tls-client-ca', certs[:ca])
  begin
    check('TLS client certificate') do
      opts = { port: mutual[:port], user: 'u', tls: true, tls_ca: certs[:ca] }
      threw = begin
        NusaDB.connect(**opts).query('SELECT 1')
        false
      rescue NusaDB::NusaError
        true
      end
      expect(threw, 'refused without a certificate')
      conn = NusaDB.connect(**opts, tls_cert: certs[:client_cert], tls_key: certs[:client_key])
      expect(conn.query('SELECT 1').rows == [[1]], 'accepted with one')
      conn.close
    end
  ensure
    stop_server(mutual)
  end
ensure
  FileUtils.remove_entry(certs[:dir])
end

check('SCRAM escapes the user name') do
  first = NusaDB::Scram.new('a,b=c').full_client_first
  expect(first.include?('n=a=2Cb=3Dc,r='), first)
end

check('SCRAM refuses a nonce that is not an extension of its own') do
  expect_error('28000') do
    NusaDB::Scram.new('u').client_final('pw', "r=someone-else,s=#{['salt'].pack('m0')},i=4096")
  end
end


auth = start_server('--auth-user', 'alice:secret')
begin
  port = auth[:port]

  check('scram correct password') do
    conn = NusaDB.connect(port: port, user: 'alice', database: 'nusadb', password: 'secret')
    expect(conn.query('SELECT 1').rows.length == 1, 'authenticated query')
    conn.close
  end

  check('scram wrong password') do
    threw = false
    begin
      NusaDB.connect(port: port, user: 'alice', database: 'nusadb', password: 'wrong')
    rescue NusaDB::NusaError
      threw = true
    end
    expect(threw, 'wrong password rejected')
  end
ensure
  stop_server(auth)
end

puts "\n#{$passed} passed, #{$failed} failed"
exit($failed.zero? ? 0 : 1)
