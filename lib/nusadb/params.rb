# frozen_string_literal: true

require 'bigdecimal'
require 'date'
require 'json'

module NusaDB
  # Encodes statement parameters. Every value is sent as text together with the type it is meant as
  # (docs/wire-protocol.md §10.4): without one the server guesses from the text, and reads the
  # string "007" as the number 7.
  #
  # @api private
  module Params
    INT64 = (-2**63..2**63 - 1).freeze
    HEX_BYTES = /\A\\x(?:\h\h)*\z/.freeze
    INTEGER_TEXT = /\A[+-]?\d+\z/.freeze

    module_function

    # Returns the text (nil is SQL NULL) and the type tag to declare, for a value bound to a
    # parameter the server gives +type+ (TAG_UNKNOWN when it cannot tell).
    def encode(value, type)
      case value
      when nil then [nil, Protocol::TAG_UNKNOWN]
      when String then encode_string(value, type)
      when Symbol then encode_string(value.to_s, type)
      when true, false then [value.to_s, type == Protocol::TAG_JSON ? type : Protocol::TAG_BOOL]
      when Integer then encode_integer(value, type)
      when Float then encode_float(value, type)
      when BigDecimal then encode_decimal(value, type)
      when DateTime, Time then encode_time(value.is_a?(DateTime) ? value.to_time : value, type)
      when Date then encode_date(value, type)
      when Array then encode_array(value, type)
      when Hash then [json(value), Protocol::TAG_JSON]
      else encode_string(value.to_s, type)
      end
    end

    def textual?(type)
      type == Protocol::TAG_TEXT || type == Protocol::TAG_JSON
    end

    def encode_string(value, type)
      return encode_bytes(value) if type == Protocol::TAG_BYTES

      if value.encoding == Encoding::BINARY && !value.ascii_only?
        return encode_bytes(value) if type == Protocol::TAG_UNKNOWN
        unless value.dup.force_encoding(Encoding::UTF_8).valid_encoding?
          raise NusaError.new("nusadb: cannot bind binary data to a parameter of type #{Protocol.type_name(type)}", '42804')
        end
      end
      text = utf8(value)
      case type
      when Protocol::TAG_INT, Protocol::TAG_FLOAT
        # Declared as the number it is; a fraction compares with an INT column as a NUMERIC.
        return [text, type] if text.match?(INTEGER_TEXT)

        [text, numeric_text?(text) ? Protocol::TAG_NUMERIC : Protocol::TAG_TEXT]
      when Protocol::TAG_BOOL
        [text, %w[true false t f].include?(text.downcase) ? type : Protocol::TAG_TEXT]
      when Protocol::TAG_RANGE, Protocol::TAG_GEOMETRY
        [text, Protocol::TAG_UNKNOWN] # typed where it is used
      else
        convertible = type == Protocol::TAG_NUMERIC ||
                      (type > Protocol::TAG_TEXT && type != Protocol::TAG_ARRAY &&
                       type != Protocol::TAG_VECTOR && type < Protocol::TAG_ARRAY_OF)
        [text, convertible ? type : Protocol::TAG_TEXT]
      end
    end

    # A binary String goes to BYTEA as its bytes. So does a text String, unless it is already the
    # `\x<hex>` form the server reads as bytes.
    def encode_bytes(value)
      return [value, Protocol::TAG_BYTES] if value.encoding != Encoding::BINARY && value.match?(HEX_BYTES)

      ["\\x#{value.unpack1('H*')}", Protocol::TAG_BYTES]
    end
    def encode_integer(value, type)
      return [value.to_s, type] if textual?(type)
      return [value.to_s, Protocol::TAG_INT] if INT64.cover?(value)

      [value.to_s, type == Protocol::TAG_FLOAT ? type : Protocol::TAG_NUMERIC]
    end

    def encode_float(value, type)
      text = float_text(value)
      return [text, type] if textual?(type)
      # round() and division give whole floats.
      whole = value.finite? && value == value.floor && INT64.cover?(value.to_i)
      return [value.to_i.to_s, Protocol::TAG_INT] if type == Protocol::TAG_INT && whole
      return [text, Protocol::TAG_NUMERIC] if type == Protocol::TAG_NUMERIC && value.finite?

      [text, Protocol::TAG_FLOAT]
    end

    def encode_decimal(value, type)
      return [float_text(value.to_f), Protocol::TAG_FLOAT] unless value.finite?

      text = value.to_s('F').sub(/\.0\z/, '')
      return [text, type] if textual?(type) || type == Protocol::TAG_FLOAT
      return [text, Protocol::TAG_INT] if type == Protocol::TAG_INT && text.match?(INTEGER_TEXT)

      [text, Protocol::TAG_NUMERIC]
    end

    # Float#to_s is the shortest text that reads back as the same number.
    def float_text(value)
      return 'NaN' if value.nan?
      return value.positive? ? 'Infinity' : '-Infinity' if value.infinite?

      value.to_s
    end

    # A TIMESTAMPTZ gets the instant. The types without a zone get the date and clock time the
    # value shows in its own zone.
    def encode_time(value, type)
      case type
      when Protocol::TAG_DATE then [value.strftime('%Y-%m-%d'), type]
      when Protocol::TAG_TIME then [value.strftime('%H:%M:%S.%6N'), type]
      when Protocol::TAG_TIMETZ then [value.strftime('%H:%M:%S.%6N%:z'), type]
      when Protocol::TAG_TIMESTAMP, Protocol::TAG_TEXT then [value.strftime('%Y-%m-%d %H:%M:%S.%6N'), type]
      else [value.strftime('%Y-%m-%d %H:%M:%S.%6N%:z'), Protocol::TAG_TIMESTAMPTZ]
      end
    end

    def encode_date(value, type)
      case type
      when Protocol::TAG_TIMESTAMP, Protocol::TAG_TIMESTAMPTZ, Protocol::TAG_TEXT then [value.iso8601, type]
      else [value.iso8601, Protocol::TAG_DATE]
      end
    end

    def encode_array(value, type)
      return [json(value), type] if type == Protocol::TAG_JSON
      return ["[#{value.map { |v| element(v) }.join(',')}]", type] if type == Protocol::TAG_VECTOR

      if type == Protocol::TAG_UNKNOWN || type == Protocol::TAG_ARRAY || type >= Protocol::TAG_ARRAY_OF
        return [array_text(value), type == Protocol::TAG_UNKNOWN ? Protocol::TAG_ARRAY : type]
      end

      raise NusaError.new("nusadb: cannot bind an Array to a parameter of type #{Protocol.type_name(type)}", '42804')
    end

    def array_text(value)
      "{#{value.map { |v| element(v) }.join(',')}}"
    end

    def element(value)
      return 'NULL' if value.nil?
      return array_text(value) if value.is_a?(Array)

      text, = encode(value, Protocol::TAG_UNKNOWN)
      return text if value.is_a?(Numeric) || value == true || value == false

      %("#{text.gsub(/(["\\])/) { "\\#{Regexp.last_match(1)}" }}")
    end

    def json(value)
      JSON.generate(value)
    rescue JSON::GeneratorError => e
      raise NusaError.new("nusadb: cannot encode a parameter as JSON: #{e.message}", '22032')
    end

    def numeric_text?(text)
      !Float(text.strip, exception: false).nil?
    end

    def utf8(value)
      text = value.encoding == Encoding::UTF_8 ? value : value.encode(Encoding::UTF_8)
      return text if text.valid_encoding?

      raise NusaError.new('nusadb: a parameter is not valid UTF-8', '22021')
    rescue EncodingError
      text = value.dup.force_encoding(Encoding::UTF_8)
      return text if text.valid_encoding?

      raise NusaError.new('nusadb: a parameter is not valid UTF-8', '22021')
    end
  end
end
