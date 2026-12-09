require "http/client"
require "socket"
require "openssl"

class Agent
  # One HTTP connection to the provider. The agent opens the socket itself,
  # rather than leaving it to `HTTP::Client`, so it can set each call's read
  # timeout on an open socket and wake a read blocked on it (`#shutdown`).
  class Connection
    protected def initialize(@socket : TCPSocket, @io : IO, host : String, port : Int32, @host_header : String)
      @client = HTTP::Client.new(@io, host, port)
    end

    # Opens a connection to `uri`'s host. Raises what connecting raises.
    def self.open(uri : URI, tls : OpenSSL::SSL::Context::Client, read_timeout : Time::Span?, connect_timeout : Time::Span?) : Connection
      scheme = uri.scheme || "http"
      host = uri.host.to_s
      port = uri.port || URI.default_port(scheme) || 80
      hostname = host.starts_with?('[') && host.ends_with?(']') ? host[1..-2] : host
      socket = TCPSocket.new(hostname, port, connect_timeout: connect_timeout)
      socket.read_timeout = read_timeout
      socket.sync = false
      io = scheme == "https" ? secure(socket, host, tls) : socket
      new(socket, io, host, port, URI.default_port(scheme) == port ? host : "#{host}:#{port}")
    end

    private def self.secure(socket : TCPSocket, host : String, tls : OpenSSL::SSL::Context::Client) : IO
      OpenSSL::SSL::Socket::Client.new(socket, context: tls, sync_close: true, hostname: host.rchop('.'))
    rescue ex
      # don't leak the TCP socket when the handshake failed
      socket.close
      raise ex
    end

    # POSTs and yields the response, as `HTTP::Client#post` does.
    def post(path : String, headers : HTTP::Headers, body : String, &)
      # The client does not know the scheme, so it cannot leave the
      # default port out by itself.
      headers["Host"] = @host_header unless headers.has_key?("Host")
      @client.post(path, headers: headers, body: body) { |response| yield response }
    end

    def close : Nil
      @client.close
      @socket.close unless @socket.closed?
    rescue IO::Error | OpenSSL::Error
      # already gone
    end

    # Wakes a read blocked on this connection in another fiber, which then
    # sees the end of the stream and closes the connection itself. Only the
    # TCP socket is shut down: OpenSSL is never entered from here.
    def shutdown : Nil
      @socket.close_read
      @socket.close_write
    rescue IO::Error
      # already gone
    end

    # Per read; unlike `HTTP::Client#read_timeout=` it takes effect on the
    # open socket.
    def read_timeout=(timeout : Time::Span?) : Nil
      @socket.read_timeout = timeout
    end

    # The reply said `Connection: close`, or the socket failed.
    def closed? : Bool
      @socket.closed?
    end

    # Whether an idle connection can take a request: nothing to read on
    # it. The peer hanging up reads as the end, and bytes left from the
    # last reply would be read as the next one.
    def usable? : Bool
      return false if @socket.closed?
      @socket.read_timeout = PROBE
      @io.peek
      false
    rescue IO::TimeoutError
      true
    rescue IO::Error | OpenSSL::Error
      false
    end

    private PROBE = 1.millisecond
  end
end
