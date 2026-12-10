#!/usr/bin/env ruby
# Regenerate data/owner_classifications.csv: ask a local Ollama model who
# stands behind each organization owner. The pipeline reads that file and
# does not need this script; run it only to label new owners or to redo
# the labels. The model sees the owner's profile, its most used packages
# and any Wikidata match, with the foundations table as reference; the ROR
# and CNCF matches are left out so they can be used to check its answers.
# Run collect/owners.rb, tools/wikidata.rb and tools/foundations.rb first.
# Owners already in the file are skipped unless --refresh is given; rows
# with model "manual" are hand-kept and always skipped.
#
# Usage: ruby tools/classify_owners.rb [--refresh] [LIMIT]
#   NEBRASKA_MODEL  model name (default qwen3.8:27b)
#   OLLAMA_HOST      server URL (default http://localhost:11434)

require "sqlite3"
require "json"
require "csv"
require "net/http"
require "uri"
require "time"
require_relative "../lib/database"

$stdout.sync = true

DB_PATH = Bernies.database_path
LABELS  = File.join(Bernies::ROOT, "data", "owner_classifications.csv")
COLUMNS = %w[host login classification steward model].freeze
MODEL  = ENV.fetch("NEBRASKA_MODEL", "qwen3.8:27b")
SERVER  = URI.join(ENV.fetch("OLLAMA_HOST", "http://localhost:11434"), "/api/chat")
REFRESH = !!ARGV.delete("--refresh")
LIMIT   = ARGV[0]&.to_i

CATEGORIES = %w[corp small_company foundation institution community unknown].freeze
SCHEMA = {
  type: "object",
  required: %w[classification steward reason],
  properties: {
    classification: { type: "string", enum: CATEGORIES },
    steward: { type: "string" },
    reason: { type: "string" }
  }
}.freeze
SYSTEM = <<~TEXT
  You classify who stands behind a GitHub organization that publishes widely used open source packages.
  corp: run by an established for-profit company, including a company's open source arm or a single-vendor project.
  small_company: a small company formed around the project by its own maintainers, such as a one-person LLC or a small vendor whose main product is the project.
  foundation: this organization or its main project is hosted, owned or directly funded by a software foundation (Apache, Linux Foundation, CNCF, Eclipse, OpenJS, Python Software Foundation, NumFOCUS and similar).
  institution: a university, government body or research lab.
  community: an independent project or a personal umbrella organization run by volunteers or one maintainer, with no company or foundation behind it.
  unknown: the evidence and your knowledge are not enough to tell.
  steward is the name of the company, foundation or institution, or empty for community and unknown.
  reason is one short sentence. Use only what you know; answer unknown instead of guessing.
TEXT
FOUNDATIONS_NOTE = <<~TEXT
  Known open source foundations and some of their projects, for reference. Answer foundation only when one of them hosts, owns or directly funds this specific organization or its main project. Being written in a language, or published to a registry, that a foundation supports is not enough: an independent Rust, Haskell, Perl, Python or JavaScript library is community.
TEXT

def ask(evidence, instructions)
  body = JSON.generate(
    model: MODEL, stream: false, think: false, format: SCHEMA,
    options: { temperature: 0, num_predict: 300 },
    messages: [{ role: "system", content: instructions }, { role: "user", content: JSON.pretty_generate(evidence) }]
  )
  res = Net::HTTP.start(SERVER.host, SERVER.port, use_ssl: SERVER.scheme == "https", read_timeout: 120) do |http|
    http.post(SERVER.path, body, "Content-Type" => "application/json")
  end
  return nil unless res.is_a?(Net::HTTPSuccess)

  answer = JSON.parse(JSON.parse(res.body).dig("message", "content").to_s)
  answer if answer.is_a?(Hash) && CATEGORIES.include?(answer["classification"])
rescue JSON::ParserError, Net::ReadTimeout, Net::OpenTimeout, SystemCallError => e
  warn "\n  #{evidence[:login]}: #{e.class}: #{e.message}"
  nil
end

db = SQLite3::Database.new(DB_PATH)
db.busy_timeout = 30_000
db.results_as_hash = true

labels = {}
if File.exist?(LABELS)
  CSV.foreach(LABELS, headers: true) { |line| labels[[line["host"], line["login"]]] = line.to_h }
end

def write_labels(labels)
  CSV.open(LABELS, "w") do |csv|
    csv << COLUMNS
    labels.values.sort_by { |label| [label["host"], label["login"].downcase] }.each { |label| csv << label.values_at(*COLUMNS) }
  end
end

owners = db.execute(<<~SQL)
  SELECT o.host, o.login, o.name, o.description, o.website, o.location, COUNT(*) AS repos
  FROM owners o JOIN repos r ON r.host=o.host AND r.owner=o.login
  WHERE o.kind='organization'
  GROUP BY o.host, o.login
  ORDER BY repos DESC, o.login
SQL
owners = owners.reject do |owner|
  label = labels[[owner["host"], owner["login"]]]
  label && (!REFRESH || label["model"] == "manual")
end
owners = owners.first(LIMIT) if LIMIT

foundations = db.execute("SELECT name, projects_notable FROM foundations ORDER BY name").map do |foundation|
  projects = foundation["projects_notable"].to_s[0, 120]
  projects.empty? ? foundation["name"] : "#{foundation['name']} (projects: #{projects})"
end
abort "foundations table is empty; run foundations.rb first" if foundations.empty?
instructions = SYSTEM + "\n" + FOUNDATIONS_NOTE + foundations.join("\n")

puts "#{owners.size} organization owners to classify with #{MODEL}, #{foundations.size} foundations for reference"

done = failed = 0
owners.each_with_index do |owner, i|
  packages = db.execute(<<~SQL, [owner["host"], owner["login"]])
    SELECT p.ecosystem, p.name FROM packages p JOIN repos r USING (repository_url)
    WHERE r.host=? AND r.owner=? ORDER BY p.dependent_repos DESC LIMIT 6
  SQL
  wikidata = db.get_first_row(<<~SQL, [owner["host"], owner["login"]])
    SELECT label, types, parents, owned_by, developers FROM owner_wikidata
    WHERE host=? AND login=? ORDER BY wikidata_id LIMIT 1
  SQL
  evidence = {
    login: owner["login"], host: owner["host"], name: owner["name"],
    description: owner["description"], website: owner["website"], location: owner["location"],
    top_packages: packages.map { |p| "#{p['ecosystem']}:#{p['name']}" },
    wikidata: wikidata&.compact
  }.compact

  answer = ask(evidence, instructions)
  if answer
    labels[[owner["host"], owner["login"]]] = {
      "host" => owner["host"], "login" => owner["login"], "classification" => answer["classification"],
      "steward" => answer["steward"].to_s.strip, "model" => MODEL
    }
    done += 1
    write_labels(labels) if (done % 25).zero?
  else
    failed += 1
  end
  print "\r[#{i + 1}/#{owners.size}] classified=#{done} failed=#{failed}"
end
write_labels(labels)
puts

labels.values.map { |label| label["classification"] }.tally.sort_by { |_, count| -count }.each do |classification, count|
  puts "#{classification.ljust(14)} #{count}"
end
puts "written to #{LABELS}; run derive/owner_classifications.rb to load it"
