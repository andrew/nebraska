#!/usr/bin/env ruby
# Store CNCF-hosted projects and their repositories from the CNCF landscape
# file in the cncf_projects table (one row per project x repository), so
# repository owners can be flagged as foundation projects. Cached under
# cache/cncf.
#
# Usage: ruby collect/cncf.rb [--refresh]

require "sqlite3"
require "yaml"
require "date"
require "fileutils"
require_relative "../lib/http"
require_relative "../lib/database"

WORKDIR  = Bernies::ROOT
DB_PATH  = Bernies.database_path
CACHE    = File.join(WORKDIR, "cache", "cncf")
SOURCE   = "https://raw.githubusercontent.com/cncf/landscape/master/landscape.yml"
MAX_SIZE = 20 * 1024 * 1024
REFRESH  = !!ARGV.delete("--refresh")

FileUtils.mkdir_p(CACHE)
file = File.join(CACHE, "landscape.yml")
if REFRESH || !File.exist?(file)
  res = conn("https://raw.githubusercontent.com").get(SOURCE) { |req| req.headers["Accept"] = "*/*" }
  raise "CNCF landscape download failed with HTTP #{res.status}" unless res.success?
  raise "CNCF landscape is over the size limit" if res.body.bytesize > MAX_SIZE

  File.write(file, res.body)
end

landscape = YAML.safe_load(File.read(file), permitted_classes: [Date, Time], aliases: true)
items = landscape.fetch("landscape").flat_map do |category|
  (category["subcategories"] || []).flat_map { |subcategory| subcategory["items"] || [] }
end

db = SQLite3::Database.new(DB_PATH)
db.busy_timeout = 30_000
db.execute_batch <<~SQL
  CREATE TABLE IF NOT EXISTS cncf_projects (
    name            TEXT NOT NULL,
    maturity        TEXT NOT NULL,
    repository_url  TEXT NOT NULL,
    host            TEXT,
    owner           TEXT,
    PRIMARY KEY (name, repository_url)
  );
  CREATE INDEX IF NOT EXISTS idx_cncf_owner ON cncf_projects(host, owner);
SQL

rows = 0
db.transaction do
  db.execute("DELETE FROM cncf_projects")
  items.each do |item|
    next unless item.is_a?(Hash) && item["project"] && item["name"]

    urls = [item["repo_url"]] + (item["additional_repos"] || []).map { |repo| repo["repo_url"] }
    urls.compact.each do |url|
      url = url.to_s.strip.downcase.chomp("/").chomp(".git")
      next unless url.start_with?("https://")

      host, owner = url.delete_prefix("https://").split("/")
      db.execute("INSERT OR IGNORE INTO cncf_projects VALUES (?,?,?,?,?)", [item["name"], item["project"].to_s, url, host, owner])
      rows += 1
    end
  end
end

projects = db.get_first_value("SELECT COUNT(DISTINCT name) FROM cncf_projects")
owners = db.get_first_value(<<~SQL)
  SELECT COUNT(*) FROM (SELECT DISTINCT c.host, c.owner FROM cncf_projects c
    JOIN repos r ON r.host=c.host AND LOWER(r.owner)=c.owner)
SQL
puts "#{projects} CNCF projects, #{rows} repositories; #{owners} of their owners are in this dataset"
