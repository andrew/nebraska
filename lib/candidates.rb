# Shared by the candidate lists: the per-repository query over
# package_signals, the roll-up of a group of repositories into one row,
# ranking and CSV writing.

require "sqlite3"
require "csv"
require_relative "database"

module Candidates
  SIGNALS     = %w[responder backporter multi_line steady growing revived solo sustained low_visibility].freeze
  TOTALS      = %w[advisories_2026 unpatched_2026 backported_2026 high_severity_2026 releases_2025 releases_2026].freeze
  MIN_SIGNALS = 2
  OUTPUT      = File.join(Bernies::ROOT, "output")

  SIGNAL_COLUMNS = %w[signals_met signals_possible check] + SIGNALS
  COVERAGE = %w[repos packages ecosystems] + TOTALS
  KEY_REPO = %w[
    key_repo key_repo_packages key_repo_signal_count key_repo_maintainers key_repo_lead_committer
    key_repo_dependent_repos key_repo_stars key_repo_human_commits_past_year key_repo_prs_merged_past_year
    key_repo_release_months_24 key_repo_older_lines_2026 other_repos
  ].freeze

  LABELS = {
    "ecosystem" => "Package ecosystem",
    "signals_met" => "Signals met",
    "signals_possible" => "Signals possible in this ecosystem",
    "check" => "Needs checking",
    "responder" => "Signal: every 2026 security advisory has a fix",
    "backporter" => "Signal: backported a 2026 security fix to older versions",
    "multi_line" => "Signal: released on an older version line in 2026",
    "steady" => "Signal: released in 8+ of the last 24 months",
    "growing" => "Signal: more releases in 2026 than 2025",
    "revived" => "Signal: first release after 2+ years without one",
    "solo" => "Signal: only 1 or 2 active maintainers",
    "sustained" => "Signal: 100+ commits by people in the past year",
    "low_visibility" => "Signal: widely depended on but few stars",
    "repos" => "Critical repositories covered",
    "packages" => "Critical packages published",
    "ecosystems" => "All ecosystems published to",
    "advisories_2026" => "Security advisories published in 2026",
    "unpatched_2026" => "2026 advisories with no fix",
    "backported_2026" => "2026 advisories fixed on several version lines",
    "high_severity_2026" => "High or critical advisories in 2026",
    "releases_2025" => "Releases in 2025",
    "releases_2026" => "Releases in 2026",
    "key_repo" => "Main repository",
    "key_repo_packages" => "Main repository: packages",
    "key_repo_signal_count" => "Main repository: signals met",
    "key_repo_maintainers" => "Main repository: active maintainers",
    "key_repo_lead_committer" => "Main repository: lead committer and share of commits",
    "key_repo_dependent_repos" => "Main repository: repositories depending on its packages",
    "key_repo_stars" => "Main repository: stars",
    "key_repo_human_commits_past_year" => "Main repository: commits by people, past year",
    "key_repo_prs_merged_past_year" => "Main repository: pull requests merged, past year",
    "key_repo_release_months_24" => "Main repository: months with a release, last 24",
    "key_repo_older_lines_2026" => "Main repository: older version lines released in 2026",
    "other_repos" => "Other critical repositories",
    "funding_links" => "Has any funding link",
    "github_sponsors" => "On GitHub Sponsors",
    "github_active_sponsors" => "Current GitHub sponsors",
    "collective_url" => "Open Collective page",
    "collective_donations" => "Open Collective total received"
  }.freeze

  def self.database
    db = SQLite3::Database.new(Bernies.database_path)
    db.busy_timeout = 30_000
    db.results_as_hash = true
    db
  end

  # One row per repository, aggregated over its packages.
  def self.repos(db, where:, having: "1", binds: [])
    db.execute(<<~SQL, binds)
      SELECT repository_url, GROUP_CONCAT(DISTINCT ecosystem) AS ecosystems,
        host, owner, owner_kind, owner_class, owner_steward, bucket, ror_name, cncf_project,
        MAX(corp_or_foundation) AS corp_or_foundation, MAX(tidelift) AS tidelift,
        MAX(funding_links) AS funding_links, MAX(sponsorable) AS sponsorable,
        MAX(active_sponsors) AS active_sponsors, MIN(collective) AS collective,
        MAX(collective_link) AS collective_link, MAX(collective_donations) AS collective_donations,
        COUNT(*) AS package_count, GROUP_CONCAT(name, ' ') AS packages,
        MAX(signal_count) AS signal_count, MIN(signals_possible) AS signals_possible,
        #{SIGNALS.map { |signal| "MAX(#{signal}) AS #{signal}" }.join(", ")},
        #{TOTALS.map { |total| "COALESCE(MAX(t.#{total}), 0) AS #{total}" }.join(", ")},
        MAX(older_lines_2026) AS older_lines_2026, MAX(release_months_24) AS release_months_24,
        MAX(active_maintainers) AS active_maintainers, MAX(maintainers_source) AS maintainers_source,
        MAX(lead_committer) AS lead_committer, MAX(lead_committer_share) AS lead_committer_share,
        MAX(human_commits_past_year) AS human_commits_past_year, MAX(past_year_prs_merged) AS prs_merged_past_year,
        MAX(dependent_repos) AS dependent_repos, MAX(stars) AS stars
      FROM package_signals
      LEFT JOIN repo_totals t USING (repository_url)
      WHERE (#{where}) AND repository_url IS NOT NULL AND owner IS NOT NULL
      GROUP BY repository_url
      HAVING #{having}
    SQL
  end

  # Fields every list shares for a group of repositories; the second
  # value is the key repository.
  def self.summary(group)
    key = group.max_by { |repo| [repo["signal_count"], repo["dependent_repos"].to_i] }
    names = key["packages"].to_s.split(" ")
    lead = key["lead_committer"] && "#{key['lead_committer']} (#{(key['lead_committer_share'].to_f * 100).round}%)"
    row = {
      "ecosystem" => key["ecosystems"].split(",").first,
      "signals_possible" => key["signals_possible"],
      "repos" => group.size,
      "packages" => group.sum { |repo| repo["package_count"] },
      "ecosystems" => group.flat_map { |repo| repo["ecosystems"].split(",") }.uniq.join(" "),
      "key_repo" => key["repository_url"],
      "key_repo_packages" => names.first(5).join(" ") + (names.size > 5 ? " ..." : ""),
      "key_repo_signal_count" => key["signal_count"],
      "key_repo_maintainers" => key["active_maintainers"],
      "key_repo_lead_committer" => lead,
      "key_repo_dependent_repos" => key["dependent_repos"],
      "key_repo_stars" => key["stars"],
      "key_repo_human_commits_past_year" => key["human_commits_past_year"],
      "key_repo_prs_merged_past_year" => key["prs_merged_past_year"],
      "key_repo_release_months_24" => key["release_months_24"],
      "key_repo_older_lines_2026" => key["older_lines_2026"],
      "other_repos" => (group - [key]).sort_by { |repo| -repo["signal_count"] }.map { |repo| repo["repository_url"] }.join(" "),
      "funding_links" => group.any? { |repo| repo["funding_links"].to_i.positive? } ? "yes" : "no",
      "github_sponsors" => group.any? { |repo| repo["sponsorable"] == 1 } ? "yes" : "no",
      "github_active_sponsors" => group.filter_map { |repo| repo["active_sponsors"] }.max,
      "collective_url" => group.filter_map { |repo| repo["collective"] }.uniq.map { |slug| "https://opencollective.com/#{slug}" }.join(" "),
      "collective_donations" => group.filter_map { |repo| repo["collective_donations"] }.max&.round
    }
    SIGNALS.each { |signal| row[signal] = group.map { |repo| repo[signal] }.max }
    row["signals_met"] = SIGNALS.sum { |signal| row[signal] }
    TOTALS.each { |total| row[total] = group.sum { |repo| repo[total] } }
    [row, key]
  end

  # Check notes that apply whichever way the rows are grouped.
  def self.owner_checks(group, flag_companies: false, flag_inactive: false)
    checks = []
    if flag_inactive
      quiet = group.reject { |repo| repo["bucket"] == "active" }
      if quiet.any?
        which = quiet.size == group.size ? (group.size == 1 ? "repository is" : "all #{group.size} repositories are") : "#{quiet.size} of #{group.size} repositories are"
        buckets = quiet.map { |repo| repo["bucket"] || "unknown" }.tally.map { |bucket, count| "#{count} #{bucket}" }.join(", ")
        checks << "#{which} not classed active (#{buckets})"
      end
    end
    if flag_companies && group.any? { |repo| repo["corp_or_foundation"] == 1 }
      backers = group.filter_map do |repo|
        repo["ror_name"] || (repo["cncf_project"] && "CNCF") || (repo["owner_steward"] unless repo["owner_steward"].to_s.empty?)
      end.uniq
      checks << "owner looks like a company, foundation or institution#{" (#{backers.join(', ')})" if backers.any?}"
    end
    companies = group.select { |repo| repo["owner_class"] == "small_company" }
      .map { |repo| repo["owner_steward"].to_s.empty? ? repo["owner"] : repo["owner_steward"] }.uniq
    checks << "owner is a small company (#{companies.join(', ')})" if companies.any?
    moved = group.select { |repo| repo["host"] == "github.com" && repo["repository_url"].split("/")[3] != repo["owner"].downcase }
    if moved.any?
      checks << "repo now under #{moved.map { |repo| repo['owner'] }.uniq.join(', ')}, was #{moved.map { |repo| repo['repository_url'].split('/')[3] }.uniq.join(', ')}"
    end
    checks
  end

  def self.finish(rows)
    kept = rows.select { |row| row["signals_met"] >= MIN_SIGNALS }
    kept.sort_by! { |row| [row["ecosystem"], *yield(row)] }
    kept.group_by { |row| row["ecosystem"] }.each_value do |group|
      group.each_with_index { |row, index| row["rank_in_ecosystem"] = index + 1 }
    end
    kept
  end

  def self.write(path, rows, columns, labels)
    labels = LABELS.merge(labels)
    CSV.open(path, "w") do |csv|
      csv << columns.map { |column| labels.fetch(column) }
      rows.each do |row|
        csv << columns.map { |column| SIGNALS.include?(column) ? (row[column] == 1 ? "yes" : "no") : row[column] }
      end
    end
    puts "#{rows.size} rows covering #{rows.sum { |row| row['repos'] }} repositories written to #{path} (#{MIN_SIGNALS}+ signals)"
    rows.group_by { |row| row["ecosystem"] }.each { |ecosystem, group| puts "  #{ecosystem.ljust(10)} #{group.size}" }
    puts "#{rows.count { |row| !row['check'].to_s.empty? }} rows have a check note"
  end

  # One row per repository owner, ranked within each ecosystem by signals
  # met, then by 2026 security advisories.
  def self.owners(path, where:, having:)
    repos = repos(database, where: where, having: having)

    rows = repos.group_by { |repo| [repo["host"], repo["owner"].downcase] }.map do |(host, owner), group|
      row, key = summary(group)
      row["owner_url"] = "https://#{host}/#{owner}"
      row["owner"] = owner
      row["owner_kind"] = key["owner_kind"]
      row["owner_class"] = group.filter_map { |repo| repo["owner_class"] }.first

      checks = owner_checks(group, flag_companies: true, flag_inactive: true)
      checks << "not hosted on GitHub, so the owner is unclassified" unless host == "github.com"
      checks << "organization owner the model could not classify" if key["owner_kind"] == "organization" && [nil, "unknown"].include?(row["owner_class"])
      row["check"] = checks.join("; ")
      row
    end

    rows = finish(rows) { |row| [-row["signals_met"], -row["advisories_2026"], row["owner"]] }

    columns = %w[ecosystem rank_in_ecosystem owner_url owner owner_kind owner_class] + SIGNAL_COLUMNS + COVERAGE +
      %w[funding_links github_sponsors github_active_sponsors collective_url collective_donations] + KEY_REPO

    write(path, rows, columns,
      "rank_in_ecosystem" => "Rank within ecosystem (most signals first, then most 2026 advisories)",
      "owner_url" => "Repository owner page",
      "owner" => "Repository owner",
      "owner_kind" => "Owner account type",
      "owner_class" => "Owner type (model's judgement, organizations only)")
  end
end
