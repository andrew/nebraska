#!/usr/bin/env ruby
# Look up GitHub Sponsors data from sponsors.ecosyste.ms for every GitHub
# repository owner and every account named in a funding link, and store it
# in the sponsors_accounts table. Accounts the service has no record of get
# no row. Cached under cache/sponsors. Run derive/funding.rb first.
#
# Usage: ruby collect/sponsors.rb [--refresh] [LIMIT]

require "sqlite3"
require "fileutils"
require "time"
require "erb"
require_relative "../lib/http"
require_relative "../lib/database"

WORKDIR = Bernies::ROOT
DB_PATH = Bernies.database_path
CACHE   = File.join(WORKDIR, "cache", "sponsors")
CONN    = conn("https://sponsors.ecosyste.ms")
REFRESH = !!ARGV.delete("--refresh")
LIMIT   = ARGV[0]&.to_i

FileUtils.mkdir_p(CACHE)

db = SQLite3::Database.new(DB_PATH)
db.busy_timeout = 30_000
db.results_as_hash = true
db.execute_batch <<~SQL
  CREATE TABLE IF NOT EXISTS sponsors_accounts (
    login                       TEXT PRIMARY KEY,
    kind                        TEXT,
    has_sponsors_listing        INTEGER,
    sponsors_count              INTEGER,
    active_sponsors_count       INTEGER,
    sponsorships_count          INTEGER,
    active_sponsorships_count   INTEGER,
    minimum_sponsorship_amount  INTEGER,
    last_synced_at              TEXT,
    fetched_at                  TEXT NOT NULL
  );
SQL

logins = db.execute(<<~SQL).map { |r| r["login"] }
  SELECT login FROM (
    SELECT LOWER(owner) AS login FROM repos WHERE host='github.com' AND owner IS NOT NULL
    UNION
    SELECT sponsors_login FROM funding_links WHERE sponsors_login IS NOT NULL
  )
  #{"WHERE login NOT IN (SELECT login FROM sponsors_accounts)" unless REFRESH}
  ORDER BY login
  #{"LIMIT #{LIMIT}" if LIMIT}
SQL

puts "#{logins.size} accounts to look up on sponsors.ecosyste.ms"

ins = db.prepare <<~SQL
  INSERT INTO sponsors_accounts
    (login, kind, has_sponsors_listing, sponsors_count, active_sponsors_count,
     sponsorships_count, active_sponsorships_count, minimum_sponsorship_amount,
     last_synced_at, fetched_at)
  VALUES (?,?,?,?,?,?,?,?,?,?)
  ON CONFLICT(login) DO UPDATE SET
    kind=excluded.kind, has_sponsors_listing=excluded.has_sponsors_listing,
    sponsors_count=excluded.sponsors_count, active_sponsors_count=excluded.active_sponsors_count,
    sponsorships_count=excluded.sponsorships_count,
    active_sponsorships_count=excluded.active_sponsorships_count,
    minimum_sponsorship_amount=excluded.minimum_sponsorship_amount,
    last_synced_at=excluded.last_synced_at, fetched_at=excluded.fetched_at
SQL

now = Time.now.utc.iso8601
hit = miss = 0
logins.each_with_index do |login, i|
  a = cached_get(CONN, "/api/v1/accounts/#{ERB::Util.url_encode(login)}", {}, CACHE, refresh: REFRESH)
  if a.is_a?(Hash) && a["login"]
    ins.execute(
      login, (a["data"] || {})["kind"], a["has_sponsors_listing"] ? 1 : 0,
      a["sponsors_count"], a["active_sponsors_count"],
      a["sponsorships_count"], a["active_sponsorships_count"],
      a["minimum_sponsorship_amount"], a["last_synced_at"], now
    )
    hit += 1
  else
    miss += 1
  end
  print "\r[#{i + 1}/#{logins.size}] hit=#{hit} miss=#{miss}"
end
ins.close
puts

n = db.get_first_value("SELECT COUNT(*) FROM sponsors_accounts WHERE has_sponsors_listing=1")
puts "#{hit} accounts stored, no record for #{miss}; #{n} accounts with a sponsors listing"
