require 'socket'
require 'stringio'
require_relative '../test_helper'
require_relative '../../script/redmine_org_sync'

class RedmineOrgSyncTest < ActiveSupport::TestCase
  ROOT = File.expand_path('../..', __dir__)

  def test_markdown_to_textile
    markdown = <<~MD
      ## Commands

      - `/status` shows status
        - Use `@example` for inline code
      - Visit [GitHub](https://github.com/mrpsycho/redmine_tg_chat)

      ```ruby
      puts 'status'
      ```
    MD

    textile = RedmineOrgSync::Textile.convert(markdown)

    assert_includes textile, 'h3. Commands'
    assert_includes textile, '* @/status@ shows status'
    assert_includes textile, '** Use @example@ for inline code'
    assert_includes textile, '"GitHub":https://github.com/mrpsycho/redmine_tg_chat'
    assert_includes textile, '<pre>'
    assert_includes textile, "puts 'status'"
    refute_includes textile, '`'
  end

  def test_metadata_builder_real_repository
    metadata = RedmineOrgSync::MetadataBuilder.new(ROOT).build

    assert_equal 'redmine_tg_chat', metadata[:plugin_id]
    assert_equal '0.1.1', metadata[:version]
    assert_includes metadata[:description_textile], 'h3. Features and flow rules'
    assert_includes metadata[:description_textile], '@/reply <text>@'
    assert_includes metadata[:installation_notes_textile], '"Full documentation on GitHub":https://github.com/mrpsycho/redmine_tg_chat#installation'
    assert_includes metadata[:changelog_textile], 'Telegram'
    assert_equal ['7.1.x', '7.0.x', '6.1.x', '6.0.x', '5.1.x', '5.0.x'], metadata[:compatible_versions]
  end

  def test_login_form_parser
    html = <<~HTML
      <html><head><meta name="csrf-token" content="meta-token"></head><body>
        <form action="/login" method="post">
          <input type="hidden" name="authenticity_token" value="login-token">
          <input type="text" name="username" value="">
          <input type="password" name="password" value="">
          <input type="submit" name="commit" value="Login">
        </form>
      </body></html>
    HTML

    parser = RedmineOrgSync::HtmlFormParser.new(html)
    form = parser.forms.first

    assert_equal '/login', form[:action]
    assert_equal 'login-token', form[:authenticity_token]
    assert_includes form[:fields].map { |field| field[:name] }, 'username'
  end

  def test_edit_form_parser_preserves_fields_and_matches_compatibility_labels
    html = <<~HTML
      <form action="/plugins/redmine_tg_chat/edit" method="post">
        <input type="hidden" name="authenticity_token" value="edit-token">
        <input type="hidden" name="_method" value="patch">
        <input type="text" name="plugin[name]" value="Old name">
        <textarea name="plugin[description]">Old description</textarea>
        <textarea name="plugin[notes]">Old notes</textarea>
        <input type="text" name="plugin[url]" value="https://old.example">
        <input type="text" name="plugin[repository]" value="https://old.example/git">
        <label for="v71">Redmine 7.1.x</label>
        <input id="v71" type="checkbox" name="plugin[compatible_versions][]" value="7.1.x" checked>
        <label for="v60">Redmine 6.0.x</label>
        <input id="v60" type="checkbox" name="plugin[compatible_versions][]" value="6.0.x">
        <select name="plugin[visibility]"><option value="public" selected>Public</option></select>
      </form>
    HTML

    parser = RedmineOrgSync::HtmlFormParser.new(html)
    form = parser.forms.first

    assert_equal 'patch', form[:fields].find { |field| field[:name] == '_method' }[:value]
    assert_equal 'edit-token', form[:authenticity_token]
    assert_equal 'Old description', form[:fields].find { |field| field[:name] == 'plugin[description]' }[:value]
    checkbox = form[:fields].find { |field| field[:name] == 'plugin[compatible_versions][]' && field[:value] == '7.1.x' }
    assert checkbox[:checked]
    assert_equal 'Redmine 7.1.x', checkbox[:label]
  end

  def test_plugin_and_version_page_links_and_published_versions
    html = <<~HTML
      <a href="/plugins/redmine_tg_chat/edit">Edit</a>
      <a href="/plugins/redmine_tg_chat/versions/new">New version</a>
      <h4 id="0.1.0">0.1.0</h4>
      <h4 id="0.1.1">0.1.1</h4>
      <form action="/plugins/redmine_tg_chat/versions/new" method="post">
        <input type="hidden" name="authenticity_token" value="token">
        <input type="text" name="plugin_version[version]" value="">
        <textarea name="plugin_version[description]"></textarea>
      </form>
    HTML

    parser = RedmineOrgSync::HtmlFormParser.new(html)

    assert_includes parser.page_links.map { |link| link[:href] }, '/plugins/redmine_tg_chat/versions/new'
    assert_includes parser.published_versions, '0.1.1'
  end

  def test_full_stubbed_login_edit_and_create_version_flow
    transport = StubTransport.new
    client = RedmineOrgSync::Client.new(
      base_url: 'https://www.redmine.org',
      username: 'owner',
      password: 'secret',
      transport: transport,
      out: StringIO.new
    )
    metadata = {
      plugin_id: 'redmine_tg_chat', version: '0.1.1', name: 'Redmine to Telegram Chat',
      website: 'https://github.com/mrpsycho/redmine_tg_chat', repository: 'https://github.com/mrpsycho/redmine_tg_chat',
      description_textile: 'h3. Features', installation_notes_textile: 'h3. Installation',
      changelog_textile: '* Test release', compatible_versions: ['7.1.x', '7.0.x', '6.1.x']
    }

    transport.routes['/login'] = stub_login
    transport.routes['/plugins/redmine_tg_chat'] = stub_plugin_page
    transport.routes['/plugins/redmine_tg_chat.atom'] = StubResponse.new('<feed><entry><title>0.1.0</title></entry></feed>')
    transport.routes['/plugins/redmine_tg_chat/edit'] = stub_edit_page
    transport.routes['/plugins/redmine_tg_chat/versions/new'] = stub_version_page

    client.sync(metadata)

    assert transport.posts.key?('/login')
    assert transport.posts.key?('/plugins/redmine_tg_chat/edit')
    assert transport.posts.key?('/plugins/redmine_tg_chat/versions/new')

    edit_pairs = URI.decode_www_form(transport.posts['/plugins/redmine_tg_chat/edit'])
    assert_includes edit_pairs, ['plugin[compatible_versions][]', '7.1.x']
    assert_includes edit_pairs, ['plugin[compatible_versions][]', '7.0.x']
    assert_includes edit_pairs, ['plugin[compatible_versions][]', '6.1.x']
    assert_includes edit_pairs, ['_method', 'patch']
    assert_includes edit_pairs, ['authenticity_token', 'edit-token']

    posts_after_first = transport.posts.transform_values(&:dup)
    transport.routes['/plugins/redmine_tg_chat/edit'] = StubResponse.new(<<~HTML)
      <form action="/plugins/redmine_tg_chat/edit" method="post">
        <input type="hidden" name="authenticity_token" value="edit-token">
        <input type="hidden" name="_method" value="patch">
        <input type="text" name="plugin[name]" value="Redmine to Telegram Chat">
        <textarea name="plugin[description]">h3. Features</textarea>
        <textarea name="plugin[notes]">h3. Installation</textarea>
        <input type="text" name="plugin[url]" value="https://github.com/mrpsycho/redmine_tg_chat">
        <input type="text" name="plugin[repository]" value="https://github.com/mrpsycho/redmine_tg_chat">
        <label for="v71">Redmine 7.1.x</label><input id="v71" type="checkbox" name="plugin[compatible_versions][]" value="7.1.x" checked>
        <label for="v70">Redmine 7.0.x</label><input id="v70" type="checkbox" name="plugin[compatible_versions][]" value="7.0.x" checked>
        <label for="v61">Redmine 6.1.x</label><input id="v61" type="checkbox" name="plugin[compatible_versions][]" value="6.1.x" checked>
      </form>
    HTML

    second = RedmineOrgSync::Client.new(
      base_url: 'https://www.redmine.org', username: 'owner', password: 'secret', transport: transport, out: StringIO.new
    )
    transport.routes['/plugins/redmine_tg_chat'] = StubResponse.new('<h4 id="0.1.1">0.1.1</h4>')
    transport.routes['/plugins/redmine_tg_chat.atom'] = StubResponse.new('<feed><entry><title>0.1.1</title></entry></feed>')
    second.sync(metadata)
    refute_nil transport.posts['/login']
    assert_equal posts_after_first['/plugins/redmine_tg_chat/edit'], transport.posts['/plugins/redmine_tg_chat/edit']
    assert_equal posts_after_first['/plugins/redmine_tg_chat/versions/new'], transport.posts['/plugins/redmine_tg_chat/versions/new']
  end

  StubResponse = Struct.new(:body, :headers) do
    def initialize(body = '', headers = {})
      super(body, headers.transform_keys(&:downcase))
    end
  end

  class StubTransport
    attr_reader :routes, :posts
    def initialize
      @routes = {}
      @posts = {}
    end
    def get(uri, headers)
      @routes.fetch(uri.path, StubResponse.new('<html></html>'))
    end
    def post(uri, body, headers)
      @posts[uri.path] = body
      StubResponse.new('<html></html>', 'location' => '/plugins/redmine_tg_chat')
    end
  end

  def stub_login
    StubResponse.new(<<~HTML)
      <form action="/login" method="post">
        <input type="hidden" name="authenticity_token" value="login-token">
        <input type="text" name="username" value="">
        <input type="password" name="password" value="">
      </form>
    HTML
  end

  def stub_plugin_page
    StubResponse.new('<h4 id="0.1.0">0.1.0</h4>')
  end

  def stub_edit_page
    StubResponse.new(<<~HTML)
      <form action="/plugins/redmine_tg_chat/edit" method="post">
        <input type="hidden" name="authenticity_token" value="edit-token">
        <input type="hidden" name="_method" value="patch">
        <input type="text" name="plugin[name]" value="Old name">
        <textarea name="plugin[description]">Old description</textarea>
        <textarea name="plugin[notes]">Old notes</textarea>
        <input type="text" name="plugin[url]" value="https://old.example">
        <input type="text" name="plugin[repository]" value="https://old.example/git">
        <label for="v71">Redmine 7.1.x</label><input id="v71" type="checkbox" name="plugin[compatible_versions][]" value="7.1.x">
        <label for="v70">Redmine 7.0.x</label><input id="v70" type="checkbox" name="plugin[compatible_versions][]" value="7.0.x">
        <label for="v61">Redmine 6.1.x</label><input id="v61" type="checkbox" name="plugin[compatible_versions][]" value="6.1.x">
      </form>
    HTML
  end

  def stub_version_page
    StubResponse.new(<<~HTML)
      <form action="/plugins/redmine_tg_chat/versions/new" method="post">
        <input type="hidden" name="authenticity_token" value="version-token">
        <input type="text" name="plugin_version[version]" value="">
        <textarea name="plugin_version[description]"></textarea>
        <label for="v71">Redmine 7.1.x</label><input id="v71" type="checkbox" name="plugin_version[compatible_versions][]" value="7.1.x">
      </form>
    HTML
  end

  def test_real_net_http_login_redirects_multipart_and_floating_labels
    recorded = []
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    base_url = "http://127.0.0.1:#{port}"

    thread = Thread.new do
      loop do
        sock = server.accept
        begin
          request_line = sock.gets
          break unless request_line

          method, path, = request_line.strip.split(' ', 3)
          headers = {}
          while (line = sock.gets) && line != "\r\n"
            k, v = line.split(':', 2)
            headers[k.downcase.strip] = v.to_s.strip if k
          end
          body = headers['content-length'] ? sock.read(headers['content-length'].to_i) : ''
          recorded << { method: method, path: path, headers: headers, body: body }

          case [method, path]
          when ['GET', '/login']
            html = <<~HTML
              <form action="/search" method="get"><input type="text" name="q" value="" /></form>
              <form action="/login" method="post">
                <input type="hidden" name="authenticity_token" value="tok-login" />
                <input type="text" name="username" value="" />
                <input type="password" name="password" value="" />
                <input type="submit" name="login" value="Login" />
              </form>
            HTML
            write_http(sock, 200, html, 'Set-Cookie' => '_redmine_session=prelogin; path=/; httponly')
          when ['POST', '/login']
            if headers['content-type'].to_s.start_with?('application/x-www-form-urlencoded') &&
               headers['cookie'].to_s.include?('_redmine_session=prelogin') &&
               headers['origin'] == base_url &&
               body.include?('username=yar') && body.include?('password=topsecret')
              write_http(sock, 302, '', 'Location' => "#{base_url}/my/page",
                                        'Set-Cookie' => '_redmine_session=authed; path=/; httponly')
            else
              # Mimics real Redmine CSRF/unparsed-body fallback: 200 OK with blank login form!
              html = '<form action="/login" method="post"><input type="text" name="username" /></form>'
              write_http(sock, 200, html)
            end
          when ['GET', '/plugins/redmine_tg_chat/edit']
            write_http(sock, 302, '', 'Location' => '/plugins/redmine_tg_chat/edit_form')
          when ['GET', '/plugins/redmine_tg_chat/edit_form']
            html = <<~HTML
              <form action="/search" method="get"><input type="text" name="q" value="" /></form>
              <form action="/plugins/redmine_tg_chat" method="post" enctype="multipart/form-data">
                <input type="hidden" name="authenticity_token" value="tok-edit" />
                <input type="hidden" name="_method" value="patch" />
                <input type="text" name="plugin[name]" value="Old Name" />
                <textarea name="plugin[description]">Old desc</textarea>
                <textarea name="plugin[notes]">Old notes</textarea>
                <input type="text" name="plugin[url]" value="https://github.com/mrpsycho/redmine_tg_chat" />
                <input type="text" name="plugin[repository]" value="https://github.com/mrpsycho/redmine_tg_chat" />
                <input type="file" name="plugin[thumbnail]" />
              </form>
            HTML
            write_http(sock, 200, html)
          when ['POST', '/plugins/redmine_tg_chat']
            write_http(sock, 302, '', 'Location' => '/plugins/redmine_tg_chat')
          when ['GET', '/plugins/redmine_tg_chat']
            html = <<~HTML
              <div class="contextual"><a href="/plugins/redmine_tg_chat/add_version">New version</a></div>
              <h4>0.1.0 (2026-12-20)</h4>
            HTML
            write_http(sock, 200, html)
          when ['GET', '/plugins/redmine_tg_chat.atom']
            write_http(sock, 200, '<feed><entry><title>0.1.0</title></entry></feed>')
          when ['GET', '/plugins/redmine_tg_chat/add_version']
            html = <<~HTML
              <form action="/search" method="get"><input type="text" name="q" value="" /></form>
              <form action="/plugins/redmine_tg_chat/add_version" method="post">
                <input type="hidden" name="authenticity_token" value="tok-ver" />
                <input type="text" name="version[version]" value="" />
                <textarea name="version[description]"></textarea>
                <label class="floating">
                  <input type="checkbox" id="version_ids_" name="version[redmine_version_ids][]" value="71" />
                  7.1.x
                </label>
                <label class="floating">
                  <input type="checkbox" id="version_ids_" name="version[redmine_version_ids][]" value="70" />
                  7.0.x
                </label>
                <label class="floating">
                  <input type="checkbox" id="version_ids_" name="version[redmine_version_ids][]" value="49" checked="checked" />
                  4.2.x
                </label>
              </form>
            HTML
            write_http(sock, 200, html)
          when ['POST', '/plugins/redmine_tg_chat/add_version']
            write_http(sock, 302, '', 'Location' => '/plugins/redmine_tg_chat')
          else
            write_http(sock, 404, 'not found')
          end
        ensure
          sock.close rescue nil
        end
      end
    rescue IOError, Errno::EBADF
      nil
    end

    client = RedmineOrgSync::Client.new(
      base_url: base_url,
      username: " yar\n",
      password: "topsecret\n",
      out: StringIO.new
    )
    metadata = {
      plugin_id: 'redmine_tg_chat',
      version: '0.1.1',
      name: 'Redmine to Telegram Chat',
      website: 'https://github.com/mrpsycho/redmine_tg_chat',
      repository: 'https://github.com/mrpsycho/redmine_tg_chat',
      description_textile: 'h3. Features',
      installation_notes_textile: '* Install plugin',
      changelog_textile: '* Fixed bugs',
      compatible_versions: ['7.1.x', '7.0.x', '6.1.x']
    }

    client.sync(metadata)

    edit_post = recorded.find { |r| r[:method] == 'POST' && r[:path] == '/plugins/redmine_tg_chat' }
    refute_nil edit_post
    assert_includes edit_post[:headers]['content-type'], 'multipart/form-data'
    assert_includes edit_post[:headers]['cookie'], '_redmine_session=authed'
    assert_includes edit_post[:body], 'name="plugin[name]"'
    refute_includes edit_post[:body], 'plugin[thumbnail]'

    ver_post = recorded.find { |r| r[:method] == 'POST' && r[:path] == '/plugins/redmine_tg_chat/add_version' }
    refute_nil ver_post
    assert_equal 'application/x-www-form-urlencoded', ver_post[:headers]['content-type']
    ver_pairs = URI.decode_www_form(ver_post[:body])
    assert_includes ver_pairs, ['version[version]', '0.1.1']
    assert_includes ver_pairs, ['version[description]', '* Fixed bugs']
    assert_includes ver_pairs, ['version[redmine_version_ids][]', '71']
    assert_includes ver_pairs, ['version[redmine_version_ids][]', '70']
    refute_includes ver_pairs, ['version[redmine_version_ids][]', '49']
  ensure
    server&.close rescue nil
    thread&.kill rescue nil
  end

  def write_http(sock, status, body, headers = {})
    reason = { 200 => 'OK', 302 => 'Found', 404 => 'Not Found' }.fetch(status, 'Status')
    sock.write("HTTP/1.1 #{status} #{reason}\r\n")
    sock.write("Content-Type: text/html; charset=utf-8\r\n")
    sock.write("Content-Length: #{body.bytesize}\r\n")
    sock.write("Connection: close\r\n")
    headers.each { |k, v| sock.write("#{k}: #{v}\r\n") }
    sock.write("\r\n")
    sock.write(body)
  end
end
