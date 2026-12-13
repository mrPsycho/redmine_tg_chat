#!/bin/sh
set -eu

gem uninstall minitest -v 6.1.0 -aIx >/dev/null 2>&1 || true

if ! ruby -e 'gem "minitest", "~> 5.25"; require "active_support"; require "active_record"; require "sqlite3"; require "active_job"; require "minitest/autorun"; require "minitest/mock"' >/dev/null 2>&1; then
  gem uninstall minitest -v 6.1.0 -aIx >/dev/null 2>&1 || true
  gem install --no-document activesupport -v "~> 7.2.0"
  gem install --no-document activerecord -v "~> 7.2.0"
  gem install --no-document activejob -v "~> 7.2.0"
  gem install --no-document sqlite3
  gem install --no-document minitest -v "~> 5.25"
fi

exec ruby -Itest -Ilib -e 'ARGV.each { |file| require File.expand_path(file) }' "$@"
