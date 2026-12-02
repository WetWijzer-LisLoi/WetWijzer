# frozen_string_literal: true

# A title query that names an act by its official type and its own date: "kb 22 februari 2001", "K.B. van
# 22/02/2001", "koninklijk besluit van 22 februari 2001 controles agentschap", "arrêté royal du 22 février 2001",
# "AR 2001-02-22", "wet van 4 augustus 1996", "loi du 1er mars 1999".
#
# 1.1.144 (Sol 2026-12-02 10:23:38Z): the title search split such a query into tokens and found only a later act whose
# note quotes the date (14 March 2001, 2001011140), never the decree itself (2001022136), whose title reads
# "22 FEBRUARI 2001. - Koninklijk besluit houdende organisatie van de controles ..." without "kb". An act is named by
# its own date, the legislation row's date, and its own type, the words that open its title after that date
# ("Koninklijk besluit", "Arrêté royal", "Wet", "Loi"), never by "besluit" as a broad type or by a date quoted in its
# note. LawSearchService finds every act of that type and date and puts them first (cited_act_ids).
module LawSearchCitation
  Citation = Data.define(:kind, :date)

  # The type words a query may use for a kind, and the words that open the title of an act of that kind.
  KINDS = {
    royal_decree: {
      query: /k\.\s*b\.?|kb|koninklijk\s+besluit|a\.\s*r\.?|ar|arr[êe]t[ée]\s+royal/i,
      title: /\A(?:koninklijk\s+besluit|arr[êe]t[ée]\s+royal|k[öo]niglicher\s+erlass)(?![[:alpha:]])/i
    },
    law: {
      query: /wet|loi/i,
      title: /\A(?:wet|loi|gesetz)(?![[:alpha:]])/i
    }
  }.freeze

  MONTHS = {
    1 => %w[januari janvier januar jan], 2 => %w[februari février fevrier februar feb febr fév févr fev fevr],
    3 => %w[maart mars märz maerz mrt mar], 4 => %w[april avril apr avr], 5 => %w[mei mai],
    6 => %w[juni juin jun], 7 => %w[juli juillet jul juil], 8 => %w[augustus août aout august aug],
    9 => %w[september septembre sep sept], 10 => %w[oktober octobre okt oct], 11 => %w[november novembre nov],
    12 => %w[december décembre decembre dezember dec déc]
  }.flat_map { |number, names| names.map { |name| [name, number] } }.to_h.freeze

  TYPE = Regexp.union(KINDS.values.map { |kind| kind[:query] })
  DATE = %r{
    (?<day>\d{1,2})(?:er|e|ste|de)?\.?\s+(?<month>[[:alpha:]]+)\.?\s+(?<year>\d{4})
    | (?<nday>\d{1,2})[./-](?<nmonth>\d{1,2})[./-](?<nyear>\d{4})
    | (?<iyear>\d{4})-(?<imonth>\d{1,2})-(?<iday>\d{1,2})
  }x
  # The type, an optional connector ("van", "du", "de", "vom", "des") and the date, standing apart from other words.
  PATTERN = /(?<![[:alnum:]])(?<type>#{TYPE})(?![[:alnum:]])\s*(?:(?:van|du|de|vom|des)\s+)?(?:#{DATE})(?![[:alnum:]])/ix
  # The date that opens an act's title, and its separator: "22 FEBRUARI 2001. - ", "1er MARS 1999 - ",
  # "22. FEBRUAR 2001 - ".
  TITLE_DATE = /\A\s*\d{1,2}(?:er|e)?\.?\s+[[:alpha:]]+\.?\s+\d{4}\s*\.?\s*[-–—]\s*/i

  module_function

  # @return [Citation, nil] the kind and the date a query cites, or nil without a type next to a valid whole date
  def parse(query)
    match = PATTERN.match(query.to_s)
    return unless match

    kind = KINDS.find { |_, spec| match[:type].match?(/\A(?:#{spec[:query]})\z/) }&.first
    year, month, day = date_parts(match)
    return unless kind && month && Date.valid_date?(year, month, day)

    Citation.new(kind: kind, date: Date.new(year, month, day))
  end

  # Whether a title is that of an act of this kind: its own type words open it, right after its own date.
  def own_kind?(title, kind)
    text = title.to_s
    rest = text.sub(TITLE_DATE, '')
    rest != text && KINDS.fetch(kind)[:title].match?(rest)
  end

  def date_parts(match)
    if match[:year]
      [match[:year].to_i, MONTHS[match[:month].downcase], match[:day].to_i]
    elsif match[:nyear]
      [match[:nyear].to_i, match[:nmonth].to_i, match[:nday].to_i]
    else
      [match[:iyear].to_i, match[:imonth].to_i, match[:iday].to_i]
    end
  end
end
