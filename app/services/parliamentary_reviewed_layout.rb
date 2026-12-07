# frozen_string_literal: true

require 'digest'
require 'json'

# The optional chamber table is populated by the reviewed-edition publisher.
# Its layout counts lines in documents.content; text never comes from markup.
class ParliamentaryReviewedLayout
  class Invalid < StandardError; end

  TEXT_TAGS = %w[p h1 h2 h3 h4 footer].freeze
  SHA256 = /\A[0-9a-f]{64}\z/
  TABLE = 'reviewed_parliamentary_layouts'

  def self.for_document(db, document)
    return unless RegionalParliamentarySource::PARLIAMENTS.include?(document[:parliament]) && document[:content].present?
    return unless db.get_first_value("SELECT count(*) FROM sqlite_schema WHERE type='table' AND name IN (?, ?) ",
                                     [TABLE, 'regional_parliamentary_sources']) == 2

    values = [document[:id], document[:parliament], document[:language], document[:pdf_url]]
    record = db.get_first_row(<<~SQL, values)
      SELECT l.source_pdf_sha256, l.content_sha256, l.layout_sha256, l.layout_json
      FROM reviewed_parliamentary_layouts l
      JOIN regional_parliamentary_sources r ON r.document_id=l.document_id AND r.parliament=l.parliament AND r.source_id=l.source_id
      WHERE l.document_id=? AND l.parliament=? AND l.language=? AND l.pdf_url=? AND l.format_version=1
    SQL
    return unless record

    pdf_hash, content_hash, layout_hash, json = record
    return unless pdf_hash.to_s.match?(SHA256) && Digest::SHA256.hexdigest(document[:content]) == content_hash
    return unless json.is_a?(String) && Digest::SHA256.hexdigest(json) == layout_hash

    new(document[:content]).render(JSON.parse(json))
  rescue JSON::ParserError, Invalid
    nil
  end

  include ActionView::Helpers::TagHelper
  include ActionView::Helpers::OutputSafetyHelper

  def initialize(content)
    @lines = content.lines(chomp: true)
    @offset = 0
    @tables = 0
  end

  def render(blocks)
    raise Invalid unless blocks.is_a?(Array) && blocks.any?

    rendered = safe_join(blocks.map { |block| render_block(block) }, "\n")
    raise Invalid unless @offset == @lines.length

    rendered
  end

  private

  def take_lines(count, allow_empty: false)
    raise Invalid unless count.is_a?(Integer) && count >= (allow_empty ? 0 : 1) && count <= @lines.length - @offset

    text = @lines.slice(@offset, count)
    @offset += count
    safe_join(text, tag.br)
  end

  def render_block(block)
    raise Invalid unless block.is_a?(Array) && block.length == 2

    kind, value = block
    case kind
    when *TEXT_TAGS then tag.public_send(kind, take_lines(value))
    when 'table' then render_table(value)
    when 'signatures' then render_signatures(value)
    else raise Invalid
    end
  end

  def render_signatures(pairs)
    raise Invalid unless pairs.is_a?(Array) && pairs.any?

    tags = pairs.map do |pair|
      raise Invalid unless pair.is_a?(Array) && pair.length == 2

      safe_join([tag.dt(take_lines(pair[0])), tag.dd(take_lines(pair[1]))])
    end
    tag.dl(safe_join(tags), class: 'grid grid-cols-[auto_1fr] gap-x-4')
  end

  def render_table(rows)
    raise Invalid unless rows.is_a?(Array) && rows.first.is_a?(Array) && rows.first.any?

    @tables += 1
    width = rows.first.size
    headers = {}
    rendered = rows.each_with_index.map do |row, idx|
      raise Invalid unless row.is_a?(Array) && row.size == width

      cells = row.each_with_index.map do |cell, col|
        render_cell(cell, idx, col, width, headers)
      end
      tag.tr(safe_join(cells))
    end
    sections = [tag.thead(rendered.first), tag.tbody(safe_join(rendered.drop(1)))]
    tag.div(tag.table(safe_join(sections), class: 'border-collapse my-4 text-sm'), class: 'overflow-x-auto')
  end

  def render_cell(cell, row, col, width, headers)
    raise Invalid unless cell.is_a?(Array) && cell.size == 3

    role, count, parents = cell
    raise Invalid unless %w[col row subcolumn data].include?(role) && parents.is_a?(Array)
    raise Invalid if (row.zero? && role != 'col') || (row.positive? && role == 'col')

    parent_ids = parents.map { |index| headers.fetch(index) { raise Invalid } }
    attrs = { headers: parent_ids.join(' ').presence, class: 'border px-2 py-1 align-top' }
    return tag.td(take_lines(count, allow_empty: true), **attrs) if role == 'data'

    id = "parl-table-#{@tables}-r#{row + 1}c#{col + 1}"
    headers[(row * width) + col] = id
    attrs[:scope] = role unless role == 'subcolumn'
    tag.th(take_lines(count), **attrs, id: id)
  end
end
