# frozen_string_literal: true

module NusaDB
  # A driver or server error; +sql_state+ is the 5-character SQLSTATE (docs/wire-protocol.md §14).
  class NusaError < StandardError
    attr_reader :sql_state

    def initialize(message, sql_state = 'HY000')
      super(message)
      @sql_state = sql_state
    end
  end
end
