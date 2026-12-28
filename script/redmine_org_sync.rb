#!/usr/bin/env ruby

require 'net/http'
require 'uri'
require 'yaml'
require 'cgi'
require 'date'
require 'openssl'
require 'optparse'

module RedmineOrgSync
  module Totp
    BASE32_ALPHABET = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567'.freeze

    module_function

    def extract_secret(raw)
      str = raw.to_s.strip
      return '' if str.empty?

      if str.start_with?('otpauth://')
        uri = URI.parse(str)
        params = URI.decode_www_form(uri.query.to_s).to_h
        str = params['secret'].to_s
      end
      str.upcase.gsub(/[\s\-=]+/, '')
    end

    def base32_decode(raw)
      clean = extract_secret(raw)
      raise ValidationError, 'TOTP secret is empty' if clean.empty?

      bits = 0
      bit_count = 0
      bytes = []
      clean.each_char do |ch|
        val = BASE32_ALPHABET.index(ch)
        raise ValidationError, "Invalid Base32 character in REDMINE_ORG_TOTP_SECRET: #{ch.inspect}" unless val

        bits = (bits << 5) | val
        bit_count += 5
        if bit_count >= 8
          bit_count -= 8
          bytes << ((bits >> bit_count) & 0xff)
        end
      end
      bytes.pack('C*')
    end

    def at(secret, time = Time.now, interval: 30, digits: 6)
      key = base32_decode(secret)
      counter = time.to_i / interval
      digest = OpenSSL::HMAC.digest('SHA1', key, [counter].pack('Q>'))
      offset = digest.getbyte(19) & 0x0f
      binary = ((digest.getbyte(offset) & 0x7f) << 24) |
               ((digest.getbyte(offset + 1) & 0xff) << 16) |
               ((digest.getbyte(offset + 2) & 0xff) << 8) |
               (digest.getbyte(offset + 3) & 0xff)
      format("%0#{digits}d", binary % (10**digits))
    end
  end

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
        action = CGI.unescapeHTML(attribute(tag, 'action') || '')
        method = (attribute(tag, 'method') || 'get').downcase
        enctype = (attribute(tag, 'enctype') || 'application/x-www-form-urlencoded').downcase
        fields = parse_fields(body)
        authenticity = fields.find { |f| f[:name] == 'authenticity_token' }&.fetch(:value, nil)
        {
          action: action,
          method: method,
          enctype: enctype,
          fields: fields,
          authenticity_token: authenticity || csrf_token
        }
      end
    end

    def page_links
      html.scan(/<a\b([^>]*)>(.*?)<\/a>/im).filter_map do |attrs, text|
        href = attribute(attrs, 'href')
        { href: CGI.unescapeHTML(href), text: CGI.unescapeHTML(text.gsub(/<[^>]+>/, '').strip) } if href
      end
    end

    def published_versions
      versions = html.scan(/<h[1-6]\b[^>]*id=["']([^"']+)['"]/i).flatten
      versions += html.scan(/<h4\b[^>]*>\s*([0-9]+\.[0-9]+(?:\.[0-9]+)?(?:-[0-9A-Za-z.-]+)?)\b/i).flatten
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
      labels = parse_labels(body) + parse_labels(html)
      id_counts = Hash.new(0)
      body.scan(/<(?:input|textarea|select)\b([^>]*)>/i).each do |capture|
        raw_attrs = capture.is_a?(Array) ? capture.first.to_s : capture.to_s
        el_id = attribute(raw_attrs, 'id')
        id_counts[el_id] += 1 if el_id && !el_id.empty?
      end

      fields = []

      body.to_enum(:scan, /<input\b([^>]*)>/i).each do
        match = Regexp.last_match
        attrs = match[1].to_s
        name = attribute(attrs, 'name')
        next unless name

        field_type = (attribute(attrs, 'type') || 'text').downcase
        fields << {
          name: name,
          type: field_type,
          value: CGI.unescapeHTML(attribute(attrs, 'value') || ''),
          checked: /\bchecked\b/i.match?(attrs),
          label: resolve_label(labels, body, match, attrs, field_type, id_counts),
          attrs: attrs
        }
      end

      body.to_enum(:scan, /<textarea\b([^>]*)>(.*?)<\/textarea>/im).each do
        match = Regexp.last_match
        attrs = match[1].to_s
        value = match[2].to_s
        name = attribute(attrs, 'name')
        next unless name

        fields << {
          name: name,
          type: 'textarea',
          value: CGI.unescapeHTML(value),
          checked: false,
          label: resolve_label(labels, body, match, attrs, 'textarea', id_counts),
          attrs: attrs
        }
      end

      body.to_enum(:scan, /<select\b([^>]*)>(.*?)<\/select>/im).each do
        match = Regexp.last_match
        attrs = match[1].to_s
        inner = match[2].to_s
        name = attribute(attrs, 'name')
        next unless name

        multiple = /\bmultiple\b/i.match?(attrs)
        select_label = resolve_label(labels, body, match, attrs, 'select', id_counts)
        options = []
        inner.scan(/<option\b([^>]*)>(.*?)<\/option>/im).each do |option_attrs, text|
          clean_text = CGI.unescapeHTML(text.gsub(/<[^>]+>/, '').strip)
          raw_val = attribute(option_attrs, 'value')
          options << {
            name: name,
            type: 'option',
            multiple: multiple,
            value: raw_val.nil? ? clean_text : CGI.unescapeHTML(raw_val),
            checked: /\bselected\b/i.match?(option_attrs),
            label: clean_text,
            group_label: select_label,
            attrs: option_attrs
          }
        end
        if !multiple && options.any? && options.none? { |opt| opt[:checked] }
          options.first[:checked] = true
        end
        fields.concat(options)
      end

      fields
    end

    def attribute(tag, name)
      tag[/\b#{Regexp.escape(name)}\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/i, 1] ||
        tag[/\b#{Regexp.escape(name)}\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/i, 2] ||
        tag[/\b#{Regexp.escape(name)}\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/i, 3]
    end

    private

    def parse_labels(source)
      list = []
      source.to_enum(:scan, /<label\b([^>]*)>(.*?)<\/label>/im).each do
        match = Regexp.last_match
        attrs = match[1].to_s
        raw_inner = match[2].to_s
        control_count = raw_inner.scan(/<(?:input|select|textarea)\b/i).length
        text = CGI.unescapeHTML(raw_inner.gsub(/<[^>]+>/, ' ').gsub(/\s+/, ' ').strip)
        list << {
          source: source,
          begin_pos: match.begin(0),
          end_pos: match.end(0),
          for_id: attribute(attrs, 'for'),
          control_count: control_count,
          text: text
        }
      end
      list
    end

    def resolve_label(labels, body, match, attrs, field_type, id_counts)
      pos = match.begin(0)
      enclosing = labels.find do |lbl|
        lbl[:source].equal?(body) && lbl[:begin_pos] <= pos && pos < lbl[:end_pos] &&
          lbl[:control_count] <= 1 && !lbl[:text].empty?
      end
      return enclosing[:text] if enclosing

      id = attribute(attrs, 'id')
      if id && !id.empty? && id_counts[id] <= 1
        by_for = labels.find { |lbl| lbl[:for_id] == id && !lbl[:text].empty? }
        return by_for[:text] if by_for
      end

      if %w[checkbox radio].include?(field_type)
        after = body[match.end(0), 160].to_s
        snippet = after.split(/<(?:input|select|textarea|label|br|p|div|tr|td|th|li|ul|ol|fieldset)\b|<\/(?:label|p|div|td|li|tr|fieldset|form)>/i).first.to_s
        adjacent = CGI.unescapeHTML(snippet.gsub(/<[^>]+>/, ' ').gsub(/\A[\s:,\-–—]+|[\s:,\-–—]+\z/, '').gsub(/\s+/, ' ').strip)
        return adjacent unless adjacent.empty?
      end

      nil
    end
  end

  class ValidationError < StandardError; end

  class Client
    attr_reader :base_url, :logs

    def initialize(base_url:, username: nil, password: nil, totp_secret: nil, session_cookie: nil, transport: nil, out: $stdout, clock: -> { Time.now }, sleeper: ->(s) { sleep(s) })
      @base_url = base_url
      @username = username.to_s.strip
      @password = password.to_s.sub(/\r?\n\z/, '')
      @totp_secret = Totp.extract_secret(totp_secret)
      @session_cookie = normalize_session_cookie(session_cookie)
      @transport = transport
      @out = out
      @clock = clock
      @sleeper = sleeper
      @logs = []
      @cookies = {}
    end

    def log(message)
      @logs << message
      @out.puts(message)
    end

    def login
      return log('Using REDMINE_ORG_SESSION_COOKIE') if @session_cookie && !@session_cookie.empty?
      raise 'REDMINE_ORG_USERNAME and REDMINE_ORG_PASSWORD are required unless REDMINE_ORG_SESSION_COOKIE is set' if @username.empty? || @password.empty?

      login_response = get('/login')
      parser = HtmlFormParser.new(login_response.body)
      form = parser.forms.find { |f| f[:method] == 'post' && f[:fields].any? { |field| field[:name] == 'username' } }
      form ||= parser.forms.find { |f| f[:fields].any? { |field| field[:name] == 'username' } }
      raise 'Login form was not found' unless form

      pairs = form_pairs(form)
      pairs = replace_pair(pairs, 'username', @username)
      pairs = replace_pair(pairs, 'password', @password)
      submit_field = form[:fields].find { |f| f[:type] == 'submit' && f[:name] && !f[:name].empty? }
      pairs << [submit_field[:name], submit_field[:value]] if submit_field
      action = absolute(form[:action].to_s.empty? ? '/login' : form[:action])
      response = post(action, pairs, referer: login_response.url)
      location = response_header(response, 'location').to_s
      body = response.body.to_s

      if location.include?('/my/twofa/')
        raise twofa_activation_required_message(location)
      end

      if location.include?('/account/twofa') || body.include?('twofa_code')
        complete_twofa_login!(location.empty? ? '/account/twofa/confirm' : location)
        return
      end

      if location.empty? && (body.include?('Invalid user or password') || HtmlFormParser.new(body).forms.any? { |f| f[:fields].any? { |field| field[:name] == 'username' } })
        flash_errors = HtmlFormParser.new(body).errors
        detail = flash_errors.empty? ? 'invalid username or password (or CSRF/session rejected)' : flash_errors.join('; ')
        raise "Redmine login failed (HTTP #{response.status}): #{detail}"
      end
      log('Logged in to redmine.org')
    end

    def complete_twofa_login!(confirm_target)
      if @totp_secret.empty?
        raise 'www.redmine.org requires 2FA verification (/account/twofa/confirm). Add your Base32 TOTP key as GitHub Actions secret REDMINE_ORG_TOTP_SECRET (or set REDMINE_ORG_SESSION_COOKIE).'
      end

      2.times do |attempt|
        confirm_page = get(confirm_target)
        if confirm_page.url && confirm_page.url.path.to_s.include?('/my/twofa/')
          raise twofa_activation_required_message(confirm_page.url.path)
        end
        parser = HtmlFormParser.new(confirm_page.body)
        form = parser.forms.find { |f| f[:fields].any? { |field| field[:name] == 'twofa_code' } }
        raise "Redmine 2FA confirmation form was not found on #{confirm_page.url}" unless form

        code = Totp.at(@totp_secret, @clock.call)
        pairs = form_pairs(form)
        pairs = replace_pair(pairs, 'twofa_code', code)
        submit_field = form[:fields].find { |f| f[:type] == 'submit' && f[:name] && !f[:name].empty? }
        pairs << [submit_field[:name], submit_field[:value]] if submit_field
        action = absolute(form[:action].to_s.empty? ? '/account/twofa' : form[:action])
        resp = post(action, pairs, referer: confirm_page.url)
        next_loc = response_header(resp, 'location').to_s

        if !next_loc.empty? && !next_loc.include?('/account/twofa') && !next_loc.include?('/login')
          if next_loc.include?('/my/twofa/')
            raise twofa_activation_required_message(next_loc)
          end
          log('Logged in to redmine.org with TOTP 2FA')
          return
        end

        if attempt.zero?
          wait_seconds = 30 - (@clock.call.to_i % 30) + 1
          log("TOTP window rejected or already used; waiting #{wait_seconds}s for next TOTP window")
          @sleeper.call(wait_seconds)
          confirm_target = '/account/twofa/confirm'
        else
          errs = HtmlFormParser.new(resp.body).errors
          detail = errs.empty? ? 'TOTP code rejected (check REDMINE_ORG_TOTP_SECRET)' : errs.join('; ')
          raise "Redmine 2FA verification failed: #{detail}"
        end
      end
    end

    def twofa_activation_required_message(target)
      path = begin
        URI.parse(target.to_s).path
      rescue URI::InvalidURIError
        target.to_s
      end
      "www.redmine.org mandates 2FA on your account, and 2FA is not activated yet (redirected to #{path}). " \
        'Log in once at https://www.redmine.org/login in a browser to complete TOTP 2FA activation, ' \
        'and save the Base32 "Plain text key" shown under the QR code into GitHub Actions secret REDMINE_ORG_TOTP_SECRET.'
    end

    def fetch(path)
      get(path)
    end

    def dry_run(metadata)
      login
      page = get("/plugins/#{metadata[:plugin_id]}")
      edit_page = get_authenticated("/plugins/#{metadata[:plugin_id]}/edit")
      plan_plugin(edit_page, metadata)
      atom = get("/plugins/#{metadata[:plugin_id]}.atom")
      parser = HtmlFormParser.new(page.body + atom.body)
      if parser.published_versions.include?(metadata[:version])
        log("Version #{metadata[:version]} is already published")
      else
        new_version_path = discover_new_version_path(page.body, metadata[:plugin_id])
        new_page = get_authenticated(new_version_path)
        plan_version(new_page, metadata)
      end
    end

    def sync(metadata)
      login
      edit_page = get_authenticated("/plugins/#{metadata[:plugin_id]}/edit")
      plan = plan_plugin(edit_page, metadata)
      post_plan(edit_page, plan) unless plan.empty?

      page = get("/plugins/#{metadata[:plugin_id]}")
      atom = get("/plugins/#{metadata[:plugin_id]}.atom")
      parser = HtmlFormParser.new(page.body + atom.body)
      if parser.published_versions.include?(metadata[:version])
        log("Version #{metadata[:version]} is already published")
      else
        new_version_path = discover_new_version_path(page.body, metadata[:plugin_id])
        log("Opening new version form at #{new_version_path}")
        new_page = get_authenticated(new_version_path)
        post_plan(new_page, plan_version(new_page, metadata), submit: true)
        verify_page = get("/plugins/#{metadata[:plugin_id]}")
        verify_atom = get("/plugins/#{metadata[:plugin_id]}.atom")
        unless HtmlFormParser.new(verify_page.body + verify_atom.body).published_versions.include?(metadata[:version])
          raise "Submitted version #{metadata[:version]}, but it did not appear on /plugins/#{metadata[:plugin_id]}"
        end
        log("Published version #{metadata[:version]} on redmine.org")
      end
    end

    def get_authenticated(path)
      resp = get(path)
      if resp.url && resp.url.path == '/login'
        raise "Authentication expired or rejected when requesting #{path} (redirected to /login)"
      end
      if resp.url && resp.url.path.to_s.include?('/my/twofa/')
        raise twofa_activation_required_message(resp.url.path)
      end
      if resp.url && resp.url.path.to_s.include?('/account/twofa')
        raise 'Session requires 2FA verification (/account/twofa/confirm). Configure REDMINE_ORG_TOTP_SECRET.'
      end
      if resp.status.to_i >= 400
        raise "HTTP #{resp.status} when requesting #{path}"
      end
      resp
    end

    def discover_new_version_path(plugin_html, plugin_id)
      links = HtmlFormParser.new(plugin_html).page_links
      discovered = links.find do |link|
        href = link[:href].to_s
        text = link[:text].to_s
        (href.include?("/plugins/#{plugin_id}/") && href.match?(/(?:versions\/new|add_version|new_version|releases\/new)/i)) ||
          (!href.start_with?('/projects/', '/issues/', '/account/') && text.match?(/\b(?:new|add)\s+(?:version|release)\b/i))
      end
      discovered ? discovered[:href] : "/plugins/#{plugin_id}/versions/new"
    end

    def plan_plugin(page, metadata)
      parser = HtmlFormParser.new(page.body)
      post_forms = parser.forms.select { |f| f[:method] == 'post' }
      candidates = post_forms.empty? ? parser.forms : post_forms
      form = candidates.find do |f|
        f[:fields].any? do |field|
          %w[name description notes install_notes installation_notes url website repository repository_url].any? do |suffix|
            field[:name].to_s.end_with?("[#{suffix}]")
          end
        end
      end
      unless form
        summary = parser.forms.map { |f| "#{f[:method].upcase} #{f[:action]} (#{f[:fields].map { |fl| fl[:name] }.join(',')})" }.join('; ')
        raise "Plugin edit form was not found on #{page.url || '/edit'} (forms: #{summary})"
      end

      log_form_schema('plugin_edit', form)
      target = {
        name: metadata[:name],
        description: metadata[:description_textile],
        notes: metadata[:installation_notes_textile],
        install: metadata[:installation_notes_textile],
        installation: metadata[:installation_notes_textile],
        install_notes: metadata[:installation_notes_textile],
        installation_notes: metadata[:installation_notes_textile],
        url: metadata[:website],
        website: metadata[:website],
        repository: metadata[:repository],
        repository_url: metadata[:repository]
      }
      compat = compatibility_plan(form[:fields], metadata[:compatible_versions])
      scalar_changes = []
      form[:fields].each do |field|
        next if %w[submit button reset image file checkbox radio option hidden].include?(field[:type])
        next if compat[:managed_names].include?(field[:name])

        suffix = field[:name].to_s[/\[([^\]]+)\]\z/, 1]
        clean_lbl = field[:label].to_s.sub(/\s*\*\s*\z/, '').strip
        wanted = suffix ? target[suffix.to_sym] : nil
        wanted ||= case clean_lbl
                   when /\Aname\z/i then metadata[:name]
                   when /\Adescription\z/i then metadata[:description_textile]
                   when /\Ainstallation(?:\s+notes)?\z/i then metadata[:installation_notes_textile]
                   when /\Awebsite\z/i then metadata[:website]
                   when /\A(?:code\s+)?repository\z/i then metadata[:repository]
                   when /\Acompatib/i then metadata[:compatible_versions].join(', ')
                   end
        if wanted && normalize_newlines(field[:value]) != normalize_newlines(wanted)
          scalar_changes << [field[:name], wanted]
          log("PLAN plugin #{field[:name]}: updated")
        end
      end
      return {} if scalar_changes.empty? && !compat[:changed]

      { form: form, scalar_changes: scalar_changes, compatibility: compat }
    end

    def plan_version(page, metadata)
      parser = HtmlFormParser.new(page.body)
      post_forms = parser.forms.select { |f| f[:method] == 'post' }
      candidates = post_forms.empty? ? parser.forms : post_forms
      form = candidates.find { |f| f[:fields].any? { |field| field[:name].to_s =~ /version|name|description|changelog|notes/i } }
      unless form
        summary = parser.forms.map { |f| "#{f[:method].upcase} #{f[:action]} (#{f[:fields].map { |fl| fl[:name] }.join(',')})" }.join('; ')
        raise "Plugin version form was not found on #{page.url || '/versions/new'} (forms: #{summary})"
      end

      log_form_schema('plugin_version', form)
      compat = compatibility_plan(form[:fields], metadata[:compatible_versions])
      scalar_changes = []
      has_explicit_version_field = form[:fields].any? { |f| f[:name].to_s.end_with?('[version]') || f[:name].to_s == 'version' }
      form[:fields].each do |field|
        next if %w[submit button reset image file checkbox radio option hidden].include?(field[:type])
        next if compat[:managed_names].include?(field[:name])

        name = field[:name].to_s
        suffix = name[/\[([^\]]+)\]\z/, 1] || name
        clean_lbl = field[:label].to_s.sub(/\s*\*\s*\z/, '').strip
        wanted = case suffix
                 when 'version', 'number'
                   metadata[:version]
                 when 'name'
                   has_explicit_version_field ? nil : metadata[:version]
                 when 'description', 'changelog', 'notes', 'comment', 'comments'
                   metadata[:changelog_textile]
                 when 'compatibility', 'compatible_versions', 'compatible_redmine_versions'
                   metadata[:compatible_versions].join(', ')
                 when 'effective_date', 'release_date', 'released_on'
                   field[:value].to_s.strip.empty? ? Date.today.iso8601 : nil
                 end
        wanted ||= metadata[:compatible_versions].join(', ') if clean_lbl.match?(/\Acompatib/i)
        if wanted && normalize_newlines(field[:value]) != normalize_newlines(wanted)
          scalar_changes << [name, wanted]
          log("PLAN version #{name}: #{wanted.lines.first.to_s.strip.inspect}")
        end
      end
      { form: form, scalar_changes: scalar_changes, compatibility: compat }
    end

    def version_branch_matches?(candidate_text, wanted_version)
      str = candidate_text.to_s.strip
      return false if str.empty?

      major_minor = wanted_version.to_s.strip.sub(/\.(?:x|\*)\z/i, '')
      return false if major_minor.empty?

      str.match?(/(?<![0-9.])#{Regexp.escape(major_minor)}(?:\.x|\.\*)?(?![0-9.])/i)
    end

    def compatibility_plan(fields, wanted_versions)
      candidates = fields.select do |f|
        (f[:type] == 'checkbox' || (f[:type] == 'option' && f[:multiple])) && (
          f[:label].to_s.match?(/\b\d+\.\d+(?:\.x|\.\*)?\b/i) ||
          f[:value].to_s.match?(/\A(?:redmine\s*)?\d+\.\d+(?:\.x|\.\*)?\z/i) ||
          f[:name].to_s.match?(/compat|redmine_version|version_ids|branches/i) ||
          f[:group_label].to_s.match?(/compat/i)
        )
      end

      if candidates.empty?
        single_select_options = fields.select do |f|
          f[:type] == 'option' && !f[:multiple] && (
            f[:name].to_s.match?(/compat|redmine_version/i) ||
            f[:group_label].to_s.match?(/compat/i)
          )
        end
        return { managed_names: [], selected_pairs: [], changed: false } if single_select_options.empty?

        chosen = nil
        wanted_versions.each do |wanted|
          chosen = single_select_options.find do |opt|
            version_branch_matches?(opt[:label], wanted) || version_branch_matches?(opt[:value], wanted)
          end
          break if chosen
        end
        return { managed_names: [], selected_pairs: [], changed: false } unless chosen

        return {
          managed_names: [chosen[:name]],
          selected_pairs: [[chosen[:name], chosen[:value]]],
          changed: !chosen[:checked]
        }
      end

      selected_pairs = []
      changed = false
      candidates.each do |field|
        label = field[:label].to_s
        val = field[:value].to_s
        should_check = wanted_versions.any? do |version|
          version_branch_matches?(label, version) || version_branch_matches?(val, version)
        end
        selected_pairs << [field[:name], field[:value]] if should_check
        if field[:checked] != should_check
          changed = true
          display = label.empty? ? val : label
          log("PLAN compatibility #{display}: #{should_check ? 'checked' : 'unchecked'}")
        end
      end

      if selected_pairs.empty?
        warn_unmatched(wanted_versions)
      end

      {
        managed_names: candidates.map { |f| f[:name] }.uniq,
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
      pairs = form_pairs(form, exclude_names: plan[:compatibility][:managed_names])
      plan[:scalar_changes].each do |name, value|
        pairs = replace_pair(pairs, name, value)
      end
      pairs.concat(plan[:compatibility][:selected_pairs])

      action_path = form[:action].to_s.empty? ? (page.respond_to?(:url) && page.url ? page.url.to_s : '/plugins') : form[:action]
      action = absolute(action_path)
      log("Submitting #{action.path}")
      response = post(action, pairs, enctype: form[:enctype], referer: page.respond_to?(:url) ? page.url : nil)
      errs = HtmlFormParser.new(response.body).errors
      raise "redmine.org rejected #{action.path} (HTTP #{response.status}): #{errs.join('; ')}" unless errs.empty?
      if response.status.to_i >= 400
        raise "redmine.org returned HTTP #{response.status} for #{action.path}"
      end

      response
    end

    def form_pairs(form, exclude_names: [])
      pairs = []
      form[:fields].each do |field|
        next if %w[submit button reset image file].include?(field[:type])
        next if exclude_names.include?(field[:name])

        if %w[checkbox radio option].include?(field[:type])
          pairs << [field[:name], field[:value]] if field[:checked]
        else
          pairs << [field[:name], field[:value]]
        end
      end
      if form[:authenticity_token] && pairs.none? { |k, _| k == 'authenticity_token' }
        pairs.unshift(['authenticity_token', form[:authenticity_token]])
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
      uri = URI.parse(path_or_uri.to_s)
      return uri if uri.absolute?
      URI.join(@base_url.end_with?('/') ? @base_url : "#{@base_url}/", path_or_uri.to_s.start_with?('/') ? path_or_uri.to_s : "/#{path_or_uri}")
    end

    def get(path)
      uri = absolute(path)
      redirects = 0
      response = @transport ? @transport.get(uri, request_headers) : http_request(:get, uri)
      remember_cookies(response)
      while response_is_redirect?(response)
        location = response_header(response, 'location')
        break if location.nil? || location.empty?

        redirects += 1
        raise 'Too many HTTP redirects' if redirects > 10

        uri = URI.join(uri, location)
        raise 'Refusing redirect outside www.redmine.org' unless uri.host == URI.parse(@base_url).host
        response = @transport ? @transport.get(uri, request_headers) : http_request(:get, uri)
        remember_cookies(response)
      end
      Response.new(response_body(response), response_headers(response), uri, response_status(response))
    end

    def post(uri, pairs, enctype: nil, referer: nil)
      uri = uri.is_a?(URI) ? uri : absolute(uri)
      base_uri = URI.parse(@base_url)
      raise 'Refusing POST outside www.redmine.org' unless uri.host == base_uri.host

      body, content_type = encode_form_body(pairs, enctype)
      extra_headers = {
        'Content-Type' => content_type,
        'Origin' => "#{base_uri.scheme}://#{base_uri.host}#{base_uri.port && ![80, 443].include?(base_uri.port) ? ":#{base_uri.port}" : ''}"
      }
      extra_headers['Referer'] = referer.to_s if referer && !referer.to_s.empty?

      response = if @transport
                   @transport.post(uri, body, request_headers.merge(extra_headers))
                 else
                   http_request(:post, uri, body, extra_headers)
                 end
      remember_cookies(response)
      Response.new(response_body(response), response_headers(response), uri, response_status(response))
    end

    def encode_form_body(pairs, enctype)
      if enctype.to_s.downcase.include?('multipart/form-data')
        boundary = "----RedmineOrgSyncBoundary#{OpenSSL::Random.random_bytes(12).unpack1('H*')}"
        parts = pairs.map do |name, value|
          escaped_name = name.to_s.gsub('"', '%22')
          "--#{boundary}\r\nContent-Disposition: form-data; name=\"#{escaped_name}\"\r\n\r\n#{value}\r\n"
        end
        ["#{parts.join}--#{boundary}--\r\n", "multipart/form-data; boundary=#{boundary}"]
      else
        [URI.encode_www_form(pairs), 'application/x-www-form-urlencoded']
      end
    end

    def http_request(method, uri, body = nil, extra_headers = {})
      Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', verify_mode: OpenSSL::SSL::VERIFY_PEER, open_timeout: 15, read_timeout: 30) do |http|
        request = method == :get ? Net::HTTP::Get.new(uri.request_uri) : Net::HTTP::Post.new(uri.request_uri)
        request_headers.merge(extra_headers).each { |key, value| request[key] = value }
        request.body = body if body
        http.request(request)
      end
    end

    def request_headers
      headers = {
        'User-Agent' => 'redmine_tg_chat-redmine-org-sync/0.1.1',
        'Accept' => 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8'
      }
      cookie_parts = @cookies.map { |k, v| "#{k}=#{v}" }
      cookie_parts << @session_cookie if @session_cookie && !@session_cookie.empty?
      headers['Cookie'] = cookie_parts.join('; ') unless cookie_parts.empty?
      headers
    end

    def remember_cookies(response)
      raw_cookies = if response.respond_to?(:get_fields)
                      Array(response.get_fields('set-cookie'))
                    else
                      Array(response_headers(response)['set-cookie'])
                    end
      raw_cookies.each do |cookie|
        pair = cookie.to_s.split(';').first.to_s
        key, value = pair.split('=', 2)
        next unless key && !key.empty?

        if value.nil? || value.empty?
          @cookies.delete(key)
        else
          @cookies[key] = value
        end
      end
    end

    def response_header(response, name)
      if response.is_a?(Net::HTTPResponse)
        response[name]
      else
        value = response_headers(response)[name.to_s.downcase]
        value.is_a?(Array) ? value.first : value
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
      response.respond_to?(:body) ? response.body.to_s : ''
    end

    def response_status(response)
      if response.respond_to?(:code)
        response.code.to_i
      elsif response.respond_to?(:status) && response.status
        response.status.to_i
      else
        200
      end
    end

    def response_is_redirect?(response)
      (300..399).cover?(response_status(response)) || response.is_a?(Net::HTTPRedirection)
    end

    def normalize_newlines(text)
      text.to_s.gsub("\r\n", "\n")
    end

    def normalize_session_cookie(raw)
      str = raw.to_s.strip
      return '' if str.empty?
      str = str.sub(/\Acookie:\s*/i, '')
      str.include?('=') ? str : "_redmine_session=#{str}"
    end

    def log_form_schema(kind, form)
      fields_desc = form[:fields].map do |f|
        val_part = %w[checkbox option radio].include?(f[:type]) ? "=#{f[:value]}" : ''
        lbl = f[:label] ? "(#{f[:label]})" : ''
        "#{f[:name]}:#{f[:type]}#{val_part}#{lbl}"
      end.uniq.join(', ')
      log("Discovered #{kind} form: #{form[:method].upcase} #{form[:action]} [#{form[:enctype]}] fields=[#{fields_desc}]")
    end

    Response = Struct.new(:body, :headers, :url, :status)
  end

  class Cli
    def self.run(argv)
      client = nil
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
        notice = 'Redmine.org sync is not configured: set REDMINE_ORG_USERNAME and REDMINE_ORG_PASSWORD (plus optional REDMINE_ORG_TOTP_SECRET if 2FA is enabled).'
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
        totp_secret: ENV['REDMINE_ORG_TOTP_SECRET'],
        session_cookie: ENV['REDMINE_ORG_SESSION_COOKIE']
      )
      options[:sync] ? client.sync(metadata) : client.dry_run(metadata)
      0
    rescue ValidationError, OptionParser::ParseError, Net::HTTPError, OpenSSL::SSL::SSLError, URI::InvalidURIError => e
      report_failure("Validation/sync error: #{e.class}: #{e.message}", client)
      1
    rescue StandardError => e
      report_failure("Sync error: #{e.class}: #{e.message}", client)
      1
    end

    def self.report_failure(message, client = nil)
      clean = message.to_s.gsub(/[\r\n]+/, ' ').strip
      if ENV['GITHUB_ACTIONS'] == 'true'
        if client
          client.logs.select { |entry| entry.start_with?('Discovered ', 'WARN ') }.each do |schema_line|
            puts "::warning::#{schema_line.gsub(/[\r\n]+/, ' ').slice(0, 900)}"
          end
        end
        puts "::error::#{clean}"
      end
      puts "::error::#{clean}" if ENV['GITHUB_ACTIONS'] == 'true'
      if (summary = ENV['GITHUB_STEP_SUMMARY']) && !summary.empty?
        File.open(summary, 'a') do |file|
          file.puts("## redmine.org sync error\n\n`#{clean}`")
          if client && client.logs.any?
            file.puts("\n### Step trace\n```text")
            client.logs.last(20).each { |entry| file.puts(entry) }
            file.puts('```')
          end
        end
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  exit RedmineOrgSync::Cli.run(ARGV)
end
