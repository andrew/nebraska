#!/usr/bin/env ruby
# Match organization owners to ROR (Research Organization Registry) records
# by website domain, the way science.ecosyste.ms does. Downloads the current
# ROR release from Zenodo into cache/ror, reads active organizations and
# their domains from it, then walks each owner's website domain up its
# parent suffixes until one matches. ROR records that link directly to a
# forge account also match. Only the matched organizations and their top
# parents are stored. Run owners.rb first.
#
# Usage: ruby collect/ror.rb [--refresh]

require "sqlite3"
require "csv"
require "json"
require "uri"
require "open3"
require "fileutils"
require "digest/md5"
require "public_suffix"
require_relative "../lib/http"
require_relative "../lib/database"

WORKDIR     = Bernies::ROOT
DB_PATH     = Bernies.database_path
CACHE       = File.join(WORKDIR, "cache", "ror")
RECORD_URL  = "https://zenodo.org/api/records/6347574"
MAX_ARCHIVE = 500 * 1024 * 1024
MIN_DOMAINS = 10_000
FORGES      = %w[github.com gitlab.com codeberg.org bitbucket.org].freeze
REFRESH     = !!ARGV.delete("--refresh")

# A page on one of these hosts says nothing about who runs the account.
SHARED_HOSTS = %w[
  linkedin.com twitter.com x.com facebook.com instagram.com youtube.com
  medium.com reddit.com discord.com discord.gg slack.com gitter.im t.me
].freeze
SHARED_SUBDOMAINS = %w[groups.google.com sites.google.com docs.google.com].freeze
SHARED_PATHS = {
  "code.google.com"    => "/p",
  "scholar.google.com" => "/citations",
  "chrome.google.com"  => "/webstore/detail",
  "play.google.com"    => "/store/apps/details"
}.freeze

def shared_page?(uri)
  host = normalize_domain(uri.host)
  path = uri.path.to_s
  return true if SHARED_SUBDOMAINS.include?(host)
  return false if ["", "/"].include?(path)
  return true if SHARED_HOSTS.any? { |shared| host == shared || host.end_with?(".#{shared}") }

  prefix = SHARED_PATHS[host]
  !prefix.nil? && (path == prefix || path.start_with?("#{prefix}/"))
end

def normalize_domain(domain)
  value = domain.to_s.strip.downcase.sub(/\Awww\./, "").sub(/\.\z/, "")
  value unless value.empty? || value.include?("/") || value.include?("@")
end

