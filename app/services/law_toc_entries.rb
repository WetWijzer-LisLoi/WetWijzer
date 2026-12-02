# frozen_string_literal: true

# WW-WER-01 (Codex inbox 2026-10-07 19:17 CEST): the logical entries of a
# stored table of contents.
#
# The updater stored Justel's TOC rows node by node. One row,
#   <A>Titel 1.</A> [<sup>1</sup> Algemene definities]<sup>1</sup><BR>
# became five lines ("Titel 1.", " [", "1", "     Algemene definities]",
# "1"), with blank lines between rows. The page rendered every fragment as
# an entry of its own: the Wetboek van economisch recht showed 4,989 list
# items, and its heading links ("Titel 1." -> section-titel-1) matched no
# section, because the article text names the heading in full
# (section-titel-1-1-algemene-definities). The importer is fixed, but the
# stored corpus keeps the old shape until it is reimported.
#
# Only recognized fragments are joined to the entry they belong to, and only
# within one row: a blank line always ends an entry.
# - A lone opening bracket "[", and what follows it until the bracket closes
#   (the editorial insertion), at most MAX_FRAGMENTS lines. The first text
#   after "[" or "[1" is joined even when it starts like a heading.
# - An editorial marker number ("1", "[1", "1]") right after "[" or "]".
# - A dash subtitle ("- Definities", "- [") right after a heading line that
#   has none yet.
# - The rest of an amendment note that a line opened with "<" (<Inséré par
#   L 2007-04-25/30, art. 1, En vigueur : 26-04-2007>), until it closes.
# - The plain description on the indented line right after a bare heading
#   label of its row ("Ondertitel 3." then " Onwaardigheid om te erven"),
#   after a space. Sol 2026-12-02 07:08:43Z, the owner's Book 4 of the Civil
#   Code (2022B30600): Justel stores a heading's label and its description as
#   two lines of one row, so the description was an entry of its own whose
#   link found no section (the article text names the heading in full,
#   "Ondertitel 3. Onwaardigheid om te erven"), and the page showed it as a
#   disabled link beside a working label. An unindented line stays an entry
#   of its own (Sol 08:24:54Z: "BIJLAGE" then "Schema"). Measured with the
#   Classic page's own resolution on 74 stored contents of production on
#   2026-12-02: the links without a target fell from 3,352 to 758 (Book 4
#   from 133 to 0 in each language, the company code 2019A40586 from 1,154
#   to 4), no law had more than before, and none of the 1,423 captions
#   joined stood on an unindented line.
# A line that starts an article ("Art. I.1") or a heading ("HOOFDSTUK 2.")
# is never joined to an earlier line. Nothing is dropped but blank lines and
# the fragments merged into their entry, so a table of contents without
# these fragments comes back line for line, each line stripped as the page
# always showed it.
module LawTocEntries
  MAX_FRAGMENTS = 8
  ORDINAL = '(?:(?:eerste|tweede|derde|vierde|vijfde|zesde|zevende|achtste|negende|tiende|' \
            'premier|premi[èe]re|deuxi[èe]me|troisi[èe]me|quatri[èe]me|cinqui[èe]me|sixi[èe]me|' \
            'septi[èe]me|huiti[èe]me|neuvi[èe]me|dixi[èe]me|first|second|third|fourth|fifth|' \
            'sixth|seventh|eighth|ninth|tenth|[ivxlc]+)\s+)?'
  # ONDERTITEL, SOUS-TITRE and UNTERTITEL since 1.1.142: the subtitles of the new Civil Code books.
  HEADING_WORDS = 'DEEL|BOEK|PART|PARTIE|LIVRE|HOOFDSTUK|CHAPITRE|CHAPTER|TITEL|TITRE|TITLE|AFDELING|' \
                  'ONDERAFDELING|SECTION|SOUS-SECTION|PARAGRAAF|PARAGRAPHE|BIJLAGE|BIJLAGEN|ANNEXE|' \
                  'ANNEXES|ANNEX|TEIL|BUCH|KAPITEL|ABSCHNITT|UNTERABSCHNITT|ANLAGE|ONDERTITEL|SOUS-TITRE|UNTERTITEL'
  HEADING_START = /\A#{ORDINAL}(?:#{HEADING_WORDS})\b/io
  # A heading label and its number alone ("Ondertitel 3.", "Titre 1er.", "HOOFDSTUK II.", "EERSTE AFDELING").
  LABEL_NUMBER = '(?:[0-9]+|[IVXLC]+)(?:er|re|e|bis|ter|quater|quinquies|sexies|septies|octies|/[0-9]+)?'
  BARE_LABEL = /\A#{ORDINAL}(?:#{HEADING_WORDS})(?:\s+#{LABEL_NUMBER})?\.?\z/io
  # The description a bare label takes: plain text, never a bracket, a marker or a note, on an indented line.
  DESCRIPTION = /\A[\p{L}"'«„(]/
  INDENTED = /\A[[:space:]]/
  ARTICLE_START = /\A(?:Art(?:ikel|icle)?\b|Art\.)/i
  MARKER = /\A\[?\d{1,3}\]?\z/
  JUST_OPENED = /\[\d{0,3}\z/
  DASH = /\A[-–—](?:\s|\[|\z)/
  DASHED_HEADING = /\A\S+(?:\s+\S+){0,3}\s+[-–—](?:\s|\[)/

  module_function

  # The entries, in order, as strings.
  def call(toc)
    entries = []
    current = nil
    joined = 0
    toc.to_s.each_line do |raw|
      line = raw.chomp
      fragment = line.strip
      if fragment.empty?
        entries << finish(current, joined) if current
        current = nil
        next
      end

      if current && joined < MAX_FRAGMENTS && continuation?(current, line)
        # A caption always comes after a space; the other fragments keep the source's own spacing ("[1 ...]1").
        current << ' ' if label_caption?(current.strip, line)
        current << line
        joined += 1
      else
        entries << finish(current, joined) if current
        current = line.dup
        joined = 0
      end
    end
    entries << finish(current, joined) if current
    entries
  end

  def continuation?(current, line)
    text = current.strip
    fragment = line.strip
    # The text of an editorial insertion that has just opened ("[" or "[1")
    # belongs to it, whatever word it starts with ("[1 Titel II van boek X]").
    return true if text.match?(JUST_OPENED)
    return false if fragment.match?(ARTICLE_START) || fragment.match?(HEADING_START)
    return true if label_caption?(text, line)
    return true if fragment == '['
    return true if text.count('[') > text.count(']')
    return true if fragment.match?(MARKER) && text.end_with?('[', ']')
    return true if text.count('<') > text.count('>')

    fragment.match?(DASH) && text.match?(HEADING_START) && !text.match?(DASHED_HEADING)
  end

  # The caption of a bare heading label: plain text on an indented line of the label's row, as Justel's stored rows give
  # it (" Onwaardigheid om te erven"). An unindented line is an entry of its own: in an already normalized contents
  # "BIJLAGE" and "Schema" are two entries (Sol 2026-12-02 08:24:54Z).
  def label_caption?(text, line)
    text.match?(BARE_LABEL) && line.match?(INDENTED) && line.strip.match?(DESCRIPTION)
  end

  # A single line is returned as the page always showed it; a joined entry
  # gets its whitespace runs collapsed (the fragments carry the source's
  # indentation).
  def finish(text, joined)
    joined.zero? ? text.strip : text.gsub(/[[:space:]]+/, ' ').strip
  end
end
