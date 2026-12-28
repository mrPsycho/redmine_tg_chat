#!/usr/bin/env ruby

require 'ripper'
require 'erb'
require 'yaml'
require 'find'
require 'open3'

root = File.expand_path('..', __dir__)
findings = []

def finding(findings, path, line, message)
  findings << "#{path}:#{line}: #{message}"
end

# Ruby syntax
Find.find(root) do |path|
  next if path == root
  rel = path.delete_prefix("#{root}/")
  if File.directory?(path)
    Find.prune if %w[.git .redmine vendor tmp log].include?(File.basename(path))
  elsif rel.end_with?('.rb', '.rake')
    finding(findings, rel, 1, 'Ruby parser could not produce a syntax tree') if Ripper.sexp(File.read(path)).nil?
    begin
      RubyVM::InstructionSequence.compile_file(path)
    rescue SyntaxError => e
      line = e.message[/:(\d+):/, 1] || 1
      finding(findings, rel, line, "invalid Ruby syntax: #{e.message}")
    end
  end
end

# ERB syntax and output sinks
Dir.glob(File.join(root, 'app/views/**/*.erb')).sort.each do |path|
  rel = path.delete_prefix("#{root}/")
  begin
    ERB.new(File.read(path), trim_mode: '-').src
  rescue SyntaxError => e
    finding(findings, rel, 1, "invalid ERB template: #{e.message}")
  end
  File.foreach(path).with_index(1) do |line, line_number|
    if line =~ /\braw\s*\(/ || line =~ /\.html_safe\b/
      finding(findings, rel, line_number, 'unsafe raw/html_safe output; require review and sanitization')
    end
  end
end

# Dangerous Ruby execution, deserialization, shell, and SQL patterns
Dir[File.join(root, 'app/**/*.rb'), File.join(root, 'lib/**/*.rb')].sort.each do |path|
  rel = path.delete_prefix("#{root}/")
  File.foreach(path).with_index(1) do |line, line_number|
    if line =~ /\b(?:eval|instance_eval|class_eval)\s*(?:\(|\b)/ && line !~ /\b(eval|instance_eval|class_eval)\b\s*['"]/
      finding(findings, rel, line_number, 'dynamic eval execution sink')
    end
    if line =~ /`[^`]+`|\bsystem\s*(?:\(|\b)|\bexec\s*(?:\(|\b)|\bIO\.popen\s*(?:\(|\b)/
      finding(findings, rel, line_number, 'shell/backtick execution sink')
    end
    finding(findings, rel, line_number, 'unsafe Marshal.load') if line =~ /Marshal\.load\s*(?:\(|\b)/
    if line =~ /YAML\.load\s*(?:\(|\b)/ && line !~ /safe_load/
      finding(findings, rel, line_number, 'YAML.load is unsafe; use YAML.safe_load')
    end
    finding(findings, rel, line_number, 'possible unparameterized SQL interpolation') if line =~ /\.where\s*\(?["'][^\n]*#\{/
  end
end

# Secret and sensitive-file scan
secret_patterns = {
  'Telegram bot token' => /\b\d{8,10}:[A-Za-z0-9_-]{35}\b/,
  'private key' => /BEGIN (?:[A-Z0-9]+ )?PRIVATE KEY/,
  'GitHub token' => /(?:ghp_[A-Za-z0-9]+|github_pat_[A-Za-z0-9_]+)/,
  'AWS access key' => /\b(?:AKIA|ASIA)[A-Z0-9]{16}\b/
}

Find.find(root) do |path|
  next if path == root
  rel = path.delete_prefix("#{root}/")
  if File.directory?(path)
    Find.prune if %w[.git .redmine vendor tmp log].include?(File.basename(path))
  else
    if rel.start_with?('.redmine')
      begin
        _stdout, _stderr, status = Open3.capture3('git', '-C', root, 'ls-files', '--error-unmatch', '--', rel)
        finding(findings, rel, 1, 'accidentally tracked .redmine credentials file') if status.success?
      rescue Errno::ENOENT
        nil
      end
    end
    next unless File.file?(path)
    begin
      File.foreach(path).with_index(1) do |line, line_number|
        secret_patterns.each do |name, pattern|
          finding(findings, rel, line_number, "possible leaked #{name}") if line.match?(pattern)
        end
      end
    rescue ArgumentError, Encoding::InvalidByteSequenceError
      nil
    end
  end
end

# Controller authentication
Dir.glob(File.join(root, 'app/controllers/**/*_controller.rb')).sort.each do |path|
  rel = path.delete_prefix("#{root}/")
  text = File.read(path)
  basename = File.basename(path)
  protected = text.include?('require_admin') || text.include?('authorize') || text.include?('verify_secret_token')
  if basename == 'tg_chat_webhooks_controller.rb'
    protected = text.include?('skip_before_action :verify_authenticity_token') &&
                (text.include?('verify_secret_token') || (text.include?('webhook_secret') && text.include?('secure_compare')))
  end
  finding(findings, rel, 1, 'controller has no require_admin, authorize, or webhook secret authentication guard') unless protected
end

# GitHub workflow validation
Dir.glob(File.join(root, '.github/workflows/*.{yml,yaml}')).sort.each do |path|
  rel = path.delete_prefix("#{root}/")
  raw = File.read(path)
  data = YAML.safe_load(raw, aliases: true)
  on_cfg = data['on'] || data[true] || {}
  if on_cfg.is_a?(Hash) && on_cfg['push'].is_a?(Hash) &&
     on_cfg['push'].key?('branches') && on_cfg['push'].key?('tags')
    finding(findings, rel, 1, 'GitHub Actions push trigger cannot combine branches and tags in the same rule')
  end
  unless data.is_a?(Hash) && data.key?('permissions')
    finding(findings, rel, 1, 'GitHub Actions workflow must declare explicit top-level permissions')
  end
  raw.each_line.with_index(1) do |line, line_number|
    if line =~ %r{uses:\s*actions/checkout@v([1-5])\b}
      finding(findings, rel, line_number, "actions/checkout@v#{$1} does not support SHA-256 Git repositories; use actions/checkout@v6 or newer")
    end
  end
end

if findings.empty?
  puts 'Security audit passed: syntax, templates, sinks, secrets, workflows, and controller authentication checks are clean.'
  exit 0
end

puts "Security audit failed with #{findings.length} finding(s):"
puts findings
exit 1
