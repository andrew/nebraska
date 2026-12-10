#!/usr/bin/env ruby
# Write data/nebraska.csv with one row per repository owner: active
# repositories with no Tidelift link and no company, foundation or
# institution behind them. No funding channel is required; what exists is
# reported in the funding columns. Load sql/signals.sql first.
#
# Usage: ruby nebraska.rb

require_relative "lib/candidates"

Candidates.owners(
  File.join(Bernies::ROOT, "data", "nebraska.csv"),
  where: "active AND NOT corp_or_foundation", having: "MAX(tidelift) = 0"
)
