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
        proxy_socket = tls_socket(raw_socket, @tg_chat_proxy.host, ssl_context_for(raw_socket, proxy: true))

        auth = nil
        if @tg_chat_proxy.user || @tg_chat_proxy.password
          credentials = "#{@tg_chat_proxy.user.to_s}:#{@tg_chat_proxy.password.to_s}".b
          auth = "Proxy-Authorization: Basic #{[credentials].pack('m0')}\r\n"
        end
        proxy_socket.write("CONNECT #{address}:#{port} HTTP/1.1\r\n")
        proxy_socket.write("Host: #{address}:#{port}\r\n")
        proxy_socket.write(auth.to_s)
        proxy_socket.write("\r\n")

        response = read_headers(proxy_socket)
        status = response.lines.first.to_s.split(' ', 3)[1].to_i
        unless status == 200
          proxy_socket.close rescue nil
          raw_socket.close rescue nil
          raise Net::HTTPError, "HTTPS proxy CONNECT failed: #{status}"
        end

        if use_ssl?
          target_socket = tls_socket(proxy_socket, address, ssl_context_for(proxy_socket, proxy: false), close_source: false)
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
        context.verify_mode = OpenSSL::SSL::VERIFY_PEER
        context.cert_store ||= OpenSSL::X509::Store.new.tap(&:set_default_paths)
        context.set_params if context.respond_to?(:set_params)
        context
      end

      def tls_socket(source_socket, hostname, context, close_source: true)
        socket = OpenSSL::SSL::SSLSocket.new(source_socket, context)
        socket.hostname = hostname
        socket.sync_close = true
        socket.connect
        socket
      rescue
        source_socket.close rescue nil if close_source
        raise
      end

      def read_headers(socket)
        data = ''.b
        loop do
          chunk = socket.readpartial(1024)
          data << chunk
          break if data.include?("\r\n\r\n")
        end
        data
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
        raw_socket = tcp_socket(@tg_chat_proxy.host, @tg_chat_proxy.port)
        Socks5HTTP.socks_handshake(raw_socket, @tg_chat_proxy, address, port)

        tunnel_socket = raw_socket
        if use_ssl?
          context = @ssl_context || OpenSSL::SSL::SSLContext.new
          context.verify_mode = OpenSSL::SSL::VERIFY_PEER
          context.cert_store ||= OpenSSL::X509::Store.new.tap(&:set_default_paths)
          context.set_params if context.respond_to?(:set_params)
          ssl_socket = OpenSSL::SSL::SSLSocket.new(raw_socket, context)
          ssl_socket.hostname = address
          ssl_socket.sync_close = true
          begin
            ssl_socket.connect
          rescue
            raw_socket.close rescue nil
            raise
          end
          tunnel_socket = ssl_socket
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

    def socks_handshake(socket, proxy, target_host, target_port)
      if proxy.user || proxy.password
        socket.write("\x05\x02\x00\x02".b)
      else
        socket.write("\x05\x01\x00".b)
      end

      method = read_exact(socket, 2)
      raise IOError, 'Invalid SOCKS5 greeting response' unless method.bytesize == 2 && method.getbyte(0) == 5

      if proxy.user || proxy.password
        if method.getbyte(1) == 2
          socks_username_password(socket, proxy)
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
      socket.write(request)

      header = read_exact(socket, 4)
      raise IOError, 'Invalid SOCKS5 connect response' unless header.getbyte(0) == 5
      raise IOError, "SOCKS5 proxy connect failed (reply #{header.getbyte(1)})" unless header.getbyte(1) == 0

      atyp = header.getbyte(3)
      case atyp
      when 1 then read_exact(socket, 4 + 2)
      when 3 then read_exact(socket, read_exact(socket, 1).getbyte(0) + 2)
      when 4 then read_exact(socket, 16 + 2)
      else raise IOError, 'Invalid SOCKS5 address type'
      end
    end

    def socks_username_password(socket, proxy)
      username = proxy.user.to_s.b
      password = proxy.password.to_s.b
      raise ArgumentError, 'SOCKS5 username or password is too long' if username.bytesize > 255 || password.bytesize > 255

      socket.write([1, username.bytesize].pack('CC') + username + [password.bytesize].pack('C') + password)
      response = read_exact(socket, 2)
      raise IOError, 'SOCKS5 username/password authentication failed' unless response.getbyte(0) == 1 && response.getbyte(1) == 0
    end

    def local_socks_ip(host)
      Addrinfo.getaddrinfo(host, nil, nil, :STREAM).each do |address|
        next unless address.ip?
        begin
          return IPAddr.new(address.ip_address)
        rescue IPAddr::InvalidAddressError
          next
        end
      end
      nil
    rescue SocketError
      nil
    end

    def read_exact(socket, length)
      data = ''.b
      while data.bytesize < length
        chunk = socket.read(length - data.bytesize)
        raise EOFError, 'Unexpected end of SOCKS5 response' if chunk.nil? || chunk.empty?
        data << chunk
      end
      data
    end
  end
end
