-- Views over data/nebraska.db. Each *_stats view has one row per package
-- (purl) with its metrics; package_signals joins them and adds a 0/1
-- column per signal, signal_count, and a 0/1 column per filter. Signals
-- measure maintainer work and are counted; filters say which lists a
-- package is eligible for. Thresholds are in package_signals.
-- release_line_stats is rebuilt as a table on each load, so reload after
-- collect/releases.rb runs.
--
-- Load with: sqlite3 data/nebraska.db < sql/signals.sql

DROP VIEW IF EXISTS package_signals;
DROP VIEW IF EXISTS owner_stats;
DROP VIEW IF EXISTS funding_stats;
DROP VIEW IF EXISTS security_stats;
DROP VIEW IF EXISTS live_advisories;
DROP VIEW IF EXISTS release_stats;
DROP VIEW IF EXISTS release_lines;
DROP VIEW IF EXISTS stable_releases;
DROP VIEW IF EXISTS scoped_packages;
DROP VIEW IF EXISTS repo_people;
DROP VIEW IF EXISTS repo_lead_committers;
DROP VIEW IF EXISTS repo_maintainers;
DROP VIEW IF EXISTS ecosystem_signals;

-- Active maintainers per repository with automation accounts removed.
CREATE VIEW repo_maintainers AS
SELECT r.repository_url, GROUP_CONCAT(j.value) AS maintainers, COUNT(*) AS maintainers_count
FROM repos r, json_each('["' || replace(r.active_maintainers, ',', '","') || '"]') j
WHERE j.value <> ''
  AND NOT (LOWER(j.value) LIKE '%-bot' OR LOWER(j.value) LIKE '%-robot' OR LOWER(j.value) LIKE '%[bot]'
    OR LOWER(j.value) LIKE '%-automation' OR LOWER(j.value) LIKE '%-ci' OR LOWER(j.value) LIKE '%-agent'
    OR LOWER(j.value) LIKE '%-claude'
    OR (LOWER(j.value) LIKE '%bot' AND LOWER(j.value) NOT IN ('paleolimbot')))
GROUP BY r.repository_url;

-- People who wrote at least a fifth of a repository's human commits in the
-- past year, most commits first. Logins are grouped case-insensitively,
-- and commits with no login count towards the total only.
CREATE VIEW repo_lead_committers AS
SELECT repository_url,
  GROUP_CONCAT(login ORDER BY commits DESC) AS committers, COUNT(*) AS committers_count,
  MAX(CASE WHEN position = 1 THEN login END) AS lead_committer, ROUND(MAX(share), 2) AS lead_share
FROM (
  SELECT repository_url, login, commits,
    1.0 * commits / SUM(commits) OVER (PARTITION BY repository_url) AS share,
    ROW_NUMBER() OVER (PARTITION BY repository_url ORDER BY login IS NULL, commits DESC, login) AS position
  FROM (SELECT repository_url, MAX(login) AS login, SUM(commits) AS commits FROM repo_committers
    WHERE bot = 0 GROUP BY repository_url, LOWER(login))
)
WHERE share >= 0.2 AND login IS NOT NULL
GROUP BY repository_url;

-- Who looks after a repository: maintainers seen on issues and PRs, or the
-- lead committers when that list is empty.
CREATE VIEW repo_people AS
SELECT r.repository_url,
  COALESCE(rm.maintainers, lc.committers) AS people,
  COALESCE(rm.maintainers_count, lc.committers_count) AS people_count,
  CASE WHEN rm.maintainers IS NOT NULL THEN 'issues' WHEN lc.committers IS NOT NULL THEN 'commits' END AS people_source,
  lc.lead_committer, lc.lead_share
FROM repos r
LEFT JOIN repo_maintainers rm ON rm.repository_url = r.repository_url
LEFT JOIN repo_lead_committers lc ON lc.repository_url = r.repository_url;

-- low_visibility needs dependent repo counts, which some registries barely
-- have: it only applies where a tenth of the packages reach its threshold.
CREATE VIEW ecosystem_signals AS
SELECT ecosystem, 1.0 * SUM(dependent_repos >= 1000) / COUNT(*) >= 0.1 AS dependents_usable
FROM packages
GROUP BY ecosystem;

-- conda has no release dates after 2022 and cocoapods is out of scope.
CREATE VIEW scoped_packages AS
SELECT * FROM packages WHERE ecosystem NOT IN ('conda', 'cocoapods');

-- Dated, non-prerelease versions with their major.minor release line.
-- Build metadata and the suffixes some registries put on stable versions
-- are removed first; any other letter or hyphen marks a prerelease.
CREATE VIEW stable_releases AS
SELECT purl, number, published_at,
  CASE
    WHEN instr(n, '.') = 0 THEN n
    WHEN instr(substr(n, instr(n, '.') + 1), '.') = 0 THEN n
    ELSE substr(n, 1, instr(n, '.') + instr(substr(n, instr(n, '.') + 1), '.') - 1)
  END AS line
