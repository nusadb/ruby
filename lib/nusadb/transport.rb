# frozen_string_literal: true
require 'openssl'
require 'socket'

module NusaDB
  # The socket under a Connection: connecting, TLS, and exact reads and writes with an optional
  # deadline.
  #
  # @api private
  class Transport
    def self.open(config)
      sock = begin
        Socket.tcp(config[:host], config[:port], connect_timeout: config[:connect_timeout])
      rescue SystemCallError, SocketError, IOError => e
        raise NusaError.new("nusadb: connect failed: #{e.message}", '08001')
      end
      # Disable Nagle's algorithm: this is a request/response protocol, so coalescing small frames
      # only adds delayed-ACK latency per round-trip.
      sock.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
      transport = new(sock)
      transport.start_tls(config) if config[:tls]
      transport
    rescue NusaError
      sock&.close
      raise
    end

    def initialize(io)
      @io = io
      @deadline = nil
      @on_deadline = nil
    end

    # Wraps the socket in TLS. The server speaks TLS 1.3 only, from the first byte.
    def start_tls(config)
      unless defined?(OpenSSL::SSL::TLS1_3_VERSION)
        raise NusaError.new('nusadb: TLS needs Ruby built with OpenSSL 1.1.1 or later', '08001')
      end

      verify = config[:tls] == :verify
      name = config[:tls_server_name] || config[:host]
      ssl = OpenSSL::SSL::SSLSocket.new(@io, tls_context(config, verify))
      ssl.sync_close = true
      # A server name goes in SNI; an address does not, it is checked against the certificate alone.
      ssl.hostname = name unless ip_address?(name)
      self.deadline = config[:connect_timeout]
      begin
        handshake(ssl)
        ssl.post_connection_check(name) if verify
      rescue OpenSSL::SSL::SSLError, SystemCallError, IOError => e
        ssl.close
        raise NusaError.new("nusadb: TLS failed: #{e.message}", '08001')
      end
      @io = ssl
    ensure
      self.deadline = nil
    end

    # Wait at most +seconds+ from now on, or for ever on nil. When the time is up the block is
    # called; it returns true after setting a new deadline, and otherwise the wait fails.
    def deadline=(seconds)
      set_deadline(seconds)
    end

    def set_deadline(seconds, &on_deadline)
      @deadline = seconds && now + seconds
      @on_deadline = on_deadline
    end

    def write(data)
      data = data.b
      until data.empty?
        n = @io.write_nonblock(data, exception: false)
        case n
        when :wait_writable then wait(:write)
        when :wait_readable then wait(:read)
        else data = data.byteslice(n, data.bytesize - n)
        end
      end
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError => e
      raise NusaError.new("nusadb: connection lost: #{e.message}", '08006')
    end

    def read(n)
      buf = ''.b
      while buf.bytesize < n
        chunk = @io.read_nonblock(n - buf.bytesize, exception: false)
        case chunk
        when :wait_readable then wait(:read)
        when :wait_writable then wait(:write)
        when nil then raise NusaError.new('nusadb: server closed the connection', '08006')
        else buf << chunk
        end
      end
      buf
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError => e
      raise NusaError.new("nusadb: connection lost: #{e.message}", '08006')
    end

    # Whether data arrives within +seconds+ (nil waits for ever).
    def readable?(seconds)
      return true if @io.respond_to?(:pending) && @io.pending.positive?

      !IO.select([@io], nil, nil, seconds).nil?
    end

    def close
      @io.close unless @io.closed?
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
      nil
    end

    private

    def tls_context(config, verify)
      ctx = OpenSSL::SSL::SSLContext.new
      ctx.min_version = OpenSSL::SSL::TLS1_3_VERSION
      if verify
        ctx.verify_mode = OpenSSL::SSL::VERIFY_PEER
        store = OpenSSL::X509::Store.new
        config[:tls_ca] ? store.add_file(readable(config[:tls_ca], :tls_ca)) : store.set_default_paths
        ctx.cert_store = store
      else
        ctx.verify_mode = OpenSSL::SSL::VERIFY_NONE
      end
      if config[:tls_cert]
        ctx.cert = OpenSSL::X509::Certificate.new(File.read(readable(config[:tls_cert], :tls_cert)))
        ctx.key = OpenSSL::PKey.read(File.read(readable(config[:tls_key], :tls_key)))
      end
      ctx
    rescue OpenSSL::OpenSSLError => e
      raise NusaError.new("nusadb: TLS setup failed: #{e.message}", '08001')
    end

    def readable(path, option)
      return path if path && File.readable?(path)

      raise NusaError.new("nusadb: cannot read #{option} #{path.inspect}", '08001')
    end

    def handshake(ssl)
      loop do
        case ssl.connect_nonblock(exception: false)
        when :wait_readable then wait(:read)
        when :wait_writable then wait(:write)
        else return
        end
      end
    end

    def ip_address?(name)
      !(IPAddr.new(name) rescue nil).nil?
    end

    def wait(direction)
      loop do
        left = @deadline && @deadline - now
        if left && left <= 0
          next if @on_deadline&.call

          raise NusaError.new('nusadb: timed out waiting for the server', '08006')
        end
        ready = direction == :read ? IO.select([@io], nil, nil, left) : IO.select(nil, [@io], nil, left)
        return if ready
      end
    end

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
