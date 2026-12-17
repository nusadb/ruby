# frozen_string_literal: true

require 'bigdecimal'
require 'date'
require 'time'
require 'json'

module NusaDB
  # The result of a statement: column names, rows, and the command tag. A query that held several
  # statements returning rows gives one Result per statement, chained through #next_result.
  class Result
    include Enumerable

    attr_reader :columns, :column_types, :rows, :command
    attr_accessor :next_result

    def initialize(columns, rows, command, column_types = nil)
      @columns = columns
      @rows = rows
      @command = command
      # Per-column type name, parallel to +columns+; each entry is a canonical name such as
      # 'INT'/'TEXT' or nil if the server did not report it.
      @column_types = column_types || Array.new(columns.size)
      @next_result = nil
    end

    # Iterate rows as hashes keyed by column name.
    def each
      return enum_for(:each) unless block_given?

      @rows.each do |row|
        yield @columns.each_with_index.to_h { |name, i| [name, row[i]] }
      end
    end

    def to_a
      each.to_a
    end

    # The affected-row count parsed from the trailing number of the command tag.
    def affected
      return 0 if @command.nil?

      last = @command.split(' ').last
      last =~ /\A\d+\z/ ? last.to_i : 0
    end
  end

  # An asynchronous LISTEN/NOTIFY message delivered by the server: the notifying backend's +pid+, the
  # +channel+, and its (possibly empty) +payload+.
  Notification = Struct.new(:pid, :channel, :payload)

  # One authenticated connection to a NusaDB server. Not safe to share between threads, except for
  # #cancel.
  class Connection
    attr_reader :backend_key

    # Seconds to wait for the server's answer to a cancelled statement before giving up on it.
    CANCEL_GRACE = 10
    # Prepared statements kept for #query and #execute with parameters.
    STATEMENT_CACHE = 64
    TLS_MODES = {
      false => false, nil => false, 'false' => false, true => :verify, 'true' => :verify,
      :verify => :verify, 'skip-verify' => :skip_verify, :skip_verify => :skip_verify
    }.freeze

    # +tls+: true verifies the server's certificate against +tls_ca+ (or the system's CAs) and
    # +tls_server_name+ (or +host+); 'skip-verify' encrypts without verifying. +tls_cert+ and
    # +tls_key+ present a client certificate. +connect_timeout+ bounds connecting, setting up TLS
    # and logging in; +timeout+ (seconds, nil for none) cancels a statement that runs longer.
    def initialize(host: '127.0.0.1', port: 5678, user: 'nusa-root', database: 'nusadb', password: 'nusa-root',
                   connect_timeout: 10, timeout: nil, tls: false, tls_ca: nil, tls_cert: nil, tls_key: nil,
                   tls_server_name: nil)
      unless TLS_MODES.key?(tls)
        raise ArgumentError, "nusadb: tls must be true, false or 'skip-verify', not #{tls.inspect}"
      end
      if !TLS_MODES[tls] && (tls_ca || tls_cert || tls_key || tls_server_name)
        raise ArgumentError, 'nusadb: tls_* options need tls: true'
      end
      raise ArgumentError, 'nusadb: tls_cert and tls_key go together' if tls_cert.nil? != tls_key.nil?

      @config = {
        host: host.to_s.delete('[]'), port: Integer(port), connect_timeout: positive(connect_timeout, :connect_timeout),
        tls: TLS_MODES[tls], tls_ca: tls_ca, tls_cert: tls_cert, tls_key: tls_key, tls_server_name: tls_server_name
      }
      @timeout = timeout && positive(timeout, :timeout)
      @user = user
      @counter = 0
      @backend_key = nil
      @busy = false
      @tx_status = 'I'
      # Statements no longer used, closed along with the next request. A finalizer may add to it.
      @released = []
      @statements = {}
      # Async LISTEN/NOTIFY messages received while reading other responses; drained by #notifications.
      @notifications = []
      @transport = Transport.open(@config)
      begin
        @transport.deadline = @config[:connect_timeout]
        handshake(user, database, password)
        @transport.deadline = nil
      rescue StandardError
        drop
        raise
      end
    end

    # Run one SQL string, optionally with positional parameters ($1, $2, …). Without parameters the
    # string may hold several statements; each that returns rows gives a Result of its own, chained
    # through Result#next_result.
    def query(sql, params = [])
      if params && !params.empty?
        cached_statement(sql).execute(params)
      else
        request(Protocol.query(utf8_sql(sql)))
        shape(collect)
      end
    end

    # Prepare a statement for repeated execution; returns an object with #execute(params).
    def prepare(sql)
      Statement.new(self, sql)
    end

    # Run a statement returning the affected-row count.
    def execute(sql, params = [])
      query(sql, params).affected
    end

    # Run one statement once per parameter set, reusing a single prepared statement — the bulk
    # insert/update path. Returns an Array of per-set affected-row counts.
    def execute_many(sql, param_sets)
      stmt = prepare(sql)
      (param_sets || []).map { |params| stmt.execute(params).affected }
    ensure
      stmt&.close
    end

    # :idle, :in_transaction or :failed, as the server last reported it.
    def transaction_status
      { 'I' => :idle, 'T' => :in_transaction, 'E' => :failed }.fetch(@tx_status, :idle)
    end

    # Whether a transaction is open, including one begun with a plain BEGIN statement.
    def in_transaction?
      transaction_status != :idle
    end

    def begin_transaction
      query('BEGIN')
      nil
    end

    # Commits. After a statement in the transaction failed, the server answers COMMIT by rolling
    # back; that raises (SQLSTATE 25P02), as nothing was saved. The transaction is over either way.
    def commit
      failed = transaction_status == :failed
      tag = query('COMMIT').command
      return nil unless failed || tag == 'ROLLBACK'

      raise NusaError.new(
        'nusadb: an earlier statement failed, so the transaction was rolled back instead of committed', '25P02'
      )
    end

    def rollback
      query('ROLLBACK')
      nil
    end

    # Ask the server, over a connection of its own, to stop the statement this connection is running,
    # which then fails with SQLSTATE 57014. Safe to call from another thread or a signal handler.
    # Does nothing when the server cannot be reached.
    def cancel
      key = @backend_key
      return nil if key.nil? || closed?

      side = Transport.open(@config)
      side.deadline = @config[:connect_timeout]
      side.write(Protocol.cancel(key[:pid], key[:secret]))
      side.read(1) # the server closes the connection once it has acted
    rescue NusaError
      nil # that close, or a server that cannot be reached
    ensure
      side&.close
    end

    # Bulk-load via COPY ... FROM STDIN (§12.1). +source+ is an IO (responds to #read) or a String
    # already in the server's text format (tab-delimited, \N for NULL). Returns the loaded row count.
    # A refused COPY (bad SQL, an RLS-protected table) raises; the connection stays usable.
    def copy_in(sql, source)
      request(Protocol.query(utf8_sql(sql)))
      await_copy_start(Protocol::B_COPY_IN)
      @transport.deadline = nil # sending the data takes its own time
      if source.respond_to?(:read)
        loop do
          begin
            chunk = source.read(65_536)
          rescue StandardError => e
            send_frame(Protocol.copy_fail('nusadb: client read error during COPY'))
            drain_to_ready
            raise NusaError.new("nusadb: COPY source read failed: #{e.message}", '57014')
          end
          break if chunk.nil?

          send_frame(Protocol.copy_data(chunk.b)) unless chunk.empty?
        end
      else
        bytes = source.to_s.b
        (0...bytes.bytesize).step(65_536) { |off| send_frame(Protocol.copy_data(bytes.byteslice(off, 65_536))) }
      end
      start_timer
      send_frame(Protocol.copy_done)
      finish_copy
    end

    # Bulk-export via COPY ... TO STDOUT (§12.2). Writes each data chunk to +sink+ (responds to
    # #write) in the server's text format; returns the exported row count. When the sink raises, the
    # rest of the export is still read, so the connection stays usable, and then the error is raised.
    def copy_out(sql, sink)
      request(Protocol.query(utf8_sql(sql)))
      await_copy_start(Protocol::B_COPY_OUT)
      sink_error = nil
      loop do
        type, reader = read_message
        case type
        when Protocol::B_COPY_DATA
          start_timer
          begin
            sink.write(reader.rest) if sink_error.nil?
          rescue StandardError => e
            sink_error = e
          end
        when Protocol::B_COPY_DONE then break
        when Protocol::B_ERROR
          err = server_error(reader)
          drain_to_ready
          raise err
        end
      end
      count = finish_copy
      raise sink_error if sink_error

      count
    end

    def close
      return if closed?

      begin
        send_frame(Protocol.terminate)
      rescue NusaError
        nil # it is being closed anyway
      end
      drop
    end

    def closed?
      @transport.nil?
    end

    # Whether a statement can be sent: the connection is open and no earlier response was left
    # unread.
    def usable?
      !closed? && !@busy
    end

    # Subscribe to asynchronous notifications on +channel+ (+LISTEN channel+). Collect them with
    # #notifications or #poll.
    def listen(channel)
      query("LISTEN #{quote_identifier(channel)}")
      nil
    end

    # Stop listening on +channel+ (+UNLISTEN channel+); +nil+ unlistens all (+UNLISTEN *+).
    def unlisten(channel = nil)
      target = channel.nil? ? '*' : quote_identifier(channel)
      query("UNLISTEN #{target}")
      nil
    end

    # Send a notification on +channel+ with an optional +payload+ (+NOTIFY channel[, 'payload']+).
    def notify(channel, payload = nil)
      sql = "NOTIFY #{quote_identifier(channel)}"
      sql += ", #{quote_literal(payload)}" unless payload.nil?
      query(sql)
      nil
    end

    # Return and clear the notifications already received (buffered while reading other responses).
    # Does not touch the socket -- use #poll to wait for new ones.
    def notifications
      pending = @notifications
      @notifications = []
      pending
    end

    # Wait up to +timeout+ seconds for the next notification (a buffered one is returned immediately;
    # +nil+ on timeout). +timeout+ of +nil+ blocks until one arrives. Only meaningful after #listen.
    def poll(timeout = 0)
      return @notifications.shift unless @notifications.empty?

      ensure_open
      deadline = timeout && monotonic + timeout
      loop do
        left = deadline && [deadline - monotonic, 0].max
        return nil unless io { |t| t.readable?(left) }

        type, reader = read_frame
        case type
        when Protocol::B_NOTIFICATION then return decode_notification(reader)
        when Protocol::B_ERROR
          drop # sent unasked only as the server closes the connection
          raise server_error(reader)
        end
      end
    end

    # @api private: store +sql+ as a server-side statement; returns its name and parameter types.
    def prepare_statement(sql)
      name = fresh_name('stmt')
      request(Protocol.parse(name, utf8_sql(sql)) + Protocol.describe_statement(name) + Protocol.sync)
      begin
        [name, collect[:param_types]]
      rescue NusaError
        release_statement(name)
        raise
      end
    end

    # @api private: run a stored statement, parsing it again first with +types+ when +sql+ is given.
    def run_statement(name, values, sql, types)
      parse = sql ? Protocol.close_statement(name) + Protocol.parse(name, utf8_sql(sql), types) : ''.b
      request(parse + Protocol.bind('', name, values) + Protocol.describe_portal('') +
              Protocol.execute('', 0) + Protocol.sync)
      shape(collect)
    end

    # @api private: close a server-side statement along with the next request.
    def release_statement(name)
      @released << name unless closed?
    end

    # @api private: kept for callers of the 0.1 API.
    def run_prepared(name, params)
      run_statement(name, params.map { |v| Params.encode(v, Protocol::TAG_UNKNOWN)[0] }, nil, [])
    end

    private

    def positive(value, name)
      number = Float(value)
      raise ArgumentError, "nusadb: #{name} must be a positive number of seconds" unless number.positive?

      number
    rescue TypeError
      raise ArgumentError, "nusadb: #{name} must be a positive number of seconds"
    end

    def cached_statement(sql)
      stmt = @statements.delete(sql)
      if stmt.nil? || stmt.closed?
        @statements.shift[1].close while @statements.size >= STATEMENT_CACHE
        stmt = Statement.new(self, sql)
      end
      @statements[sql] = stmt # most recently used last
    end

    def decode_notification(reader)
      Notification.new(reader.u32, reader.str, reader.str)
    end

    # Quote an identifier (a LISTEN/NOTIFY channel) so an arbitrary name is emitted safely; the
    # server folds a quoted identifier to its literal value.
    def quote_identifier(name)
      %("#{name.to_s.gsub('"', '""')}")
    end

    # Quote a string as a SQL literal ('...', doubling '), for a NOTIFY payload.
    def quote_literal(text)
      "'#{text.to_s.gsub("'", "''")}'"
    end

    # SQL that is not valid UTF-8 would make the server drop the connection.
    def utf8_sql(sql)
      text = sql.to_s
      text = text.encode(Encoding::UTF_8) unless [Encoding::UTF_8, Encoding::BINARY, Encoding::US_ASCII].include?(text.encoding)
      return text if text.dup.force_encoding(Encoding::UTF_8).valid_encoding?

      raise NusaError.new('nusadb: the SQL text is not valid UTF-8', '22021')
    rescue EncodingError
      raise NusaError.new('nusadb: the SQL text is not valid UTF-8', '22021')
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # --- requests and responses ---

    def ensure_open
      raise NusaError.new('nusadb: the connection is closed', '08003') if closed?
    end

    # Give the connection up: nothing more can be sent or read on it.
    def drop
      @transport&.close
      @transport = nil
      @busy = false
      @released.clear
      @statements.clear
      @tx_status = 'I'
    end

    # Run the block on the transport. A failure there, or an exception raised into it (a timeout,
    # say), loses the connection: what is left of the response cannot be told apart from the next.
    def io
      ensure_open
      yield @transport
    rescue NusaError => e
      drop if %w[08006 08P01].include?(e.sql_state)
      raise
    end

    def send_frame(frame)
      io { |t| t.write(frame) }
    end

    # Send a request, whose response ends with ReadyForQuery.
    def request(frames)
      ensure_open
      if @busy
        # An earlier response was abandoned part way. Reading on would hand its rows to this request.
        drop
        raise NusaError.new('nusadb: connection lost: an earlier response was not read to its end', '08006')
      end
      closing = @released.shift(@released.size).map { |name| Protocol.close_statement(name) }.join.b
      @busy = true
      start_timer
      if closing.empty?
        send_frame(frames)
      else
        send_frame(closing + Protocol.sync + frames)
        drain_to_ready
        @busy = true
        start_timer
      end
    end

    # With a +timeout+, cancel the statement when the server takes longer than that.
    def start_timer
      return if @timeout.nil? || closed?

      transport = @transport
      transport.set_deadline(@timeout) do
        cancel
        # The server answers a cancelled statement with an error; if it does not, give up.
        transport.set_deadline(CANCEL_GRACE)
        true
      end
    end

    def read_message
      loop do
        type, reader = read_frame
        if type == Protocol::B_NOTIFICATION
          # A pending LISTEN/NOTIFY message can lead the next query's response; buffer it.
          @notifications << decode_notification(reader)
          next
        end
        if type == Protocol::B_READY
          @busy = false
          @tx_status = reader.rest
          @tx_status = 'I' if @tx_status.empty?
          @transport.deadline = nil
        end
        return [type, reader]
      end
    end

    def read_frame
      io do |t|
        header = t.read(Protocol::HEADER_LEN)
        type = header.getbyte(0)
        total = header.byteslice(1, 4).unpack1('N')
        if total < Protocol::HEADER_LEN || total > Protocol::MAX_FRAME_LEN
          raise NusaError.new("nusadb: invalid frame length #{total}", '08P01')
        end

        [type, Reader.new(total > Protocol::HEADER_LEN ? t.read(total - Protocol::HEADER_LEN) : ''.b)]
      end
    end

    def handshake(user, database, password)
      send_frame(Protocol.startup(user, database))
      loop do
        type, reader = read_message
        case type
        when Protocol::B_READY then return
        when Protocol::B_ERROR then raise server_error(reader)
        when Protocol::B_AUTH
          scram(reader, user, password) if reader.u32 == Protocol::AUTH_SASL
        when Protocol::B_BACKEND_KEY
          @backend_key = { pid: reader.u32, secret: reader.u32 }
        end
      end
    end

    def scram(offer, user, password)
      count = offer.u16
      supported = false
      count.times { supported = true if offer.str == Protocol::SCRAM_MECHANISM }
      raise NusaError.new('nusadb: server offered no supported SASL mechanism', '28000') unless supported
      raise NusaError.new('nusadb: server requires a password but none was given', '28000') if password.nil?

      scram = Scram.new(user)
      send_frame(Protocol.sasl_initial(Protocol::SCRAM_MECHANISM, scram.full_client_first.b))

      type, reader = read_message
      raise server_error(reader) if type == Protocol::B_ERROR
      unless type == Protocol::B_AUTH && reader.u32 == Protocol::AUTH_SASL_CONTINUE
        raise NusaError.new('nusadb: expected a SASL continue message', '08P01')
      end

      server_first = reader.rest.force_encoding(Encoding::UTF_8)

      send_frame(Protocol.sasl_response(scram.client_final(password, server_first).b))

      type, reader = read_message
      raise server_error(reader) if type == Protocol::B_ERROR
      unless type == Protocol::B_AUTH && reader.u32 == Protocol::AUTH_SASL_FINAL
        raise NusaError.new('nusadb: expected a SASL final message', '08P01')
      end
      return if scram.verify_server_final(reader.rest.force_encoding(Encoding::UTF_8))

      raise NusaError.new('nusadb: server signature did not verify', '28000')
    end

    # Read a response to its end. Each statement that returns rows gives one entry of :sets.
    def collect
      result = { sets: [], tag: nil, param_types: [] }
      error = nil
      loop do
        type, reader = read_message
        case type
        when Protocol::B_ROW_DESCRIPTION, Protocol::B_ROW_DESCRIPTION_TYPED, Protocol::B_ROW_DESCRIPTION_META
          result[:sets] << describe(type, reader).merge(rows: [], tag: nil)
        when Protocol::B_DATA_ROW
          result[:sets].last[:rows] << reader.fields
        when Protocol::B_COMMAND_COMPLETE
          result[:tag] = reader.str
          open_set = result[:sets].last
          open_set[:tag] ||= result[:tag] if open_set
        when Protocol::B_PARAMETER_DESCRIPTION
          count = reader.u16
          tags = reader.rest # empty before protocol 1.4
          result[:param_types] = tags.empty? ? Array.new(count, Protocol::TAG_UNKNOWN) : tags.unpack('C*')
        when Protocol::B_COPY_IN, Protocol::B_COPY_OUT
          error = refuse_copy(type)
        when Protocol::B_ERROR
          error ||= server_error(reader)
        when Protocol::B_READY
          raise error if error

          return result
        end
      end
    end

    def describe(type, reader)
      columns = []
      types = []
      reader.u16.times do
        columns << reader.str
        # From protocol 1.1 each column has a 1-byte type tag (§9.2), and from 1.4 metadata (§9.5).
        types << (type == Protocol::B_ROW_DESCRIPTION ? nil : Protocol.type_name(reader.u8))
        reader.take(reader.u16) if type == Protocol::B_ROW_DESCRIPTION_META
      end
      { columns: columns, column_types: types }
    end

    # Answer a COPY that was not run through the method for its direction.
    def refuse_copy(type)
      if type == Protocol::B_COPY_OUT
        return NusaError.new('nusadb: COPY ... TO STDOUT needs copy_out', '0A000')
      end

      # The server now waits for data that will never come: refuse, or both sides wait.
      send_frame(Protocol.copy_fail('the statement was not run through copy_in'))
      NusaError.new('nusadb: COPY ... FROM STDIN needs copy_in', '0A000')
    end

    # Read until the expected CopyInResponse/CopyOutResponse; a refused COPY arrives as Error then
    # ReadyForQuery and is raised, the connection left ready.
    def await_copy_start(expected)
      error = nil
      loop do
        type, reader = read_message
        case type
        when expected
          return if error.nil?

          error = refuse_copy(type)
        when Protocol::B_COPY_IN, Protocol::B_COPY_OUT then error = refuse_copy(type)
        when Protocol::B_ERROR then error ||= server_error(reader)
        when Protocol::B_READY
          raise(error || NusaError.new('nusadb: COPY did not start', '08P01'))
        end
      end
    end

    # Drain to ReadyForQuery, returning the row count from the "COPY <n>" command tag.
    def finish_copy
      tag = nil
      error = nil
      loop do
        type, reader = read_message
        case type
        when Protocol::B_COMMAND_COMPLETE then tag = reader.str
        when Protocol::B_ERROR then error ||= server_error(reader)
        when Protocol::B_READY
          raise error if error

          return Result.new([], [], tag).affected
        end
      end
    end

    def drain_to_ready
      loop { break if read_message[0] == Protocol::B_READY }
    end

    def shape(raw)
      results = raw[:sets].map do |set|
        types = set[:column_types]
        rows = set[:rows].map { |fields| fields.each_index.map { |i| decode_cell(fields[i], types[i]) } }
        Result.new(set[:columns], rows, set[:tag] || raw[:tag], types)
      end
      return Result.new([], [], raw[:tag]) if results.empty?

      results.each_cons(2) { |a, b| a.next_result = b }
      results.first
    end

    # Decode a text-format cell into the natural Ruby type for its type tag: BOOL -> boolean, INT ->
    # Integer, FLOAT -> Float, NUMERIC -> BigDecimal, DATE -> Date, TIMESTAMP -> Time, JSON -> parsed
    # value, ARRAY -> Array, BYTES -> binary String. TEXT/UUID/TIME/INTERVAL stay UTF-8 strings. A
    # value that does not parse as its tag falls back to the raw text.
    def decode_cell(cell, type)
      return nil if cell.nil?
      return decode_bytea(cell) if type == 'BYTES'

      text = cell.force_encoding(Encoding::UTF_8)
      case type
      when 'BOOL' then %w[true t 1].include?(text)
      when 'INT' then (Integer(text, 10) rescue text)
      when 'FLOAT' then decode_float(text)
      when 'NUMERIC' then (BigDecimal(text) rescue text)
      when 'DATE' then (Date.parse(text) rescue text)
      when 'TIMESTAMP', 'TIMESTAMPTZ' then (Time.parse(text) rescue text)
      when 'JSON' then (JSON.parse(text) rescue text)
      when 'ARRAY' then (parse_array(text) rescue text)
      else text
      end
    end

    def decode_float(text)
      case text
      when 'Infinity' then Float::INFINITY
      when '-Infinity' then -Float::INFINITY
      when 'NaN' then Float::NAN
      else (Float(text) rescue text)
      end
    end

    def decode_bytea(cell)
      text = cell.force_encoding(Encoding::UTF_8)
      hex = text.start_with?('\x') ? text[2..] : text
      [hex].pack('H*')
    end

    # Parse a SQL array literal (`{a,b,c}`, possibly nested, quoted, or with NULL) into a Ruby
    # Array. Elements stay strings; a quoted element is unescaped and an unquoted NULL becomes nil.
    def parse_array(text)
      value, pos = parse_array_at(text, 0)
      raise 'trailing array data' unless pos == text.length

      value
    end

    def parse_array_at(text, pos)
      raise 'not an array' unless text[pos] == '{'

      pos += 1
      items = []
      return [items, pos + 1] if text[pos] == '}'

      loop do
        case text[pos]
        when '{' then val, pos = parse_array_at(text, pos)
        when '"' then val, pos = parse_quoted_at(text, pos)
        else val, pos = parse_unquoted_at(text, pos)
        end
        items << val
        case text[pos]
        when ',' then pos += 1
        when '}' then return [items, pos + 1]
        else raise 'malformed array'
        end
      end
    end

    def parse_quoted_at(text, pos)
      pos += 1 # opening quote
      out = +''
      while text[pos] != '"'
        raise 'unterminated array element' if pos >= text.length

        pos += 1 if text[pos] == '\\'
        out << text[pos]
        pos += 1
      end
      [out, pos + 1]
    end

    def parse_unquoted_at(text, pos)
      start = pos
      pos += 1 while pos < text.length && text[pos] != ',' && text[pos] != '}'
      token = text[start...pos]
      [token == 'NULL' ? nil : token, pos]
    end

    def fresh_name(prefix)
      @counter += 1
      "nusa_#{prefix}_#{@counter}"
    end

    def server_error(reader)
      code = reader.str
      message = reader.str
      NusaError.new("nusadb: #{message}", code)
    end
  end

  # A prepared statement. The server-side statement is freed by #close, or after the object is
  # garbage collected, along with the connection's next request.
  class Statement
    def self.releaser(connection, name)
      proc { connection.release_statement(name) }
    end

    def initialize(connection, sql)
      @connection = connection
      @sql = sql
      @closed = false
      @name, @param_types = connection.prepare_statement(sql)
      # The type tags the server-side statement was last parsed with; nil when unknown.
      @declared = nil
      ObjectSpace.define_finalizer(self, self.class.releaser(connection, @name))
    end

    # The server-side name, nil once closed.
    def name
      @closed ? nil : @name
    end

    def closed?
      @closed
    end

    def execute(params = [])
      raise NusaError.new('nusadb: the statement is closed', '26000') if closed?

      values = []
      types = []
      (params || []).each_with_index do |value, i|
        text, type = Params.encode(value, @param_types[i] || Protocol::TAG_UNKNOWN)
        type = (@declared && @declared[i]) || Protocol::TAG_UNKNOWN if value.nil? # NULL fits any type
        values << text
        types << type
      end
      # A parameter's type is declared when a statement is parsed, so values of other types than
      # last time need it parsed again.
      parse_again = @declared != types
      @declared = nil
      result = @connection.run_statement(@name, values, parse_again ? @sql : nil, types)
      @declared = types
      result
    end

    def close
      return if closed?

      @closed = true
      ObjectSpace.undefine_finalizer(self)
      @connection.release_statement(@name)
    end
  end
end
