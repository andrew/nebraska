#!/usr/bin/env ruby
# Look up organization owners on Wikidata by GitHub username (P2037) and
# store what each matching item is (P31), its parent organization (P749),
# owner (P127), developer (P178) and maintainer (P126) in owner_wikidata.
# Cached under cache/wikidata. Only tools/classify_owners.rb reads the
# result. Run collect/owners.rb first.
#
# Usage: ruby tools/wikidata.rb [--refresh]

require "sqlite3"
require "json"
require "digest"
require "fileutils"
require "time"
require_relative "../lib/http"
require_relative "../lib/database"

WORKDIR  = Bernies::ROOT
DB_PATH  = Bernies.database_path
CACHE    = File.join(WORKDIR, "cache", "wikidata")
CONN     = conn("https://query.wikidata.org")
REFRESH  = !!ARGV.delete("--refresh")
BATCH    = 150
PROPERTIES = {
  "P31"  => "types",
  "P749" => "parents",
  "P127" => "owned_by",
  "P178" => "developers",
  "P126" => "maintained_by"
}.freeze

FileUtils.mkdir_p(CACHE)

def query(logins)
  values = logins.map { |login| %("#{login}") }.join(" ")
  properties = PROPERTIES.keys.map { |p| "wdt:#{p}" }.join(" ")
  sparql = <<~SPARQL
    SELECT ?login ?item ?itemLabel ?property ?valueLabel WHERE {
      VALUES ?login { #{values} }
      ?item wdt:P2037 ?login .
      OPTIONAL { VALUES ?property { #{properties} } ?item ?property ?value }
      SERVICE wikibase:label { bd:serviceParam wikibase:language "en" }
    }
  SPARQL
  file = File.join(CACHE, "#{Digest::SHA256.hexdigest(sparql)[0, 32]}.json")
  return JSON.parse(File.read(file)) if !REFRESH && File.exist?(file)

  res = CONN.post("/sparql", URI.encode_www_form(query: sparql),
    { "Accept" => "application/sparql-results+json", "Content-Type" => "application/x-www-form-urlencoded" })
  raise "Wikidata query failed with HTTP #{res.status}" unless res.success?

  bindings = JSON.parse(res.body).fetch("results").fetch("bindings")
  File.write(file, JSON.generate(bindings))
  sleep 1
  bindings
end

db = SQLite3::Database.new(DB_PATH)
db.busy_timeout = 30_000
db.results_as_hash = true
db.execute_batch <<~SQL
  CREATE TABLE IF NOT EXISTS owner_wikidata (
    host           TEXT NOT NULL,
    login          TEXT NOT NULL,
    wikidata_id    TEXT NOT NULL,
    label          TEXT,
    types          TEXT,
    parents        TEXT,
    owned_by       TEXT,
    developers     TEXT,
    maintained_by  TEXT,
    fetched_at     TEXT NOT NULL,
    PRIMARY KEY (host, login, wikidata_id)
  );
SQL

owners = db.execute("SELECT login, html_url FROM owners WHERE host='github.com' AND kind='organization' ORDER BY login")

# Wikidata stores usernames as written, so ask for the display case and lowercase.
spellings = {}
owners.each do |owner|
  [owner["login"], owner["html_url"].to_s.split("/").last, owner["login"].downcase].compact.uniq.each do |spelling|
    spellings[spelling] = owner["login"] if spelling.match?(/\A[A-Za-z0-9-]+\z/)
  end
end

puts "#{owners.size} organization owners to look up on Wikidata"

items = {}
spellings.keys.each_slice(BATCH).with_index do |slice, i|
  query(slice).each do |binding|
    login = spellings[binding.dig("login", "value")]
    id = binding.dig("item", "value").to_s.split("/").last
    next unless login && id

    item = (items[[login, id]] ||= { "label" => binding.dig("itemLabel", "value") })
    column = PROPERTIES[binding.dig("property", "value").to_s.split("/").last]
    value = binding.dig("valueLabel", "value")
    (item[column] ||= []) << value if column && value && !item[column]&.include?(value)
  end
  print "\r[#{[(i + 1) * BATCH, spellings.size].min}/#{spellings.size}] items=#{items.size}"
end
puts

now = Time.now.utc.iso8601
db.transaction do
  db.execute("DELETE FROM owner_wikidata WHERE host='github.com'")
  items.each do |(login, id), item|
    db.execute(
      "INSERT INTO owner_wikidata (host, login, wikidata_id, label, types, parents, owned_by, developers, maintained_by, fetched_at) " \
      "VALUES ('github.com',?,?,?,?,?,?,?,?,?)",
      [login, id, item["label"], *PROPERTIES.values.map { |column| item[column]&.join(", ") }, now]
    )
  end
end

n = db.get_first_value("SELECT COUNT(DISTINCT login) FROM owner_wikidata")
puts "#{n} of #{owners.size} organization owners have a Wikidata item"
