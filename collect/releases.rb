#!/usr/bin/env ruby
# Store every published version of each package from packages.ecosyste.ms
# in the releases table (one row per purl x version number), so release
# cadence, year-on-year change and releases on older lines can be queried.
# Cached under cache/releases.
#
# Usage: ruby collect/releases.rb [--refresh] [LIMIT]

require "sqlite3"
require "fileutils"
require "time"
require "erb"
require_relative "../lib/http"
require_relative "../lib/database"

WORKDIR  = Bernies::ROOT
DB_PATH  = Bernies.database_path
CACHE    = File.join(WORKDIR, "cache", "releases")
CONN     = conn("https://packages.ecosyste.ms")
REFRESH  = !!ARGV.delete("--refresh")
LIMIT    = ARGV[0]&.to_i
PER_PAGE = 1000

FileUtils.mkdir_p(CACHE)

def fetch(registry, name)
  path = "/api/v1/registries/#{registry}/packages/#{ERB::Util.url_encode(name)}/versions"
  versions = []
  page = 1
  loop do
    data = cached_get(CONN, path, { per_page: PER_PAGE, page: page }, CACHE, refresh: REFRESH)
    return nil unless data.is_a?(Array) && data.all? { |v| v.is_a?(Hash) && v["number"] }

    versions.concat(data)
    return versions if data.size < PER_PAGE

    page += 1
  end
end

db = SQLite3::Database.new(DB_PATH)
db.busy_timeout = 30_000
db.results_as_hash = true
db.execute_batch <<~SQL
  CREATE TABLE IF NOT EXISTS releases (
    purl          TEXT NOT NULL,
    number        TEXT NOT NULL,
    published_at  TEXT,
    status        TEXT,
    PRIMARY KEY (purl, number)
  ) WITHOUT ROWID;
SQL

pkgs = db.execute(<<~SQL)
  SELECT purl, registry, name FROM packages
  #{"WHERE NOT EXISTS (SELECT 1 FROM releases r WHERE r.purl=packages.purl)" unless REFRESH}
  ORDER BY registry, name
  #{"LIMIT #{LIMIT}" if LIMIT}
SQL

puts "#{pkgs.size} packages to fetch releases for"

ins = db.prepare <<~SQL
  INSERT INTO releases (purl, number, published_at, status)
  VALUES (?,?,?,?)
  ON CONFLICT(purl, number) DO UPDATE SET
    published_at=excluded.published_at, status=excluded.status
SQL

total = miss = 0
pkgs.each_with_index do |p, i|
  versions = fetch(p["registry"], p["name"])
  if versions.nil?
    miss += 1
    $stderr.puts "\n#{p['purl']}: release fetch incomplete; preserving saved releases"
    next
  end

  db.transaction do
    db.execute("DELETE FROM releases WHERE purl=?", [p["purl"]])
    versions.each do |v|
      # Stored to the second; nothing reads finer than a day.
      ins.execute(p["purl"], v["number"], v["published_at"]&.sub(/\.\d+Z\z/, "Z"), v["status"])
    end
  end
  total += versions.size
  print "\r[#{i + 1}/#{pkgs.size}] releases=#{total} miss=#{miss}"
end
ins.close
puts

n = db.get_first_value("SELECT COUNT(*) FROM releases")
c = db.get_first_value("SELECT COUNT(DISTINCT purl) FROM releases")
puts "#{n} releases across #{c} packages, no data for #{miss}"
