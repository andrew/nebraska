#!/usr/bin/env ruby
# Find the Open Collective behind each repository and funding link via
# opencollective.ecosyste.ms. Repositories are matched with the project
# lookup and recorded in repo_collectives; slugs named in funding links are
# fetched directly. Balances and donation totals land in the collectives
# table. Cached under cache/opencollective. Run derive/funding.rb first.
#
# Usage: ruby collect/opencollective.rb [--refresh] [LIMIT]

require "sqlite3"
require "fileutils"
require "time"
require "erb"
require_relative "../lib/http"
require_relative "../lib/database"

WORKDIR = Bernies::ROOT
DB_PATH = Bernies.database_path
CACHE   = File.join(WORKDIR, "cache", "opencollective")
CONN    = conn("https://opencollective.ecosyste.ms")
REFRESH = !!ARGV.delete("--refresh")
LIMIT   = ARGV[0]&.to_i

FileUtils.mkdir_p(CACHE)

db = SQLite3::Database.new(DB_PATH)
db.busy_timeout = 30_000
db.results_as_hash = true
db.execute_batch <<~SQL
  CREATE TABLE IF NOT EXISTS collectives (
    slug                      TEXT PRIMARY KEY,
    name                      TEXT,
    account_type              TEXT,
    host                      TEXT,
    currency                  TEXT,
    balance                   REAL,
    total_donations           REAL,
    total_expenses            REAL,
    transactions_count        INTEGER,
    projects_count            INTEGER,
    archived                  INTEGER,
    no_funding                INTEGER,
    collective_created_at     TEXT,
    last_project_activity_at  TEXT,
    last_synced_at            TEXT,
    fetched_at                TEXT NOT NULL
  );
  CREATE TABLE IF NOT EXISTS repo_collectives (
    repository_url  TEXT PRIMARY KEY,
    slug            TEXT,
    checked_at      TEXT NOT NULL
  );
SQL

ins = db.prepare <<~SQL
  INSERT INTO collectives
    (slug, name, account_type, host, currency, balance, total_donations, total_expenses,
     transactions_count, projects_count, archived, no_funding, collective_created_at,
     last_project_activity_at, last_synced_at, fetched_at)
  VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
  ON CONFLICT(slug) DO UPDATE SET
    name=excluded.name, account_type=excluded.account_type, host=excluded.host,
    currency=excluded.currency, balance=excluded.balance,
    total_donations=excluded.total_donations, total_expenses=excluded.total_expenses,
    transactions_count=excluded.transactions_count, projects_count=excluded.projects_count,
    archived=excluded.archived, no_funding=excluded.no_funding,
    collective_created_at=excluded.collective_created_at,
    last_project_activity_at=excluded.last_project_activity_at,
    last_synced_at=excluded.last_synced_at, fetched_at=excluded.fetched_at
SQL

now = Time.now.utc.iso8601
boolean = ->(value) { value.nil? ? nil : (value ? 1 : 0) }
save = lambda do |c|
  slug = c["slug"].to_s.downcase
  ins.execute(
    slug, c["name"], c["account_type"], c["host"], c["currency"],
    c["balance"], c["total_donations"], c["total_expenses"],
    c["transactions_count"], c["projects_count"],
    boolean.call(c["archived"]), boolean.call(c["no_funding"]),
    c["collective_created_at"], c["last_project_activity_at"], c["last_synced_at"], now
  )
  slug
end

urls = db.execute(<<~SQL).map { |r| r["repository_url"] }
  SELECT repository_url FROM repos
  #{"WHERE repository_url NOT IN (SELECT repository_url FROM repo_collectives)" unless REFRESH}
  ORDER BY (host='github.com') DESC, repository_url
  #{"LIMIT #{LIMIT}" if LIMIT}
SQL

puts "#{urls.size} repos to look up on opencollective.ecosyste.ms"

mark = db.prepare <<~SQL
  INSERT INTO repo_collectives (repository_url, slug, checked_at) VALUES (?,?,?)
  ON CONFLICT(repository_url) DO UPDATE SET slug=excluded.slug, checked_at=excluded.checked_at
SQL

hit = miss = 0
urls.each_with_index do |url, i|
  result = cached_response(CONN, "/api/v1/projects/lookup", { url: url }, CACHE, refresh: REFRESH)
  collective = result.data.is_a?(Hash) ? result.data["collective"] : nil
  if collective.is_a?(Hash) && collective["slug"]
    mark.execute(url, save.call(collective), now)
    hit += 1
  elsif result.status == 404
    mark.execute(url, nil, now)
    miss += 1
  else
    miss += 1
  end
  print "\r[#{i + 1}/#{urls.size}] hit=#{hit} miss=#{miss}"
end
mark.close
puts

slugs = db.execute(<<~SQL).map { |r| r["collective_slug"] }
  SELECT DISTINCT collective_slug FROM funding_links
  WHERE collective_slug IS NOT NULL
  #{"AND collective_slug NOT IN (SELECT slug FROM collectives)" unless REFRESH}
  ORDER BY collective_slug
  #{"LIMIT #{LIMIT}" if LIMIT}
SQL

puts "#{slugs.size} collectives from funding links to fetch"

hit = miss = 0
slugs.each_with_index do |slug, i|
  c = cached_get(CONN, "/api/v1/collectives/#{ERB::Util.url_encode(slug)}", {}, CACHE, refresh: REFRESH)
  if c.is_a?(Hash) && c["slug"]
    save.call(c)
    hit += 1
  else
    miss += 1
  end
  print "\r[#{i + 1}/#{slugs.size}] hit=#{hit} miss=#{miss}"
end
ins.close
puts

n = db.get_first_value("SELECT COUNT(*) FROM collectives")
r = db.get_first_value("SELECT COUNT(*) FROM repo_collectives WHERE slug IS NOT NULL")
puts "#{n} collectives stored, #{r} repos matched to a collective"