FROM (
  SELECT purl, number, published_at,
    CASE
      WHEN b LIKE '%.Final' THEN substr(b, 1, length(b) - 6)
      WHEN b LIKE '%.RELEASE' THEN substr(b, 1, length(b) - 8)
      WHEN b LIKE '%.GA' THEN substr(b, 1, length(b) - 3)
      WHEN b LIKE '%-jre' THEN substr(b, 1, length(b) - 4)
      WHEN b LIKE '%-LTS' THEN substr(b, 1, length(b) - 4)
      ELSE b
    END AS n
  FROM (
    SELECT purl, number, published_at,
      CASE WHEN instr(number, '+') > 0 THEN substr(ltrim(number, 'vV'), 1, instr(ltrim(number, 'vV'), '+') - 1)
        ELSE ltrim(number, 'vV') END AS b
    FROM releases WHERE published_at IS NOT NULL
      AND COALESCE(status, '') NOT IN ('yanked', 'removed', 'retracted', 'unlisted')
  )
)
WHERE n NOT GLOB '*[A-Za-z]*' AND instr(n, '-') = 0;

-- A table, not a view: release_stats probes it once per package.
DROP TABLE IF EXISTS release_line_stats;
CREATE TABLE release_line_stats (
  purl TEXT NOT NULL, line TEXT NOT NULL, major INTEGER, minor INTEGER, first_at TEXT, last_at TEXT,
  PRIMARY KEY (purl, line)
) WITHOUT ROWID;
INSERT INTO release_line_stats
SELECT purl, line,
  CAST(line AS INTEGER) AS major,
  CASE WHEN instr(line, '.') > 0 THEN CAST(substr(line, instr(line, '.') + 1) AS INTEGER) ELSE 0 END AS minor,
  MIN(published_at) AS first_at, MAX(published_at) AS last_at
FROM stable_releases
GROUP BY purl, line;

-- An older line counts as maintained in 2026 when it got a release this
-- year, at least 30 days after a line with a higher version had started.
CREATE VIEW release_stats AS
SELECT s.purl,
  SUM(s.published_at >= '2025' AND s.published_at < '2026') AS releases_2025,
  SUM(s.published_at >= '2026') AS releases_2026,
  COUNT(DISTINCT CASE WHEN s.published_at >= date('now', 'start of month', '-24 months') THEN substr(s.published_at, 1, 7) END) AS release_months_24,
  (SELECT COUNT(*) FROM release_line_stats a
    WHERE a.purl = s.purl AND a.last_at >= '2026'
      AND EXISTS (SELECT 1 FROM release_line_stats b
        WHERE b.purl = a.purl AND (b.major > a.major OR (b.major = a.major AND b.minor > a.minor))
          AND julianday(a.last_at) - julianday(b.first_at) >= 30)) AS older_lines_2026,
  CAST(julianday(MIN(CASE WHEN s.published_at >= '2026' THEN s.published_at END))
     - julianday(MAX(CASE WHEN s.published_at < '2026' THEN s.published_at END)) AS INTEGER) AS gap_before_2026_days
FROM stable_releases s
GROUP BY s.purl;

-- Advisories that have not been withdrawn, with how many different
-- patched versions each one lists.
CREATE VIEW live_advisories AS
SELECT *,
  (SELECT COUNT(DISTINCT trim(j.value))
    FROM json_each('["' || replace(COALESCE(first_patched_version, ''), ';', '","') || '"]') j
    WHERE trim(j.value) <> '') AS patched_versions
FROM advisories
WHERE withdrawn_at IS NULL;

CREATE VIEW security_stats AS
SELECT purl,
  SUM(published_at >= '2025' AND published_at < '2026') AS advisories_2025,
  SUM(published_at >= '2026') AS advisories_2026,
  SUM(published_at >= '2026' AND patched = 0) AS unpatched_2026,
  SUM(published_at >= '2026' AND patched_versions >= 2) AS backported_2026,
  SUM(published_at >= '2026' AND severity IN ('HIGH', 'CRITICAL')) AS high_severity_2026
FROM live_advisories
GROUP BY purl;

-- Per-repository totals across all of its in-scope packages. An advisory
-- or a version number shared by several packages counts once.
DROP TABLE IF EXISTS repo_totals;
CREATE TABLE repo_totals AS
SELECT u.repository_url,
  COALESCE(adv.advisories_2026, 0) AS advisories_2026,
  COALESCE(adv.unpatched_2026, 0) AS unpatched_2026,
  COALESCE(adv.backported_2026, 0) AS backported_2026,
  COALESCE(adv.high_severity_2026, 0) AS high_severity_2026,
  COALESCE(rel.releases_2025, 0) AS releases_2025,
  COALESCE(rel.releases_2026, 0) AS releases_2026
