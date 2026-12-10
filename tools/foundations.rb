#!/usr/bin/env ruby
# Load the FOSS Foundations Directory (fossfoundation.info) into the
# foundations table: one row per foundation with its name, website and
# notable projects. classify_owners.rb gives this list to the model.
# Cached under cache/foundations.
#
# Usage: ruby tools/foundations.rb [--refresh]

require "sqlite3"
require "yaml"
require "json"
require "date"
require "fileutils"
require_relative "../lib/http"
require_relative "../lib/database"

WORKDIR  = Bernies::ROOT
DB_PATH  = Bernies.database_path
CACHE    = File.join(WORKDIR, "cache", "foundations")
BASE     = "/Punderthings/fossfoundation/main/_foundations"
CONN     = conn("https://raw.githubusercontent.com")
MAX_SIZE = 1024 * 1024
REFRESH  = !!ARGV.delete("--refresh")

FileUtils.mkdir_p(CACHE)

def fetch(name)
  file = File.join(CACHE, name)
  return File.read(file) if !REFRESH && File.exist?(file)

  res = CONN.get("#{BASE}/#{name}") { |req| req.headers["Accept"] = "*/*" }
  return nil unless res.success? && res.body.bytesize <= MAX_SIZE

  File.write(file, res.body)
  sleep 0.1
  res.body
end

index = fetch("list.json") or abort "could not fetch the foundations list"
identifiers = JSON.parse(index).keys.select { |id| id.match?(/\A[a-z0-9_-]+\z/) }

db = SQLite3::Database.new(DB_PATH)
db.busy_timeout = 30_000
db.execute_batch <<~SQL
  CREATE TABLE IF NOT EXISTS foundations (
    identifier        TEXT PRIMARY KEY,
    name              TEXT NOT NULL,
    legal_name        TEXT,
    website           TEXT,
    projects_notable  TEXT,
    nonprofit_status  TEXT,
    wikidata_id       TEXT
  );
SQL

rows = identifiers.filter_map do |identifier|
  text = fetch("#{identifier}.md") or next
  front = text[/\A---\r?\n(.*?)\r?\n---/m, 1] or next
  data = YAML.safe_load(front, permitted_classes: [Date, Time]) rescue next
  next unless data.is_a?(Hash) && data["commonName"].to_s.strip != ""

  [
    identifier, data["commonName"].to_s.strip, data["legalName"]&.to_s, data["website"]&.to_s,
    data["projectsNotable"]&.to_s&.gsub(/\s+/, " ")&.strip, data["nonprofitStatus"]&.to_s, data["wikidataId"]&.to_s
  ]
end
abort "only #{rows.size} foundations parsed; keeping the saved table" if rows.size < 50

db.transaction do
  db.execute("DELETE FROM foundations")
  rows.each { |row| db.execute("INSERT INTO foundations VALUES (?,?,?,?,?,?,?)", row) }
end

puts "#{rows.size} foundations loaded"
