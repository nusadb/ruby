# frozen_string_literal: true

module NusaDB
  # Low-level Nusa Wire Protocol codec (docs/wire-protocol.md, PROTOCOL_VERSION 1.4).
  #
  # A frame is [type:u8][len:u32][payload]; len is the total including the 5-byte header.
  # Big-endian throughout; strings are [len:u32][utf8 bytes], not null-terminated.
  module Protocol
    MAGIC = 0x4E55_5341 # "NUSA"
    MAJOR = 1
    # Request minor 4 to receive column types and the types of a statement's parameters. An older
    # server answers at its own minor, in the older forms, which the driver still handles.
    MINOR = 4
    HEADER_LEN = 5
    MAX_FRAME_LEN = 256 * 1024 * 1024
    SCRAM_MECHANISM = 'SCRAM-SHA-256'

    # Frontend type bytes.
    T_STARTUP = 'S'.ord
    T_QUERY = 'Q'.ord
    T_PARSE = 'P'.ord
    T_BIND = 'B'.ord
    T_DESCRIBE = 'D'.ord
    T_EXECUTE = 'E'.ord
    T_CLOSE = 'C'.ord
    T_CANCEL = 'K'.ord # on a connection of its own: [pid:u32][secret:u32]
    T_SYNC = 'Y'.ord
    T_SASL_INITIAL = 'p'.ord
    T_SASL_RESPONSE = 'r'.ord
    T_TERMINATE = 'X'.ord
    T_COPY_DATA = 'd'.ord # COPY ... FROM STDIN data chunk (§12.1)
    T_COPY_DONE = 'c'.ord # end of the client's COPY data stream
    T_COPY_FAIL = 'f'.ord # abort the in-progress COPY: [message:Str]

    # Backend type bytes.
    B_AUTH = 'R'.ord
    B_BACKEND_KEY = 'K'.ord
    B_READY = 'Z'.ord
    B_COMMAND_COMPLETE = 'C'.ord
    B_ERROR = 'E'.ord
    B_ROW_DESCRIPTION = 'T'.ord
    B_ROW_DESCRIPTION_TYPED = 'y'.ord # protocol 1.1 (typed columns)
    B_ROW_DESCRIPTION_META = 'm'.ord # protocol 1.4 (typed columns with metadata)
    B_PARAMETER_DESCRIPTION = 't'.ord # with type tags from protocol 1.4
    B_DATA_ROW = 'D'.ord
    B_COPY_IN = 'G'.ord   # CopyInResponse (§12.1)
    B_COPY_OUT = 'H'.ord  # CopyOutResponse (§12.2)
    B_COPY_DATA = 'd'.ord # a COPY data chunk
    B_COPY_DONE = 'c'.ord # end of the COPY data stream
    B_NOTIFICATION = 'A'.ord # async LISTEN/NOTIFY: [pid:u32][channel:str][payload:str]

    # Column type tags carried by RowDescriptionTyped (protocol 1.1, wire-protocol.md §9.2). Maps the
    # 1-byte tag to a canonical type name; an unknown/0x00 tag is UNKNOWN (treated as text).
    TYPE_TAGS = {
      0x00 => 'UNKNOWN', 0x01 => 'BOOL', 0x02 => 'INT', 0x03 => 'FLOAT', 0x04 => 'NUMERIC',
      0x05 => 'TEXT', 0x06 => 'BYTES', 0x07 => 'DATE', 0x08 => 'TIME', 0x09 => 'TIMETZ',
      0x0A => 'TIMESTAMP', 0x0B => 'TIMESTAMPTZ', 0x0C => 'INTERVAL', 0x0D => 'UUID',
      0x0E => 'JSON', 0x0F => 'ARRAY', 0x10 => 'VECTOR', 0x11 => 'MACADDR', 0x12 => 'INET',
      0x13 => 'CIDR', 0x14 => 'BIT', 0x15 => 'VARBIT', 0x16 => 'RANGE', 0x17 => 'MACADDR8',
      0x18 => 'GEOMETRY', 0x19 => 'TSVECTOR', 0x1A => 'TSQUERY', 0x1B => 'XML'
    }.freeze

    TAG_UNKNOWN = 0x00
    TAG_BOOL = 0x01
    TAG_INT = 0x02
    TAG_FLOAT = 0x03
    TAG_NUMERIC = 0x04
    TAG_TEXT = 0x05
    TAG_BYTES = 0x06
    TAG_DATE = 0x07
    TAG_TIME = 0x08
    TAG_TIMETZ = 0x09
    TAG_TIMESTAMP = 0x0A
    TAG_TIMESTAMPTZ = 0x0B
    TAG_JSON = 0x0E
    TAG_ARRAY = 0x0F
    TAG_VECTOR = 0x10
    TAG_RANGE = 0x16
    TAG_GEOMETRY = 0x18
    # The bit set over the element's tag for an array whose element type is known (protocol 1.2).
    TAG_ARRAY_OF = 0x80

    # Canonical type name for a type tag (UNKNOWN if unrecognised).
    def self.type_name(tag)
      (tag & TAG_ARRAY_OF).zero? ? TYPE_TAGS.fetch(tag, 'UNKNOWN') : 'ARRAY'
    end

    # Auth sub-codes.
    AUTH_OK = 0
    AUTH_SASL = 10
    AUTH_SASL_CONTINUE = 11
    AUTH_SASL_FINAL = 12

    module_function

    def u16(value)
      [value].pack('n')
    end

    def u32(value)
      [value].pack('N')
    end

    def str(value)
      bytes = value.to_s.dup.force_encoding(Encoding::BINARY)
      u32(bytes.bytesize) + bytes
    end

    # Encode a Fields list: [count:u16] then per field present byte + optional [len][bytes].
    def fields(values)
      out = u16(values.length)
      values.each do |v|
        if v.nil?
          out += "\x00".b
        else
          v = v.dup.force_encoding(Encoding::BINARY)
          out += "\x01".b + u32(v.bytesize) + v
        end
      end
      out
    end

    def frame(type, payload)
      total = payload.bytesize + HEADER_LEN
      (type.chr + u32(total) + payload).force_encoding(Encoding::BINARY)
    end

    def startup(user, database)
      payload = u32(MAGIC) + u16(MAJOR) + u16(MINOR) + str(user) + str(database)
      frame(T_STARTUP, payload)
    end

    def query(sql)
      frame(T_QUERY, str(sql))
    end

    # +types+ holds one type tag per parameter; none, or TAG_UNKNOWN, leaves it to the server.
    def parse(name, sql, types = [])
      frame(T_PARSE, str(name) + str(sql) + u16(types.length) + types.pack('C*'))
    end

    def describe_statement(name)
      frame(T_DESCRIBE, 'S'.b + str(name))
    end

    def close_statement(name)
      frame(T_CLOSE, 'S'.b + str(name))
    end

    def cancel(pid, secret)
      frame(T_CANCEL, u32(pid) + u32(secret))
    end

    def bind(portal, statement, values)
      frame(T_BIND, str(portal) + str(statement) + fields(values) + u16(0))
    end

    def describe_portal(name)
      frame(T_DESCRIBE, 'P'.b + str(name))
    end

    def execute(portal, max_rows = 0)
      frame(T_EXECUTE, str(portal) + u32(max_rows))
    end

    def sync
      frame(T_SYNC, ''.b)
    end

    def terminate
      frame(T_TERMINATE, ''.b)
    end

    def sasl_initial(mechanism, data)
      frame(T_SASL_INITIAL, str(mechanism) + u32(data.bytesize) + data)
    end

    def sasl_response(data)
      frame(T_SASL_RESPONSE, data)
    end

    def copy_data(data)
      frame(T_COPY_DATA, data)
    end

    def copy_done
      frame(T_COPY_DONE, ''.b)
    end

    def copy_fail(message)
      frame(T_COPY_FAIL, str(message))
    end
  end

  # Reads the protocol's primitive encodings from a payload buffer. Reading past its end raises.
  class Reader
    def initialize(buf)
      @buf = buf
      @pos = 0
    end

    def take(n)
      raise NusaError.new('nusadb: truncated message', '08P01') if n > @buf.bytesize - @pos

      s = @buf.byteslice(@pos, n)
      @pos += n
      s
    end

    def u8
      take(1).getbyte(0)
    end

    def u16
      take(2).unpack1('n')
    end

    def u32
      take(4).unpack1('N')
    end

    def str
      take(u32).force_encoding(Encoding::UTF_8)
    end

    def rest
      take(@buf.bytesize - @pos)
    end

    # Decode a Fields list; a nil entry is SQL NULL.
    def fields
      Array.new(u16) { u8.zero? ? nil : take(u32) }
    end
  end
end