FROM (SELECT DISTINCT repository_url FROM scoped_packages WHERE repository_url IS NOT NULL) u
LEFT JOIN (
  SELECT p.repository_url,
    COUNT(DISTINCT CASE WHEN a.published_at >= '2026' THEN a.identifier END) AS advisories_2026,
    COUNT(DISTINCT CASE WHEN a.published_at >= '2026' AND a.patched = 0 THEN a.identifier END) AS unpatched_2026,
    COUNT(DISTINCT CASE WHEN a.published_at >= '2026' AND a.patched_versions >= 2 THEN a.identifier END) AS backported_2026,
    COUNT(DISTINCT CASE WHEN a.published_at >= '2026' AND a.severity IN ('HIGH', 'CRITICAL') THEN a.identifier END) AS high_severity_2026
  FROM live_advisories a JOIN scoped_packages p ON p.purl = a.purl
  GROUP BY p.repository_url
) adv ON adv.repository_url = u.repository_url
LEFT JOIN (
  SELECT p.repository_url,
    COUNT(DISTINCT CASE WHEN s.published_at >= '2025' AND s.published_at < '2026' THEN s.number END) AS releases_2025,
    COUNT(DISTINCT CASE WHEN s.published_at >= '2026' THEN s.number END) AS releases_2026
  FROM stable_releases s JOIN scoped_packages p ON p.purl = s.purl
  GROUP BY p.repository_url
) rel ON rel.repository_url = u.repository_url;
CREATE INDEX idx_repo_totals_repo ON repo_totals(repository_url);

-- Sponsors listings count for the repository owner and any account in a
-- funding link. A collective named in the package's own funding links wins
-- over the Open Collective project listing, which also includes repositories
-- a collective merely references.
CREATE VIEW funding_stats AS
SELECT p.purl,
  (SELECT COUNT(*) FROM funding_links f WHERE f.purl = p.purl) AS funding_links,
  EXISTS (SELECT 1 FROM funding_links f WHERE f.purl = p.purl AND f.url LIKE '%tidelift.com%') AS tidelift_link,
  EXISTS (SELECT 1 FROM funding_links f WHERE f.purl = p.purl AND f.collective_slug IS NOT NULL) AS collective_link,
  (SELECT MAX(s.has_sponsors_listing) FROM sponsors_accounts s
    WHERE s.login = LOWER(r.owner)
       OR s.login IN (SELECT f.sponsors_login FROM funding_links f WHERE f.purl = p.purl)) AS sponsors_listing,
  (SELECT MAX(s.active_sponsors_count) FROM sponsors_accounts s
    WHERE s.has_sponsors_listing = 1 AND (s.login = LOWER(r.owner)
       OR s.login IN (SELECT f.sponsors_login FROM funding_links f WHERE f.purl = p.purl))) AS active_sponsors,
  COALESCE((SELECT MIN(f.collective_slug) FROM funding_links f WHERE f.purl = p.purl), rc.slug) AS collective,
  (SELECT c.total_donations FROM collectives c
    WHERE c.slug = COALESCE((SELECT MIN(f.collective_slug) FROM funding_links f WHERE f.purl = p.purl), rc.slug)) AS collective_donations,
  (SELECT c.balance FROM collectives c
    WHERE c.slug = COALESCE((SELECT MIN(f.collective_slug) FROM funding_links f WHERE f.purl = p.purl), rc.slug)) AS collective_balance
FROM scoped_packages p
LEFT JOIN repos r ON r.repository_url = p.repository_url
LEFT JOIN repo_collectives rc ON rc.repository_url = p.repository_url;

CREATE VIEW owner_stats AS
SELECT p.purl, r.host, r.owner, o.kind AS owner_kind,
  oc.classification AS owner_class, oc.steward AS owner_steward,
  (SELECT ro.name FROM owner_ror m JOIN ror_organizations ro ON ro.ror_id = m.root_ror_id
    WHERE m.host = r.host AND m.login = r.owner LIMIT 1) AS ror_name,
  (SELECT ro.types FROM owner_ror m JOIN ror_organizations ro ON ro.ror_id = m.root_ror_id
    WHERE m.host = r.host AND m.login = r.owner LIMIT 1) AS ror_types,
  (SELECT c.name FROM cncf_projects c WHERE c.host = r.host AND c.owner = LOWER(r.owner) LIMIT 1) AS cncf_project
FROM scoped_packages p
LEFT JOIN repos r ON r.repository_url = p.repository_url
LEFT JOIN owners o ON o.host = r.host AND o.login = r.owner
LEFT JOIN owner_classifications oc ON oc.host = r.host AND oc.login = r.owner;