def parse_website(value)
  text = value.to_s.strip
  return nil if text.empty?

  URI.parse(text.match?(%r{\Ahttps?://}i) ? text : "https://#{text}")
rescue URI::InvalidURIError
  nil
end

def split_values(value)
  value.to_s.split(";").map(&:strip).reject(&:empty?)
end

def release
  res = conn("https://zenodo.org").get(RECORD_URL)
  raise "Zenodo metadata request failed with HTTP #{res.status}" unless res.success?

  metadata = JSON.parse(res.body)
  file = metadata.fetch("files").find { |f| f.fetch("key").end_with?(".zip") }
  raise "ROR release does not contain a ZIP file" unless file

  name = File.basename(file.fetch("key"))
  raise "unexpected ROR archive name #{name.inspect}" unless name.match?(/\A[\w.-]+\.zip\z/)
  raise "ROR archive is #{file['size']} bytes, over the limit" if file["size"].to_i > MAX_ARCHIVE

  algorithm, expected = file.fetch("checksum").split(":", 2)
  raise "unsupported ROR checksum algorithm #{algorithm}" unless algorithm == "md5"

  dir = File.join(CACHE, metadata.fetch("id").to_s[/\A\d+\z/] || raise("unexpected Zenodo record id"))
  path = File.join(dir, name)
  unless !REFRESH && File.exist?(path) && Digest::MD5.file(path).hexdigest == expected
    FileUtils.mkdir_p(dir)
    download = conn("https://zenodo.org").get(file.dig("links", "self")) { |req| req.headers["Accept"] = "*/*" }
    raise "ROR download failed with HTTP #{download.status}" unless download.success?
    raise "ROR archive is over the size limit" if download.body.bytesize > MAX_ARCHIVE

    File.binwrite(path, download.body)
    actual = Digest::MD5.file(path).hexdigest
    unless actual == expected
      File.delete(path)
      raise "ROR checksum mismatch: expected #{expected}, got #{actual}"
    end
  end
  { path: path, version: metadata.dig("metadata", "version"), published_at: metadata.dig("metadata", "publication_date") }
end

def each_row(archive)
  listing, error, status = Open3.capture3("bsdtar", "-tf", archive)
  raise "could not inspect ROR archive: #{error.strip}" unless status.success?

  name = listing.lines.map(&:strip).find { |entry| entry.end_with?(".csv") }
  raise "ROR archive does not contain a CSV file" unless name

  Open3.popen3("bsdtar", "-xOf", archive, name) do |stdin, stdout, stderr, thread|
    stdin.close
    errors = Thread.new { stderr.read }
    CSV.new(stdout, headers: true).each { |row| yield row }
    raise "could not extract ROR CSV: #{errors.value.strip}" unless thread.value.success?
  end
end

db = SQLite3::Database.new(DB_PATH)
db.busy_timeout = 30_000
db.results_as_hash = true
db.execute_batch <<~SQL
  DROP TABLE IF EXISTS ror_organizations;
  CREATE TABLE ror_organizations (
    ror_id        TEXT PRIMARY KEY,
    name          TEXT,
    types         TEXT,
    country_code  TEXT,
    website       TEXT,
    wikidata_id   TEXT,
    parent_ror_id TEXT,
    ror_version   TEXT
  );
  CREATE TABLE IF NOT EXISTS owner_ror (
    host            TEXT NOT NULL,
    login           TEXT NOT NULL,
    ror_id          TEXT NOT NULL,
    root_ror_id     TEXT NOT NULL,
    match_method    TEXT NOT NULL,
    input_domain    TEXT,
    matched_domain  TEXT,
    PRIMARY KEY (host, login, ror_id)
  );
SQL

source = release
puts "reading ROR #{source[:version]} (#{source[:published_at]})"
organizations = {}
domains = {}
forges = {}
parents = {}
each_row(source[:path]) do |row|
  next unless row["status"] == "active"

  id = row.fetch("id")
  websites = split_values(row["links.type.website"])
  parent = split_values(row["relationships"]).find { |r| r.start_with?("parent:") }.to_s[%r{https://ror\.org/\w+}]
  parents[id] = parent if parent
  organizations[id] = [
    id, row["names.types.ror_display"], split_values(row["types"]).join(","),
    split_values(row["locations.geonames_details.country_code"]).uniq.join(","),
    websites.first, row["external_ids.type.wikidata.preferred"] || split_values(row["external_ids.type.wikidata.all"]).first,
    parent, source[:version]
  ]

  curated = split_values(row["domains"])
  from_website = curated.empty?
  candidates = curated
  if from_website
    # A website only stands in for a domain when it points at the host root.
    candidates = websites.filter_map do |website|
      uri = parse_website(website)
      uri.host if uri&.host && ["", "/"].include?(uri.path.to_s)
    end
  end
  candidates.each do |candidate|
    domain = normalize_domain(candidate)
    next unless domain && PublicSuffix.valid?(domain) && !FORGES.include?(domain)

    domains[[domain, id]] = from_website ? "ror_website" : "ror_domain"
  end

  websites.each do |website|
    uri = parse_website(website)
    host = normalize_domain(uri&.host)
    next unless FORGES.include?(host)

    segments = uri.path.to_s.split("/").reject(&:empty?)
    segments.shift if host == "gitlab.com" && segments.first == "groups"
    forges[[host, segments.first.downcase, id]] = true if segments.size == 1
  end
end
raise "ROR release contained only #{domains.size} valid domains" if domains.size < MIN_DOMAINS

puts "#{organizations.size} organizations, #{domains.size} domains, #{forges.size} forge accounts"

lookup = Hash.new { |hash, key| hash[key] = [] }
domains.sort.each { |(domain, id), method| lookup[domain] << [id, method] }
forge_lookup = Hash.new { |hash, key| hash[key] = [] }
forges.keys.sort.each { |host, login, id| forge_lookup[[host, login]] << id }

root = lambda do |ror_id|
  seen = {}
  while parents[ror_id] && !seen[ror_id]
    seen[ror_id] = true
    ror_id = parents[ror_id]
  end
  ror_id
end

owners = db.execute("SELECT host, login, website FROM owners WHERE kind='organization'")
matched = 0
used = {}
db.transaction do
  db.execute("DELETE FROM owner_ror")
  owners.each do |owner|
    found = {}
    website = parse_website(owner["website"])
    input = normalize_domain(website&.host)
    if input && !shared_page?(website)
      labels = input.split(".")
      labels.each_index do |index|
        domain = labels[index..].join(".")
        next unless lookup.key?(domain)

        lookup[domain].each { |ror_id, method| found[ror_id] = [method, input, domain] }
        break
      end
    end
    forge_lookup[[owner["host"].to_s.downcase, owner["login"].to_s.downcase]].each do |ror_id|
      found[ror_id] = ["ror_forge_url", input, found.dig(ror_id, 2)]
    end
    matched += 1 unless found.empty?
    found.each do |ror_id, (method, input_domain, matched_domain)|
      top = root.call(ror_id)
      used[ror_id] = used[top] = true
      db.execute(
        "INSERT INTO owner_ror (host, login, ror_id, root_ror_id, match_method, input_domain, matched_domain) VALUES (?,?,?,?,?,?,?)",
        [owner["host"], owner["login"], ror_id, top, method, input_domain, matched_domain]
      )
    end
  end
  used.each_key do |ror_id|
    db.execute("INSERT INTO ror_organizations VALUES (?,?,?,?,?,?,?,?)", organizations.fetch(ror_id)) if organizations[ror_id]
  end
end

puts "#{matched} of #{owners.size} organization owners matched to a ROR record"
