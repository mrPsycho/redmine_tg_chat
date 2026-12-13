require 'ipaddr'
require 'net/http'
require 'openssl'
require 'resolv'
require 'socket'
require 'uri'

module RedmineTgChat
  module Socks5HTTP
    class ProxyError < StandardError; end

    Proxy = Struct.new(:scheme, :host, :port, :user, :password, keyword_init: true)

    module_function

    def parse_proxy(raw_url)
      value = raw_url.to_s.strip
      return nil if value.empty?

      uri = URI.parse(value)
      scheme = uri.scheme.to_s.downcase
      raise ArgumentError, "Unsupported proxy scheme: #{scheme.empty? ? 'missing' : scheme}" unless %w[http https socks5 socks5h].include?(scheme)
      raise ArgumentError, 'Proxy host is missing' if uri.host.to_s.empty?

      default_port = { 'http' => 80, 'https' => 443, 'socks5' => 1080, 'socks5h' => 1080 }.fetch(scheme)
      user = uri.user ? URI.decode_www_form_component(uri.user) : nil
      password = uri.password ? URI.decode_www_form_component(uri.password) : nil
      Proxy.new(scheme: scheme, host: uri.host, port: uri.port || default_port, user: user, password: password)
    rescue URI::InvalidURIError => e
      raise ArgumentError, "Invalid proxy URL: #{e.message}"
    end

    def masked_proxy_url(raw_url)
      proxy = parse_proxy(raw_url)
      return nil unless proxy

      credentials = (!proxy.user.to_s.empty? || !proxy.password.to_s.empty?) ? '***@' : ''
      "#{proxy.scheme}://#{credentials}#{proxy.host}:#{proxy.port}"
    end

    def mask_proxy_url(raw_url)
      masked_proxy_url(raw_url)
    end

    def redact_credentials(message)
      text = message.to_s.dup
      text.gsub!(%r{([a-z][a-z0-9+.-]*://)([^/@\s:]+):([^@\s]+)@}i, '\1***:***@')
      text
    end

    def tunnel_deadline(open_timeout, read_timeout)
      timeout = if open_timeout.to_f > 0
                  open_timeout.to_f
                elsif read_timeout.to_f > 0
                  read_timeout.to_f
                else
                  10.0
                end
      Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    end

    def remaining_time(deadline)
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise Net::OpenTimeout, 'Proxy tunnel establishment timed out' if remaining <= 0
      remaining
    end

    def write_all(socket, buffer, deadline)
      view = buffer.b
      offset = 0
      unless socket.respond_to?(:write_nonblock)
        socket.write(view)
        return
      end
      socket.nonblock = true if socket.respond_to?(:nonblock=)
      while offset < view.bytesize
        begin
          written = socket.write_nonblock(view.byteslice(offset, view.bytesize - offset), exception: false)
          if written == :wait_writable
            IO.select(nil, [socket], nil, remaining_time(deadline))
          elsif written.to_i > 0
            offset += written.to_i
          else
            raise EOFError, 'Unexpected end of proxy socket while writing'
          end
        rescue IO::WaitWritable
          IO.select(nil, [socket], nil, remaining_time(deadline))
        end
      end
    end

    def read_exact(socket, length, deadline = nil)
      deadline ||= tunnel_deadline(10, 10)
      data = ''.b
      unless socket.respond_to?(:read_nonblock)
        while data.bytesize < length
          chunk = socket.read(length - data.bytesize)
          raise EOFError, 'Unexpected end of SOCKS5 response' if chunk.nil? || chunk.empty?
          data << chunk
        end
        return data
      end
      while data.bytesize < length
        begin
          chunk = socket.read_nonblock(length - data.bytesize, exception: false)
          if chunk == :wait_readable
            readable = IO.select([socket], nil, nil, remaining_time(deadline))
            raise Net::OpenTimeout, 'Proxy tunnel establishment timed out' if readable.nil?
          elsif chunk.nil? || chunk == ''
            raise EOFError, 'Unexpected end of SOCKS5 response'
          else
            data << chunk
          end
        rescue IO::WaitReadable
          readable = IO.select([socket], nil, nil, remaining_time(deadline))
          raise Net::OpenTimeout, 'Proxy tunnel establishment timed out' if readable.nil?
        end
      end
      data
    end

    def read_until(socket, terminator, deadline)
      data = ''.b
      loop do
        begin
          chunk = socket.read_nonblock(1024, exception: false)
          if chunk == :wait_readable
            readable = IO.select([socket], nil, nil, remaining_time(deadline))
            raise Net::OpenTimeout, 'Proxy tunnel establishment timed out' if readable.nil?
          elsif chunk.nil? || chunk == ''
            raise EOFError, 'Unexpected end of proxy response'
          else
            data << chunk
            break if data.include?(terminator)
          end
        rescue IO::WaitReadable
          readable = IO.select([socket], nil, nil, remaining_time(deadline))
          raise Net::OpenTimeout, 'Proxy tunnel establishment timed out' if readable.nil?
        end
      end
      data
    end

    def tls_connect(socket, hostname, context, deadline)
      ssl_socket = OpenSSL::SSL::SSLSocket.new(socket, context)
      ssl_socket.hostname = hostname
      ssl_socket.sync_close = true
      ssl_socket.nonblock = true if ssl_socket.respond_to?(:nonblock=)
      loop do
        begin
          result = ssl_socket.connect_nonblock(exception: false)
          break if result == true || result == ssl_socket
          if result == :wait_readable
            readable = IO.select([ssl_socket.to_io], nil, nil, remaining_time(deadline))
            raise Net::OpenTimeout, 'Proxy tunnel establishment timed out' if readable.nil?
          elsif result == :wait_writable
            writable = IO.select(nil, [ssl_socket.to_io], nil, remaining_time(deadline))
            raise Net::OpenTimeout, 'Proxy tunnel establishment timed out' if writable.nil?
          elsif result == 0
            break
          elsif result.nil?
            break
          end
        rescue IO::WaitReadable
          readable = IO.select([ssl_socket.to_io], nil, nil, remaining_time(deadline))
          raise Net::OpenTimeout, 'Proxy tunnel establishment timed out' if readable.nil?
        rescue IO::WaitWritable
          writable = IO.select(nil, [ssl_socket.to_io], nil, remaining_time(deadline))
          raise Net::OpenTimeout, 'Proxy tunnel establishment timed out' if writable.nil?
        end
      end
      ssl_socket.post_connection_check(hostname) if context.verify_mode == OpenSSL::SSL::VERIFY_PEER
      ssl_socket
    end

    def build_http(target_uri, proxy_url: nil, open_timeout: 10, read_timeout: 30)
      proxy = parse_proxy(proxy_url)
      uri = target_uri.is_a?(URI) ? target_uri : URI.parse(target_uri.to_s)

      http = if proxy.nil?
               Net::HTTP.new(uri.host, uri.port)
             elsif proxy.scheme == 'http'
               Net::HTTP.new(uri.host, uri.port, proxy.host, proxy.port, proxy.user, proxy.password)
             elsif proxy.scheme == 'https'
               HttpsProxyHTTP.new(uri.host, uri.port, proxy)
             elsif proxy.scheme.start_with?('socks5')
               Socks5ProxyHTTP.new(uri.host, uri.port, proxy)
             end

      http.use_ssl = (uri.scheme.downcase == 'https')
      http.open_timeout = open_timeout
      http.read_timeout = read_timeout
      http.write_timeout = read_timeout if http.respond_to?(:write_timeout=)
      http.ssl_timeout = open_timeout if http.respond_to?(:ssl_timeout=)
      http.continue_timeout = [open_timeout.to_f, 1].max if http.respond_to?(:continue_timeout=)
      http
    end

    class HttpsProxyHTTP < Net::HTTP
      def self.new(host, port, proxy)
        http = allocate
        http.send(:initialize, host, port, proxy)
        http
      end

      def initialize(host, port, proxy)
        super(host, port)
        @tg_chat_proxy = proxy
      end

      def connect
        raw_socket = nil
        proxy_socket = nil
        raw_socket = tcp_socket(@tg_chat_proxy.host, @tg_chat_proxy.port)
        deadline = Socks5HTTP.tunnel_deadline(@open_timeout, @read_timeout)
        proxy_socket = tls_socket(raw_socket, @tg_chat_proxy.host,
                                  ssl_context_for(raw_socket, proxy: true), deadline,
                                  close_source: true)

        auth = nil
        if @tg_chat_proxy.user || @tg_chat_proxy.password
          credentials = "#{@tg_chat_proxy.user.to_s}:#{@tg_chat_proxy.password.to_s}".b
          auth = "Proxy-Authorization: Basic #{[credentials].pack('m0')}\r\n"
        end
        Socks5HTTP.write_all(proxy_socket, "CONNECT #{address}:#{port} HTTP/1.1\r\n", deadline)
        Socks5HTTP.write_all(proxy_socket, "Host: #{address}:#{port}\r\n", deadline)
        Socks5HTTP.write_all(proxy_socket, auth.to_s, deadline)
        Socks5HTTP.write_all(proxy_socket, "\r\n", deadline)

        response = Socks5HTTP.read_until(proxy_socket, "\r\n\r\n", deadline)
        status = response.lines.first.to_s.split(' ', 3)[1].to_i
        unless status == 200
          proxy_socket.close rescue nil
          raw_socket.close rescue nil
          raise Net::HTTPError, "HTTPS proxy CONNECT failed: #{status}"
        end

        if use_ssl?
          target_socket = tls_socket(proxy_socket, address,
                                     ssl_context_for(proxy_socket, proxy: false), deadline,
                                     close_source: false)
          @socket = Net::BufferedIO.new(target_socket, read_timeout: @read_timeout,
                                           write_timeout: @write_timeout,
                                           continue_timeout: @continue_timeout,
                                           debug_output: @debug_output)
        else
          @socket = Net::BufferedIO.new(proxy_socket, read_timeout: @read_timeout,
                                           write_timeout: @write_timeout,
                                           continue_timeout: @continue_timeout,
                                           debug_output: @debug_output)
        end
      rescue => e
        close_connecting_sockets(proxy_socket, raw_socket)
        raise
      end

      private

      def tcp_socket(host, port)
        Socket.tcp(host, port, connect_timeout: @open_timeout)
      end

      def ssl_context_for(source_socket, proxy:)
        context = @ssl_context || OpenSSL::SSL::SSLContext.new
        context.verify_mode = proxy ? OpenSSL::SSL::VERIFY_NONE : OpenSSL::SSL::VERIFY_PEER
        context.cert_store ||= OpenSSL::X509::Store.new.tap(&:set_default_paths)
        context.set_params if context.respond_to?(:set_params)
        context
      end

      def tls_socket(source_socket, hostname, context, deadline, close_source: true)
        Socks5HTTP.tls_connect(source_socket, hostname, context, deadline)
      rescue
        source_socket.close rescue nil if close_source
        raise
      end

      def close_connecting_sockets(*sockets)
        sockets.compact.uniq.each { |socket| socket.close rescue nil }
      end

      def on_connect
      end
    end

    class Socks5ProxyHTTP < Net::HTTP
      def self.new(host, port, proxy)
        http = allocate
        http.send(:initialize, host, port, proxy)
        http
      end

      def initialize(host, port, proxy)
        super(host, port)
        @tg_chat_proxy = proxy
      end

      def connect
        deadline = Socks5HTTP.tunnel_deadline(@open_timeout, @read_timeout)
        raw_socket = tcp_socket(@tg_chat_proxy.host, @tg_chat_proxy.port)
        ssl_socket = nil
        Socks5HTTP.socks_handshake(raw_socket, @tg_chat_proxy, address, port, deadline)

        tunnel_socket = raw_socket
        if use_ssl?
          context = @ssl_context || OpenSSL::SSL::SSLContext.new
          context.verify_mode = OpenSSL::SSL::VERIFY_PEER
          context.cert_store ||= OpenSSL::X509::Store.new.tap(&:set_default_paths)
          context.set_params if context.respond_to?(:set_params)
          begin
            ssl_socket = Socks5HTTP.tls_connect(raw_socket, address, context, deadline)
            tunnel_socket = ssl_socket
          rescue
            ssl_socket.close rescue nil if ssl_socket
            raw_socket.close rescue nil
            raise
          end
        end

        @socket = Net::BufferedIO.new(tunnel_socket, read_timeout: @read_timeout,
                                         write_timeout: @write_timeout,
                                         continue_timeout: @continue_timeout,
                                         debug_output: @debug_output)
      rescue
        raw_socket.close rescue nil
        raise
      end

      private

      def tcp_socket(host, port)
        Socket.tcp(host, port, connect_timeout: @open_timeout)
      end

      def on_connect
      end
    end

    def socks_handshake(socket, proxy, target_host, target_port, deadline = nil)
      deadline ||= tunnel_deadline(10, 10)
      if proxy.user || proxy.password
        write_all(socket, "\x05\x02\x00\x02".b, deadline)
      else
        write_all(socket, "\x05\x01\x00".b, deadline)
      end

      method = read_exact(socket, 2, deadline)
      raise IOError, 'Invalid SOCKS5 greeting response' unless method.bytesize == 2 && method.getbyte(0) == 5

      if proxy.user || proxy.password
        if method.getbyte(1) == 2
          socks_username_password(socket, proxy, deadline)
        elsif method.getbyte(1) != 0
          raise IOError, 'SOCKS5 server rejected authentication'
        end
      elsif method.getbyte(1) != 0
        raise IOError, 'SOCKS5 server requires unsupported authentication'
      end

      request = [5, 1, 0].pack('C*')
      if proxy.scheme == 'socks5h'
        request << [3, target_host.bytesize].pack('CC') << target_host.b
      else
        ip = local_socks_ip(target_host)
        if ip
          packed = ip.ipv6? ? ip.hton : ip.hton
          request << (ip.ipv6? ? "\x04" : "\x01") << packed
        else
          request << [3, target_host.bytesize].pack('CC') << target_host.b
        end
      end
      request << [target_port].pack('n')
      write_all(socket, request, deadline)

      header = read_exact(socket, 4, deadline)
      raise IOError, 'Invalid SOCKS5 connect response' unless header.getbyte(0) == 5
      raise IOError, "SOCKS5 proxy connect failed (reply #{header.getbyte(1)})" unless header.getbyte(1) == 0

      atyp = header.getbyte(3)
      case atyp
      when 1 then read_exact(socket, 4 + 2, deadline)
      when 3 then read_exact(socket, read_exact(socket, 1, deadline).getbyte(0) + 2, deadline)
      when 4 then read_exact(socket, 16 + 2, deadline)
      else raise IOError, 'Invalid SOCKS5 address type'
      end
    end

    def socks_username_password(socket, proxy, deadline)
      username = proxy.user.to_s.b
      password = proxy.password.to_s.b
      raise ArgumentError, 'SOCKS5 username or password is too long' if username.bytesize > 255 || password.bytesize > 255

      write_all(socket, [1, username.bytesize].pack('CC') + username + [password.bytesize].pack('C') + password, deadline)
      response = read_exact(socket, 2, deadline)
      raise IOError, 'SOCKS5 username/password authentication failed' unless response.getbyte(0) == 1 && response.getbyte(1) == 0
    end

    def local_socks_ip(host)
      IPAddr.new(host.to_s)
    rescue IPAddr::InvalidAddressError
      nil
    end

  end
end
