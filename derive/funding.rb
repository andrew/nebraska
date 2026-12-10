#!/usr/bin/env ruby
# Store each package's funding_links from packages.ecosyste.ms in the
# funding_links table (one row per purl x url), read from the responses
# fetch.rb saved under cache/packages. GitHub account and Open Collective
# slugs are pulled out of the URLs so sponsors.rb and opencollective.rb can
# look them up. Run fetch.rb first.
#
# Usage: ruby derive/funding.rb

require "sqlite3"
require "json"
require "uri"
require_relative "../lib/database"

WORKDIR = Bernies::ROOT
DB_PATH = Bernies.database_path
CACHE   = File.join(WORKDIR, "cache", "packages")

# Composer's "github" funding type links the bare profile, not /sponsors/.
def identifiers(url)
  uri = URI.parse(url)
  host = uri.host.to_s.downcase.delete_prefix("www.")
  segments = uri.path.to_s.split("/").reject(&:empty?)
  case host
  when "github.com"
    login = segments[1] if segments.first == "sponsors"
    login ||= segments.first if segments.size == 1
    [login&.downcase, nil]
  when "opencollective.com"
    [nil, segments.first&.downcase]
  else
    [nil, nil]
  end
rescue URI::InvalidURIError
  [nil, nil]
end

db = SQLite3::Database.new(DB_PATH)
db.busy_timeout = 30_000
columns = db.execute("PRAGMA table_info(funding_links)").map { |c| c[1] }
db.execute("DROP TABLE funding_links") unless columns.empty? || columns == %w[purl url sponsors_login collective_slug]
db.execute_batch <<~SQL
  CREATE TABLE IF NOT EXISTS funding_links (
    purl             TEXT NOT NULL,
    url              TEXT NOT NULL,
    sponsors_login   TEXT,
    collective_slug  TEXT,
    PRIMARY KEY (purl, url)
  );
  CREATE INDEX IF NOT EXISTS idx_funding_sponsors   ON funding_links(sponsors_login);
  CREATE INDEX IF NOT EXISTS idx_funding_collective ON funding_links(collective_slug);
SQL

known = db.execute("SELECT purl FROM packages").flatten.to_h { |purl| [purl, true] }
db.transaction do
  db.execute("DELETE FROM funding_links")
  Dir[File.join(CACHE, "*.json")].each do |file|
    JSON.parse(File.read(file))["packages"].each do |package|
      purl = package["purl"]
      urls = package["funding_links"]
      next unless known[purl] && urls.is_a?(Array)

      urls.each do |url|
        next unless url.is_a?(String) && !url.strip.empty?

        login, slug = identifiers(url.strip)
        db.execute(
          "INSERT OR IGNORE INTO funding_links (purl, url, sponsors_login, collective_slug) VALUES (?,?,?,?)",
          [purl, url.strip, login, slug]
        )
      end
    end
  end
end

n = db.get_first_value("SELECT COUNT(*) FROM funding_links")
c = db.get_first_value("SELECT COUNT(DISTINCT purl) FROM funding_links")
puts "#{n} funding links across #{c} packages"
