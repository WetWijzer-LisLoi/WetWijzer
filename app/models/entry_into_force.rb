# frozen_string_literal: true

# What a law's stored lines of entry into force say (contents.effective_date, as Justel gives them). Read in one
# place for the law page's status badge (LawsHelper#entry_into_force_status) and for the chatbot, which leaves the
# text of an act out while none of it applies yet (LegalChatbot::FutureLaw.pending_laws).
module EntryIntoForce
  MONTHS = {
    'januari' => 1, 'janvier' => 1, 'februari' => 2, 'février' => 2, 'fevrier' => 2, 'maart' => 3, 'mars' => 3,
    'april' => 4, 'avril' => 4, 'mei' => 5, 'mai' => 5, 'juni' => 6, 'juin' => 6, 'juli' => 7, 'juillet' => 7,
    'augustus' => 8, 'août' => 8, 'aout' => 8, 'september' => 9, 'septembre' => 9, 'oktober' => 10, 'octobre' => 10,
    'november' => 11, 'novembre' => 11, 'december' => 12, 'décembre' => 12, 'decembre' => 12
  }.freeze
  # The shapes Justel stores (measured on production 2026-11-06, 10,155 rows with a value): a date, or "onbepaald" /
  # "indéterminée" (no date set yet), each optionally followed by the provisions it covers ("(ART. 15)", "A6").
  # Anything after the date that starts as a provision reference is accepted ("(ART. 15)", "(Art.126(2))", "A6",
  # "ART. 1 - ART. 9"); other text ("abrogé", "later te bepalen") makes the line unreadable: 3 of the 9,927 rows not
  # repealed.
  PROVISIONS = /(?:\s+(?:\(|A\d|[Aa]rt\b|ART\b).*)?/
  DATE = /\A(\d{1,2})(?:er)?\s+(\p{L}+)\s+(\d{4})(#{PROVISIONS})\z/
  UNSET = /\A(?i:onbepaald|indéterminée|indeterminee)(#{PROVISIONS})\z/
  LINE_BREAK = %r{<br\s*/?>|&lt;br\s*/?&gt;}i

  # One stored line: its Date, :unset for "onbepaald" / "indéterminée" or nil for a line we cannot read, and the
  # provisions it names ("(ART. 15)"), empty when it names none.
  Line = Struct.new(:value, :provisions)

  module_function

  def parse(value)
    value.to_s.split(LINE_BREAK).map(&:squish).compact_blank.map do |line|
      unset = UNSET.match(line)
      next Line.new(:unset, unset[1].strip) if unset

      match = DATE.match(line)
      month = match && MONTHS[match[2].downcase]
      day = Date.new(match[3].to_i, month, match[1].to_i) if month && Date.valid_date?(match[3].to_i, month, match[1].to_i)
      Line.new(day, match ? match[4].strip : '')
    end
  end

  # Each stored line: its Date, :unset, or nil for a line we cannot read.
  def lines(value)
    parse(value).map(&:value)
  end

  # What the stored dates say, and nothing more (Sol 12:23:48Z: an explicit contract, no inferred legal force):
  #   :in_force  every line a date on or before today
  #   :pending   every line a date after today, or not set, and at least one date
  #   :unset     every line "not set"
  #   :partial   a date on or before today, and a date after today or a line not set
  #   nil        no value, or a line we cannot read: the badge stays what it was before 1.1.21 ("In force" unless
  #              repealed); the dates themselves are shown as stored below it.
  # Partly in force describes the stored lines only: which provisions apply is in the text, not decided here.
  def status(value, today = Date.current)
    stored = lines(value)
    return nil if stored.empty? || stored.include?(nil)

    dates = stored.grep(Date)
    passed = dates.count { |date| date <= today }
    return :unset if dates.empty?
    return :in_force if passed == stored.size
    return :partial if passed.positive?

    :pending
  end

  # The day the first part of an act starts to apply, when the stored lines say that none of it applies yet: the
  # status is :pending and no line names provisions. A line such as "1 januari 2027 (ART. 15)" speaks of those
  # provisions only, so it does not decide the rest of the act (none of the 160 Dutch acts stored as pending on
  # 11 December 2026 had one). nil in every other case: in force, partly in force, not set, unreadable, no value.
  # Not set alone is no sign that an act does not apply: the 33 Dutch acts dated since 2022 that store only
  # "onbepaald" are circulars, notices of filed collective agreements and individual decisions.
  def pending_from(value, today = Date.current)
    parsed = parse(value)
    return nil if parsed.any? { |line| line.provisions.present? }
    return nil unless status(value, today) == :pending

    parsed.map(&:value).grep(Date).min
  end
end
