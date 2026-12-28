#!/usr/bin/env ruby

require 'net/http'
require 'uri'
require 'yaml'
require 'cgi'
require 'openssl'
require 'optparse'

module RedmineOrgSync
  module Textile
    module_function

    def convert(markdown)
      in_fence = false
      fence_language = nil
      lines = []

      markdown.to_s.each_line do |raw|
        line = raw.chomp
        if line =~ /^```\s*([[:alnum:]_-]*)\s*$/
          if in_fence
            lines << '</pre>'
            in_fence = false
          else
            lines << '<pre>'
            in_fence = true
          end
          next
        end
        next lines << line if in_fence

        if line =~ /^### (.+)$/
          lines << "h3. #{inline($1)}"
        elsif line =~ /^## (.+)$/
          lines << "h3. #{inline($1)}"
        elsif line =~ /^# (.+)$/
          lines << "h3. #{inline($1)}"
        elsif line =~ /^\s{2,}- (.+)$/
          lines << "** #{inline($1)}"
        elsif line =~ /^- (.+)$/
          lines << "* #{inline($1)}"
        elsif line.strip.empty?
          lines << ''
        else
          lines << inline(line)
        end
      end
      lines << '</pre>' if in_fence
      lines.join("\n").gsub(/\n{3,}/, "\n\n").strip
    end

    def inline(text)
      text = text.gsub(/`([^`]+)`/) do
        inner = Regexp.last_match(1).sub(/^@/, '').sub(/@$/, '')
        "@#{inner}@"
      end
      text = text.gsub(/\[([^\]]+)\]\(([^)]+)\)/, '"\\1":\\2')
      text.gsub(/\*\*([^*]+)\*\*/, '*\\1*')
    end
  end

  class MetadataBuilder
    attr_reader :root

    def initialize(root = File.expand_path('..', __dir__))
      @root = root
    end

    def build
      init_text = read('init.rb')
      readme = read('README.md')
      changelog = read('CHANGELOG.md')
      config = YAML.safe_load(read('.github/redmine_org.yml')) || {}

      version_match = init_text.match(/\bversion\s+['"]([^'"]+)['"]/) or raise ValidationError, 'init.rb: version is missing'
      version = version_match[1]
      latest_match = changelog.match(/^##\s+([^\s(]+)(?:\s+\([^)]+\))?\s*$\n(.*?)(?=^##\s+|\z)/m) or raise ValidationError, 'CHANGELOG.md: no release heading found'
      latest_version = latest_match[1]
      unless version == latest_version
        raise ValidationError, "init.rb version #{version.inspect} does not match latest CHANGELOG.md release #{latest_version.inspect}"
      end

      release_notes = latest_match[2].scan(/^[-*]\s+(.+)$/).flatten
      description = description_textile(readme)
      changelog_textile = release_notes.map { |line| "* #{Textile.inline(line)}" }.join("\n")

      result = {
        plugin_id: config.fetch('plugin_id'),
        base_url: config.fetch('base_url', 'https://www.redmine.org'),
        version: version,
        name: config.fetch('name'),
        website: config.fetch('website'),
        repository: config.fetch('repository'),
        description_textile: description,
        installation_notes_textile: installation_textile,
        changelog_textile: changelog_textile,
        compatible_versions: Array(config['compatible_redmine_versions'])
      }

      validate_payload!(result)
      result
    end

    def description_textile(readme)
      intro = readme.to_s.lines.take_while { |line| !line.start_with?('## ') }.join.strip
      intro = intro.sub(/^#[^\n]*\n/, '').strip
      section_match = readme.match(/^## Features and flow rules\s*$\n(.*?)(?=^##\s+|\z)/m)
      raise ValidationError, 'README.md: missing ## Features and flow rules section' unless section_match
      "#{Textile.convert(intro)}\n\nh3. Features and flow rules\n\n#{Textile.convert(section_match[1])}".strip
    end

    def installation_textile
      "* Install the plugin under the Redmine @plugins@ directory as @plugins/redmine_tg_chat@.\n" \
        "* Run @bundle exec rake redmine:plugins:migrate NAME=redmine_tg_chat RAILS_ENV=production@ from the Redmine root directory.\n" \
        "* Restart Redmine and any ActiveJob workers.\n\n" \
        '"Full documentation on GitHub":https://github.com/mrpsycho/redmine_tg_chat#installation'
    end

    private

    def read(path)
      File.read(File.join(root, path))
    rescue Errno::ENOENT
      raise ValidationError, "missing #{path}"
    end

    def validate_payload!(payload)
      payload[:compatible_versions].tap do |versions|
        raise ValidationError, 'compatible_redmine_versions must not be empty' if versions.empty?
      end
      textile = [payload[:description_textile], payload[:installation_notes_textile], payload[:changelog_textile]].join("\n")
      raise ValidationError, 'generated Textile contains stray Markdown backticks' if textile.include?('`')
      raise ValidationError, 'generated Textile contains a Markdown link' if textile =~ /\[[^\]]+\]\([^)]+\)/
    end
  end

  class HtmlFormParser
    attr_reader :html

    def initialize(html)
      @html = html.to_s
    end

    def csrf_token
      html[/<meta[^>]+name=["']csrf-token["'][^>]+content=["']([^"']+)/i, 1] ||
        html[/<meta[^>]+content=["']([^"']+)["'][^>]+name=["']csrf-token["']/i, 1]
    end

    def forms
      html.scan(/<form\b[^>]*>.*?<\/form>/im).filter_map do |body|
        tag = body[/\A<form\b([^>]*)>/i, 1].to_s
        action = attribute(tag, 'action') || ''
        method = (attribute(tag, 'method') || 'get').downcase
        fields = parse_fields(body)
        authenticity = fields.find { |f| f[:name] == 'authenticity_token' }&.fetch(:value, nil)
        { action: action, method: method, fields: fields, authenticity_token: authenticity || csrf_token }
      end
    end

    def page_links
      html.scan(/<a\b([^>]*)>(.*?)<\/a>/im).filter_map do |attrs, text|
        href = attribute(attrs, 'href')
        { href: href, text: CGI.unescapeHTML(text.gsub(/<[^>]+>/, '').strip) } if href
      end
    end

    def published_versions
      versions = html.scan(/<h[1-6]\b[^>]*id=["']([^"']+)['"]/i).flatten
      versions += html.scan(/<entry\b.*?<title[^>]*>([^<]+)<\/title>/im).flatten.map(&:strip)
      versions.uniq
    end

    def errors
      pattern = /(?:id=["'](?:errorExplanation|flash_error)["']|class=["'][^"']*\bflash\b[^"']*\berror\b[^"']*["'])/i
      return [] unless html.match?(pattern)

      html.scan(/<(?:div|p)\b[^>]*#{pattern}[^>]*>(.*?)<\/(?:div|p)>/im).flatten.map do |fragment|
        CGI.unescapeHTML(fragment.gsub(/<[^>]+>/, ' ').gsub(/\s+/, ' ').strip)
      end.reject(&:empty?)
    end

    def parse_fields(body)
      fields = []
      body.scan(/<input\b([^>]*)>/i).each do |capture|
        attrs = capture.is_a?(Array) ? capture.first.to_s : capture.to_s
        name = attribute(attrs, 'name')
        next unless name
        fields << {
          name: name,
          type: (attribute(attrs, 'type') || 'text').downcase,
          value: CGI.unescapeHTML(attribute(attrs, 'value') || ''),
          checked: /\bchecked\b/i.match?(attrs),
          label: input_label(attrs, name),
          attrs: attrs
        }
      end
      body.scan(/<textarea\b([^>]*)>(.*?)<\/textarea>/im).each do |attrs, value|
        name = attribute(attrs, 'name')
        fields << { name: name, type: 'textarea', value: CGI.unescapeHTML(value), checked: false, label: input_label(attrs, name), attrs: attrs } if name
      end
      body.scan(/<select\b([^>]*)>(.*?)<\/select>/im).each do |attrs, inner|
        name = attribute(attrs, 'name')
        next unless name
        inner.scan(/<option\b([^>]*)>(.*?)<\/option>/im).each do |option_attrs, text|
          fields << { name: name, type: 'option', value: CGI.unescapeHTML(attribute(option_attrs, 'value') || text.gsub(/<[^>]+>/, '').strip), checked: /\bselected/i.match?(option_attrs), label: CGI.unescapeHTML(text.gsub(/<[^>]+>/, '').strip), attrs: option_attrs }
        end
      end
      fields
    end

    def attribute(tag, name)
      tag[/\b#{Regexp.escape(name)}\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/i, 1] ||
        tag[/\b#{Regexp.escape(name)}\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/i, 2] ||
        tag[/\b#{Regexp.escape(name)}\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/i, 3]
    end

    private

    def input_label(attrs, name)
      id = attribute(attrs, 'id')
      if id && (label = html.match(/<label[^>]+for=["']#{Regexp.escape(id)}["'][^>]*>(.*?)<\/label>/im))
        return CGI.unescapeHTML(label[1].gsub(/<[^>]+>/, '').strip)
      end
      html.scan(/<label\b[^>]*>(.*?)<\/label>/im).flatten.find { |text| text =~ /#{Regexp.escape(name.split(/[\[\]]+/).last.to_s)}/i }.then { |text| text && CGI.unescapeHTML(text.gsub(/<[^>]+>/, '').strip) }
    end
  end

  class ValidationError < StandardError; end

  class Client
    attr_reader :base_url, :logs

    def initialize(base_url:, username: nil, password: nil, session_cookie: nil, transport: nil, out: $stdout)
      @base_url = base_url
      @username = username
      @password = password
      @session_cookie = session_cookie
      @transport = transport
      @out = out
      @logs = []
      @cookies = {}
    end

    def log(message)
      @logs << message
      @out.puts(message)
    end

    def login
      return log('Using REDMINE_ORG_SESSION_COOKIE') if @session_cookie && !@session_cookie.empty?
      raise 'REDMINE_ORG_USERNAME and REDMINE_ORG_PASSWORD are required unless REDMINE_ORG_SESSION_COOKIE is set' if @username.to_s.empty? || @password.to_s.empty?

      login_response = get('/login')
      parser = HtmlFormParser.new(login_response.body)
      form = parser.forms.find { |f| f[:fields].any? { |field| field[:name] == 'username' } }
      raise 'Login form was not found' unless form

      pairs = form_pairs(form)
      pairs = replace_pair(pairs, 'username', @username)
      pairs = replace_pair(pairs, 'password', @password)
      action = absolute(form[:action].to_s.empty? ? '/login' : form[:action])
      response = post(action, pairs)
      location = response_headers(response)['location'].to_s
      if location.include?('twofa')
        raise 'Redmine login requires 2FA. Set REDMINE_ORG_SESSION_COOKIE from an authenticated browser session.'
      end
      body = response_body(response)
      if location.empty? && (body.include?('Invalid user or password') || HtmlFormParser.new(body).forms.any? { |f| f[:fields].any? { |field| field[:name] == 'username' } })
        raise 'Redmine login failed: invalid username or password'
      end
      log('Logged in to redmine.org')
    end

    def fetch(path)
      get(path)
    end

    def dry_run(metadata)
      login
      page = get("/plugins/#{metadata[:plugin_id]}")
      edit_page = get("/plugins/#{metadata[:plugin_id]}/edit")
      plan_plugin(edit_page, metadata)
      atom = get("/plugins/#{metadata[:plugin_id]}.atom")
      parser = HtmlFormParser.new(page.body + atom.body)
      if parser.published_versions.include?(metadata[:version])
        log("Version #{metadata[:version]} is already published")
      else
        new_version_path = discover_new_version_path(page.body, metadata[:plugin_id])
        new_page = get(new_version_path)
        plan_version(new_page, metadata)
      end
    end

    def sync(metadata)
      login
      edit_page = get("/plugins/#{metadata[:plugin_id]}/edit")
      plan = plan_plugin(edit_page, metadata)
      post_plan(edit_page, plan) unless plan.empty?

      page = get("/plugins/#{metadata[:plugin_id]}")
      atom = get("/plugins/#{metadata[:plugin_id]}.atom")
      parser = HtmlFormParser.new(page.body + atom.body)
      if parser.published_versions.include?(metadata[:version])
        log("Version #{metadata[:version]} is already published")
      else
        new_version_path = discover_new_version_path(page.body, metadata[:plugin_id])
        new_page = get(new_version_path)
        post_plan(new_page, plan_version(new_page, metadata), submit: true)
      end
    end

    def discover_new_version_path(plugin_html, plugin_id)
      links = HtmlFormParser.new(plugin_html).page_links
      discovered = links.find do |link|
        href = link[:href].to_s
        href.include?("/plugins/#{plugin_id}/") && href.match?(/(?:versions\/new|add_version|new_version)/i)
      end
      discovered ? discovered[:href] : "/plugins/#{plugin_id}/versions/new"
    end

    def plan_plugin(page, metadata)
      parser = HtmlFormParser.new(page.body)
      form = parser.forms.find { |f| f[:fields].any? { |field| %w[name description notes url repository].any? { |suffix| field[:name].to_s.end_with?("[#{suffix}]", "[#{suffix}_url]") } } } or raise 'Plugin edit form was not found'
      target = {
        name: metadata[:name], description: metadata[:description_textile], notes: metadata[:installation_notes_textile],
        installation_notes: metadata[:installation_notes_textile], url: metadata[:website], website: metadata[:website],
        repository: metadata[:repository], repository_url: metadata[:repository]
      }
      scalar_changes = []
      form[:fields].each do |field|
        next if %w[submit button checkbox radio].include?(field[:type])
        suffix = field[:name].to_s[/\[([^\]]+)\]\z/, 1]
        wanted = suffix ? target[suffix.to_sym] : nil
        if wanted && field[:value].to_s != wanted
          scalar_changes << [field[:name], wanted]
          log("PLAN plugin #{field[:name]}: updated")
        end
      end
      compat = compatibility_plan(form[:fields], metadata[:compatible_versions])
      return {} if scalar_changes.empty? && !compat[:changed]

      { form: form, scalar_changes: scalar_changes, compatibility: compat }
    end

    def plan_version(page, metadata)
      parser = HtmlFormParser.new(page.body)
      form = parser.forms.find { |f| f[:fields].any? { |field| field[:name].to_s =~ /version|name|description|changelog|notes/i } } or raise 'Plugin version form was not found'
      scalar_changes = []
      form[:fields].each do |field|
        next if %w[submit button checkbox radio].include?(field[:type])
        name = field[:name].to_s
        suffix = name[/\[([^\]]+)\]\z/, 1]
        wanted = case suffix
                 when 'name', 'version' then metadata[:version]
                 when 'description', 'changelog', 'notes' then metadata[:changelog_textile]
                 end
        if wanted && field[:value].to_s != wanted
          scalar_changes << [name, wanted]
          log("PLAN version #{name}: #{wanted.inspect}")
        end
      end
      compat = compatibility_plan(form[:fields], metadata[:compatible_versions])
      { form: form, scalar_changes: scalar_changes, compatibility: compat }
    end

    def compatibility_plan(fields, wanted_versions)
      version_checkboxes = fields.select do |f|
        f[:type] == 'checkbox' && (
          f[:label].to_s.match?(/\b\d+\.\d+(?:\.x|\.\*)?\b/i) ||
          f[:name].to_s.match?(/compat|redmine_version/i)
        )
      end
      return { managed_names: [], selected_pairs: [], changed: false } if version_checkboxes.empty?

      selected_pairs = []
      changed = false
      version_checkboxes.each do |field|
        label = field[:label].to_s
        should_check = wanted_versions.any? { |version| label.match?(/\b#{Regexp.escape(version)}\b/) }
        selected_pairs << [field[:name], field[:value]] if should_check
        if field[:checked] != should_check
          changed = true
          log("PLAN compatibility #{label.empty? ? field[:value] : label}: #{should_check ? 'checked' : 'unchecked'}")
        end
      end

      if selected_pairs.empty?
        warn_unmatched(wanted_versions)
      end

      {
        managed_names: version_checkboxes.map { |f| f[:name] }.uniq,
        selected_pairs: selected_pairs,
        changed: changed
      }
    end

    def warn_unmatched(wanted)
      matched_names = wanted.join(', ')
      log("WARN no compatibility checkbox labels matched configured versions: #{matched_names}")
    end

    def post_plan(page, plan, submit: false)
      return if plan.empty?
      has_changes = plan[:scalar_changes].any? || plan[:compatibility][:changed]
      return unless submit || has_changes

      form = plan[:form]
      pairs = form_pairs(form, exclude_checkbox_names: plan[:compatibility][:managed_names])
      plan[:scalar_changes].each do |name, value|
        pairs = replace_pair(pairs, name, value)
      end
      pairs.concat(plan[:compatibility][:selected_pairs])

      action_path = form[:action].to_s.empty? ? (page.respond_to?(:url) ? page.url.to_s : '/plugins') : form[:action]
      action = absolute(action_path)
      log("Submitting #{action.path}")
      response = post(action, pairs)
      errs = HtmlFormParser.new(response.body).errors
      raise "redmine.org rejected #{action.path}: #{errs.join('; ')}" unless errs.empty?

      response
    end

    def form_pairs(form, exclude_checkbox_names: [])
      pairs = []
      form[:fields].each do |field|
        next if %w[submit button].include?(field[:type])
        if field[:type] == 'checkbox'
          next if exclude_checkbox_names.include?(field[:name])
          pairs << [field[:name], field[:value]] if field[:checked]
        elsif %w[radio option].include?(field[:type])
          pairs << [field[:name], field[:value]] if field[:checked]
        else
          pairs << [field[:name], field[:value]]
        end
      end
      pairs
    end

    def replace_pair(pairs, target_name, new_value)
      replaced = false
      updated = pairs.map do |name, value|
        if name == target_name && !replaced
          replaced = true
          [name, new_value]
        else
          [name, value]
        end
      end
      updated << [target_name, new_value] unless replaced
      updated
    end

    def absolute(path_or_uri)
      uri = URI.parse(path_or_uri)
      return uri if uri.absolute?
      URI.join(@base_url.end_with?('/') ? @base_url : "#{@base_url}/", path_or_uri.start_with?('/') ? path_or_uri : "/#{path_or_uri}")
    end

    def get(path)
      uri = absolute(path)
      response = @transport ? @transport.get(uri, request_headers) : http_request(:get, uri)
      remember_cookies(response_headers(response))
      while response_is_redirect?(response)
        location = response_headers(response)['location'] or break
        uri = URI.join(uri, location)
        raise 'Refusing redirect outside www.redmine.org' unless uri.host == URI.parse(@base_url).host
        response = @transport ? @transport.get(uri, request_headers) : http_request(:get, uri)
        remember_cookies(response_headers(response))
      end
      Response.new(response_body(response), response_headers(response), uri)
    end

    def post(uri, pairs)
      uri = uri.is_a?(URI) ? uri : absolute(uri)
      raise 'Refusing POST outside www.redmine.org' unless uri.host == URI.parse(@base_url).host
      body = URI.encode_www_form(pairs)
      response = @transport ? @transport.post(uri, body, request_headers.merge('Content-Type' => 'application/x-www-form-urlencoded')) : http_request(:post, uri, body)
      remember_cookies(response_headers(response))
      Response.new(response_body(response), response_headers(response), uri)
    end

    def http_request(method, uri, body = nil)
      Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', verify_mode: OpenSSL::SSL::VERIFY_PEER) do |http|
        request = method == :get ? Net::HTTP::Get.new(uri.request_uri) : Net::HTTP::Post.new(uri.request_uri)
        request_headers.each { |key, value| request[key] = value }
        request.body = body if body
        http.request(request)
      end
    end

    def request_headers
      headers = { 'User-Agent' => 'redmine_tg_chat-redmine-org-sync/0.1.1', 'Accept' => 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8' }
      headers['Cookie'] = @cookies.map { |k, v| "#{k}=#{v}" }.join('; ') unless @cookies.empty?
      if @session_cookie && !@session_cookie.empty?
        headers['Cookie'] = [headers['Cookie'], @session_cookie].compact.reject(&:empty?).join('; ')
      end
      headers
    end

    def remember_cookies(headers)
      Array(headers['set-cookie']).each do |cookie|
        pair = cookie.split(';').first
        key, value = pair.split('=', 2)
        @cookies[key] = value if key && value
      end
    end

    def response_headers(response)
      if response.respond_to?(:headers)
        response.headers
      elsif response.respond_to?(:to_hash)
        response.to_hash.transform_keys(&:downcase)
      else
        {}
      end
    end

    def response_body(response)
      response.respond_to?(:body) ? response.body : ''
    end

    def response_is_redirect?(response)
      response.respond_to?(:status) ? (300..399).cover?(response.status.to_i) : response.is_a?(Net::HTTPRedirection)
    end

    Response = Struct.new(:body, :headers, :url)
  end

  class Cli
    def self.run(argv)
      options = { check: false, render: false, dry_run: false, sync: false, require_credentials: false, skip_if_unconfigured: false }
      parser = OptionParser.new do |opts|
        opts.on('--check') { options[:check] = true }
        opts.on('--render') { options[:render] = true }
        opts.on('--dry-run') { options[:dry_run] = true }
        opts.on('--sync') { options[:sync] = true }
        opts.on('--require-credentials') { options[:require_credentials] = true }
        opts.on('--skip-if-unconfigured') { options[:skip_if_unconfigured] = true }
      end
      parser.parse!(argv)

      root = File.expand_path('..', __dir__)
      metadata = MetadataBuilder.new(root).build
      puts "Validated #{metadata[:plugin_id]} #{metadata[:version]}"

      if options[:render]
        puts "\nDescription (Textile):\n#{metadata[:description_textile]}"
        puts "\nInstallation notes (Textile):\n#{metadata[:installation_notes_textile]}"
        puts "\nChangelog (Textile):\n#{metadata[:changelog_textile]}"
        return 0
      end

      return 0 if options[:check]

      session = ENV['REDMINE_ORG_SESSION_COOKIE'].to_s
      configured = !session.empty? || (!ENV['REDMINE_ORG_USERNAME'].to_s.empty? && !ENV['REDMINE_ORG_PASSWORD'].to_s.empty?)

      unless configured
        notice = "Redmine.org sync is not configured: set REDMINE_ORG_USERNAME and REDMINE_ORG_PASSWORD, or REDMINE_ORG_SESSION_COOKIE for 2FA."
        if options[:require_credentials]
          puts notice
          puts 'Setup: add the secrets in GitHub repository Settings > Secrets and variables > Actions.'
          return 1
        end
        if options[:skip_if_unconfigured]
          puts notice
          if (summary = ENV['GITHUB_STEP_SUMMARY'])
            File.open(summary, 'a') { |file| file.puts("## redmine.org sync skipped\n#{notice}") }
          end
          return 0
        end
        return options[:dry_run] ? 0 : 1
      end

      client = Client.new(
        base_url: metadata[:base_url],
        username: ENV['REDMINE_ORG_USERNAME'],
        password: ENV['REDMINE_ORG_PASSWORD'],
        session_cookie: ENV['REDMINE_ORG_SESSION_COOKIE']
      )
      options[:sync] ? client.sync(metadata) : client.dry_run(metadata)
      0
    rescue ValidationError, OptionParser::ParseError, Net::HTTPError, OpenSSL::SSL::SSLError, URI::InvalidURIError => e
      warn "Validation/sync error: #{e.message}"
      1
    rescue StandardError => e
      warn "Sync error: #{e.message}"
      1
    end
  end
end

if $PROGRAM_NAME == __FILE__
  exit RedmineOrgSync::Cli.run(ARGV)
end