CREATE VIEW package_signals AS
SELECT
  p.purl, p.ecosystem, p.name, p.repository_url,
  p.dependent_repos, p.dependent_packages, p.downloads, p.registry_maintainers_count,
  r.bucket, r.stars,
  COALESCE(rp.people_count, CASE WHEN r.active_maintainers_count IS NOT NULL THEN 0 END) AS active_maintainers_count,
  rp.people AS active_maintainers, rp.people_source AS maintainers_source,
  rp.lead_committer, rp.lead_share AS lead_committer_share,
  8 + es.dependents_usable AS signals_possible,
  r.past_year_commits - COALESCE(r.past_year_bot_commits, 0) AS human_commits_past_year,
  r.past_year_committers - COALESCE(r.past_year_bot_committers, 0) AS human_committers_past_year,
  r.past_year_prs_merged,
  rel.releases_2025, rel.releases_2026, rel.release_months_24, rel.older_lines_2026, rel.gap_before_2026_days,
  sec.advisories_2025, sec.advisories_2026, sec.unpatched_2026, sec.backported_2026, sec.high_severity_2026,
  own.host, own.owner, own.owner_kind, own.owner_class, own.owner_steward, own.ror_name, own.cncf_project,
  fun.funding_links, fun.sponsors_listing, fun.active_sponsors, fun.collective, fun.collective_link,
  fun.collective_donations, fun.collective_balance,
  ROUND(1.0 * p.dependent_repos / MAX(r.stars, 1), 1) AS dependents_per_star,

  r.bucket = 'active' AS active,
  COALESCE(sec.advisories_2026 > 0 AND sec.unpatched_2026 = 0, 0) AS responder,
  COALESCE(sec.backported_2026 > 0, 0) AS backporter,
  COALESCE(rel.older_lines_2026 >= 1, 0) AS multi_line,
  COALESCE(rel.release_months_24 >= 8 AND rel.releases_2026 > 0, 0) AS steady,
  COALESCE(rel.releases_2026 >= 3 AND rel.releases_2026 > rel.releases_2025, 0) AS growing,
  COALESCE(rel.gap_before_2026_days >= 730, 0) AS revived,
  COALESCE(r.bucket = 'active' AND rp.people_count BETWEEN 1 AND 2, 0) AS solo,
  COALESCE(r.past_year_commits - COALESCE(r.past_year_bot_commits, 0) >= 100, 0) AS sustained,
  COALESCE(es.dependents_usable AND p.dependent_repos >= 1000 AND 1.0 * p.dependent_repos / MAX(r.stars, 1) >= 20, 0) AS low_visibility,
  COALESCE(fun.sponsors_listing = 1, 0) AS sponsorable,
  COALESCE(fun.sponsors_listing = 1 OR fun.collective IS NOT NULL, 0) AS fundable,
  COALESCE(fun.tidelift_link, 0) AS tidelift,
  COALESCE(own.owner_class IN ('corp', 'foundation', 'institution')
    OR own.ror_name IS NOT NULL OR own.cncf_project IS NOT NULL
    OR own.host LIKE '%apache.org' OR own.host LIKE '%opensource.google', 0) AS corp_or_foundation,

  COALESCE(sec.advisories_2026 > 0 AND sec.unpatched_2026 = 0, 0)
  + COALESCE(sec.backported_2026 > 0, 0)
  + COALESCE(rel.older_lines_2026 >= 1, 0)
  + COALESCE(rel.release_months_24 >= 8 AND rel.releases_2026 > 0, 0)
  + COALESCE(rel.releases_2026 >= 3 AND rel.releases_2026 > rel.releases_2025, 0)
  + COALESCE(rel.gap_before_2026_days >= 730, 0)
  + COALESCE(r.bucket = 'active' AND rp.people_count BETWEEN 1 AND 2, 0)
  + COALESCE(r.past_year_commits - COALESCE(r.past_year_bot_commits, 0) >= 100, 0)
  + COALESCE(es.dependents_usable AND p.dependent_repos >= 1000 AND 1.0 * p.dependent_repos / MAX(r.stars, 1) >= 20, 0) AS signal_count
FROM scoped_packages p
LEFT JOIN repos r ON r.repository_url = p.repository_url
LEFT JOIN repo_people rp ON rp.repository_url = p.repository_url
LEFT JOIN ecosystem_signals es ON es.ecosystem = p.ecosystem
LEFT JOIN release_stats rel ON rel.purl = p.purl
LEFT JOIN security_stats sec ON sec.purl = p.purl
LEFT JOIN owner_stats own ON own.purl = p.purl
LEFT JOIN funding_stats fun ON fun.purl = p.purl;
