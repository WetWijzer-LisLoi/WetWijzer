# frozen_string_literal: true

# A reviewed wording (open item 59): an article whose Justel consolidation omits an amendment that is in force, composed
# from Justel's row and the amending provisions and checked against the Flemish Codex (config/reviewed_wordings.json).
# The law reader shows it in place of Justel's row, with a notice that names its sources, only while every pinned Justel
# row is stored exactly as reviewed. A consolidation that changes one of them switches the wording off: the reader
# shows Justel's text again until it is reviewed anew. Nothing in the corpus is written.
class ReviewedWording
  FILE = Rails.root.join('config/reviewed_wordings.json')

  Entry = Data.define(:numac, :language_id, :article_title, :since, :pins, :folds, :basis, :checked_against,
                      :checked_on, :text) do
    # Every pinned row is stored once, with the reviewed SHA-256.
    def applies_to?(rows_by_title)
      pins.all? do |title, digest|
        rows = rows_by_title[title]
        rows&.one? && Digest::SHA256.hexdigest(rows.first.article_text.to_s) == digest
      end
    end

    # The provision Justel's consolidation leaves out.
    def omitted = basis.find { |act| act['omitted_by_justel'] }

    # The reader's notice as one plain paragraph, for the plain-text page and the exports.
    def note(locale = I18n.locale)
      I18n.with_locale(locale) do
        day = ->(date) { I18n.l(date.is_a?(Date) ? date : Date.iso8601(date), format: I18n.t('reviewed_wording.date_format')) }
        act = I18n.t('reviewed_wording.act', article: omitted['article'], date: day.call(omitted['date']))
        acts = basis.map { |row| I18n.t('reviewed_wording.act_link', article: row['article'], date: day.call(row['date'])) }
        [I18n.t('reviewed_wording.title'), I18n.t('reviewed_wording.notice', omitted: act, date: day.call(omitted['in_force'])),
         "#{acts.join('; ')}; #{I18n.t('reviewed_wording.codex', date: day.call(checked_on))}: #{checked_against}"].join(' ')
      end
    end
  end

  # The wordings shown on one page, by article title, and the rows they fold in (title => [owner title, row]).
  Overlay = Data.define(:entries, :folded) do
    def entry(title) = entries[title]
    def folded_into(title) = folded.values.filter_map { |owner, row| row if owner == title }
  end

  class << self
    # Tests put their own entries in place; nil reads the shipped file again.
    attr_writer :entries

    def entries
      @entries ||= load(FILE)
    end
  end

  def self.load(path)
    JSON.parse(File.read(path)).map do |row|
      text = row.fetch('text')
      title = row.fetch('article_title')
      raise ArgumentError, "#{title}: the text differs from its digest" unless Digest::SHA256.hexdigest(text) == row.fetch('text_sha256')
      raise ArgumentError, "#{title}: a folded row is not pinned" unless (row.fetch('folds') - row.fetch('pins').keys).empty?
      raise ArgumentError, "#{title}: the reviewed row is not pinned" unless row.fetch('pins').key?(title)

      Entry.new(numac: row.fetch('numac'), language_id: row.fetch('language_id'), article_title: title,
                since: Date.iso8601(row.fetch('since')), pins: row.fetch('pins').freeze, folds: row.fetch('folds').freeze,
                basis: row.fetch('basis').freeze, checked_against: row.fetch('checked_against'),
                checked_on: Date.iso8601(row.fetch('checked_on')), text: text.freeze)
    end.freeze
  end

  # Gives each reviewed article its wording, in memory only, and drops the rows it folds in. Returns the overlay for the
  # reader's notice and the folded rows' anchors, or nil when no wording applies to this page.
  def self.apply!(articles, numac, language_id, entries: self.entries)
    candidates = entries.select { |entry| entry.numac == numac.to_s && entry.language_id == language_id.to_i }
    return if candidates.empty?

    by_title = articles.group_by(&:article_title)
    active = candidates.select { |entry| entry.applies_to?(by_title) }
    return if active.empty?

    folded = {}
    active.each do |entry|
      by_title.fetch(entry.article_title).first.article_text = entry.text
      entry.folds.each { |title| folded[title] = [entry.article_title, by_title.fetch(title).first] }
    end
    articles.reject! { |article| folded.key?(article.article_title) }
    Overlay.new(entries: active.index_by(&:article_title), folded: folded)
  end
end
