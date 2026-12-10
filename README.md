# nebraska

[Weekend at Bernie's](https://nesbitt.io/2026/05/08/weekend-at-bernies.html) listed widely used packages whose last maintainer had stopped working on them. nebraska, named after the maintainer in [xkcd 2347](https://xkcd.com/2347/), uses the same data to select packages from the `critical=true` set on [packages.ecosyste.ms](https://packages.ecosyste.ms) whose maintainers shipped security fixes and backports and released regularly during 2026, usually with one or two maintainers. Each row reports the funding that is publicly visible for the owner: funding links, a GitHub Sponsors listing with its sponsor count, and an Open Collective page with its total received. The collectors write to one SQLite database, `data/nebraska.db`, and SQL views do the selection afterwards, so a different selection is a new query.

## Setup

    bundle install

`collect/ror.rb` requires `bsdtar` on the PATH. The collectors cache every response under `cache/` and take `--refresh` to fetch again.

## Layout

  * `collect/`: scripts that fetch data from the network and write it to `data/nebraska.db`.
  * `derive/`: scripts that fill tables from what is already in `cache/`, `data/` and the database.
  * `lib/`: code the scripts share, including the HTTP client and the schema.
  * `sql/signals.sql`: the views that compute signals and filters.
  * `nebraska.rb`: the script that writes `data/nebraska.csv`, the ranked list of repository owners.
  * `lists/` and `output/`: list scripts for specific recipients and the CSVs they write, both kept out of the repository.
  * `data/owner_classifications.csv`: one label per organization owner.
  * `tools/`: the scripts that regenerate `data/owner_classifications.csv`, separate from the pipeline.

## Pipeline

    ruby collect/fetch.rb                 # critical packages and their repos
    ruby collect/repos.rb                 # repo metadata from repos.ecosyste.ms
    ruby collect/commits.rb               # past-year commits and committers, bot split
    ruby collect/issues.rb                # past-year issues and PRs, active maintainers
    ruby collect/advisories.rb            # advisories per package with patched versions
    ruby collect/owners.rb                # repo owners: user or organization, website
    ruby collect/releases.rb              # every published version with its date
    ruby collect/ror.rb                   # match organization owners to ROR records
    ruby collect/cncf.rb                  # CNCF project repos from the CNCF landscape
    ruby derive/funding.rb                # funding links per package; the next two look up its accounts
    ruby collect/sponsors.rb              # GitHub Sponsors listings and sponsor counts
    ruby collect/opencollective.rb        # collectives, balances and donations
    ruby derive/committers.rb             # who wrote the past year's commits, per repo
    ruby derive/classify.rb               # active / dormant / dead / unknown per repo
    ruby derive/owner_classifications.rb  # owner labels from data/
    sqlite3 data/nebraska.db < sql/signals.sql
    ruby nebraska.rb                      # data/nebraska.csv, one row per repository owner

`fetch.rb`, `repos.rb`, `commits.rb`, `issues.rb`, `advisories.rb`, `owners.rb` and `classify.rb` are copies from weekend-at-bernies with the database name and file paths changed. `ror.rb`, `cncf.rb` and `owner_classifications.rb` identify who is behind an organization owner. `ror.rb` downloads the current [ROR](https://ror.org) release from Zenodo, matches each organization's website domain to a ROR record and follows parent links to the top organization, the same matching science.ecosyste.ms uses. `cncf.rb` reads the [CNCF landscape](https://github.com/cncf/landscape) file, and the labels in `data/owner_classifications.csv` are loaded by `owner_classifications.rb`.

## Owner labels

`data/owner_classifications.csv` labels each organization account `corp`, `small_company`, `foundation`, `institution`, `community` or `unknown`, with a steward name. The labels are model output, committed as data so the pipeline runs without a model, and the `model` column holds the model that produced each one, or `manual` for a row corrected by hand. The scripts in `tools/` regenerate the model-labelled rows, and the `manual` rows carry over with their hand-corrected labels. Only `classify_owners.rb` needs a local [Ollama](https://ollama.com) server:

    ruby tools/wikidata.rb          # Wikidata items for organization owners
    ruby tools/foundations.rb       # foundations and their projects from fossfoundation.info
    ruby tools/classify_owners.rb   # labels owners missing from the file; --refresh redoes all

`wikidata.rb` looks organizations up by GitHub username. `foundations.rb` loads the [FOSS Foundations Directory](https://fossfoundation.info), which names foundations such as the Rails Foundation and the Haskell Foundation that a model working from an organization's profile alone tends to miss. `classify_owners.rb` sends each organization's profile, top packages and Wikidata match, with that foundation list as reference, to the model (`qwen3.8:27b` by default, set `NEBRASKA_MODEL` to change it). The ROR and CNCF matches are withheld from the model, so its labels can be checked against them.

## Tables

  * `packages`, `repos`, `advisories`, `owners`, `lookup_failures`: as in weekend-at-bernies.
  * `releases`: one row per package version with its publish date.
  * `funding_links`: one row per package and funding URL, with the GitHub account or Open Collective slug taken from the URL.
  * `sponsors_accounts`: GitHub Sponsors listing status and sponsor counts per account, from [sponsors.ecosyste.ms](https://sponsors.ecosyste.ms).
  * `collectives`, `repo_collectives`: Open Collective balances and totals, and which repo belongs to which collective, from [opencollective.ecosyste.ms](https://opencollective.ecosyste.ms).
  * `owner_ror`, `ror_organizations`: the owners matched to a ROR record, and the matched records with their top parents.
  * `cncf_projects`, `owner_classifications`: the other owner sources.
  * `owner_wikidata`, `foundations`: written by the scripts in `tools/` as input for the model.
  * `repo_committers`: past-year committers per repo with commit counts and a bot flag.
  * `release_line_stats`, `repo_totals`: rebuilt each time `sql/signals.sql` is loaded, with the first and last release date of each version line, and advisory and release counts per repository.

## Signals

`sql/signals.sql` creates a `package_signals` view with one row per package in every ecosystem except conda and CocoaPods. Nine of its 0/1 columns are signals that each measure maintainer work during 2026 and sum to `signal_count`, and the other 0/1 columns are filters that mark which lists a package is eligible for. A query combines both in a `WHERE` clause:

    SELECT name, ecosystem, signal_count FROM package_signals
    WHERE active AND backporter AND solo AND sponsorable AND NOT corp_or_foundation
    ORDER BY signal_count DESC;

| Signal | CSV column | A package meets it when |
|---|---|---|
| `responder` | every 2026 security advisory has a fix | it had at least one advisory published in 2026 and each has a patched version |
| `backporter` | backported a 2026 security fix to older versions | a 2026 advisory lists two or more different patched versions |
| `multi_line` | released on an older version line in 2026 | a major.minor line got a release in 2026, 30 days or more after a line with a higher version number had started |
| `steady` | released in 8+ of the last 24 months | it has releases in at least 8 calendar months, counting the 24 months before the current month and the current month so far, and one release in 2026 |
| `growing` | more releases in 2026 than 2025 | it has 3 or more releases in 2026 and more than in 2025 |
| `revived` | first release after 2+ years without one | its first 2026 release came 730 days or more after the previous one |
| `solo` | only 1 or 2 active maintainers | its repo is active and 1 or 2 people with maintainer rights responded to issues or PRs in the past year, or, when that list is empty, 1 or 2 people each wrote a fifth or more of the past year's commits |
| `sustained` | 100+ commits by people in the past year | its repo has 100 or more commits by people in the past year |
| `low_visibility` | widely depended on but few stars | 1,000 or more repos depend on it and that is 20 or more per star |

The release signals count stable versions that have a publish date. A version is stable when it has no letters or hyphens once build metadata (`+...`) and the suffixes `.Final`, `.RELEASE`, `.GA`, `-jre` and `-LTS` are removed. `solo` counts human maintainers only. `low_visibility` is computed only in ecosystems where at least a tenth of the packages have 1,000 dependent repos. In an ecosystem below that, `signals_possible` is 8 instead of 9.

## Filters

| Filter | True when |
|---|---|
| `active` | the repo is in the `active` bucket from `classify.rb` |
| `sponsorable` | the repo owner, or an account in the package's funding links, has a GitHub Sponsors listing |
| `fundable` | `sponsorable`, or the package has an Open Collective |
| `tidelift` | the package's funding links include tidelift.com |
| `corp_or_foundation` | the owner is classified `corp`, `foundation` or `institution`, has a ROR or CNCF match, or the repo is on an Apache or Google source host |

## Lists

A list is a CSV of candidates for one audience, built from `package_signals`. `nebraska.rb` writes the list for a general audience, `data/nebraska.csv`, with one row per repository owner. It selects repositories where `active` is true and `corp_or_foundation` is false, with `tidelift` false for every package, then ranks the owners within each ecosystem by signals met, then by 2026 security advisories. Every list is built with `lib/candidates.rb` in four steps, which `Candidates.owners` runs together for a list grouped by owner:

  1. `Candidates.repos` takes the filters as a `WHERE` clause and returns one row per repository.
  2. The rows are grouped, for example by repository owner or by GitHub Sponsors account, and each group is passed to `Candidates.summary`, which returns the shared columns.
  3. `Candidates.finish` selects rows with at least two signals (`MIN_SIGNALS`) and ranks them within each ecosystem by a sort key the caller supplies.
  4. `Candidates.write` outputs the CSV with descriptive column headers.

`Candidates.summary` provides these columns, and `data/nebraska.csv` adds the owner's page, login and account type, with the label for an organization:

  * Package ecosystem and rank within it.
  * Signals met and signals possible in the ecosystem, then a yes/no column per signal. A signal is yes when any of the row's repos meets it.
  * Needs checking: reasons a person should look at the row before using it, such as a small-company owner or a repo that has changed owner.
  * Critical repositories and packages covered, and all ecosystems published to.
  * Security advisories published in 2026, with counts of those lacking a patched version, those fixed on several version lines and those rated high or critical, then releases in 2025 and 2026, each summed across the repos. Within a repo, an advisory or a version number shared by several packages counts once.
  * Main repository: the repo meeting the most signals, with its packages, active maintainers, lead committer and share of commits, dependent repos, stars, past-year commits by people, merged PRs, months with a release and older lines released in 2026.
  * Other critical repositories.
  * Funding: whether there is any funding link, then the GitHub Sponsors listing with its current sponsor count and the Open Collective page with its total received.

## License

The code is released under the [MIT License](LICENSE). The data in `data/` is released under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/).

