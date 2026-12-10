#!/usr/bin/env ruby
# Store each repository's past-year committers from commits.ecosyste.ms in
# the repo_committers table, so the people doing the work are known even
# when nobody with maintainer rights answered an issue. Reads the responses
# commits.rb saved under cache/commits. Run commits.rb first.
#
# Usage: ruby derive/committers.rb

require "sqlite3"
require "fileutils"
require_relative "../lib/http"
require_relative "../lib/database"

WORKDIR = Bernies::ROOT
DB_PATH = Bernies.database_path
CACHE   = File.join(WORKDIR, "cache", "commits")
CONN    = conn("https://commits.ecosyste.ms")
BOT     = /\[bot\]\z|-bot\z|-robot\z|-automation\z|-ci\z|-agent\z|-claude\z|bot\z/i
HUMANS  = %w[paleolimbot].freeze

FileUtils.mkdir_p(CACHE)

db = SQLite3::Database.new(DB_PATH)
db.busy_timeout = 30_000
db.results_as_hash = true
db.execute_batch <<~SQL
  CREATE TABLE IF NOT EXISTS repo_committers (
    repository_url  TEXT NOT NULL,
    login           TEXT,
    name            TEXT,
    commits         INTEGER NOT NULL,
    bot             INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_repo_committers_repo ON repo_committers(repository_url);
SQL

urls = db.execute("SELECT repository_url FROM repos WHERE commits_synced_at IS NOT NULL ORDER BY repository_url").map { |r| r["repository_url"] }
puts "#{urls.size} repos to read committers for"

rows = 0
urls.each_with_index do |url, i|
  data = cached_get(CONN, "/api/v1/repositories/lookup", { url: url }, CACHE)
  committers = data.is_a?(Hash) ? data["past_year_committers"] : nil
  next unless committers.is_a?(Array)

  db.transaction do
    db.execute("DELETE FROM repo_committers WHERE repository_url=?", [url])
    committers.each do |committer|
      next unless committer.is_a?(Hash) && committer["count"].to_i.positive?

      login = committer["login"].to_s.strip
      label = login.empty? ? committer["name"].to_s : login
      bot = label.match?(BOT) && !HUMANS.include?(label.downcase)
      db.execute(
        "INSERT INTO repo_committers (repository_url, login, name, commits, bot) VALUES (?,?,?,?,?)",
        [url, login.empty? ? nil : login, committer["name"], committer["count"].to_i, bot ? 1 : 0]
      )
      rows += 1
    end
  end
  print "\r[#{i + 1}/#{urls.size}] committers=#{rows}"
end
puts

n = db.get_first_value("SELECT COUNT(DISTINCT repository_url) FROM repo_committers WHERE bot=0 AND login IS NOT NULL")
puts "#{rows} committer rows; #{n} repos have at least one identified human committer"
