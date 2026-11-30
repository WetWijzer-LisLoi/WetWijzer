# frozen_string_literal: true

module Api
  class BookmarksController < ApplicationController
    before_action :require_user

    # FBL-041: shared bounded pagination contract. limit is clamped, the
    # cursor is an opaque keyset token on (bookmarked_at, id) descending -
    # the same order .recent always used - and the response carries explicit
    # page metadata so existing clients (which sent no params and got
    # everything up to 500) see identical results plus the metadata.
    MAX_PAGE = 500
    IMPORT_MAX_BYTES = 256 * 1024
    CHECK_LIMIT = 200
    # A legislation or FiscoNet NUMAC, or a search result's juris:<id> or parl:<id> (Bookmark::KEY_FORMAT).
    KEY_FORMAT = Bookmark::KEY_FORMAT

    # GET /api/bookmarks
    def index
      limit = params[:limit].presence&.to_i || MAX_PAGE
      return render_code('invalid_limit', :unprocessable_entity) unless limit.between?(1, MAX_PAGE)

      bookmarks = current_user.bookmarks.recent.order(id: :desc)
      bookmarks = bookmarks.by_folder(params[:folder]) if params[:folder].present?

      if params[:cursor].present?
        cursor_at, cursor_id = decode_cursor(params[:cursor])
        return render_code('invalid_cursor', :unprocessable_entity) unless cursor_id

        bookmarks = bookmarks.where(
          '(bookmarked_at < ?) OR (bookmarked_at = ? AND id < ?)',
          cursor_at, cursor_at, cursor_id
        )
      end

      page = bookmarks.limit(limit + 1).to_a
      has_more = page.size > limit
      page = page.first(limit)
      case_numbers = jurisprudence_case_numbers(page)
      parliamentary_titles = parliamentary_bookmark_titles(page)

      render json: {
        bookmarks: page.map { |b| bookmark_json(b, case_numbers, parliamentary_titles) },
        folders: Bookmark.folders_for_user(current_user),
        page: {
          limit: limit,
          has_more: has_more,
          next_cursor: has_more ? encode_cursor(page.last) : nil
        }
      }
    end

    # POST /api/bookmarks
    def create
      # Sol 2026-11-28 14:44:14Z: a key is saved only in a shape the check and the import accept.
      return render_code('invalid_numac', :unprocessable_entity) unless KEY_FORMAT.match?(params[:numac].to_s)

      bookmark = current_user.bookmarks.build(
        numac: params[:numac],
        title: params[:title],
        url: params[:url],
        folder: params[:folder],
        bookmarked_at: Time.current
      )

      if bookmark.save
        render json: { success: true, bookmark: bookmark_json(bookmark) }
      else
        render json: { error: bookmark.errors.full_messages.join(', ') }, status: :unprocessable_entity
      end
    end

    # DELETE /api/bookmarks/:numac
    def destroy
      bookmark = current_user.bookmarks.find_by(numac: params[:numac] || params[:id])
      if bookmark&.destroy
        render json: { success: true }
      else
        render json: { error: 'Bookmark not found' }, status: :not_found
      end
    end

    # PATCH /api/bookmarks/:numac
    def update
      bookmark = current_user.bookmarks.find_by(numac: params[:numac] || params[:id])
      return render json: { error: 'Bookmark not found' }, status: :not_found unless bookmark

      bookmark.update!(folder: params[:folder])
      render json: { success: true, bookmark: bookmark_json(bookmark) }
    end

    # POST /api/bookmarks/import
    # Bulk import from localStorage migration
    IMPORT_LIMIT = 1000 # localStorage migration is a one-shot; cap the batch so
    # an authenticated client can't hold the accounts write lock with a huge POST.

    def import
      if request.content_length.to_i > IMPORT_MAX_BYTES
        return render_code('payload_too_large', :content_too_large)
      end

      items = params[:bookmarks]
      return render_code('missing_bookmarks', :bad_request) unless items.is_a?(Array)
      return render_code('too_many_bookmarks', :unprocessable_entity) if items.size > IMPORT_LIMIT

      # FBL-041: observable import. Every item lands in exactly one bucket,
      # with a per-item error code instead of a silent rescue-and-continue.
      imported = 0
      skipped_existing = 0
      errors = []

      items.each_with_index do |item, index|
        numac = item[:numac].to_s.strip
        next errors << { index: index, code: 'invalid_numac' } unless KEY_FORMAT.match?(numac)

        bookmarked_at = parse_import_timestamp(item[:addedAt])
        next errors << { index: index, code: 'invalid_timestamp' } if bookmarked_at == :invalid

        bookmark = current_user.bookmarks.find_or_initialize_by(numac: numac)
        if bookmark.persisted?
          skipped_existing += 1
          next
        end

        bookmark.assign_attributes(
          title: item[:title].to_s.presence,
          url: item[:url].to_s.presence,
          folder: item[:folder].to_s.presence,
          bookmarked_at: bookmarked_at
        )
        if bookmark.save
          imported += 1
        else
          errors << { index: index, code: 'validation_failed' }
        end
      rescue StandardError => e
        Rails.logger.warn("[BookmarkImport] item #{index} failed: #{e.class}")
        errors << { index: index, code: 'internal_error' }
      end

      render json: {
        success: errors.empty?,
        imported: imported,
        skipped_existing: skipped_existing,
        errors: errors
      }
    end

    # GET /api/bookmarks/check
    # Quick check if a NUMAC is bookmarked (for toggle button state)
    def check
      # Single-numac form: the bookmark toggle button sends ?numac=X and
      # expects {bookmarked: boolean}. It had ALWAYS received a 400 here
      # (the action only accepted the array form), so every toggle's state
      # check silently failed; found by the FBL-041 client audit.
      if params[:numac].present?
        numac = params[:numac].to_s
        return render_code('invalid_numac', :unprocessable_entity) unless KEY_FORMAT.match?(numac)

        return render json: { bookmarked: current_user.bookmarks.exists?(numac: numac) }
      end

      numacs = params[:numacs]
      return render_code('missing_numacs', :bad_request) unless numacs.is_a?(Array)
      return render_code('too_many_numacs', :unprocessable_entity) if numacs.size > CHECK_LIMIT

      cleaned = numacs.map(&:to_s)
      return render_code('invalid_numac', :unprocessable_entity) unless cleaned.all? { |n| KEY_FORMAT.match?(n) }

      bookmarked = current_user.bookmarks.where(numac: cleaned).pluck(:numac)
      render json: { bookmarked: bookmarked }
    end

    private

    def render_code(code, status)
      render json: { error: { code: code } }, status: status
    end

    def encode_cursor(bookmark)
      timestamp = (bookmark.bookmarked_at || Time.at(0)).utc.iso8601(6)
      Base64.urlsafe_encode64("#{timestamp}|#{bookmark.id}", padding: false)
    end

    def decode_cursor(cursor)
      raw = Base64.urlsafe_decode64(cursor.to_s)
      timestamp, id = raw.split('|', 2)
      [Time.iso8601(timestamp), Integer(id)]
    rescue ArgumentError, TypeError
      [nil, nil]
    end

    # Imported timestamps must be real, bounded ISO 8601 instants; anything
    # else is a per-item error, never Time.parse guesswork.
    def parse_import_timestamp(value)
      return Time.current if value.blank?

      parsed = Time.iso8601(value.to_s)
      return :invalid unless parsed.between?(Time.utc(1990), 1.day.from_now)

      parsed
    rescue ArgumentError
      :invalid
    end

    def require_user
      return if current_user

      render json: { error: 'Login required' }, status: :unauthorized
    end

    # kind says which source a key opens; path is that source's own page, built here from the validated key (never
    # by following the stored url, which an import supplies), and reference is a judgment's case number. A judgment
    # whose case row cannot be read has no path. A law opens in the edition it was saved from (legislation_path);
    # without a known edition it has no path, and the page opens it in its own language.
    def bookmark_json(bookmark, case_numbers = {}, parliamentary_titles = parliamentary_bookmark_titles([bookmark]))
      kind, id = Bookmark.source(bookmark.numac)
      reference = case_numbers[id] if kind == :jurisprudence
      path = case kind
             when :jurisprudence then jurisprudence_path(reference) if reference
             when :parliamentary then parliamentary_path(id, same_language: 1) # the document saved, in its own language
             else legislation_path(bookmark)
             end
      {
        numac: bookmark.numac,
        title: parliamentary_titles.fetch(bookmark.numac, bookmark.title),
        url: bookmark.url,
        folder: bookmark.folder,
        bookmarked_at: bookmark.bookmarked_at&.iso8601,
        kind: kind.to_s
      }.merge({ path: path, reference: reference }.compact)
    end

    # Sol 2026-11-28 14:44:14Z: a French result saved from the Dutch site reopened in Dutch. The edition is the
    # language id of the stored url, taken only when that url is this law's own page and the id is one of the three
    # editions; the path is built from the key and that id alone. Any other url (an older bookmark, an import, a
    # tampered one) gives no path.
    LAW_EDITIONS = %w[1 2 3].freeze

    def legislation_path(bookmark)
      uri = URI.parse(bookmark.url.to_s)
      return nil unless uri.path == show_law_path(bookmark.numac)

      language = Rack::Utils.parse_query(uri.query.to_s)['language_id']
      show_law_path(bookmark.numac, language_id: language) if language.is_a?(String) && LAW_EDITIONS.include?(language)
    rescue URI::InvalidURIError
      nil
    end

    PARLIAMENTARY_TITLE_FIELDS = %i[id title parliament legislature dossier_number document_number document_type language].freeze

    # Older search results saved the raw catalogue title, shortened to 200 characters.
    # Resolve those labels when reading so imported or user-supplied names stay intact.
    def parliamentary_bookmark_titles(bookmarks)
      by_id = bookmarks.filter_map do |bookmark|
        kind, id = Bookmark.source(bookmark.numac)
        [id, bookmark] if kind == :parliamentary
      end.to_h
      return {} if by_id.empty? || !File.file?(ParliamentaryRelations.chamber_db_path)

      # With the opening of a document the own-heading rule can apply to, so the title names the type its page reads.
      rows = ParliamentaryRelations.chamber_db.execute(<<~SQL, [by_id.keys.to_json])
        SELECT #{PARLIAMENTARY_TITLE_FIELDS.join(', ')},
               CASE WHEN length(title) = #{ParliamentaryHelper::LEGACY_TITLE_CUT} THEN substr(content, 1, 4000) END AS cover,
               #{ParliamentaryHelper::OWN_HEADING_SQL} AS opening
        FROM documents WHERE id IN (SELECT value FROM json_each(?))
      SQL
      rows.each_with_object({}) do |row, titles|
        document = PARLIAMENTARY_TITLE_FIELDS.zip(row).to_h
        document[:cover], document[:opening] = row.last(2)
        bookmark = by_id.fetch(document[:id])
        next unless generated_parliamentary_title?(bookmark, document)

        title = helpers.parliamentary_bookmark_title(document)
        titles[bookmark.numac] = title if title.present?
      end
    rescue SQLite3::Exception, SystemCallError => e
      Rails.logger.warn("[Bookmarks] parliamentary titles unavailable: #{e.class}")
      {}
    end

    def generated_parliamentary_title?(bookmark, document)
      saved = bookmark.title
      return true if saved.blank? || saved == bookmark.numac

      former = document[:title].presence || document[:document_number].presence || document[:dossier_number].to_s
      return true if saved == former.truncate(200)

      # The labels generated before a rule or a name changed (a custom title is never one of them): before 1.1.127 a
      # document the own-heading rule or a correction by number has retyped since was named by its stored type (Sol
      # 2026-11-29 21:37:49Z), and until 1.1.128 a type without names of its own was named as stored, a "resolutie" as
      # "Resolutie" also on the French site, while a proposal to amend the Rules had no type (Sol 2026-11-30
      # 02:23:54Z: the French record of 55K2145001 read "DOC 55 2145/001 · PROPOSITION modifiant le Règlement ...").
      # Each with the stored title too where the document's own is shown since 1.1.128 (Sol 2026-11-30 03:08:31Z).
      types = [document[:document_type].to_s, helpers.parliamentary_document_type(document)].uniq
      former_labels = types.product([false, true]).map do |type, stored_title|
        helpers.parliamentary_bookmark_title(document, type_key: type, former_label: true, stored_title: stored_title)
      end
      return true if former_labels.include?(saved)

      # A later catalogue repair may complete a word cut in the original import.
      # Recognize this only on the saved document's own link and at the known cutoff.
      return false unless ParliamentaryHelper.legacy_cut_title?(saved) && saved[-1].match?(/\p{L}/) &&
                          former[saved.length].to_s.match?(/\p{L}/) && former.tr('’', "'").start_with?(saved.tr('’', "'"))

      URI.parse(bookmark.url.to_s).path == parliamentary_path(document[:id])
    rescue URI::InvalidURIError
      false
    end

    # The case numbers of the page's juris:<id> bookmarks, in one query of the jurisprudence corpus. None when it
    # cannot be read: those bookmarks then have no path, and the page stays usable.
    def jurisprudence_case_numbers(bookmarks)
      ids = bookmarks.filter_map do |bookmark|
        kind, id = Bookmark.source(bookmark.numac)
        id if kind == :jurisprudence
      end
      return {} if ids.empty?

      CourtCase.where(id: ids).pluck(:id, :case_number).to_h
    rescue StandardError => e
      Rails.logger.warn("[Bookmarks] case numbers unavailable: #{e.class}")
      {}
    end
  end
end
